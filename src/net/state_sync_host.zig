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
//! into the baselines of the next deltas. Every client is told of the
//! replicated entities that appear and go (`host_roster.zig`), out of the same
//! budget.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const session_mod = @import("session.zig");
const input_frame_mod = @import("input_frame.zig");
const replication = @import("replication.zig");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");
const World = @import("../ecs/world.zig").World;
const relevance = @import("relevance.zig");
const rooms_mod = @import("rooms.zig");
const sight = @import("sight.zig");
const sight_turns = @import("sight_turns.zig");
const net_settings = @import("../project/net_settings.zig");
const description = @import("description.zig");
const roster = @import("roster.zig");
const HostRoster = @import("host_roster.zig").HostRoster;
const scene_clock = @import("scene_clock.zig");
const scene_record = @import("scene_record.zig");
const SceneRecord = scene_record.SceneRecord;
const state_sync_part = @import("state_sync_part.zig");
const story_share = @import("story_share.zig");
const actions = @import("actions.zig");
const host_actions = @import("host_actions.zig");
const host_cues = @import("host_cues.zig");

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const NetSession = session_mod.NetSession;
const InputFrame = input_frame_mod.InputFrame;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Library = @import("../animation/library.zig").Library;
const Record = replication.Record;
const Layout = replication.Layout;
const lag_comp = sync.lag_comp;

/// Snapshots a link remembers until acknowledged.
pub const sent_ring: usize = 64;
/// Snapshot digests a link keeps for the stream check.
pub const digest_ring: usize = 4096;
/// Player slots.
pub const max_players: usize = session_mod.max_peers;
/// A client keeps the last 32 records of a thing. One it said it has is a baseline
/// however old it is, until it was sent so many newer ones that it may have let it go.
pub const max_newer_records: u32 = 30;

/// An entry names its baseline by its age, how many snapshots ago it was sent; 0 is
/// none. An older one than this is written `tellings` higher: the numbers between say
/// which thing is meant (`referenceTo`).
pub const max_baseline_age: u32 = 30;
const tellings: u32 = 90;

/// What an entry says in place of a baseline's age while the client has not
/// said that it has the thing: a full state, and of which thing it is, the
/// `number`th of what this client was told. One the client was not told of yet
/// is then never taken for the one before it on the same id.
pub fn referenceTo(number: u32) u64 {
    std.debug.assert(number != 0);
    return max_baseline_age + 1 + (number - 1) % tellings;
}

pub fn referenceOf(age: u32) u64 {
    return if (age <= max_baseline_age) age else @as(u64, age) + tellings;
}

/// The other way; null for one that says which thing is meant.
pub fn ageOf(reference: u64) ?u32 {
    if (reference <= max_baseline_age) return @intCast(reference);
    if (reference <= max_baseline_age + tellings) return null;
    return std.math.cast(u32, reference - tellings);
}
/// Of the budget, what the client may be told of who appeared.
const roster_share: usize = 750;
/// How much later than its ping, its input buffer and the interpolation explain
/// a client may say it saw the others, milliseconds: the time between two
/// snapshots, one or two that were lost.
const unexplained_ms: f32 = 100;
/// The distance of what is the client's own player's, before all the rest.
const own_first: f32 = -1;
/// Reliable messages of a link the roster leaves to everything else.
const roster_leaves: usize = @import("channel.zig").window / 2;
/// Bytes told that wait for a link to take them, past which its client is told
/// of nothing new: twice what a link takes in one round trip.
const roster_waits: usize = 2 * roster_leaves * message_limit;

const Entry = struct {
    entity: Entity,
    record: Record,
    /// The client had the entity when this was sent, as the `number`th of what
    /// it was told: what it acknowledges is a baseline.
    sure: bool,
    number: u32,
    /// Which one of the records of it that this client was sent.
    nth: u32,
    /// `Baseline.next`.
    next: ?u16,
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
    nth: u32,
    /// It was a part of a state that no snapshot carries (`state_sync_part.zig`), and this
    /// is where the next one begins; null for a whole state.
    next: ?u16,

    fn isWhole(self: *const Baseline) bool {
        return self.next == null;
    }
};

/// When a thing with a `Replicated.rate` was sent last, and in which snapshot.
const Rated = struct { tick: u64, seq: u32 };

/// Ticks between two scenes a client is taken into: each costs the host a word
/// on everything that is not as the scene came.
const scene_ticks: u64 = 60;

/// The host's view of one client.
pub const Link = struct {
    peer: u8,
    slot: u8,
    /// What the host's world had at this `write_revision` this client has too,
    /// on the same ids: it came with the scene they both loaded.
    began: u64 = 0,
    /// How often it said that its game went to another scene.
    loads: u32 = 0,
    /// The scene it is in (`scene_record.keyOf`), as long as that is not taken
    /// for the host's: until then it is told of nothing.
    elsewhere: ?u64 = null,
    /// The first tick it may be taken into another at.
    next_scene: u64 = 0,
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
    /// How many records of each it was sent.
    records: std.AutoHashMapUnmanaged(Entity, u32) = .empty,
    rated: std.AutoHashMapUnmanaged(Entity, Rated) = .empty,
    /// What it has of the world, and what it is told of it.
    roster: HostRoster,
    /// Snapshots since it came, or went to another scene (`scene_clock.isSaid`).
    clocks: u32 = 0,
    /// Where its player is and what they see: who is told of what (`relevance.zig`).
    viewer: relevance.Viewer,
    /// The digest of every snapshot sent, by seq (the stream check).
    digests: [digest_ring]u64 = @splat(0),
    digest_seqs: [digest_ring]u32 = @splat(std.math.maxInt(u32)),
    bytes: u64 = 0,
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
        self.records.deinit(allocator);
        self.rated.deinit(allocator);
        self.roster.deinit();
        self.viewer.deinit(allocator);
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

    /// The client has `entity` no more: nothing it said of it holds.
    fn forget(self: *Link, allocator: Allocator, entity: Entity) void {
        if (self.acked.fetchRemove(entity)) |removed| {
            var record = removed.value.record;
            record.deinit(allocator);
        }
        _ = self.accumulators.remove(entity);
        _ = self.records.remove(entity);
        _ = self.rated.remove(entity);
    }

    /// Its game went to another scene: it has nothing of what it had.
    fn startAgain(self: *Link, allocator: Allocator) void {
        for (&self.sent) |*sent| sent.clear(allocator);
        var baselines = self.acked.valueIterator();
        while (baselines.next()) |baseline| baseline.record.deinit(allocator);
        self.acked.clearRetainingCapacity();
        self.accumulators.clearRetainingCapacity();
        self.records.clearRetainingCapacity();
        self.rated.clearRetainingCapacity();
        self.roster.startAgain();
        self.began = 0;
        self.clocks = 0;
    }

    /// The client as its cues are decided and sent.
    fn hearer(self: *Link) host_cues.Client {
        return .{ .peer = self.peer, .slot = self.slot, .has = &self.roster, .viewer = &self.viewer, .began = self.began };
    }

    /// Replicated entities this client has (or is being sent): what is
    /// relevant to it.
    pub fn relevantCount(self: *const Link) usize {
        return self.roster.count();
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
    /// Ticks between two sendings of it; 0 is every snapshot.
    interval: u32,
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
    /// The entities whose `Replicated.fields` can't be sent: said once each.
    unsent: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Ticks run.
    tick: u64 = 0,
    links: std.ArrayList(Link) = .empty,
    /// The replicated entities as last seen, and when each was born: an id the
    /// world hands out again in the same tick is another thing.
    replicated: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// The scene the match began in: whoever joins has loaded it.
    first: SceneRecord = .{},
    /// The scene the host's game went to since, null while it is in the first.
    now: ?SceneRecord = null,
    /// The one it went to since the last tick, `now` after the next.
    next: ?SceneRecord = null,
    /// Which world the game is in (`scene_record.epochOf`).
    epoch: u64 = 0,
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
    /// What the clients' players start (`host_actions.zig`).
    actions: host_actions.HostActions,
    /// What the clients see and hear of it (`host_cues.zig`).
    cues: host_cues.HostCues,
    /// It was said once that a thing or its parts are too much to tell of.
    warned: bool = false,
    /// What `leftOver` said last, so the log has each of it once.
    said_left_over: ?[]const u8 = null,
    /// What the project says of everything (`project.json` → `net`), as the
    /// match began.
    project: net_settings.Settings = .{},
    /// The level's rooms at the last snapshot, and what they are kept in.
    rooms: rooms_mod.Rooms = .{},
    rooms_arena: std.heap.ArenaAllocator,
    /// Whose turn it is to look (`sight_turns.zig`).
    turns: sight_turns.Turns,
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
            .actions = host_actions.HostActions.init(allocator, local_slot),
            .cues = host_cues.HostCues.init(allocator),
            .rooms_arena = .init(allocator),
            .turns = .init(allocator),
        };
        errdefer self.deinit();
        _ = latency_ms;
        const buffer = options.input_delay orelse bufferFor(jitter_ms);
        self.link_buffer = buffer;
        self.stats.input_delay = buffer;
        for (net.peers.items) |peer| {
            if (!peer.joined) continue;
            try self.addLink(peer.id, peer.slot, buffer);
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
        self.unsent.deinit(self.allocator);
        self.replicated.deinit(self.allocator);
        self.first.deinit(self.allocator);
        if (self.now) |*record| record.deinit(self.allocator);
        if (self.next) |*record| record.deinit(self.allocator);
        self.layouts.deinit();
        self.history.deinit();
        self.actions.deinit();
        self.cues.deinit();
        self.rooms_arena.deinit();
        self.turns.deinit();
    }

    /// **Frames of `shape`** (the match's map), before the first tick: every
    /// link's ring and the applied frames make room for its pages.
    pub fn widen(self: *Host, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        self.shape = shape;
        try self.applied.widen(self.allocator, shape.pages());
        for (self.links.items) |*link| try link.widen(self.allocator, shape);
    }

    fn addLink(self: *Host, peer: u8, slot: u8, buffer: u32) error{OutOfMemory}!void {
        try self.links.append(self.allocator, .{ .peer = peer, .slot = slot, .buffer = buffer, .roster = .init(self.allocator), .viewer = .{ .slot = slot } });
        const added = &self.links.items[self.links.items.len - 1];
        added.widen(self.allocator, self.shape) catch |err| {
            added.deinit(self.allocator);
            self.links.items.len -= 1;
            return err;
        };
        try self.actions.join(slot);
        self.cues.changeOver(slot);
    }

    /// Admit a client that joined after the match started. It has loaded the
    /// scene the match began in, wherever the host is by now.
    pub fn addLatePeer(self: *Host, session: *Session, peer_id: u8, slot: u8) error{OutOfMemory}!void {
        for (self.links.items) |*existing| {
            if (existing.peer == peer_id) return;
        }
        try self.addLink(peer_id, slot, self.link_buffer);
        self.players = @max(self.players, slot);
        const link = &self.links.items[self.links.items.len - 1];
        const here = self.sceneNow();
        if (here.key == self.first.key) return self.takeIn(session, link, here);
        try self.takeIn(session, link, &self.first);
        try link.roster.away(self.tick);
    }

    /// The scene the host is in.
    fn sceneNow(self: *Host) *SceneRecord {
        return if (self.now) |*record| record else &self.first;
    }

    /// **`link`'s client has loaded `record`'s scene as it was**: it is told what
    /// of that is gone, however much, and then of everything that appeared since
    /// (`tellWanted`).
    fn takeIn(self: *Host, session: *Session, link: *Link, record: *const SceneRecord) error{OutOfMemory}!void {
        link.began = record.began;
        var gone: std.ArrayList(Entity) = .empty;
        defer gone.deinit(self.allocator);
        var gone_keys = record.gone.keyIterator();
        while (gone_keys.next()) |entity| try gone.append(self.allocator, entity.*);
        std.mem.sort(Entity, gone.items, {}, std.sort.asc(Entity));
        const world = &session.world;
        for (gone.items) |entity| {
            // Its birth is forgotten, and nobody asks for it any more.
            try link.roster.fromScene(.{ .entity = entity, .born = 0 }, record.partsOf(entity));
            try link.roster.gone(world, entity, self.tick);
        }
        link.viewer.look(&self.sceneOf(session));
        for (world.entitiesWith(components.Replicated)) |entity| {
            // One that appeared since the last tick is `scanWorld`'s to find.
            const born = self.replicated.get(entity) orelse continue;
            if (born != world.entity_table.birth(entity)) continue;
            if (record.here.get(entity) == born) {
                try link.roster.fromScene(.{ .entity = entity, .born = born }, record.partsOf(entity));
            } else try self.wantOrKeepOut(session, link, entity);
        }
    }

    /// **Another scene** (docs/NETWORKING.md → "The next level"): what it came
    /// with is written down before the first tick in it, for the clients that
    /// load it too. What was there before goes with that tick, for all of them
    /// (`scanWorld`).
    fn turn(self: *Host, session: *Session) error{OutOfMemory}!void {
        if (self.local_slot == 0) try sync.tellOfRoots(&session.world);
        try story_share.tend(&session.stories.marks, session.allocator, &session.world);
        const record = try SceneRecord.of(self.allocator, session);
        if (self.next) |*skipped| skipped.deinit(self.allocator);
        self.next = record;
        self.epoch = scene_record.epochOf(&session.world);
    }

    /// **Who loaded another scene is taken into it once the host is in it too**,
    /// as one who joined late.
    fn takeInThose(self: *Host, session: *Session) error{OutOfMemory}!void {
        for (self.links.items) |*link| {
            const record = self.sceneNow();
            const key = link.elsewhere orelse continue;
            if (key != record.key or self.tick < link.next_scene) continue;
            link.elsewhere = null;
            link.next_scene = self.tick + scene_ticks;
            try link.roster.scene(link.loads, self.tick);
            try self.takeIn(session, link, record);
        }
    }

    /// Drop a disconnected client's link cleanly so remaining peers keep playing.
    pub fn removePeer(self: *Host, peer_id: u8) void {
        for (self.links.items, 0..) |*link, index| {
            if (link.peer != peer_id) continue;
            self.actions.leave(link.slot);
            self.cues.changeOver(link.slot);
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
        if (!self.started) try self.begin(session) else if (scene_record.epochOf(&session.world) != self.epoch) try self.turn(session);
        try self.receive(&session.world);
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
        session.net_present = self.present();
        try self.runStep(session);
        try self.scanWorld(session);
        try self.takeInThose(session);
        const due = self.tick % @max(self.options.snapshot_interval, 1) == 0;
        if (due) try self.lookAround(session);
        var written: Descriptions = .{};
        defer written.deinit(self.allocator);
        for (self.links.items) |*link| {
            if (due) {
                try self.updateRelevance(session, link);
                try self.tellWanted(session, link, &written);
            }
            try self.passOn(link);
        }
        if (due) try self.sendSnapshots(session);
        return true;
    }

    /// The slots with somebody on them, a bit each: the rest are the game's own
    /// to play, and no story waits for them.
    fn present(self: *const Host) u32 {
        var slots: u32 = 0;
        for (self.links.items) |*link| {
            if (link.slot >= 1 and link.slot <= max_players) slots |= @as(u32, 1) << @intCast(link.slot - 1);
        }
        if (self.local_slot >= 1 and self.local_slot <= max_players) slots |= @as(u32, 1) << @intCast(self.local_slot - 1);
        return slots;
    }

    /// Take what the clients sent without running a tick (the run is over).
    pub fn drain(self: *Host, session: *Session) error{OutOfMemory}!void {
        try self.receive(&session.world);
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
        self.actions.rewind_cap = self.rewindCap();
        var clients: [session_mod.max_peers]host_cues.Client = undefined;
        var hearing: usize = 0;
        for (self.links.items) |*link| {
            if (link.elsewhere != null) continue;
            clients[hearing] = link.hearer();
            hearing += 1;
        }
        self.cues.audience = .{ .scene = self.sceneOf(session), .clients = clients[0..hearing], .known = &self.replicated };
        defer self.cues.audience = null;
        try stepWithHistory(&self.history, &self.actions, &self.cues, session, self.applied_lags[0..self.players], self.tick);
        self.tick += 1;
        self.stats.rewinds = self.history.rewinds;
        self.stats.hits = session.actions.shots.tally;
    }

    /// The furthest back a query looks, quarter ticks.
    fn rewindCap(self: *const Host) u8 {
        return quarterTicks(self.options.rewind_max_ms orelse self.project.lookBackMs());
    }

    fn quarterTicks(milliseconds: f32) u8 {
        const quarters = @as(f64, milliseconds) / (@as(f64, sync.tick_seconds) * 1000) * lag_comp.lag_steps_per_tick;
        if (!(quarters > 0)) return 0;
        return @intFromFloat(@min(@floor(quarters), 255));
    }

    /// **How late a client saw the others**, as far as its ping can explain
    /// what it says: with fair hits a client that claims more is not let shoot
    /// at where everybody was half a second ago.
    fn believed(self: *Host, link: *const Link, said: u8) u8 {
        if (!self.project.fair_hits) return said;
        const peer = self.net.peerById(link.peer) orelse return said;
        // One that answers no ping has none to explain anything with.
        const ping = if (peer.pongs == 0) 0 else @max(peer.rtt_ms, 0);
        const buffered = @as(f32, @floatFromInt(link.buffer)) * sync.tick_seconds * 1000;
        return @min(said, quarterTicks(ping + buffered + self.options.interpolation_ms + unexplained_ms));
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
        self.project = session.project.manifest().netSettings();
        self.history.fair = lag_comp.Fair.of(&self.project, self.options.snapshot_interval);
        self.cues.radius = self.project.relevance;
        self.epoch = scene_record.epochOf(&session.world);
        if (self.local_slot == 0) try sync.tellOfRoots(&session.world);
        session.stories.marks.reset();
        try story_share.tend(&session.stories.marks, session.allocator, &session.world);
        try self.lookAround(session);
        try self.history.record(&session.world, modelsOf(session), self.tick);
        self.first = try .of(self.allocator, session);
        for (self.links.items) |*link| link.began = self.first.began;
        for (session.world.entitiesWith(components.Replicated)) |entity| {
            try self.replicated.put(self.allocator, entity, session.world.entity_table.birth(entity));
            for (self.links.items) |*link| try link.roster.fromScene(.of(&session.world, entity), self.first.partsOf(entity));
        }
    }

    fn receive(self: *Host, world: *const World) error{OutOfMemory}!void {
        self.actions.tick = self.tick;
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
                        link.view_lags[index] = self.believed(link, input.view_lags[offset]);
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
                .actions => try self.takeActions(world, link, message.bytes),
                .roster_ack => {
                    var reader = roster.Reader{ .bytes = message.bytes };
                    link.roster.heard(std.math.cast(u32, reader.varint() catch continue) orelse continue);
                },
                .loaded => {
                    const loaded = sync.LoadedMessage.decode(message.bytes) orelse continue;
                    if (loaded.load <= link.loads) continue;
                    link.loads = loaded.load;
                    link.elsewhere = loaded.key;
                    link.startAgain(self.allocator);
                    self.cues.hush(link.slot);
                },
                else => {},
            }
        }
    }

    /// What `link`'s client says its player started, with the host's own words
    /// on it: whom it is about, and how far back that player may have seen.
    fn takeActions(self: *Host, world: *const World, link: *Link, bytes: []const u8) error{OutOfMemory}!void {
        var list: [actions.max_undecided]actions.Incoming = undefined;
        for (actions.decode(bytes, &list) orelse return) |*action| {
            if (!self.actions.isNew(link.slot, action)) continue;
            action.view_lag = link.view_lags[@intCast(action.tick % link.view_lags.len)];
            action.view_most = self.believed(link, std.math.maxInt(u8));
            if (action.target) |id| action.who = self.meant(world, link, id, action.told);
            try self.actions.offer(world, link.slot, action.*);
        }
    }

    /// **Whom `link`'s client means by `id`** (docs/NETWORKING.md → "Predicted
    /// actions"): what its roster told it of, or what came with the scene both
    /// loaded. Null for anything else, a thing kept from it above all: it gets
    /// the answer an id nobody has gets.
    fn meant(self: *const Host, world: *const World, link: *const Link, id: Entity, told: u32) ?EntityRef {
        if (link.roster.meant(id, told)) |who| return who;
        if (told != 0) return null;
        // The scene's, and not `Replicated` itself: it goes by what holds it.
        const who = EntityRef.of(world, id);
        if (who.born > link.began) return null;
        const holder = relevance.holderOf(world, id) orelse return if (self.replicated.contains(id)) null else who;
        const thing = link.roster.things.get(holder) orelse return null;
        return if (thing.number == 0) who else null;
    }

    /// The client read snapshot `seq` whole: what it carried becomes the
    /// baselines (unless a newer one already is).
    fn acknowledge(self: *Host, link: *Link, seq: u32) error{OutOfMemory}!void {
        const sent = &link.sent[seq % sent_ring];
        if (!sent.set or sent.seq != seq or sent.acked) return;
        sent.acked = true;
        self.actions.acknowledged(link.slot, seq);
        for (sent.entries.items) |*entry| {
            // Sent before the client had it, or of the thing before it on this id.
            const thing = link.roster.things.getPtr(entry.entity) orelse continue;
            if (!entry.sure or entry.number != thing.number) continue;
            thing.forgetState(self.allocator);
            if (link.acked.getPtr(entry.entity)) |baseline| {
                // A newer baseline stays (acknowledgements arrive out of order).
                if (@as(i32, @bitCast(seq -% baseline.seq)) <= 0) continue;
                const copy = try entry.record.clone(self.allocator);
                baseline.record.deinit(self.allocator);
                baseline.* = .{ .seq = seq, .record = copy, .nth = entry.nth, .next = entry.next };
            } else {
                var copy = try entry.record.clone(self.allocator);
                errdefer copy.deinit(self.allocator);
                try link.acked.put(self.allocator, entry.entity, .{ .seq = seq, .record = copy, .nth = entry.nth, .next = entry.next });
            }
        }
    }

    // ─── Who is there ───────────────────────────────────────────────────────

    /// **Who appeared and who went this tick.** Of what is gone every client
    /// that had it is told; what appeared waits to be told of (`tellWanted`), or
    /// is kept from those it is not relevant to.
    fn scanWorld(self: *Host, session: *Session) error{OutOfMemory}!void {
        const world = &session.world;
        var changed: std.ArrayList(Entity) = .empty;
        defer changed.deinit(self.allocator);
        var seen = self.replicated.iterator();
        while (seen.next()) |entry| {
            const entity = entry.key_ptr.*;
            const same = world.isAlive(entity) and world.entity_table.birth(entity) == entry.value_ptr.*;
            if (!same or world.getComponent(entity, components.Replicated) == null) try changed.append(self.allocator, entity);
        }
        std.mem.sort(Entity, changed.items, {}, std.sort.asc(Entity));
        for (changed.items) |entity| {
            const birth = self.replicated.fetchRemove(entity).?.value;
            try self.first.lose(self.allocator, entity, birth);
            if (self.now) |*record| try record.lose(self.allocator, entity, birth);
            for (self.links.items) |*link| {
                link.forget(self.allocator, entity);
                link.viewer.sight.forget(entity);
                try link.roster.gone(world, entity, self.tick);
            }
            self.stats.despawns_sent += 1;
        }
        // Nobody has anything of the scene before now, nor its parts.
        if (self.next) |*record| {
            if (self.now) |*before| before.deinit(self.allocator);
            self.now = record.*;
            self.next = null;
            try self.now.?.review(self.allocator, world);
            for (self.links.items) |*link| {
                if (link.elsewhere == null) try link.roster.away(self.tick);
            }
        }
        changed.clearRetainingCapacity();
        for (world.entitiesWith(components.Replicated)) |entity| {
            const found = try self.replicated.getOrPut(self.allocator, entity);
            if (found.found_existing) continue;
            found.value_ptr.* = world.entity_table.birth(entity);
            self.stats.spawns_sent += 1;
            try changed.append(self.allocator, entity);
        }
        if (changed.items.len == 0) return;
        for (self.links.items) |*link| {
            if (link.elsewhere != null) continue;
            for (changed.items) |entity| {
                try self.wantOrKeepOut(session, link, entity);
            }
        }
    }

    /// One it was never told of: wanted, unless something is known to keep it
    /// from them.
    fn wantOrKeepOut(self: *Host, session: *Session, link: *Link, entity: Entity) error{OutOfMemory}!void {
        const kept = self.keptFrom(session, link, entity) orelse .unasked;
        if (kept == .unasked) try link.roster.want(entity, false) else try link.roster.keepOut(entity);
    }

    /// Where the rooms are and what each client's player sees, before a
    /// snapshot decides who is told of what.
    fn lookAround(self: *Host, session: *Session) error{OutOfMemory}!void {
        self.rooms = .{};
        _ = self.rooms_arena.reset(.retain_capacity);
        self.rooms = try .gather(self.rooms_arena.allocator(), &session.world);
        if (self.leftOver()) |what| {
            const said = if (self.said_left_over) |before| before.ptr == what.ptr else false;
            if (!said) log.warn("net: {s}", .{what});
            self.said_left_over = what;
        }
        const scene = self.sceneOf(session);
        const viewers = try self.rooms_arena.allocator().alloc(*relevance.Viewer, self.links.items.len);
        for (self.links.items, viewers) |*link, *viewer| {
            link.viewer.lead = sight.leadFor(self.rttOf(link) orelse 0);
            link.viewer.look(&scene);
            viewer.* = &link.viewer;
        }
        try self.turns.take(&scene, viewers, sight_turns.rays_a_snapshot);
    }

    /// What of the game is more than the host keeps apart, as of the last
    /// snapshot; null when all of it fits. The match plays on without.
    pub fn leftOver(self: *const Host) ?[]const u8 {
        if (self.rooms.rest.len > 0) return std.fmt.comptimePrint("more than {d} Rooms: what stands in the others is told to everyone", .{rooms_mod.max_rooms});
        if (self.history.left_out > 0) return std.fmt.comptimePrint("more than {d} things that can be hit: fair hits judge the others where they stand", .{lag_comp.max_poses});
        return null;
    }

    fn sceneOf(self: *Host, session: *Session) relevance.Scene {
        return .{
            .allocator = self.allocator,
            .world = &session.world,
            .physics = session.physics,
            .rooms = &self.rooms,
            .radius = self.project.relevance,
            .sight = self.project.sight,
            .tick = self.tick,
        };
    }

    /// What keeps `entity` from `link`'s client; null: it is told of it.
    pub fn keptFrom(self: *Host, session: *Session, link: *Link, entity: Entity) ?relevance.Kept {
        const scene = self.sceneOf(session);
        return relevance.decide(&scene, &link.viewer, entity, link.roster.has(relevance.rootOf(&session.world, entity)));
    }

    /// Bytes a snapshot may carry.
    fn budget(self: *const Host) usize {
        return self.options.snapshot_budget orelse self.project.snapshotBudget();
    }

    /// **Tell a client of what it should have and was not told of**, the
    /// nearest first and a thing before what is under it, as far as its share
    /// of the budget goes. On a snapshot's tick, just before it: the state a
    /// thing is told with is the snapshot's. A client that takes in nothing of
    /// it is told no more until it does: what it was not told waits in the
    /// world, not in memory for it.
    ///
    /// What is its own player's comes before all of it and in one piece, though
    /// that is more than the share: a script that looks for its parts as it
    /// starts runs there.
    fn tellWanted(self: *Host, session: *Session, link: *Link, written: *Descriptions) error{OutOfMemory}!void {
        const world = &session.world;
        const list = &link.roster;
        const share: isize = @intCast(@max(self.budget() * roster_share / 1000, 1));
        list.allowance = @min(list.allowance +| share, share);
        if (list.wanted.items.len == 0 or list.allowance <= 0 or list.teller.unsent() > roster_waits) return;
        for (list.wanted.items) |*one| {
            const own = link.slot != 0 and sync.ownerSlot(world, one.entity) == link.slot;
            one.distance = if (own) own_first else if (link.viewer.place) |at| relevance.distanceTo(world, relevance.rootOf(world, one.entity), at) else 0;
            one.depth = relevance.depthOf(world, one.entity);
        }
        std.mem.sort(HostRoster.Wanted, list.wanted.items, {}, HostRoster.Wanted.nearest);
        var kept: usize = 0;
        var together = false;
        for (list.wanted.items) |one| {
            const own = one.distance == own_first;
            if (together and !own) {
                try list.together(false, self.tick);
                together = false;
            }
            // What it is under comes first, if it comes.
            const waits = if (relevance.holderOf(world, one.entity)) |holder| !list.has(holder) and !list.out.contains(holder) else false;
            if ((list.allowance <= 0 and !own) or waits) {
                list.wanted.items[kept] = one;
                kept += 1;
                continue;
            }
            if (self.keptFrom(session, link, one.entity)) |why| {
                // Nobody looked yet, or it moved off since it was wanted.
                if (why == .unasked) {
                    list.wanted.items[kept] = one;
                    kept += 1;
                } else try list.keepOut(one.entity);
                continue;
            }
            const told = try written.of(self.allocator, session, &self.actions, one.entity);
            if (told.bytes.len > roster.max_description or told.left_out) self.warnTooMuch(world, one.entity, told);
            if (told.bytes.len > roster.max_description) {
                // As if it had it, or it would be wanted again and again.
                try list.fromScene(.of(world, one.entity), &.{});
                continue;
            }
            if (own and !together) {
                try list.together(true, self.tick);
                together = true;
            }
            try list.spawn(.of(world, one.entity), told, self.tick, one.back);
            if (one.back) self.stats.relevance_enters += 1;
        }
        if (together) try list.together(false, self.tick);
        list.wanted.shrinkRetainingCapacity(kept);
    }

    /// Pass on what `link`'s client is told, as much of it as its connection
    /// takes now.
    fn passOn(self: *Host, link: *Link) error{OutOfMemory}!void {
        const teller = &link.roster.teller;
        while (teller.unsent() > 0 and self.net.reliableRoom(link.peer) > roster_leaves) {
            const message = teller.front(message_limit);
            self.net.send(link.peer, .roster, message, true) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return;
            };
            teller.took(message.len);
        }
    }

    fn warnTooMuch(self: *Host, world: *const World, entity: Entity, told: *const description.Written) void {
        if (self.warned) return;
        self.warned = true;
        const name = world.getName(entity) orelse "";
        if (told.bytes.len > roster.max_description) {
            log.warn("net: entity {d} (\"{s}\") is too much to tell a client of ({d} bytes): the clients do without it", .{ entity, name, told.bytes.len });
        } else {
            log.warn("net: entity {d} (\"{s}\") has more parts than a client is told of with it ({d}): give some of them a Replicated", .{ entity, name, told.parts.len });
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
                else => {
                    if (!(try self.unsent.getOrPut(self.allocator, entity)).found_existing) {
                        log.warn("net: entity {d} (\"{s}\") is not sent: {s}", .{ entity, world.getName(entity) orelse "", replication.whyNot(err) });
                    }
                    continue;
                },
            };
            const velocity: ?[3]f32 = if (session.physics) |simulation| sync.wireVelocity(simulation, entity) else null;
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
                .interval = sync.sendInterval(replicated, self.options.snapshot_interval),
            });
        }
        for (self.links.items) |*link| {
            try self.sendSnapshot(link, current.items, session.sceneClock());
            try self.cues.send(session, self.net, link.hearer(), self.tick);
        }
        self.cues.sweep(self.tick);
        self.noteRelevant();
    }

    // ─── Relevance (`relevance.zig`) ────────────────────────────────────────

    /// **What this client has, once a snapshot**: what is not for it any more
    /// leaves (`relevance.decide`: it is too far, in another room, hidden, for
    /// others), its baselines forgotten, and what is for it again is told of
    /// anew (`tellWanted`). Its first snapshot entry is then its full state.
    fn updateRelevance(self: *Host, session: *Session, link: *Link) error{OutOfMemory}!void {
        const world = &session.world;
        const Leaving = struct {
            entity: Entity,
            depth: u32,

            fn deepest(_: void, a: @This(), b: @This()) bool {
                if (a.depth != b.depth) return a.depth > b.depth;
                return a.entity < b.entity;
            }
        };
        var leaving: std.ArrayList(Leaving) = .empty;
        defer leaving.deinit(self.allocator);
        for (world.entitiesWith(components.Replicated)) |entity| {
            const has = link.roster.has(entity);
            // Neither: it is wanted already.
            if (!has and !link.roster.out.contains(entity)) continue;
            const why = self.keptFrom(session, link, entity);
            // Nobody looked yet: it keeps what it has, and does without the rest.
            if (why == .unasked) continue;
            const want = why == null;
            if (has == want) continue;
            if (want) try link.roster.want(entity, true) else try leaving.append(self.allocator, .{ .entity = entity, .depth = relevance.depthOf(world, entity) });
        }
        std.mem.sort(Leaving, leaving.items, {}, Leaving.deepest);
        for (leaving.items) |one| {
            link.forget(self.allocator, one.entity);
            try link.roster.left(one.entity, self.tick);
            self.stats.relevance_leaves += 1;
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

    /// Whether a thing with a rate of its own goes with this snapshot: it is
    /// its turn, or the one it went with last was lost.
    fn isDue(self: *const Host, link: *const Link, entry: *const Current, answered_within: u64) bool {
        const last = link.rated.get(entry.entity) orelse return true;
        const since = self.tick - last.tick;
        if (since >= entry.interval) return true;
        // All of it: the rest of what came in parts does not wait for the next turn.
        const heard = if (link.acked.getPtr(entry.entity)) |known| known.isWhole() and @as(i32, @bitCast(known.seq -% last.seq)) >= 0 else false;
        return !heard and since >= answered_within;
    }

    /// Ticks after which a snapshot that `link`'s client read has been
    /// answered.
    fn answeredWithin(self: *Host, link: *const Link) u64 {
        const rtt_ms = self.rttOf(link) orelse return 60;
        return @as(u64, @intFromFloat(@ceil(rtt_ms / (sync.tick_seconds * 1000)))) + 8;
    }

    /// How long a message to `link`'s client and its answer take.
    fn rttOf(self: *Host, link: *const Link) ?f32 {
        const peer = self.net.peerById(link.peer) orelse return null;
        return std.math.clamp(if (peer.pongs > 0) peer.rtt_ms else peer.channel.rtt_ms, 0, 10_000);
    }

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

    /// `seconds`: the scene's clock.
    fn sendSnapshot(self: *Host, link: *Link, current: []const Current, seconds: f32) error{OutOfMemory}!void {
        const seq = link.seq;
        link.seq +%= 1;
        const says_clock = scene_clock.isSaid(link.clocks);
        link.clocks +%= 1;
        // Looked for just now, for who is told of what (`lookAround`).
        const anchor = link.viewer.anchor;
        const answered_within = self.answeredWithin(link);
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.allocator);
        for (current, 0..) |*entry, index| {
            const thing = link.roster.things.getPtr(entry.entity) orelse continue;
            const forced = entry.owner == link.slot;
            const baseline = link.acked.getPtr(entry.entity);
            if (!forced or !thing.here) {
                // What it knows of it: what it acknowledged, else what it was
                // told of it.
                if (baseline == null and thing.number != 0 and thing.state == null) thing.state = try entry.record.clone(self.allocator);
                const known: ?*const Record = if (baseline) |found| &found.record else if (thing.state) |*told| told else null;
                const has_all = if (baseline) |found| found.isWhole() else true;
                if (has_all and known != null and known.?.eql(&entry.record)) {
                    try link.accumulators.put(self.allocator, entry.entity, 0);
                    continue;
                }
                if (entry.interval > 0 and !self.isDue(link, entry, answered_within)) continue;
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

        // What the host decided of this client's actions goes first: it is
        // what the state below is to be read with.
        var answers_buffer: [actions.max_answer_len]u8 = undefined;
        var answers = quantize.BitWriter.init(&answers_buffer);
        self.actions.writeAnswers(link.slot, &answers, seq, link.roster.teller.count);
        const room = message_limit - header_room - answers.byteLen();

        // The entries go into one stream, the header into another, then both
        // into the message (the count is only known at the end). What it was
        // told of the world since the last one is of the same budget.
        const whole = self.budget();
        const left: usize = @min(@max(whole / 4, whole -| link.roster.spent), room);
        link.roster.spent = 0;
        const budget_bits = left * 8;
        var body_buffer: [message_limit]u8 = undefined;
        var body = quantize.BitWriter.init(&body_buffer);
        var scratch_buffer: [message_limit]u8 = undefined;
        var count: usize = 0;
        var digest = std.hash.Wyhash.init(seq);
        // The first of the others goes in parts too when it has no room behind this
        // client's own, as those do, and may take all the message has left for what goes
        // whole or not at all: it would never go.
        var first = true;
        for (candidates.items) |candidate| {
            const entry = &current[candidate.index];
            const thing = link.roster.things.get(entry.entity) orelse continue;
            const records = (try link.records.getOrPutValue(self.allocator, entry.entity, 0)).value_ptr;
            // Not said to be there yet: it says which one told of it is meant.
            var reference: u64 = if (thing.here) 0 else referenceTo(thing.number);
            var baseline: *const Record = try self.defaultFor(entry.layout);
            var from: usize = 0;
            if (link.acked.getPtr(entry.entity)) |known| {
                from = known.next orelse 0;
                if (records.* -% known.nth < max_newer_records) {
                    reference = referenceOf(seq -% known.seq);
                    baseline = &known.record;
                }
            }
            const must_go = candidate.forced or first;
            if (!candidate.forced) first = false;
            var limit = if (candidate.forced) room * 8 else budget_bits;
            var payload = quantize.BitWriter.init(&scratch_buffer);
            payload.flag(false);
            replication.encode(&payload, entry.layout, &entry.record, baseline);
            var part: ?state_sync_part.Part = null;
            defer if (part) |*piece| piece.record.deinit(self.allocator);
            if (payload.overflow or payload.bit + entry_head > limit - (if (must_go) @min(body.bit, limit) else 0)) {
                // No snapshot carries it whole: what this one has room for.
                const free = @min(limit, budget_bits) -| body.bit -| entry_head;
                part = try state_sync_part.cut(self.allocator, entry.layout, &entry.record, baseline, from, free -| 1, free * 2 >= budget_bits);
                if (part == null and must_go) {
                    limit = room * 8;
                    part = try state_sync_part.cut(self.allocator, entry.layout, &entry.record, baseline, from, limit -| body.bit -| entry_head -| 1, false);
                }
                if (part == null) continue;
                payload = quantize.BitWriter.init(&scratch_buffer);
                payload.flag(true);
                replication.encodePart(&payload, entry.layout, &part.?.record, baseline);
            }
            const told: *const Record = if (part) |*piece| &piece.record else &entry.record;
            const mark = body.bit;
            body.varint(entry.entity);
            body.varint(reference);
            body.varint(payload.bit);
            appendBits(&body, &scratch_buffer, payload.bit);
            if (body.overflow or body.bit > limit) {
                // Undo it: this entry waits for the next snapshot.
                body = truncated(&body_buffer, mark);
                continue;
            }
            count += 1;
            try link.accumulators.put(self.allocator, entry.entity, 0);
            if (entry.interval > 0) try link.rated.put(self.allocator, entry.entity, .{ .tick = self.tick, .seq = seq });
            var copy = try told.clone(self.allocator);
            errdefer copy.deinit(self.allocator);
            records.* +%= 1;
            try sent.entries.append(self.allocator, .{ .entity = entry.entity, .record = copy, .sure = thing.here, .number = thing.number, .nth = records.*, .next = if (part) |piece| piece.next else null });
            digest.update(std.mem.asBytes(&entry.entity));
            const record_digest = told.digest();
            digest.update(std.mem.asBytes(&record_digest));
        }

        var message_buffer: [message_limit]u8 = undefined;
        var message = quantize.BitWriter.init(&message_buffer);
        message.varint(seq);
        message.varint(self.tick);
        message.varint(if (self.lastApplied()) |tick| tick + 1 else 0);
        appendBits(&message, &answers_buffer, answers.bit);
        scene_clock.write(&message, if (says_clock) seconds else null);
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
/// The bits an entry says before its state: which entity, which baseline, how long.
const entry_head: usize = 96;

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
/// world's new poses are written down as tick `tick + 1`. `players_actions`
/// is what the clients' players started: it answers `zigame.net.act` in the
/// step, and runs what is due. `cues` passes on what the step plays (null: a
/// replay has nobody to tell). The stories there are, and those the step brings,
/// are everybody's (`story_share.tend`). The host and its replay (`sim_harness`)
/// run it alike, so their hits are the same.
pub fn stepWithHistory(
    history: *lag_comp.History,
    players_actions: *host_actions.HostActions,
    cues: ?*host_cues.HostCues,
    session: *Session,
    lags: []const u8,
    tick: u64,
) error{OutOfMemory}!void {
    const marks = &session.stories.marks;
    try story_share.tend(marks, session.allocator, &session.world);
    history.setLags(lags);
    history.log = &session.actions.shots;
    defer history.log = null;
    session.actions.shots.now = tick;
    const scripts = session.scripts;
    if (scripts) |runtime| runtime.lag_comp = history;
    players_actions.tick = tick;
    players_actions.history = history;
    session.actions.side = .{ .host = players_actions };
    session.actions.tick = tick;
    session.cues.local = players_actions.slot;
    if (cues) |passed_on| {
        passed_on.makers = players_actions;
        session.cues.sink = passed_on.sink();
    }
    session.ops().step(1) catch {};
    session.cues.local = null;
    session.cues.sink = null;
    if (cues) |passed_on| passed_on.makers = null;
    session.actions.side = .alone;
    session.actions.tick = null;
    players_actions.history = null;
    if (scripts) |runtime| runtime.lag_comp = null;
    if (session.scripts) |runtime| runtime.lag_comp = null;
    try story_share.tend(marks, session.allocator, &session.world);
    try history.record(&session.world, modelsOf(session), tick + 1);
}

/// What the characters of the past are posed from: none in a flat world, where
/// nobody falls and a capsule is all there is to hit.
fn modelsOf(session: *Session) ?*Library {
    const simulation = session.physics orelse return null;
    return if (simulation.engine() == .three_d) &session.animation_library else null;
}

/// What the clients are told of the things of one tick, written once and shared
/// by every link that needs it.
const Descriptions = struct {
    written: std.AutoHashMapUnmanaged(Entity, description.Written) = .empty,

    /// Good until the next call.
    fn of(self: *Descriptions, allocator: Allocator, session: *Session, made: *const host_actions.HostActions, entity: Entity) error{OutOfMemory}!*const description.Written {
        const found = try self.written.getOrPut(allocator, entity);
        if (!found.found_existing) {
            found.value_ptr.* = description.write(allocator, session, made.madeBy(&session.world, entity), entity) catch |err| {
                _ = self.written.remove(entity);
                return err;
            };
        }
        return found.value_ptr;
    }

    fn deinit(self: *Descriptions, allocator: Allocator) void {
        var written = self.written.valueIterator();
        while (written.next()) |one| one.deinit(allocator);
        self.written.deinit(allocator);
    }
};
