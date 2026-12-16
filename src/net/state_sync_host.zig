//! **The host's end of state sync** (docs/NETWORKING.md → "State sync"; the
//! model is described in `state_sync.zig`).
//!
//! **One tick numbering.** The host starts ticking only once it holds every
//! client's frame for tick `buffer` (a few ticks of slack for the jitter), and
//! from then on tick `t` runs on every client's frame `t` — so a client's tick
//! and the host's tick of the same number took the same input for that
//! client's player, which is what a correction compares. The host's own
//! person's frame is the one pressed now; a client's frame that has not
//! arrived in time is replaced by its last one (a *late* input). Every `snapshot_interval`
//! ticks it captures each `Replicated` entity once (`replication.capture`)
//! and builds, per client, a snapshot of what differs from what that client
//! acknowledged: the client's own player always, then the rest by the
//! priority accumulator until the budget is spent. A snapshot remembers what
//! it carried, so the client's acknowledgement turns exactly those records
//! into the baselines of the next deltas. Replicated entities that appear or
//! go are spawned and despawned on every client, reliably; a client hears of
//! a new entity in snapshots only after it said it has it.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const session_mod = @import("session.zig");
const input_frame_mod = @import("input_frame.zig");
const replication = @import("replication.zig");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");
const relevance = @import("relevance.zig");

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const NetSession = session_mod.NetSession;
const InputFrame = input_frame_mod.InputFrame;
const Entity = sparse_set.Entity;
const Record = replication.Record;
const Layout = replication.Layout;
const despawn_relevance = sync.despawn_relevance;
const lag_comp = sync.lag_comp;

/// Snapshots a link remembers until acknowledged.
pub const sent_ring: usize = 64;
/// Snapshot digests a link keeps for the stream check.
pub const digest_ring: usize = 4096;
/// Player slots.
pub const max_players: usize = session_mod.max_peers;
/// A baseline older than this many snapshots is not used (the client's
/// per-entity history is shorter).
pub const max_baseline_age: u32 = 30;

const Entry = struct {
    entity: Entity,
    record: Record,
};

/// One snapshot as sent: what it carried, for the acknowledgement.
const Sent = struct {
    seq: u32 = 0,
    set: bool = false,
    acked: bool = false,
    entries: std.ArrayList(Entry) = .empty,

    fn clear(self: *Sent, allocator: Allocator) void {
        for (self.entries.items) |*entry| entry.record.deinit(allocator);
        self.entries.clearRetainingCapacity();
        self.set = false;
        self.acked = false;
    }
};

const Baseline = struct {
    seq: u32,
    record: Record,
};

/// The host's view of one client.
pub const Link = struct {
    peer: u8,
    slot: u8,
    /// Ticks of slack the host waited for at the start.
    buffer: u32,
    /// The client's frames by tick, as they came (`input_frame.Shape.encode`).
    frames: input_frame_mod.FrameBytes(sync.frame_ring) = .{},
    /// `tick + 1` of the frame in each ring slot; 0 is none.
    known_ticks: [sync.frame_ring]u64 = @splat(0),
    /// The frame applied last, again when the next is late.
    last: input_frame_mod.FrameBytes(1) = .{},
    late: u64 = 0,
    seq: u32 = 0,
    sent: [sent_ring]Sent = @splat(.{}),
    acked: std.AutoHashMapUnmanaged(Entity, Baseline) = .empty,
    accumulators: std.AutoHashMapUnmanaged(Entity, f32) = .empty,
    /// Entities the client has: true once acknowledged (scene entities at
    /// the start, a spawn once its `spawn_ack` came), false while pending.
    known: std.AutoHashMapUnmanaged(Entity, bool) = .empty,
    /// The digest of every snapshot sent, by seq (the stream check).
    digests: [digest_ring]u64 = @splat(0),
    digest_seqs: [digest_ring]u32 = @splat(std.math.maxInt(u32)),
    bytes: u64 = 0,
    /// Replicated entities kept from this client by relevance: it does not
    /// have them (never in `known`), and gets them spawned when they are near.
    out: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// The view lag that came with each ring slot's frame, quarter ticks
    /// (`sync.InputMessage.view_lags`), and the last one applied.
    view_lags: [sync.frame_ring]u8 = @splat(0),
    last_view_lag: u8 = 0,

    fn deinit(self: *Link, allocator: Allocator) void {
        for (&self.sent) |*sent| {
            sent.clear(allocator);
            sent.entries.deinit(allocator);
        }
        var baselines = self.acked.valueIterator();
        while (baselines.next()) |baseline| baseline.record.deinit(allocator);
        self.acked.deinit(allocator);
        self.accumulators.deinit(allocator);
        self.known.deinit(allocator);
        self.out.deinit(allocator);
        self.frames.deinit();
        self.last.deinit();
    }

    /// Room for frames of `shape`.
    fn widen(self: *Link, allocator: Allocator, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        try self.frames.widen(allocator, shape);
        try self.last.widen(allocator, shape);
    }

    /// The frame for the client's tick `tick`, its bytes, or null.
    fn frameAt(self: *const Link, tick: u64) ?[]const u8 {
        const index: usize = @intCast(tick % sync.frame_ring);
        if (self.known_ticks[index] != tick + 1) return null;
        return self.frames.get(index);
    }

    /// The digest of the snapshot `seq` sent, if still kept.
    pub fn sentDigest(self: *const Link, seq: u32) ?u64 {
        const index = seq % digest_ring;
        if (self.digest_seqs[index] != seq) return null;
        return self.digests[index];
    }

    fn forget(self: *Link, allocator: Allocator, entity: Entity) void {
        if (self.acked.fetchRemove(entity)) |removed| {
            var record = removed.value.record;
            record.deinit(allocator);
        }
        _ = self.accumulators.remove(entity);
        _ = self.known.remove(entity);
        _ = self.out.remove(entity);
    }

    /// Replicated entities this client has (or is being sent): what is
    /// relevant to it.
    pub fn relevantCount(self: *const Link) usize {
        return self.known.count();
    }
};

/// This tick's state of one replicated entity.
const Current = struct {
    entity: Entity,
    layout: *const Layout,
    record: Record,
    owner: u8,
    position: [3]f32,
    priority: f32,
};

pub const Host = struct {
    allocator: Allocator,
    net: *NetSession,
    options: sync.Options,
    players: u8,
    local_slot: u8,
    layouts: replication.LayoutCache,
    /// The default record of each layout (the first send's baseline).
    defaults: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    /// Ticks run.
    tick: u64 = 0,
    links: std.ArrayList(Link) = .empty,
    /// The replicated entities as last seen (spawns and despawns).
    replicated: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Replicated entities present when the match started (clients load these
    /// with the scene, so late joiners already have them).
    initial_replicated: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Scene entities gone since the start: a late joiner loaded them with
    /// the scene, so it is told to despawn each (before any spawn, so an id
    /// the world handed out again arrives as the new entity).
    initial_gone: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Input buffer ticks given to newly added links (including late joiners).
    link_buffer: u32 = 2,
    started: bool = false,
    /// Not ticking yet: waiting for every client's first `buffer` frames.
    waiting: bool = true,
    /// The frames the last tick ran on, one per slot from 1 (each `shape`'s
    /// pages).
    applied: input_frame_mod.Frames(max_players) = .{},
    /// The match's frames (`widen`; a full page until then).
    shape: input_frame_mod.Shape = .{},
    /// The view lag of each slot's applied frame, quarter ticks, held to
    /// `rewind_max_ms` (what lag-compensated queries rewind by this tick).
    applied_lags: [max_players]u8 = @splat(0),
    /// Every player collider's pose, one entry a tick (`lag_comp.zig`).
    history: lag_comp.History,
    stats: sync.Stats = .{},

    /// The slack a client's frames need for their jitter: both ways' of it,
    /// in whole ticks, plus two.
    pub fn bufferFor(jitter_ms: u32) u32 {
        const spread_us: u64 = 2 * @as(u64, jitter_ms) * std.time.us_per_ms;
        const ticks: u32 = @intCast((spread_us + session_mod.tick_us - 1) / session_mod.tick_us);
        return ticks + 2;
    }

    pub fn init(allocator: Allocator, net: *NetSession, local_slot: u8, players: u8, options: sync.Options, latency_ms: u32, jitter_ms: u32) error{OutOfMemory}!Host {
        var self = Host{
            .allocator = allocator,
            .net = net,
            .options = options,
            .players = @max(players, local_slot),
            .local_slot = local_slot,
            .layouts = replication.LayoutCache.init(allocator),
            .history = lag_comp.History.init(allocator),
        };
        errdefer self.deinit();
        _ = latency_ms;
        const buffer = options.input_delay orelse bufferFor(jitter_ms);
        self.link_buffer = buffer;
        self.stats.input_delay = buffer;
        for (net.peers.items) |peer| {
            if (!peer.joined) continue;
            try self.addLink(.{ .peer = peer.id, .slot = peer.slot, .buffer = buffer });
            self.players = @max(self.players, peer.slot);
        }
        return self;
    }

    pub fn deinit(self: *Host) void {
        self.applied.deinit();
        for (self.links.items) |*link| link.deinit(self.allocator);
        self.links.deinit(self.allocator);
        var defaults = self.defaults.valueIterator();
        while (defaults.next()) |record| record.deinit(self.allocator);
        self.defaults.deinit(self.allocator);
        self.replicated.deinit(self.allocator);
        self.initial_replicated.deinit(self.allocator);
        self.initial_gone.deinit(self.allocator);
        self.layouts.deinit();
        self.history.deinit();
    }

    /// **Frames of `shape`** (the match's map), before the first tick: every
    /// link's ring and the applied frames make room for its pages.
    pub fn widen(self: *Host, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        self.shape = shape;
        try self.applied.widen(self.allocator, shape.pages());
        for (self.links.items) |*link| try link.widen(self.allocator, shape);
    }

    fn addLink(self: *Host, link: Link) error{OutOfMemory}!void {
        try self.links.append(self.allocator, link);
        const added = &self.links.items[self.links.items.len - 1];
        added.widen(self.allocator, self.shape) catch |err| {
            added.deinit(self.allocator);
            self.links.items.len -= 1;
            return err;
        };
    }

    /// Admit a client that joined after the match started: create its link, mark
    /// scene-initial replicated entities as known, and let `scanSpawns` send any
    /// dynamic spawns plus full baselines on the next snapshot tick.
    pub fn addLatePeer(self: *Host, session: *Session, peer_id: u8, slot: u8) error{OutOfMemory}!void {
        for (self.links.items) |*existing| {
            if (existing.peer == peer_id) return;
        }
        try self.addLink(.{ .peer = peer_id, .slot = slot, .buffer = self.link_buffer });
        self.players = @max(self.players, slot);
        const link = &self.links.items[self.links.items.len - 1];
        var gone: std.ArrayList(Entity) = .empty;
        defer gone.deinit(self.allocator);
        var gone_keys = self.initial_gone.keyIterator();
        while (gone_keys.next()) |entity| try gone.append(self.allocator, entity.*);
        std.mem.sort(Entity, gone.items, {}, std.sort.asc(Entity));
        for (gone.items) |entity| {
            var body: [4]u8 = undefined;
            std.mem.writeInt(u32, &body, entity, .little);
            self.net.send(peer_id, .despawn, &body, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        var initial = self.initial_replicated.keyIterator();
        while (initial.next()) |entity| {
            if (session.world.isAlive(entity.*) and session.world.getComponent(entity.*, components.Replicated) != null) {
                try link.known.put(self.allocator, entity.*, true);
            }
        }
        // Any dynamically spawned entity since `begin` is absent from `link.known`,
        // so `scanSpawns` will reliably transmit it (parents before children).
        try self.scanSpawns(session);
    }

    /// Drop a disconnected client's link cleanly so remaining peers keep playing.
    pub fn removePeer(self: *Host, peer_id: u8) void {
        for (self.links.items, 0..) |*link, index| {
            if (link.peer != peer_id) continue;
            link.deinit(self.allocator);
            _ = self.links.orderedRemove(index);
            return;
        }
    }

    /// The link to the client in `slot`, if one.
    pub fn linkFor(self: *Host, slot: u8) ?*Link {
        for (self.links.items) |*link| {
            if (link.slot == slot) return link;
        }
        return null;
    }

    /// **One frame**: take the clients' messages; with `run_tick`, run one
    /// tick on the frames and, on a snapshot tick, send the snapshots.
    pub fn frame(self: *Host, session: *Session, local: []const InputFrame, run_tick: bool) error{OutOfMemory}!bool {
        if (!self.started) try self.begin(session);
        try self.receive();
        if (!run_tick) return false;
        if (self.waiting) {
            for (self.links.items) |*link| {
                if (link.frameAt(link.buffer) == null) return false;
            }
            self.waiting = false;
        }
        const pages = self.applied.pages;
        const frames = self.applied.run(0, max_players);
        @memset(frames, .{});
        if (self.local_slot >= 1 and self.local_slot <= max_players) {
            const own = frames[(self.local_slot - 1) * pages ..][0..pages];
            const kept = @min(local.len, pages);
            @memcpy(own[0..kept], local[0..kept]);
        }
        for (self.links.items) |*link| {
            if (link.slot == 0 or link.slot > max_players) continue;
            self.take(link, frames[(link.slot - 1) * pages ..][0..pages]);
        }
        self.applied_lags = @splat(0);
        for (self.links.items) |*link| {
            if (link.slot == 0 or link.slot > max_players) continue;
            self.applied_lags[link.slot - 1] = @min(link.last_view_lag, self.rewindCap());
        }
        session.setNetworkFrames(frames[0 .. @as(usize, self.players) * pages], pages);
        try self.runStep(session);
        try self.scanSpawns(session);
        if (self.tick % @max(self.options.snapshot_interval, 1) == 0) try self.sendSnapshots(session);
        return true;
    }

    /// Take what the clients sent without running a tick (the run is over).
    pub fn drain(self: *Host) error{OutOfMemory}!void {
        try self.receive();
    }

    /// The client tick whose frame the last host tick applied (the same
    /// number: one tick numbering).
    pub fn lastApplied(self: *const Host) ?u64 {
        if (self.tick == 0) return null;
        return self.tick - 1;
    }

    /// **The step, with the players' pose history**: the queries in it can
    /// ask as seen by a slot (`zigame.physics.raycast{as_seen_by=}`), then
    /// the new poses are written down as the next tick.
    fn runStep(self: *Host, session: *Session) error{OutOfMemory}!void {
        try stepWithHistory(&self.history, session, self.applied_lags[0..self.players], self.tick);
        self.tick += 1;
        self.stats.rewinds = self.history.rewinds;
    }

    /// The furthest back a query looks, quarter ticks.
    fn rewindCap(self: *const Host) u8 {
        const quarters = @as(f64, self.options.rewind_max_ms) / (@as(f64, sync.tick_seconds) * 1000) * lag_comp.lag_steps_per_tick;
        if (!(quarters > 0)) return 0;
        return @intFromFloat(@min(@floor(quarters), 255));
    }

    /// The client's frame for this tick into `out`, or its last one again
    /// when this one is late.
    fn take(self: *Host, link: *Link, out: []InputFrame) void {
        if (link.frameAt(self.tick)) |found| {
            @memcpy(link.last.at(0), found);
            link.last_view_lag = link.view_lags[@intCast(self.tick % sync.frame_ring)];
        } else {
            link.late += 1;
            self.stats.late_inputs += 1;
        }
        link.last.read(0, out);
    }

    /// Every replicated entity there at the start is one the clients loaded
    /// with the scene.
    fn begin(self: *Host, session: *Session) error{OutOfMemory}!void {
        self.started = true;
        try self.history.record(&session.world, self.tick);
        for (session.world.entitiesWith(components.Replicated)) |entity| {
            try self.replicated.put(self.allocator, entity, {});
            try self.initial_replicated.put(self.allocator, entity, {});
            for (self.links.items) |*link| try link.known.put(self.allocator, entity, true);
        }
    }

    fn receive(self: *Host) error{OutOfMemory}!void {
        while (self.net.nextMessage()) |message| {
            const link = blk: {
                for (self.links.items) |*candidate| {
                    if (candidate.peer == message.peer) break :blk candidate;
                }
                continue;
            };
            switch (message.kind) {
                .sync_input => {
                    const input = sync.InputMessage.decode(message.bytes, self.shape) catch continue;
                    const first = input.newest_tick + 1 - input.count;
                    for (0..input.count) |offset| {
                        const tick = first + offset;
                        if (tick >= self.tick +| sync.frame_ring or tick +| sync.frame_ring <= self.tick) continue;
                        const index: usize = @intCast(tick % sync.frame_ring);
                        @memcpy(link.frames.at(index), input.frameBytes(offset));
                        link.view_lags[index] = input.view_lags[offset];
                        link.known_ticks[index] = tick + 1;
                    }
                    if (input.ack_newest) |newest| {
                        try self.acknowledge(link, newest);
                        var bit: u5 = 0;
                        while (true) : (bit += 1) {
                            if (input.ack_mask & (@as(u32, 1) << bit) != 0) try self.acknowledge(link, newest -% (@as(u32, bit) + 1));
                            if (bit == 31) break;
                        }
                    }
                },
                .spawn_ack => {
                    if (message.bytes.len < 4) continue;
                    const entity = std.mem.readInt(u32, message.bytes[0..4], .little);
                    if (link.known.getPtr(entity)) |known| known.* = true;
                },
                else => {},
            }
        }
    }

    /// The client read snapshot `seq` whole: what it carried becomes the
    /// baselines (unless a newer one already is).
    fn acknowledge(self: *Host, link: *Link, seq: u32) error{OutOfMemory}!void {
        const sent = &link.sent[seq % sent_ring];
        if (!sent.set or sent.seq != seq or sent.acked) return;
        sent.acked = true;
        for (sent.entries.items) |*entry| {
            if (link.known.get(entry.entity) != true) continue;
            if (link.acked.getPtr(entry.entity)) |baseline| {
                // A newer baseline stays (acknowledgements arrive out of order).
                if (@as(i32, @bitCast(seq -% baseline.seq)) <= 0) continue;
                const copy = try entry.record.clone(self.allocator);
                baseline.record.deinit(self.allocator);
                baseline.* = .{ .seq = seq, .record = copy };
            } else {
                var copy = try entry.record.clone(self.allocator);
                errdefer copy.deinit(self.allocator);
                try link.acked.put(self.allocator, entry.entity, .{ .seq = seq, .record = copy });
            }
        }
    }

    fn scanSpawns(self: *Host, session: *Session) error{OutOfMemory}!void {
        const world = &session.world;
        // Gone: every replicated entity no longer there.
        var gone: std.ArrayList(Entity) = .empty;
        defer gone.deinit(self.allocator);
        var seen = self.replicated.keyIterator();
        while (seen.next()) |entity| {
            if (!world.isAlive(entity.*) or world.getComponent(entity.*, components.Replicated) == null) try gone.append(self.allocator, entity.*);
        }
        std.mem.sort(Entity, gone.items, {}, std.sort.asc(Entity));
        for (gone.items) |entity| {
            _ = self.replicated.remove(entity);
            if (self.initial_replicated.remove(entity)) try self.initial_gone.put(self.allocator, entity, {});
            var body: [4]u8 = undefined;
            std.mem.writeInt(u32, &body, entity, .little);
            for (self.links.items) |*link| {
                link.forget(self.allocator, entity);
                self.net.send(link.peer, .despawn, &body, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            }
            self.stats.despawns_sent += 1;
        }
        // New or still-unsent spawns (late joiners or previous WindowFull retry),
        // ordered parents before children so parent references resolve on arrival.
        const PendingSpawn = struct { entity: Entity, depth: u32 };
        var to_spawn: std.ArrayList(PendingSpawn) = .empty;
        defer to_spawn.deinit(self.allocator);
        for (world.entitiesWith(components.Replicated)) |entity| {
            const is_new = !self.replicated.contains(entity);
            if (is_new) try self.replicated.put(self.allocator, entity, {});
            if (is_new) try self.keepFromFar(session, entity);
            var any_missing = false;
            for (self.links.items) |*link| {
                if (!link.known.contains(entity) and !link.out.contains(entity)) {
                    any_missing = true;
                    break;
                }
            }
            if (!any_missing) continue;
            var depth: u32 = 0;
            var cursor = entity;
            while (world.getParent(cursor)) |parent| {
                depth += 1;
                cursor = parent;
                if (depth >= 64) break;
            }
            try to_spawn.append(self.allocator, .{ .entity = entity, .depth = depth });
        }
        const orderSpawn = struct {
            fn lessThan(_: void, lhs: PendingSpawn, rhs: PendingSpawn) bool {
                if (lhs.depth != rhs.depth) return lhs.depth < rhs.depth;
                return lhs.entity < rhs.entity;
            }
        }.lessThan;
        std.mem.sort(PendingSpawn, to_spawn.items, {}, orderSpawn);

        for (to_spawn.items) |item| {
            const entity = item.entity;
            const message = try spawnMessage(self.allocator, session, entity);
            defer self.allocator.free(message);
            var sent_any = false;
            for (self.links.items) |*link| {
                if (link.known.contains(entity) or link.out.contains(entity)) continue;
                self.net.send(link.peer, .spawn, message, true) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Reliable window temporarily full: leave absent from `link.known`
                    // so the next tick retries instead of permanently dropping the spawn.
                    error.WindowFull => continue,
                    else => {
                        log.warn("net: entity {d} is too big to spawn on a client ({d} bytes)", .{ entity, message.len });
                        try link.known.put(self.allocator, entity, true);
                        continue;
                    },
                };
                try link.known.put(self.allocator, entity, false);
                sent_any = true;
            }
            if (sent_any) self.stats.spawns_sent += 1;
        }
    }

    fn sendSnapshots(self: *Host, session: *Session) error{OutOfMemory}!void {
        var current: std.ArrayList(Current) = .empty;
        defer {
            for (current.items) |*entry| entry.record.deinit(self.allocator);
            current.deinit(self.allocator);
        }
        const world = &session.world;
        var ordered: std.ArrayList(Entity) = .empty;
        defer ordered.deinit(self.allocator);
        var keys = self.replicated.keyIterator();
        while (keys.next()) |entity| try ordered.append(self.allocator, entity.*);
        std.mem.sort(Entity, ordered.items, {}, std.sort.asc(Entity));
        for (ordered.items) |entity| {
            const replicated = world.getComponent(entity, components.Replicated) orelse continue;
            const layout = self.layouts.get(&session.registry, replicated) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const velocity: ?[3]f32 = if (session.physics) |simulation| blk: {
                const found = simulation.getVelocity(entity) orelse break :blk null;
                break :blk .{ found[0], found[1], found[2] };
            } else null;
            var record = try replication.capture(self.allocator, layout, world, entity, velocity, .{});
            errdefer record.deinit(self.allocator);
            const position = world_matrices.positionOf(world, entity);
            try current.append(self.allocator, .{
                .entity = entity,
                .layout = layout,
                .record = record,
                .owner = sync.ownerSlot(world, entity),
                .position = .{ position[0], position[1], position[2] },
                .priority = replicated.priority,
            });
        }
        var spawns: SpawnCache = .{};
        defer spawns.deinit(self.allocator);
        for (self.links.items) |*link| {
            try self.updateRelevance(session, link, ordered.items, &spawns);
            try self.sendSnapshot(session, link, current.items);
        }
        self.noteRelevant();
    }

    // ─── Relevance (`relevance.zig`) ────────────────────────────────────────

    /// A replicated entity that just appeared is kept from every client it
    /// is not relevant to: `scanSpawns` spawns it only where it is.
    fn keepFromFar(self: *Host, session: *Session, entity: Entity) error{OutOfMemory}!void {
        const world = &session.world;
        if (relevance.radiusOf(world, relevance.rootOf(world, entity)) == null) return;
        for (self.links.items) |*link| {
            const root = relevance.rootOf(world, entity);
            const was_in = root != entity and link.known.contains(root);
            if (!relevance.decide(world, entity, link.slot, relevance.anchorOf(world, link.slot), was_in)) try link.out.put(self.allocator, entity, {});
        }
    }

    /// **What this client has, once a snapshot**: a tree farther than its
    /// radius (× `relevance.leave_factor` once in) leaves — despawned on the
    /// client, reliably, its baselines forgotten — and one that came near
    /// again is spawned whole, the nearest first and parents before
    /// children, at most a snapshot's budget of spawn bytes a snapshot (the
    /// rest the next one). Its first snapshot entry is then its full state.
    fn updateRelevance(self: *Host, session: *Session, link: *Link, ordered: []const Entity, spawns: *SpawnCache) error{OutOfMemory}!void {
        const world = &session.world;
        const anchor = relevance.anchorOf(world, link.slot);
        const Change = struct {
            entity: Entity,
            distance: f32,
            depth: u32,

            fn nearest(_: void, a: @This(), b: @This()) bool {
                if (a.distance != b.distance) return a.distance < b.distance;
                if (a.depth != b.depth) return a.depth < b.depth;
                return a.entity < b.entity;
            }
            fn deepest(_: void, a: @This(), b: @This()) bool {
                if (a.depth != b.depth) return a.depth > b.depth;
                return a.entity < b.entity;
            }
        };
        var leaving: std.ArrayList(Change) = .empty;
        defer leaving.deinit(self.allocator);
        var entering: std.ArrayList(Change) = .empty;
        defer entering.deinit(self.allocator);
        for (ordered) |entity| {
            if (!world.isAlive(entity) or world.getComponent(entity, components.Replicated) == null) continue;
            const has = link.known.contains(entity);
            const was_out = link.out.contains(entity);
            // Neither: a new entity `scanSpawns` has not sent yet.
            if (!has and !was_out) continue;
            const root = relevance.rootOf(world, entity);
            const was_in = if (root == entity) has else link.known.contains(root);
            const want = relevance.decide(world, entity, link.slot, anchor, was_in);
            if (has == want) continue;
            const change = Change{
                .entity = entity,
                .distance = if (anchor) |at| relevance.distanceTo(world, root, at) else 0,
                .depth = relevance.depthOf(world, entity),
            };
            try (if (has) &leaving else &entering).append(self.allocator, change);
        }
        std.mem.sort(Change, leaving.items, {}, Change.deepest);
        for (leaving.items) |change| {
            var body: [5]u8 = undefined;
            std.mem.writeInt(u32, body[0..4], change.entity, .little);
            body[4] = despawn_relevance;
            self.net.send(link.peer, .despawn, &body, true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The reliable window is full: it leaves at a later snapshot.
                else => break,
            };
            link.forget(self.allocator, change.entity);
            try link.out.put(self.allocator, change.entity, {});
            self.stats.relevance_leaves += 1;
        }
        std.mem.sort(Change, entering.items, {}, Change.nearest);
        var spent: usize = 0;
        for (entering.items) |change| {
            if (spent >= self.options.snapshot_budget) break;
            // Parents first: a child waits until its parent is on the client.
            if (world.getParent(change.entity)) |parent| {
                if (world.getComponent(parent, components.Replicated) != null and !link.known.contains(parent)) continue;
            }
            const message = try spawns.get(self.allocator, session, change.entity);
            self.net.send(link.peer, .spawn, message, true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WindowFull => break,
                else => {
                    log.warn("net: entity {d} is too big to spawn on a client ({d} bytes)", .{ change.entity, message.len });
                    continue;
                },
            };
            _ = link.out.remove(change.entity);
            try link.known.put(self.allocator, change.entity, false);
            spent += message.len;
            self.stats.relevance_enters += 1;
        }
    }

    /// The relevant-entity numbers after a snapshot: the mean a client and
    /// the most any one has.
    fn noteRelevant(self: *Host) void {
        if (self.links.items.len == 0) return;
        var sum: usize = 0;
        var most: usize = 0;
        for (self.links.items) |*link| {
            sum += link.relevantCount();
            most = @max(most, link.relevantCount());
        }
        self.stats.relevant = @intCast((sum + self.links.items.len / 2) / self.links.items.len);
        self.stats.relevant_max = @intCast(most);
    }

    /// Where a client's player is: the mass-weighted centre of what it owns.
    fn anchorOf(session: *Session, slot: u8, current: []const Current) ?[3]f32 {
        var sum: [3]f32 = .{ 0, 0, 0 };
        var weight: f32 = 0;
        for (current) |entry| {
            if (entry.owner != slot) continue;
            const mass: f32 = if (session.world.getComponent(entry.entity, components.RigidBody)) |body| body.mass else 1;
            for (&sum, entry.position) |*lane, value| lane.* += value * mass;
            weight += mass;
        }
        if (!(weight > 0)) return null;
        return .{ sum[0] / weight, sum[1] / weight, sum[2] / weight };
    }

    const Candidate = struct {
        index: usize,
        forced: bool,
        score: f32,
        entity: Entity,

        fn before(_: void, a: Candidate, b: Candidate) bool {
            if (a.forced != b.forced) return a.forced;
            if (a.score != b.score) return a.score > b.score;
            return a.entity < b.entity;
        }
    };

    fn defaultFor(self: *Host, layout: *const Layout) error{OutOfMemory}!*const Record {
        const found = try self.defaults.getOrPut(self.allocator, layout.key);
        if (!found.found_existing) {
            found.value_ptr.* = replication.defaultRecord(self.allocator, layout) catch |err| {
                _ = self.defaults.remove(layout.key);
                return err;
            };
        }
        return found.value_ptr;
    }

    fn sendSnapshot(self: *Host, session: *Session, link: *Link, current: []const Current) error{OutOfMemory}!void {
        const seq = link.seq;
        link.seq +%= 1;
        const anchor = anchorOf(session, link.slot, current);
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.allocator);
        for (current, 0..) |*entry, index| {
            if (link.known.get(entry.entity) != true) continue;
            const forced = entry.owner == link.slot;
            const baseline = link.acked.getPtr(entry.entity);
            if (!forced) {
                if (baseline) |known| {
                    if (known.record.eql(&entry.record)) {
                        try link.accumulators.put(self.allocator, entry.entity, 0);
                        continue;
                    }
                }
            }
            var factor: f32 = 1;
            if (anchor) |at| {
                var distance_squared: f32 = 0;
                for (at, entry.position) |a, b| distance_squared += (a - b) * (a - b);
                factor = 1 / (1 + @sqrt(distance_squared) / @max(self.options.priority_distance, 0.001));
            }
            const accumulator = try link.accumulators.getOrPutValue(self.allocator, entry.entity, 0);
            accumulator.value_ptr.* += @max(entry.priority, 0.001) * factor;
            try candidates.append(self.allocator, .{ .index = index, .forced = forced, .score = accumulator.value_ptr.*, .entity = entry.entity });
        }
        std.mem.sort(Candidate, candidates.items, {}, Candidate.before);

        const sent = &link.sent[seq % sent_ring];
        sent.clear(self.allocator);
        sent.seq = seq;
        sent.set = true;

        // The entries go into one stream, the header into another, then both
        // into the message (the count is only known at the end).
        const budget: usize = @min(self.options.snapshot_budget, message_limit - header_room);
        const budget_bits = budget * 8;
        var body_buffer: [message_limit]u8 = undefined;
        var body = quantize.BitWriter.init(&body_buffer);
        var scratch_buffer: [message_limit]u8 = undefined;
        var count: usize = 0;
        var digest = std.hash.Wyhash.init(seq);
        for (candidates.items) |candidate| {
            const entry = &current[candidate.index];
            var reference: u64 = 0;
            var baseline: *const Record = try self.defaultFor(entry.layout);
            if (link.acked.getPtr(entry.entity)) |known| {
                const age = seq -% known.seq;
                if (age >= 1 and age <= max_baseline_age) {
                    reference = age;
                    baseline = &known.record;
                }
            }
            var payload = quantize.BitWriter.init(&scratch_buffer);
            replication.encode(&payload, entry.layout, &entry.record, baseline);
            if (payload.overflow) continue;
            const mark = body.bit;
            body.varint(entry.entity);
            body.varint(reference);
            body.varint(payload.bit);
            appendBits(&body, &scratch_buffer, payload.bit);
            const over = body.bit > (if (candidate.forced) (message_limit - header_room) * 8 else budget_bits);
            if (body.overflow or over) {
                // Undo it: this entry waits for the next snapshot.
                body = truncated(&body_buffer, mark);
                continue;
            }
            count += 1;
            try link.accumulators.put(self.allocator, entry.entity, 0);
            var copy = try entry.record.clone(self.allocator);
            errdefer copy.deinit(self.allocator);
            try sent.entries.append(self.allocator, .{ .entity = entry.entity, .record = copy });
            digest.update(std.mem.asBytes(&entry.entity));
            const record_digest = entry.record.digest();
            digest.update(std.mem.asBytes(&record_digest));
        }

        var message_buffer: [message_limit]u8 = undefined;
        var message = quantize.BitWriter.init(&message_buffer);
        message.varint(seq);
        message.varint(self.tick);
        message.varint(if (self.lastApplied()) |tick| tick + 1 else 0);
        message.varint(count);
        appendBits(&message, &body_buffer, body.bit);
        if (message.overflow) return;
        const bytes = message_buffer[0..message.byteLen()];
        self.net.send(link.peer, .snapshot, bytes, false) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        const digest_index = seq % digest_ring;
        link.digests[digest_index] = digest.final();
        link.digest_seqs[digest_index] = seq;
        link.bytes += bytes.len;
        self.stats.snapshots_sent += 1;
        self.stats.entries_sent += count;
    }
};

/// The largest message the channel takes, and the room the header needs.
const message_limit: usize = @import("channel.zig").max_message_len;
const header_room: usize = 24;

/// Copy the first `count` bits of `source` onto `writer`.
fn appendBits(writer: *quantize.BitWriter, source: []const u8, count: usize) void {
    var reader = quantize.BitReader.slice(source, 0, count) catch return;
    var left = count;
    while (left > 0) {
        const take: u7 = @intCast(@min(left, 32));
        writer.bits(reader.bits(take) catch return, take);
        left -= take;
    }
}

/// A writer holding only the first `bits` of what `buffer` holds.
fn truncated(buffer: []u8, bits: usize) quantize.BitWriter {
    const whole = bits / 8;
    const rest: u3 = @intCast(bits % 8);
    if (rest != 0) buffer[whole] &= (@as(u8, 1) << rest) - 1;
    const clear_from = whole + @intFromBool(rest != 0);
    if (clear_from < buffer.len) @memset(buffer[clear_from..], 0);
    return .{ .buffer = buffer, .bit = bits };
}

/// **One step with the players' pose history reachable from the scripts**
/// (`ScriptRuntime.lag_comp`, only for the step: the pointer never outlives
/// it), on this step's view lags (one a slot from 1, quarter ticks); then the
/// world's new poses are written down as tick `tick + 1`. The host and its
/// replay (`sim_harness`) run it alike, so their hits are the same.
pub fn stepWithHistory(history: *lag_comp.History, session: *Session, lags: []const u8, tick: u64) error{OutOfMemory}!void {
    history.setLags(lags);
    const scripts = session.scripts;
    if (scripts) |runtime| runtime.lag_comp = history;
    session.ops().step(1) catch {};
    if (scripts) |runtime| runtime.lag_comp = null;
    if (session.scripts) |runtime| runtime.lag_comp = null;
    try history.record(&session.world, tick + 1);
}

/// Spawn messages made once a snapshot and shared by every link that needs
/// one (entities coming back into relevance).
const SpawnCache = struct {
    messages: std.AutoHashMapUnmanaged(Entity, []u8) = .empty,

    fn get(self: *SpawnCache, allocator: Allocator, session: *Session, entity: Entity) error{OutOfMemory}![]const u8 {
        const found = try self.messages.getOrPut(allocator, entity);
        if (!found.found_existing) {
            found.value_ptr.* = spawnMessage(allocator, session, entity) catch |err| {
                _ = self.messages.remove(entity);
                return err;
            };
        }
        return found.value_ptr.*;
    }

    fn deinit(self: *SpawnCache, allocator: Allocator) void {
        var messages = self.messages.valueIterator();
        while (messages.next()) |message| allocator.free(message.*);
        self.messages.deinit(allocator);
    }
};

/// The spawn message of `entity`: its id, its parent, its name and every
/// component as compact JSON.
pub fn spawnMessage(allocator: Allocator, session: *Session, entity: Entity) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const world = &session.world;
    var head: [9]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], entity, .little);
    const parent: u32 = if (world.getParent(entity)) |found| found + 1 else 0;
    std.mem.writeInt(u32, head[4..8], parent, .little);
    const name = world.getName(entity) orelse "";
    const name_len: usize = @min(name.len, 255);
    head[8] = @intCast(name_len);
    out.writer.writeAll(&head) catch return error.OutOfMemory;
    out.writer.writeAll(name[0..name_len]) catch return error.OutOfMemory;
    var json: std.json.Stringify = .{ .writer = &out.writer };
    serialization.writeComponents(&json, world, &session.registry, entity) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}
