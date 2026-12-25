//! **What the host's world has, as this client is told it** (docs/NETWORKING.md
//! → "What appears and what goes"): the client's end of `roster.zig`.
//!
//! A client draws the others in the past, so what it is told of now is not in
//! the picture yet. **A thing comes and goes when the picture gets there**: a
//! bullet is drawn from the muzzle to the wall and not a metre less, and the
//! crate that was there before a new one on its id is drawn until it went.
//! Until then what the snapshots say of it is kept (`Mode.waiting`).
//!
//! What this person acts on is in the present, and comes and goes at once: what
//! is their player's, what an action of theirs made or took, and what is within
//! `Options.prediction_radius` of them (the coin under their hand). What is
//! their player's comes in one piece (`Teller.together`), however many messages
//! it took: its script runs here, and finds its parts as it starts.
const std = @import("std");
const components = @import("../components/mod.zig");
const description = @import("description.zig");
const entity_remap = @import("../scene/entity_remap.zig");
const client_actions = @import("client_actions.zig");
const json_depth = @import("../util/json_depth.zig");
const ops_mod = @import("../ops/ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const relevance = @import("relevance.zig");
const replication = @import("replication.zig");
const roster = @import("roster.zig");
const serialization = @import("../scene/serialization.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const sync = @import("state_sync.zig");
const client_mod = @import("state_sync_client.zig");
const placed = @import("../effects/placed.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Description = description.Description;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const null_entity = sparse_set.null_entity;
const Remote = client_mod.Remote;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;

/// The most things a client keeps for a host, here or still to come, and the
/// most parts it makes for one.
pub const max_things: usize = 4096;
/// The most bytes of descriptions kept for what is still to come.
pub const max_described: usize = 8 << 20;
/// Ticks past the newest snapshot the host may speak of, one minute: no link
/// lives that long without a word, so no host has got there.
pub const max_ahead: u64 = 3600;
const max_parts_here: usize = 16 * 1024;
const max_depth: usize = 64;

/// Something the picture has not got to yet.
const Event = struct {
    /// The host's tick of it, and how far behind the others the thing is drawn
    /// (`Remote.late`).
    due: u64,
    host_id: Entity,
    /// Which thing of that id (`Remote.number`).
    number: u32,
    goes: bool,
    /// Until all of the own player's things are told, whatever `due` says.
    waits: bool = false,
};

/// A thing still drawn although its id is another's by now.
const Replaced = struct { host_id: Entity, remote: Remote };

/// What came under a thing and has no `Replicated` of its own; `of` is null
/// once that thing went and left it behind. `number`: the entry that told of
/// both.
pub const Part = struct { local: EntityRef, of: ?Entity, number: u32 };

pub const ClientRoster = struct {
    allocator: Allocator,
    listener: roster.Listener,
    /// How many entries the host knows to be read.
    acked: u32 = 0,
    /// What is still to come and to go, in the host's order.
    coming: std.ArrayList(Event) = .empty,
    replaced: std.ArrayList(Replaced) = .empty,
    /// The parts here, by the host's ids.
    parts: std.AutoHashMapUnmanaged(Entity, Part) = .empty,
    /// Bytes of descriptions kept, at most: what was made since is counted
    /// until `hasRoom` looks again.
    described: usize = 0,
    /// What is told now is the own player's, and comes in one piece.
    together: bool = false,

    pub fn init(allocator: Allocator) ClientRoster {
        return .{ .allocator = allocator, .listener = .init(allocator) };
    }

    pub fn deinit(self: *ClientRoster) void {
        self.listener.deinit();
        self.coming.deinit(self.allocator);
        for (self.replaced.items) |*old| old.remote.deinit(self.allocator);
        self.replaced.deinit(self.allocator);
        self.parts.deinit(self.allocator);
    }

    /// **This machine's game went to another scene**: nothing of what the host
    /// told is here, or will be.
    pub fn startAgain(self: *ClientRoster) void {
        self.coming.clearRetainingCapacity();
        for (self.replaced.items) |*old| old.remote.deinit(self.allocator);
        self.replaced.clearRetainingCapacity();
        self.parts.clearRetainingCapacity();
        self.described = 0;
        self.together = false;
    }

    // ─── What the host tells ────────────────────────────────────────────────

    /// A message of the host's stream.
    pub fn receive(self: *ClientRoster, client: *Client, session: *Session, bytes: []const u8) error{OutOfMemory}!void {
        const was_broken = self.listener.broken;
        try self.listener.take(bytes);
        while (try self.listener.next()) |entry| {
            // Or a changed host has a thing wait for ever, and another, ….
            if (client.clock_set and entry.tick > client.newest_tick + max_ahead) {
                self.listener.broken = true;
                break;
            }
            // About a scene this machine has left.
            if (client.elsewhere and entry.what != .scene) continue;
            switch (entry.what) {
                .scene => |load| if (load == client.loads) {
                    client.elsewhere = false;
                    client.since = entry.tick;
                },
                .away => {
                    client.cues.began = 0;
                    client.actions.shared.clearRetainingCapacity();
                },
                .spawn => |told| try self.appear(client, session, told, entry.tick, false),
                .shown => |told| try self.appear(client, session, told, entry.tick, true),
                .gone => |gone| try self.disappear(client, session, gone.entity, entry.tick, gone.stays, false),
                .left => |host_id| try self.disappear(client, session, host_id, entry.tick, .none, true),
                .together => |begins| {
                    self.together = begins;
                    if (!begins) try self.bringOwn(client, session);
                },
            }
        }
        if (self.listener.broken and !was_broken) log.warn("net: what the host tells of its world cannot be read: nothing new appears here from now on", .{});
    }

    /// Whether the first `number` entries are read, or nothing more ever is.
    pub fn hasRead(self: *const ClientRoster, number: u32) bool {
        return self.listener.broken or @as(i32, @bitCast(self.listener.count -% number)) >= 0;
    }

    /// Tell the host how much of it was read, once a frame.
    pub fn acknowledge(self: *ClientRoster, client: *Client) error{OutOfMemory}!void {
        if (self.acked == self.listener.count) return;
        const host_peer = client.net.hostPeer() orelse return;
        var buffer: [10]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        roster.writeVarint(&writer, self.listener.count) catch return;
        client.net.send(host_peer.id, .roster_ack, writer.buffered(), true) catch |err| {
            // No room in its window: the next frame says it.
            return if (err == error.OutOfMemory) error.OutOfMemory else {};
        };
        self.acked = self.listener.count;
    }

    /// A thing is there at the host's `tick`. `was_there`: before too, and only
    /// now it is this client's to see, so there is no moment for the picture to
    /// wait for, and who runs round a corner finds it there.
    fn appear(self: *ClientRoster, client: *Client, session: *Session, bytes: []const u8, tick: u64, was_there: bool) error{OutOfMemory}!void {
        const told = Description.read(bytes) orelse return;
        if (told.host_id == null_entity or !self.hasRoom(client, bytes.len)) return;
        const start = try readStart(client, session, &told) orelse return;
        try self.coming.ensureUnusedCapacity(self.allocator, 1);
        try client.remotes.ensureUnusedCapacity(self.allocator, 1);
        if (client.remotes.getPtr(told.host_id)) |older| {
            // One that is not said to be gone: no host tells of two at once.
            if (older.until == null) return;
            try self.replaced.append(self.allocator, .{ .host_id = told.host_id, .remote = older.* });
            _ = client.remotes.remove(told.host_id);
        }
        const number = self.listener.count;
        const late = if (told.parent) |parent| @max(start.late, self.laterAbove(client, parent)) else start.late;
        client.remotes.putAssumeCapacity(told.host_id, .{
            .local = null_entity,
            .layout = start.layout,
            .mode = .waiting,
            .from = tick,
            .number = number,
            .late = late,
            .spawned_as = try self.allocator.dupe(u8, bytes),
        });
        self.described += bytes.len;
        client.stats.spawns_received += 1;
        if (was_there) client.stats.relevance_enters += 1;

        if (told.extra.made) |made| {
            if (made.slot == client.local_slot) {
                if (client.actions.adopt(session, made.number, made.ordinal)) |own| return self.keepOwn(client, session, told, own);
            }
        }
        if (self.together) return self.coming.appendAssumeCapacity(.{ .due = tick, .host_id = told.host_id, .number = number, .goes = false, .waits = true });
        if (was_there or isDrawn(client, tick + late) or start.slot == client.local_slot or isNear(client, session, start.place)) {
            return self.makeNow(client, session, told.host_id, number, 0);
        }
        self.coming.appendAssumeCapacity(.{ .due = tick + late, .host_id = told.host_id, .number = number, .goes = false });
    }

    /// Whether one more thing is kept, whose description is `len` bytes.
    fn hasRoom(self: *ClientRoster, client: *const Client, len: usize) bool {
        if (client.remotes.count() + self.replaced.items.len >= max_things) return false;
        if (self.described + len <= max_described) return true;
        self.described = 0;
        var remotes = client.remotes.valueIterator();
        while (remotes.next()) |remote| self.described += if (remote.spawned_as) |text| text.len else 0;
        for (self.replaced.items) |*old| self.described += if (old.remote.spawned_as) |text| text.len else 0;
        return self.described + len <= max_described;
    }

    /// How far behind the others what the host calls `parent` is drawn. One
    /// that is not here yet may be a part of anything still to come.
    fn laterAbove(self: *const ClientRoster, client: *const Client, parent: Entity) u32 {
        if (client.remotes.getPtr(parent)) |remote| return remote.late;
        if (self.parts.get(parent)) |part| {
            const whole = client.remotes.getPtr(part.of orelse return 0) orelse return 0;
            return whole.late;
        }
        var latest: u32 = 0;
        for (self.coming.items) |event| {
            if (event.goes) continue;
            if (client.remotes.getPtr(event.host_id)) |remote| latest = @max(latest, remote.late);
        }
        return latest;
    }

    fn disappear(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity, tick: u64, stays: roster.Stays, relevance_only: bool) error{OutOfMemory}!void {
        const remote = client.remotes.getPtr(host_id) orelse return;
        if (remote.until != null) return;
        switch (stays) {
            .none => {},
            .all => remote.leaves_all = true,
            .these => |parts| remote.leaves = try self.allocator.dupe(Entity, parts),
        }
        remote.hides = relevance_only;
        remote.until = tick;
        if (relevance_only) client.stats.relevance_leaves += 1 else client.stats.despawns_received += 1;
        const due = tick + remote.late;
        const at_once = isDrawn(client, due) or switch (remote.mode) {
            .waiting => false,
            .proxy => isNear(client, session, placeOf(&session.world, remote.local)),
            .owned, .predicted, .held, .ghost => true,
        };
        if (at_once) return self.remove(client, session, host_id, remote.number);
        try self.coming.append(self.allocator, .{ .due = due, .host_id = host_id, .number = remote.number, .goes = true });
    }

    /// **What is due at the render clock comes and goes**, before anything is
    /// drawn.
    pub fn comeAndGo(self: *ClientRoster, client: *Client, session: *Session) error{OutOfMemory}!void {
        var kept: usize = 0;
        for (self.coming.items) |event| {
            if (event.waits or !isDrawn(client, event.due)) {
                self.coming.items[kept] = event;
                kept += 1;
            } else if (event.goes) {
                self.remove(client, session, event.host_id, event.number);
            } else try self.makeNow(client, session, event.host_id, event.number, 0);
        }
        self.coming.shrinkRetainingCapacity(kept);
    }

    /// All of the own player's things are told: they come.
    fn bringOwn(self: *ClientRoster, client: *Client, session: *Session) error{OutOfMemory}!void {
        var kept: usize = 0;
        for (self.coming.items) |event| {
            if (event.waits) {
                try self.makeNow(client, session, event.host_id, event.number, 0);
            } else {
                self.coming.items[kept] = event;
                kept += 1;
            }
        }
        self.coming.shrinkRetainingCapacity(kept);
    }

    /// Whether the picture has got to `tick`.
    fn isDrawn(client: *const Client, tick: u64) bool {
        return !client.clock_set or @as(f64, @floatFromInt(tick)) <= client.render_tick;
    }

    /// Whether `place` is so near the own player that it is acted on in the
    /// present.
    fn isNear(client: *const Client, session: *const Session, place: ?[3]f32) bool {
        const radius = client.options.prediction_radius;
        const at = place orelse return false;
        if (!(radius > 0)) return false;
        const own = relevance.anchorOf(&session.world, client.local_slot) orelse return false;
        return client_mod.distance(own, at) <= radius;
    }

    fn placeOf(world: *const World, local: Entity) ?[3]f32 {
        if (!world.isAlive(local) or world.getComponent(local, components.Transform) == null) return null;
        const at: [4]f32 = world_matrices.positionOf(world, local);
        return .{ at[0], at[1], at[2] };
    }

    /// What must be known of a thing before it is made.
    const Start = struct {
        layout: *const replication.Layout,
        /// The player it belongs to, 0 for none.
        slot: u8,
        /// Where it stands, when it stands under nothing.
        place: ?[3]f32,
        /// Ticks it is drawn behind the others for its own rate.
        late: u32,
    };

    /// Null for a description of nothing the snapshots could send.
    fn readStart(client: *Client, session: *Session, told: *const Description) error{OutOfMemory}!?Start {
        var parsed = parse(client.allocator, told.json) orelse return null;
        defer parsed.deinit();
        const fields = &parsed.value.object;
        const spec = readComponent(components.Replicated, session, fields, "Replicated") orelse return null;
        const layout = client.layouts.get(&session.registry, &spec) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const above: ?Entity = if (told.parent) |parent| client.roster.localOf(client, &session.world, parent) else null;
        const slot = if (readComponent(components.PlayerSlot, session, fields, "PlayerSlot")) |own|
            own.slot
        else if (above) |parent| sync.ownerSlot(&session.world, parent) else 0;
        const place: ?[3]f32 = if (told.parent != null) null else if (readComponent(components.Transform, session, fields, "Transform")) |transform|
            .{ transform.position[0], transform.position[1], transform.position[2] }
        else
            null;
        return .{ .layout = layout, .slot = slot, .place = place, .late = client.laterOf(&spec, layout) };
    }

    fn readComponent(comptime Component: type, session: *Session, fields: *const std.json.ObjectMap, name: []const u8) ?Component {
        const value = fields.get(name) orelse return null;
        const meta = session.registry.getMetaByName(name) orelse return null;
        var component = Component{};
        var diag = serialization.Diag{ .hold_range = true };
        serialization.applyComponentJsonRegistryDiag(&session.registry, meta, @ptrCast(&component), value, &diag) catch {};
        return component;
    }

    /// The components of a description, when they are any.
    fn parse(allocator: Allocator, json: []const u8) ?std.json.Parsed(std.json.Value) {
        if (json_depth.exceeds(json, json_depth.max_depth)) return null;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return null;
        if (parsed.value == .object) return parsed;
        parsed.deinit();
        return null;
    }

    // ─── What is here ───────────────────────────────────────────────────────

    /// Where the host's `host_id` is in this world, null when it is not.
    pub fn localOf(self: *const ClientRoster, client: *const Client, world: *const World, host_id: Entity) ?Entity {
        if (client.remotes.getPtr(host_id)) |remote| return if (world.isAlive(remote.local)) remote.local else null;
        if (self.parts.get(host_id)) |part| return part.local.get(world);
        return if (isOfScene(client, world, host_id)) host_id else null;
    }

    /// The part an entity of this world is, null when it is none.
    pub fn partOf(self: *const ClientRoster, client: *const Client, world: *const World, local: Entity) ?*const Part {
        const part = self.parts.getPtr(client.hostOf(local)) orelse return null;
        return if (part.local.eql(.of(world, local))) part else null;
    }

    /// Whether an entity here is the scene's: both ends have it on this id.
    fn isOfScene(client: *const Client, world: *const World, entity: Entity) bool {
        return world.isAlive(entity) and world.entity_table.birth(entity) <= client.cues.began;
    }

    /// Whether an entity of a thing that is one here (a part) is in the present.
    pub fn isPresent(self: *const ClientRoster, client: *const Client, host_id: Entity) bool {
        const part = self.parts.get(host_id) orelse return false;
        const whole = client.remotes.getPtr(part.of orelse return false) orelse return false;
        return whole.mode != .proxy;
    }

    /// The thing an entry of the snapshot of `tick` is about; null for one this
    /// client was not told of, or has no more.
    pub fn ofEntry(self: *const ClientRoster, client: *const Client, host_id: Entity, tick: u64, reference: u64) ?*Remote {
        // While the host does not know that it is here, it says which it means.
        const named = sync.host.ageOf(reference) == null;
        if (client.remotes.getPtr(host_id)) |remote| {
            if (if (named) isNamed(remote, reference) else tick >= remote.from) return remote;
        }
        for (self.replaced.items) |*old| {
            if (old.host_id != host_id) continue;
            if (if (named) isNamed(&old.remote, reference) else tick >= old.remote.from and tick < old.remote.until.?) return &old.remote;
        }
        return null;
    }

    fn isNamed(remote: *const Remote, reference: u64) bool {
        return remote.number != 0 and sync.host.referenceTo(remote.number) == reference;
    }

    /// The thing a cue of the host's tick `tick` is about: it was there in the
    /// first snapshot after it.
    pub fn ofCue(self: *const ClientRoster, client: *const Client, host_id: Entity, tick: u64) ?*Remote {
        for (self.replaced.items) |*old| {
            if (old.host_id == host_id and old.remote.from <= tick + client.options.snapshot_interval and old.remote.until.? > tick + 1) return &old.remote;
        }
        return client.remotes.getPtr(host_id);
    }

    // ─── Coming ─────────────────────────────────────────────────────────────

    /// Make a thing: first the one before it on its id goes, and what it is
    /// under comes.
    fn makeNow(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity, number: u32, depth: usize) error{OutOfMemory}!void {
        if (client.remotes.getPtr(host_id)) |remote| {
            if (remote.number == number) {
                self.dropReplaced(client, session, host_id);
                const told = Description.read(remote.spawned_as orelse return) orelse return;
                if (told.parent) |parent| {
                    if (client.remotes.getPtr(parent)) |above| {
                        if (above.mode == .waiting and depth < max_depth) try self.makeNow(client, session, parent, above.number, depth + 1);
                    }
                }
                return self.make(client, session, host_id, remote);
            }
        }
        for (self.replaced.items) |*old| {
            if (old.host_id == host_id and old.remote.number == number) return self.make(client, session, host_id, &old.remote);
        }
    }

    /// Make what `remote.spawned_as` tells of, and what is under it.
    pub fn make(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity, remote: *Remote) error{OutOfMemory}!void {
        if (remote.mode != .waiting) return;
        const bytes = remote.spawned_as orelse return;
        var told = Description.read(bytes) orelse return;
        const world = &session.world;
        const local = try self.claim(client, session, host_id);
        remote.local = local;
        const above: ?Entity = if (told.parent) |parent| self.localOf(client, world, parent) else null;
        try dress(session, local, told.name, above, told.json);
        if (told.extra.shut_at) |place| {
            if (world.getComponentMut(local, components.Door)) |door| {
                door.origin = .{ place[0], place[1], place[2], 0 };
                door.origin_set = true;
            }
        }
        // The thing, then its parts, as a part says what it is under.
        var here: [description.max_parts + 1]Entity = undefined;
        here[0] = local;
        var host_ids: [description.max_parts]Entity = undefined;
        var count: usize = 0;
        while (told.nextPart()) |part| {
            if (part.host_id == null_entity or self.parts.count() >= max_parts_here) break;
            const entity = try self.claim(client, session, part.host_id);
            try self.parts.put(self.allocator, part.host_id, .{ .local = .of(world, entity), .of = host_id, .number = remote.number });
            here[count + 1] = entity;
            host_ids[count] = part.host_id;
            count += 1;
            try dress(session, entity, part.name, here[part.under], part.json);
        }
        self.allocator.free(remote.parts);
        remote.parts = &.{};
        remote.parts = try self.allocator.dupe(Entity, host_ids[0..count]);
        // What they name is the host's ids until here.
        if (client.to_local.count() > 0) {
            const ids = client.to_local.promote(self.allocator);
            for (here[0 .. count + 1]) |entity| entity_remap.entity(world, &session.registry, entity, &ids, .keep) catch {};
        }

        // How old its effect is now, only this message says.
        if (remote.layout.effect_playing) placed.tell(world, local, true);
        const slot = sync.ownerSlot(world, local);
        const owned = slot == client.local_slot;
        remote.mode = if (owned) .owned else .proxy;
        remote.player = slot != 0;
        remote.dynamic = if (world.getComponent(local, components.RigidBody)) |body| body.motion == .dynamic else false;
        try Client.awaitWord(world, remote.layout, local);
        const first = try replication.capture(self.allocator, remote.layout, world, local, null, client.entityMap());
        try remote.begin(self.allocator, first, try client.defaultFor(remote.layout));
        self.allocator.free(bytes);
        remote.spawned_as = null;
        if (owned) return client.own(host_id);
        for (here[0 .. count + 1], 0..) |entity, index| {
            // A door is no wall to the own player's agent, also without its `Door`.
            const remembered = session.nav.placing.rememberOne(world, entity);
            client.actions.strip(session, entity, index == 0);
            try remembered;
        }
    }

    /// Keep how the host's was when it was told of, for one that is here
    /// already and may differ: a thing that stays as it was is in no snapshot,
    /// so this is all there ever is to compare it with and draw it from.
    fn recordAsTold(self: *ClientRoster, client: *Client, session: *Session, remote: *Remote, json: []const u8) error{OutOfMemory}!void {
        const world = &session.world;
        const sample = world.createEntity() catch return error.OutOfMemory;
        defer world.destroyEntity(sample);
        try dress(session, sample, "", null, json);
        // Whom it names is by the host's ids, in a record too.
        const first = try replication.capture(self.allocator, remote.layout, world, sample, null, .{});
        try remote.begin(self.allocator, first, try client.defaultFor(remote.layout));
    }

    /// Components, name and parent onto a new entity.
    fn dress(session: *Session, entity: Entity, name: []const u8, above: ?Entity, json: []const u8) error{OutOfMemory}!void {
        const world = &session.world;
        if (name.len > 0) world.setName(entity, name) catch {};
        if (above) |parent| world.setParent(entity, parent) catch {};
        var parsed = parse(session.allocator, json) orelse return;
        defer parsed.deinit();
        var fields = parsed.value.object.iterator();
        while (fields.next()) |field| {
            const meta = session.registry.getMetaByName(field.key_ptr.*) orelse continue;
            const pointer = world.ensureComponentByMeta(entity, meta) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            var diag = serialization.Diag{ .hold_range = true };
            serialization.applyComponentJsonRegistryDiag(&session.registry, meta, pointer, field.value_ptr.*, &diag) catch {};
        }
    }

    /// An entity here for the host's `host_id`: on the same id when it is free
    /// (a thing of the scene that comes back takes its old one), else a new one,
    /// mapped.
    fn claim(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity) error{OutOfMemory}!Entity {
        const world = &session.world;
        self.dropPart(client, session, host_id);
        // The scene's own on this id is not there on the host any more.
        if (isOfScene(client, world, host_id) and client.remoteOf(host_id) == null) {
            procgen_ops.destroyWithGround(session, host_id);
            client.actions.shelf.forget(host_id);
        }
        if (!world.isAlive(host_id)) {
            if (world.createEntityWithId(host_id)) |_| return host_id else |_| {}
        }
        const local = world.createEntity() catch return error.OutOfMemory;
        try client.to_local.put(self.allocator, host_id, local);
        try client.to_host.put(self.allocator, local, host_id);
        return local;
    }

    /// What was a part on `host_id` is not on the host any more: the id is
    /// somebody else's. What was under it is orphaned there as here.
    fn dropPart(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity) void {
        const old = self.parts.fetchRemove(host_id) orelse return;
        const local = old.value.local;
        unmap(client, host_id, local.entity);
        if (!local.isAlive(&session.world) or client.remoteOf(local.entity) != null) return;
        procgen_ops.destroyWithGround(session, local.entity);
        client.actions.shelf.forget(local.entity);
    }

    /// Take the entity an action of the own player made for the host's: it is
    /// here already, and so are its parts.
    fn keepOwn(self: *ClientRoster, client: *Client, session: *Session, told: Description, own: client_actions.ClientActions.Adopted) error{OutOfMemory}!void {
        const world = &session.world;
        const host_id = told.host_id;
        self.dropReplaced(client, session, host_id);
        const remote = client.remotes.getPtr(host_id) orelse return;
        const local = own.local orelse null_entity;
        remote.local = local;
        remote.mode = .held;
        remote.held = .{ .number = own.number };
        remote.born = own.born;
        try client.to_local.put(self.allocator, host_id, local);
        if (own.local == null) return;
        try client.to_host.put(self.allocator, local, host_id);
        remote.player = sync.ownerSlot(world, local) != 0;
        remote.dynamic = if (world.getComponent(local, components.RigidBody)) |body| body.motion == .dynamic else false;
        try Client.awaitWord(world, remote.layout, local);
        try self.recordAsTold(client, session, remote, told.json);
        // Both were made of the same prefab, so its parts are in one order.
        var found = description.Parts{};
        found.of(world, local);
        var host_ids: [description.max_parts]Entity = undefined;
        var count: usize = 0;
        var reader = told;
        while (reader.nextPart()) |part| {
            if (count == found.len) break;
            const entity = found.list[count].entity;
            self.dropPart(client, session, part.host_id);
            try self.parts.put(self.allocator, part.host_id, .{ .local = .of(world, entity), .of = host_id, .number = remote.number });
            host_ids[count] = part.host_id;
            count += 1;
            if (entity == part.host_id) continue;
            try client.to_local.put(self.allocator, part.host_id, entity);
            try client.to_host.put(self.allocator, entity, part.host_id);
        }
        remote.parts = try self.allocator.dupe(Entity, host_ids[0..count]);
    }

    // ─── Going ──────────────────────────────────────────────────────────────

    /// The `number`th thing goes, wherever it is kept.
    fn remove(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity, number: u32) void {
        if (client.remotes.getPtr(host_id)) |remote| {
            if (remote.number == number and remote.until != null) {
                const old = remote.*;
                _ = client.remotes.remove(host_id);
                return self.drop(client, session, host_id, old);
            }
        }
        for (self.replaced.items, 0..) |*old, index| {
            if (old.host_id != host_id or old.remote.number != number) continue;
            const gone = self.replaced.orderedRemove(index);
            return self.drop(client, session, host_id, gone.remote);
        }
    }

    /// What had `host_id` before goes now: an id stands for one thing at a time.
    fn dropReplaced(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity) void {
        var index: usize = 0;
        while (index < self.replaced.items.len) {
            if (self.replaced.items[index].host_id != host_id) {
                index += 1;
                continue;
            }
            const old = self.replaced.orderedRemove(index);
            self.drop(client, session, host_id, old.remote);
        }
    }

    /// Destroy what stands for `remote` here, with what is under it and is not
    /// a thing of its own.
    fn drop(self: *ClientRoster, client: *Client, session: *Session, host_id: Entity, remote: Remote) void {
        var gone = remote;
        defer gone.deinit(self.allocator);
        const world = &session.world;
        const local = gone.local;
        // One made here and gone here may have left its id to somebody else. One
        // an action took away left the empty one that keeps its place.
        const reborn = if (gone.born) |born| gone.mode != .ghost and world.entity_table.birth(local) != born else false;
        const until = gone.until orelse gone.from;
        for (gone.parts) |part_id| {
            const part = self.parts.getPtr(part_id) orelse continue;
            // Another thing's by now.
            if (part.of != host_id or gone.leavesPart(part_id)) continue;
            if (part.local.get(world)) |here| client.cues.entityGoes(part_id, until, world_matrices.positionOf(world, here));
        }
        if (local != null_entity and !reborn) {
            if (world.isAlive(local)) {
                client.cues.entityGoes(host_id, until, world_matrices.positionOf(world, local));
                self.dropUnder(client, session, local, &gone, 0);
                procgen_ops.destroyWithGround(session, local);
            }
            client.actions.shelf.forget(local);
        }
        for (gone.parts) |part_id| {
            const part = self.parts.getPtr(part_id) orelse continue;
            if (part.of != host_id) continue;
            if (gone.leavesPart(part_id)) {
                part.of = null;
                continue;
            }
            unmap(client, part_id, part.local.entity);
            _ = self.parts.remove(part_id);
        }
        unmap(client, host_id, local);
        if (client.remotes.contains(host_id)) return;
        if (std.mem.indexOfScalar(Entity, client.owned.items, host_id)) |at| _ = client.owned.orderedRemove(at);
    }

    /// `host_id` is `local` no more. Either may be somebody else's by now.
    fn unmap(client: *Client, host_id: Entity, local: Entity) void {
        if (client.to_local.get(host_id)) |mapped| {
            if (mapped == local) _ = client.to_local.remove(host_id);
        }
        if (client.to_host.get(local)) |mapped| {
            if (mapped == host_id) _ = client.to_host.remove(local);
        }
    }

    /// Destroy what under `local`, a part of `gone` or itself, went with it,
    /// the deepest first. The rest is orphaned, as on the host: what is in the
    /// match still, and what this machine put there itself (a cue's smoke). A
    /// thing of its own under it is told of by itself; one that went no later
    /// goes with it, however late it is drawn itself.
    fn dropUnder(self: *ClientRoster, client: *Client, session: *Session, local: Entity, gone: *const Remote, depth: usize) void {
        if (depth >= max_depth) return;
        const world = &session.world;
        const until = gone.until orelse gone.from;
        var skipped: usize = 0;
        while (true) {
            const children = world.getChildren(local) orelse return;
            if (skipped >= children.len) return;
            const child = children[skipped];
            const host_id = client.to_host.get(child) orelse child;
            if (client.remoteOf(child)) |remote| {
                if (remote.until) |went| {
                    if (went <= until) self.remove(client, session, host_id, remote.number);
                }
                if (world.isAlive(child)) skipped += 1;
                continue;
            }
            self.dropUnder(client, session, child, gone, depth + 1);
            const is_part = self.parts.contains(host_id) or isOfScene(client, world, child);
            if (!gone.hides and (!is_part or gone.leavesPart(host_id))) {
                skipped += 1;
                continue;
            }
            procgen_ops.destroyWithGround(session, child);
            client.actions.shelf.forget(child);
        }
    }
};

test {
    _ = @import("client_roster_tests.zig");
}
