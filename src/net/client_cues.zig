//! **A client's end of cues** (docs/NETWORKING.md → "Cues"): what the host's
//! game played, each once, when what this machine draws has come to it, and
//! never again what this machine's own player has played already.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const actions = @import("actions.zig");
const cue_file = @import("../cues/cue_file.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const cues = @import("cues.zig");
const host_cues = @import("host_cues.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const state_sync_client = @import("state_sync_client.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Allocator = std.mem.Allocator;
const Client = state_sync_client.Client;
const Entity = sparse_set.Entity;
const Session = ops_mod.Session;

/// Cue numbers told apart from ones seen, as many as the host may have waiting
/// (a power of two: numbers go round): one older than this is dropped.
const window: u32 = host_cues.max_waiting;
/// The most waiting for their moment.
const max_waiting: usize = 512;
/// Ticks a cue waits for its name or its entity to arrive.
const patience: u64 = cues.max_age;
/// What this machine's player played, remembered to know the host's copy.
const own_len: usize = 64;
/// The host's copy of an own cue is this near in ticks, and in metres.
const same_ticks: u64 = 8;
const same_place: f32 = 3;

const Waiting = struct {
    sent: cues.Sent,
    /// This client's tick when it came.
    arrived: u64,
    /// Where the entity it is about stood when that went.
    stood: ?math.Vec = null,
};

/// A cue this machine's own player played.
const Own = struct {
    hash: u32 = 0,
    /// The host's id of whom it was about.
    entity: ?Entity = null,
    at: math.Vec = math.vec3_zero,
    tick: u64 = 0,
    part: ?cue_ops.Part = null,
    number: u32 = 0,
    /// The host's copy has come.
    matched: bool = false,
};

pub const Stats = struct {
    /// The host's cues played here.
    shown: u64 = 0,
    /// Cues this machine's player played by itself.
    own: u64 = 0,
    /// The host's copies of those, not played again.
    matched: u64 = 0,
    /// Came too late, or about something this machine never got.
    late: u64 = 0,
};

pub const ClientCues = struct {
    allocator: Allocator,
    /// The names told so far, by their place in the host's list.
    names: std.ArrayList(cue_ops.Name) = .empty,
    waiting: std.ArrayList(Waiting) = .empty,
    /// The newest number seen, and which of the `window` up to it were, each at
    /// its number's place.
    newest: ?u32 = null,
    seen: std.StaticBitSet(window) = .empty,
    own: [own_len]Own = @splat(.{}),
    own_count: usize = 0,
    /// The world as the match began, or as this machine loaded the scene it is
    /// in since: an entity from before has the same id on every machine there.
    /// 0: the host is in another scene, and none here has.
    began: u64 = 0,
    /// The client, while it steps.
    client: ?*const Client = null,
    stats: Stats = .{},

    pub fn init(allocator: Allocator) ClientCues {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ClientCues) void {
        self.names.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
    }

    /// **This machine's game went to another scene**: what waits happened in the
    /// one before, and what its player played is counted from nothing again.
    pub fn startAgain(self: *ClientCues) void {
        self.waiting.clearRetainingCapacity();
        self.own = @splat(.{});
        self.own_count = 0;
    }

    // ─── What this machine plays itself ─────────────────────────────────

    pub fn sink(self: *ClientCues) cue_ops.Sink {
        return .{ .ctx = self, .played = played, .maker = maker, .host_id = hostId, .take_back = takeBack };
    }

    fn played(ctx: *anyopaque, session: *Session, _: *const cue_file.Cue, one: *const cue_ops.Played) void {
        const self: *ClientCues = @ptrCast(@alignCast(ctx));
        _ = session;
        const client = self.client orelse return;
        self.own[self.own_count % own_len] = .{
            .hash = one.hash,
            .entity = if (one.entity) |entity| client.hostOf(entity) else null,
            .at = one.at,
            .tick = one.tick,
            .part = one.part,
            .number = one.number,
        };
        self.own_count += 1;
        self.stats.own += 1;
    }

    fn maker(ctx: *anyopaque, session: *Session, entity: Entity) ?cue_ops.Part {
        const self: *ClientCues = @ptrCast(@alignCast(ctx));
        const client = self.client orelse return null;
        const made = client.actions.madeBy(&session.world, entity) orelse return null;
        return .{ .slot = client.local_slot, .number = made.number, .made = made.ordinal +| 1 };
    }

    fn hostId(ctx: *anyopaque, entity: Entity) Entity {
        const self: *ClientCues = @ptrCast(@alignCast(ctx));
        const client = self.client orelse return entity;
        return client.hostOf(entity);
    }

    fn takeBack(ctx: *anyopaque, count: u64) void {
        const self: *ClientCues = @ptrCast(@alignCast(ctx));
        while (self.own_count > 0) {
            const last = &self.own[(self.own_count - 1) % own_len];
            if (last.number <= count) return;
            last.* = .{};
            self.own_count -= 1;
            self.stats.own -|= 1;
        }
    }

    // ─── What the host sent ─────────────────────────────────────────────

    pub fn receiveNames(self: *ClientCues, bytes: []const u8) error{OutOfMemory}!void {
        var reader = cues.NameReader.init(bytes) orelse return;
        // In order, and reliable: anything else is not the host's list.
        if (reader.first != self.names.items.len) return;
        while (reader.next()) |name| {
            if (self.names.items.len >= cues.max_names) return;
            try self.names.append(self.allocator, name);
        }
    }

    pub fn receive(self: *ClientCues, client: *const Client, bytes: []const u8) error{OutOfMemory}!void {
        var out: [cues.max_count]cues.Sent = undefined;
        const list = cues.decode(bytes, &out, client.newest_tick, self.newest orelse 0, client.local_slot) orelse return;
        for (list) |*sent| {
            if (!self.isNew(sent.number)) continue;
            // In a scene this machine is not in, or was in before.
            if (client.elsewhere or sent.tick + 1 < client.since) continue;
            if (self.waiting.items.len >= max_waiting) {
                self.stats.late += 1;
                continue;
            }
            try self.waiting.append(self.allocator, .{ .sent = sent.*, .arrived = client.tick });
        }
    }

    fn isNew(self: *ClientCues, number: u32) bool {
        const newest = self.newest orelse number -% 1;
        const ahead: i32 = @bitCast(number -% newest);
        if (ahead > 0) {
            // Those between were not seen yet.
            for (0..@min(@as(u32, @intCast(ahead)), window)) |back| self.seen.unset((number -% @as(u32, @intCast(back))) % window);
            self.newest = number;
        } else if (-@as(i64, ahead) >= window or self.seen.isSet(number % window)) return false;
        self.seen.set(number % window);
        return true;
    }

    /// **Play what is due**, after the others are drawn and before the step.
    pub fn playDue(self: *ClientCues, client: *const Client, session: *Session) void {
        if (self.waiting.items.len == 0) return;
        var kept: usize = 0;
        for (self.waiting.items) |*waiting| {
            switch (self.look(client, session, waiting)) {
                .wait => {
                    self.waiting.items[kept] = waiting.*;
                    kept += 1;
                },
                .late => self.stats.late += 1,
                .mine => self.stats.matched += 1,
                .now => |one| {
                    cue_ops.playSent(session, &one);
                    self.stats.shown += 1;
                },
            }
        }
        self.waiting.items.len = kept;
    }

    /// **An entity goes at the host's tick `until`**: what happened to it
    /// before, and has not been played yet, happens where it stands now.
    pub fn entityGoes(self: *ClientCues, host_id: Entity, until: u64, at: math.Vec) void {
        for (self.waiting.items) |*waiting| {
            if (waiting.sent.entity == host_id and waiting.stood == null and waiting.sent.tick + 1 < until) waiting.stood = at;
        }
    }

    const Verdict = union(enum) { wait, late, mine, now: cue_ops.Played };

    fn look(self: *ClientCues, client: *const Client, session: *Session, waiting: *const Waiting) Verdict {
        const sent = &waiting.sent;
        var given_up = client.tick > waiting.arrived + patience;
        if (sent.name >= self.names.items.len) return if (given_up) .late else .wait;
        const name = &self.names.items[sent.name];
        const world = &session.world;

        var local: ?Entity = null;
        // Drawn at the present here, so there is nothing to wait for.
        var present = false;
        // How far behind the others the thing is drawn.
        var late: u32 = 0;
        if (sent.entity != null and waiting.stood == null) {
            const host_id = sent.entity.?;
            if (client.roster.ofCue(client, host_id, sent.tick)) |remote| {
                late = remote.late;
                given_up = client.tick > waiting.arrived + patience + late;
                if (remote.mode == .waiting) return if (given_up) .late else .wait;
                local = remote.local;
                present = remote.mode != .proxy;
            } else if (client.roster.localOf(client, world, host_id)) |entity| {
                local = entity;
                present = client.roster.isPresent(client, host_id);
            } else return if (given_up) .late else .wait;
            if (!world.isAlive(local.?)) return .late;
        }
        const offset: math.Vec = if (sent.at) |at| math.vec3(at[0], at[1], at[2]) else math.vec3_zero;
        const about: math.Vec = if (local) |entity| world_matrices.positionOf(world, entity) else waiting.stood orelse math.vec3_zero;
        var one = cue_ops.Played{
            .name = name.*,
            .hash = actions.nameHash(name.slice()),
            .tick = sent.tick,
            .scale = sent.scale,
            .entity = local,
            .placed = sent.at != null or waiting.stood != null,
            .at = math.vec3(about[0] + offset[0], about[1] + offset[1], about[2] + offset[2]),
            .normal = if (sent.normal) |lanes| math.vec3(lanes[0], lanes[1], lanes[2]) else null,
            .nth = sent.nth,
            .part = sent.part,
            .seeded = sent.seed != null,
        };
        one.seed = sent.seed orelse cue_ops.seedOf(one.tick, one.hash, sent.entity orelse sparse_set.null_entity, one.nth);
        if (self.isMine(sent, &one)) return .mine;
        // The host's tick t is what a snapshot of t + 1 shows.
        const age = client.render_tick - @as(f64, @floatFromInt(sent.tick + late + 1));
        if (!present and age < 0) return if (given_up) .late else .wait;
        if (age > @as(f64, @floatFromInt(cues.max_age))) return .late;
        return .{ .now = one };
    }

    /// Whether this machine's player has played it already: the same cue of
    /// the same action, or one like it at the same moment.
    fn isMine(self: *ClientCues, sent: *const cues.Sent, one: *const cue_ops.Played) bool {
        const first = self.own_count -| own_len;
        if (sent.part) |part| {
            for (first..self.own_count) |index| {
                const own = &self.own[index % own_len];
                const other = own.part orelse continue;
                if (own.matched or own.hash != one.hash) continue;
                if (other.number != part.number or other.made != part.made or other.nth != part.nth) continue;
                own.matched = true;
                return true;
            }
        }
        for (first..self.own_count) |index| {
            const own = &self.own[index % own_len];
            if (own.matched or own.hash != one.hash or own.number == 0) continue;
            if (@max(own.tick, one.tick) - @min(own.tick, one.tick) > same_ticks) continue;
            // One of another action than the host's is another cue.
            if (own.part != null and sent.part != null and own.part.?.number != sent.part.?.number) continue;
            const near = if (own.entity != null or sent.entity != null)
                own.entity == sent.entity
            else
                math.length3(own.at - one.at)[0] <= same_place;
            if (!near) continue;
            own.matched = true;
            return true;
        }
        return false;
    }
};

test {
    _ = @import("client_cues_tests.zig");
}
