//! **The host's end of cues** (docs/NETWORKING.md → "Cues"): what its game
//! plays goes to every client that should see it, beside the snapshots.
//!
//! **Who hears of one** is decided as it plays, once: the one player it is
//! `to`; with a `range`, everyone whose player is that near; about an entity,
//! every client that is told of it, or of the `Replicated` thing it is a part
//! of (`relevance.zig`); at a place, everyone within the project's own distance
//! (`project.json` → `net.relevance`), if it has one. What is kept from a
//! client stays so: nothing that happens to it, or to its parts, is told, not
//! even where.
//!
//! **Each client gets each of its cues** `cues.repeats` times, in messages that
//! may be lost, those it had least often first and of those the newest: a burst
//! is spread over the next snapshots and none of it waits behind the copies of
//! another. One that found no room before it was over is counted (`dropped`).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const cue_file = @import("../cues/cue_file.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const cues = @import("cues.zig");
const host_actions = @import("host_actions.zig");
const HostRoster = @import("host_roster.zig").HostRoster;
const log = @import("../util/log.zig").scoped(.net);
const player_slot = @import("../components/player_slot.zig");
const relevance = @import("relevance.zig");
const session_mod = @import("session.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const distance = @import("state_sync_client.zig").distance;

/// Bytes of cues one client is sent with one snapshot.
pub const budget: usize = 320;
/// The most cues waiting to be sent: past it the oldest is dropped.
pub const max_waiting: usize = 512;
/// Rays cast between two snapshots for things nobody looked at yet, when
/// something happens to them.
const rays_a_snapshot: u32 = 256;

/// A bit for each player's slot.
const Slots = std.StaticBitSet(session_mod.max_peers + 1);

const Waiting = struct {
    sent: cues.Sent,
    /// The game's own count of it (`cue_ops.Played.number`).
    own: u32,
    /// Where it was, in the world.
    at: [3]f32,
    placed: bool,
    /// It rides on the entity or moves it: no use without.
    needs_entity: bool,
    born: u64,
    /// The players who hear of it.
    hears: Slots,
    /// How often each was sent it, by slot.
    rides: [session_mod.max_peers + 1]u8 = @splat(0),

    fn owes(self: *const Waiting, slot: usize) bool {
        return self.hears.isSet(slot) and self.rides[slot] < cues.repeats;
    }

    fn owesAnyone(self: *const Waiting) bool {
        var slots = self.hears.iterator(.{});
        while (slots.next()) |slot| if (self.owes(slot)) return true;
        return false;
    }

    fn wasSent(self: *const Waiting) bool {
        return !std.mem.allEqual(u8, &self.rides, 0);
    }
};

/// One client, as deciding and sending need it.
pub const Client = struct {
    peer: u8,
    slot: u8,
    /// What it has.
    has: *const HostRoster,
    /// Where its player is and what they see.
    viewer: *relevance.Viewer,
    /// It has the scene the host is in, as that was at this `write_revision`:
    /// what is no younger has the same id there.
    began: u64,
};

/// Everyone a cue may be for, while the game steps.
pub const Audience = struct {
    scene: relevance.Scene,
    clients: []const Client,
    /// The `Replicated` things of the last snapshot, and their births: one that
    /// came since is on nobody's list.
    known: *const std.AutoHashMapUnmanaged(Entity, u64),
};

pub const Stats = struct {
    /// Cues the game played for someone else.
    played: u64 = 0,
    /// Cues sent, counted once a client and a ride.
    sent: u64 = 0,
    bytes: u64 = 0,
    /// Cues one of the clients they were for was never sent, counted once a
    /// client.
    dropped: u64 = 0,
};

pub const HostCues = struct {
    allocator: Allocator,
    waiting: std.ArrayList(Waiting) = .empty,
    names: std.ArrayList(cue_ops.Name) = .empty,
    /// Names each player has been told, from the first; by slot.
    told: [session_mod.max_peers + 1]u16 = @splat(0),
    next: u32 = 1,
    /// The project's own distance, for what happens at a place; 0: none.
    radius: f32 = 0,
    /// What the clients' players started, while the game steps.
    makers: ?*const host_actions.HostActions = null,
    /// The clients, while the game steps.
    audience: ?Audience = null,
    rays: u32 = rays_a_snapshot,
    said_dropped: bool = false,
    said_names: bool = false,
    stats: Stats = .{},

    pub fn init(allocator: Allocator) HostCues {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HostCues) void {
        self.waiting.deinit(self.allocator);
        self.names.deinit(self.allocator);
    }

    /// The player on `slot` comes, or is gone: the next one there knows no name,
    /// and nothing that was played before is for them.
    pub fn changeOver(self: *HostCues, slot: u8) void {
        if (slot >= self.told.len) return;
        self.told[slot] = 0;
        self.hush(slot);
    }

    /// Nothing that was played before is for the player on `slot`.
    pub fn hush(self: *HostCues, slot: u8) void {
        if (slot >= self.told.len) return;
        for (self.waiting.items) |*waiting| {
            waiting.hears.unset(slot);
            waiting.rides[slot] = 0;
        }
    }

    pub fn sink(self: *HostCues) cue_ops.Sink {
        return .{ .ctx = self, .played = played, .maker = maker, .host_id = hostId, .take_back = takeBack };
    }

    fn maker(ctx: *anyopaque, session: *Session, entity: Entity) ?cue_ops.Part {
        const self: *HostCues = @ptrCast(@alignCast(ctx));
        const makers = self.makers orelse return null;
        const made = makers.madeBy(&session.world, entity) orelse return null;
        return .{ .slot = made.slot, .number = made.number, .made = made.ordinal +| 1 };
    }

    fn hostId(_: *anyopaque, entity: Entity) Entity {
        return entity;
    }

    fn played(ctx: *anyopaque, session: *Session, cue: *const cue_file.Cue, one: *const cue_ops.Played) void {
        const self: *HostCues = @ptrCast(@alignCast(ctx));
        var waiting = Waiting{
            .own = one.number,
            .sent = .{
                .number = self.next,
                .tick = one.tick,
                .entity = one.entity,
                .normal = if (one.normal) |normal| .{ normal[0], normal[1], normal[2] } else null,
                .scale = one.scale,
                .seed = if (one.seeded) one.seed else null,
                .nth = one.nth,
                .part = one.part,
            },
            .at = .{ one.at[0], one.at[1], one.at[2] },
            .placed = one.placed,
            .needs_entity = cue.effect_len == 0 and cue.sound_len == 0,
            .born = if (one.entity) |entity| session.world.entity_table.birth(entity) else 0,
            .hears = .empty,
        };
        const audience = &(self.audience orelse return);
        for (audience.clients) |*client| {
            if (client.slot >= waiting.rides.len) continue;
            if (self.isFor(audience, client, &waiting, cue.range, one.to)) waiting.hears.set(client.slot);
        }
        if (waiting.hears.count() == 0) return;
        waiting.sent.name = self.nameIndex(&one.name) orelse return self.drop(&waiting);
        if (self.waiting.items.len >= max_waiting) {
            const oldest = self.waiting.orderedRemove(0);
            self.drop(&oldest);
        }
        self.waiting.append(self.allocator, waiting) catch return self.drop(&waiting);
        self.next +%= 1;
        self.stats.played += 1;
    }

    /// The last ones were part of an action that was refused: nobody hears of
    /// them.
    fn takeBack(ctx: *anyopaque, count: u64) void {
        const self: *HostCues = @ptrCast(@alignCast(ctx));
        while (self.waiting.getLastOrNull()) |last| {
            if (last.own <= count or last.wasSent()) return;
            _ = self.waiting.pop();
            self.next -%= 1;
            self.stats.played -|= 1;
        }
    }

    fn nameIndex(self: *HostCues, name: *const cue_ops.Name) ?u16 {
        for (self.names.items, 0..) |*known, index| {
            if (std.mem.eql(u8, known.slice(), name.slice())) return @intCast(index);
        }
        if (self.names.items.len >= cues.max_names) {
            if (!self.said_names) log.warn("net: more than {d} different cues in one match: \"{s}\" and the others after it are played by the host alone", .{ cues.max_names, name.slice() });
            self.said_names = true;
            return null;
        }
        self.names.append(self.allocator, name.*) catch return null;
        return @intCast(self.names.items.len - 1);
    }

    // ─── Who hears of it ────────────────────────────────────────────────

    /// Whether what just happened is for `client`.
    fn isFor(self: *HostCues, audience: *const Audience, client: *const Client, waiting: *const Waiting, range: f32, to: u8) bool {
        if (to != 0) return client.slot == to;
        const world = audience.scene.world;
        // It says how far it carries: steps behind a wall, a blast over a hill.
        if (range > 0) {
            const near = standsAt(world, client.slot) orelse return false;
            return distance(near, waiting.at) <= range;
        }
        const entity = waiting.sent.entity orelse return self.carries(world, client.slot, waiting);
        const holder = if (world.getComponent(entity, components.Replicated) != null) entity else relevance.holderOf(world, entity);
        if (holder) |thing| return self.isTold(audience, client, thing);
        // Who loaded the scene has what it came with. What was made since, and
        // is under nothing that is sent, is a place to them.
        if (waiting.born <= client.began) return true;
        return !waiting.needs_entity and self.carries(world, client.slot, waiting);
    }

    /// Whether `client` is told of `thing`: it has it, or will.
    fn isTold(self: *HostCues, audience: *const Audience, client: *const Client, thing: Entity) bool {
        const world = audience.scene.world;
        if (audience.known.get(thing) == world.entity_table.birth(thing)) {
            if (client.has.has(thing)) return true;
            if (client.has.out.contains(thing)) return false;
        }
        const kept = relevance.decideNow(&audience.scene, client.viewer, thing, false, &self.rays) catch return false;
        return kept == null;
    }

    /// Whether what happens at a place is near enough for the project to tell of
    /// it.
    fn carries(self: *const HostCues, world: *const World, slot: u8, waiting: *const Waiting) bool {
        if (!(self.radius > 0)) return true;
        const near = standsAt(world, slot) orelse return true;
        return distance(near, waiting.at) <= self.radius;
    }

    /// Where the player on `slot` is.
    fn standsAt(world: *const World, slot: u8) ?[3]f32 {
        return relevance.placeOf(world, player_slot.playerOf(world, slot), slot);
    }

    // ─── What goes out ──────────────────────────────────────────────────

    /// The cues `client` should see, beside its snapshot of `tick`.
    pub fn send(self: *HostCues, session: *Session, net: *session_mod.NetSession, client: Client, tick: u64) error{OutOfMemory}!void {
        if (self.waiting.items.len == 0) return;
        var chosen: [cues.max_count]cues.Sent = undefined;
        const list = self.choose(&session.world, client, tick, &chosen);
        if (list.len == 0) return;
        try self.tellNames(net, client, list);
        var buffer: [budget + 8]u8 = undefined;
        const bytes = cues.encode(&buffer, list, tick) orelse return;
        net.send(client.peer, .cues, bytes, false) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return;
        };
        self.rode(client.slot, list);
        self.stats.bytes += bytes.len;
    }

    /// What `client` should hear of beside its snapshot of `tick`, as much as
    /// the budget holds, by number.
    pub fn choose(self: *const HostCues, world: *const World, client: Client, tick: u64, chosen: *[cues.max_count]cues.Sent) []const cues.Sent {
        var message = Message{ .list = chosen, .tick = tick };
        for (0..cues.repeats) |rides| {
            var index = self.waiting.items.len;
            while (index > 0) {
                index -= 1;
                const waiting = &self.waiting.items[index];
                if (!waiting.hears.isSet(client.slot) or waiting.rides[client.slot] != rides) continue;
                const sent = forClient(world, waiting, client) orelse continue;
                if (!message.take(&sent)) return message.list[0..message.len];
            }
        }
        return message.list[0..message.len];
    }

    /// `list` is on its way to the player on `slot`.
    pub fn rode(self: *HostCues, slot: u8, list: []const cues.Sent) void {
        var index: usize = 0;
        for (list) |*sent| {
            // Both go up by number.
            while (self.waiting.items[index].sent.number != sent.number) index += 1;
            self.waiting.items[index].rides[slot] += 1;
        }
        self.stats.sent += list.len;
    }

    /// Every client has been served: what all have had often enough goes, and
    /// what is over.
    pub fn sweep(self: *HostCues, tick: u64) void {
        self.rays = rays_a_snapshot;
        var kept: usize = 0;
        for (self.waiting.items) |*waiting| {
            if (tick > waiting.sent.tick + cues.max_age) {
                self.drop(waiting);
                continue;
            }
            if (!waiting.owesAnyone()) continue;
            self.waiting.items[kept] = waiting.*;
            kept += 1;
        }
        self.waiting.items.len = kept;
    }

    /// It will not be sent any more: whoever never was sent it goes without.
    fn drop(self: *HostCues, waiting: *const Waiting) void {
        var without: u64 = 0;
        var slots = waiting.hears.iterator(.{});
        while (slots.next()) |slot| without += @intFromBool(waiting.rides[slot] == 0);
        self.stats.dropped += without;
        if (without == 0 or self.said_dropped) return;
        self.said_dropped = true;
        log.warn("net: more cues at once than a client is sent in half a second ({d} bytes a snapshot): some are never played on its machine", .{budget});
    }

    /// The name the wire's number `index` stands for.
    pub fn nameOf(self: *const HostCues, index: u16) []const u8 {
        return if (index < self.names.items.len) self.names.items[index].slice() else "";
    }

    fn tellNames(self: *HostCues, net: *session_mod.NetSession, client: Client, list: []const cues.Sent) error{OutOfMemory}!void {
        if (client.slot >= self.told.len) return;
        const told = &self.told[client.slot];
        var needed: usize = 0;
        for (list) |*sent| needed = @max(needed, sent.name + 1);
        while (told.* < needed) {
            var buffer: [1024]u8 = undefined;
            var count: usize = 0;
            const bytes = cues.encodeNames(&buffer, self.names.items[told.*..], told.*, &count);
            if (count == 0) return;
            net.send(client.peer, .cue_names, bytes, true) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // The reliable window is full: with the next cues.
                return;
            };
            told.* += @intCast(count);
        }
    }
};

/// `waiting` as `client`, who hears of it, can place it: on the thing it is
/// about where that client has it, else where it happened. Null: not now.
fn forClient(world: *const World, waiting: *const Waiting, client: Client) ?cues.Sent {
    var sent = waiting.sent;
    if (sent.part) |part| {
        if (part.slot != client.slot) sent.part = null;
    }
    if (sent.entity) |entity| {
        const alive = world.isAlive(entity) and world.entity_table.birth(entity) == waiting.born;
        if (alive and hasIt(world, client.has, entity, waiting.born, client.began)) {
            if (!waiting.placed) return sent;
            const now = world_matrices.positionOf(world, entity);
            sent.at = .{ waiting.at[0] - now[0], waiting.at[1] - now[1], waiting.at[2] - now[2] };
            return sent;
        }
        if (waiting.needs_entity) return null;
    }
    sent.entity = null;
    sent.at = waiting.at;
    return sent;
}

/// Whether the client has `entity` itself, by an id both know.
fn hasIt(world: *const World, has: *const HostRoster, entity: Entity, born: u64, began: u64) bool {
    if (world.getComponent(entity, components.Replicated) != null) return has.has(entity);
    if (has.hasPart(entity, born)) return true;
    if (born > began) return false;
    // It came with the scene, and stays where the client has what it is under.
    const holder = relevance.holderOf(world, entity) orelse return true;
    return has.has(holder);
}

/// One message as it is put together: its cues by number, and the bits they
/// take.
const Message = struct {
    list: *[cues.max_count]cues.Sent,
    len: usize = 0,
    bits: usize = cues.header_bits,
    tick: u64,

    /// Take `sent` in, in its place, if it finds room.
    fn take(self: *Message, sent: *const cues.Sent) bool {
        if (self.len == self.list.len) return false;
        var at = self.len;
        while (at > 0 and @as(i32, @bitCast(self.list[at - 1].number -% sent.number)) > 0) at -= 1;
        var bits = self.bits + cues.sizeOf(sent, self.before(at, sent), self.tick);
        if (at < self.len) {
            // The next one is counted from this one now.
            const next = &self.list[at];
            bits += cues.sizeOf(next, sent.number, self.tick);
            bits -= cues.sizeOf(next, self.before(at, next), self.tick);
        }
        if (bits > budget * 8) return false;
        std.mem.copyBackwards(cues.Sent, self.list[at + 1 .. self.len + 1], self.list[at..self.len]);
        self.list[at] = sent.*;
        self.len += 1;
        self.bits = bits;
        return true;
    }

    /// The number one at `at` is counted from; the first, from its own.
    fn before(self: *const Message, at: usize, one: *const cues.Sent) u32 {
        return if (at > 0) self.list[at - 1].number else one.number -% 1;
    }
};

test {
    _ = @import("host_cues_tests.zig");
}
