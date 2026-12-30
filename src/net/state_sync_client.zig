//! **A client's end of state sync** (docs/NETWORKING.md → "State sync"; the
//! model is described in `state_sync.zig`).
//!
//! Every tick the client sends its own frame (with the eleven before it, and
//! which snapshots it read whole), draws the other replicated entities at the
//! render clock — `interpolation_ms` behind the newest snapshot, blended
//! between the two records around it, carried forward at its velocity for at
//! most `extrapolation_ms` when there is nothing newer, a jump fresher data
//! asks for faded out over a few frames rather than drawn (`smooth`) — and
//! runs one tick of its own player on its own frame.
//!
//! **One tick numbering.** The host runs its tick `t` on every client's frame
//! `t` (`state_sync_host.zig`), so a snapshot of the host's tick `t` and this
//! client's own tick `t` took the same input for this client's player.
//!
//! **Prediction and reconciliation.** After each tick the client writes down
//! where its player's centre of mass is and how fast it moves (plus what is
//! still owed of a correction). A snapshot carries the host's records of the
//! player after one of those ticks: the difference between the host's centre
//! and the one written down is the correction. Its size is measured
//! (`Stats.corrections`, `correction_max_cm`), it is added to what is owed,
//! and every tick pays `correction_rate` of what is owed — every body of the
//! player moved by the same step (`PhysicsWorld.shiftBody`, a rigid move that
//! keeps the pose and spends nothing on friction) and given the same share of
//! the velocity owed — so a correction is smoothed in rather than snapped; one
//! of more than `correction_jump` is paid at once: the host put the player
//! elsewhere. The ticks written down since are shifted by it too, so the next
//! snapshot measures only what is new.
//!
//! **A character that falls is the host's** (`physics/jolt_told.zig`), the own
//! player's too. From when the render clock comes to its fall until it stands
//! again, everything the own character is made of goes where the snapshots have
//! it, and nothing is predicted, written down or corrected. Its rise is shown
//! faster until it is as far as the host's will be on this tick, so it stands,
//! and walks, from the same tick on.
//!
//! **The props the player touches are predicted too.** A replicated body that
//! is dynamic on the host is drawn in the past like everything else — until it
//! comes within `prediction_radius` of the own player. Then it is brought to
//! the present (its newest record carried forward), turned dynamic and
//! simulated here, so the crate the player shoves or carries moves when the
//! player does rather than 200 ms later; each snapshot corrects it the same
//! way as the player (`Stats.prop_corrections`). Far away and at rest again,
//! it goes back to being drawn from the snapshots.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const tick_ops = @import("../ops/tick_ops.zig");
const body_pose = @import("../animation/body_pose.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");
const input_frame_mod = @import("input_frame.zig");
const relevance = @import("relevance.zig");
const replication = @import("replication.zig");
const state_sync_part = @import("state_sync_part.zig");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");
const actions = @import("actions.zig");
const client_actions = @import("client_actions.zig");
const client_cues = @import("client_cues.zig");
const client_roster = @import("client_roster.zig");
const roster = @import("roster.zig");
const scene_clock = @import("scene_clock.zig");
const scene_record = @import("scene_record.zig");
const scene_set = @import("../scene/scene_set.zig");
const behaviour = @import("../project/behaviour.zig");
const story_share = @import("story_share.zig");
const lag_comp = sync.lag_comp;

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const NetSession = session_mod.NetSession;
const InputFrame = input_frame_mod.InputFrame;
const Entity = sparse_set.Entity;
const Record = replication.Record;
const Layout = replication.Layout;
const World = @import("../ecs/world.zig").World;

/// Records a client keeps per entity (baselines and interpolation).
pub const remote_history: usize = 32;
/// Ticks of prediction written down.
pub const history_len: usize = 256;
/// Parts of the own player whose corrections are measured one by one.
pub const max_owned: usize = 32;
/// Player slots.
pub const max_players: usize = session_mod.max_peers;
/// Parents walked at most (a cycle in a stranger's scene ends here).
const max_depth: usize = 64;
/// A predicted prop far from the player this many ticks, and at rest, is
/// drawn from the snapshots again.
pub const demote_after_ticks: u32 = 30;
/// "At rest", m/s.
pub const rest_speed: f32 = 0.2;
/// How much of a smoothed jump is left after a frame: about 15 frames to a tenth.
pub const smoothing: f32 = 0.85;
/// Ticks the own player's character goes on by itself at most when it falls, if
/// no body of its own begins (a game with no 3D physics).
const goes_on_for = 10;

const Received = struct {
    /// The snapshot it came with; null: what the client was told of the thing
    /// with (`client_roster.zig`).
    seq: ?u32,
    tick: u64,
    record: Record,
    /// What the host sent, where that was a part of a state (`state_sync_part.zig`): `record`
    /// is that part over what was here.
    part: ?Record = null,

    fn deinit(self: *Received, allocator: Allocator) void {
        self.record.deinit(allocator);
        if (self.part) |*part| part.deinit(allocator);
        self.* = undefined;
    }

    /// The state as the host has it down: what its next one may be the difference from.
    fn asSent(self: *const Received) *const Record {
        return if (self.part) |*part| part else &self.record;
    }
};

/// How a client treats a replicated entity.
pub const Mode = enum {
    /// Its own player: simulated here from its own input, corrected.
    owned,
    /// Drawn from the snapshots, in the past.
    proxy,
    /// A prop near the player, simulated here in the present, corrected.
    predicted,
    /// An action of the own player set it in motion or made it: moved here,
    /// until the snapshots say the same (`client_actions.zig`).
    held,
    /// An action of the own player took it away: nothing is drawn.
    ghost,
    /// Told of, and not in the picture yet: nothing stands for it here.
    waiting,
};

/// Ticks a refused action's correction is paid fast for, and how much of what
/// is owed a tick then pays, however far that is.
const hurry_ticks: u64 = 20;
const hurry_rate: f32 = 0.5;
/// Ticks a thing made here and gone here already waits for the host's to go
/// too, before the host's is shown after all.
pub const gone_early_ticks: u32 = 90;

/// One tick of a predicted prop as written down.
const Past = struct {
    tick: u64 = 0,
    set: bool = false,
    position: [3]f32 = .{ 0, 0, 0 },
    velocity: [3]f32 = .{ 0, 0, 0 },
};

/// Ticks of a predicted prop written down.
const past_len: usize = 128;

/// A held entity's bookkeeping.
pub const Held = struct {
    /// The latest action that touched it.
    number: u32 = 0,
    /// Where it stood last frame, here and in the snapshots, and the frames
    /// neither moved.
    here: [3]f32 = .{ 0, 0, 0 },
    there: [3]f32 = .{ 0, 0, 0 },
    still: u32 = 0,
    /// Frames since the snapshots drawn are from after the host's decision.
    waited: u32 = 0,
};

/// One replicated entity as a client knows it.
pub const Remote = struct {
    local: Entity,
    layout: *const Layout,
    mode: Mode,
    /// The host's tick it was told of with, and which entry told of it (0: it
    /// came with the scene).
    from: u64 = 0,
    number: u32 = 0,
    /// The host's tick it was gone at, once that is known: it is drawn until
    /// the picture gets there.
    until: ?u64 = null,
    /// The host's ids of its parts (`ClientRoster.parts`).
    parts: []Entity = &.{},
    /// How it goes (`until`): what under it is still in the match is left here
    /// too, by the host's ids or all of it.
    leaves: []Entity = &.{},
    leaves_all: bool = false,
    /// It is still in the match and only not this client's to see: everything
    /// under it goes too.
    hides: bool = false,
    /// Ticks it is drawn behind the others (`sync.drawnLater`): its own rate's,
    /// or that of what it is under when that is more. A tree is drawn at one
    /// moment.
    late: u32 = 0,
    /// While `mode` is held.
    held: Held = .{},
    /// Made here first (`ClientActions.adopt`): the birth that tells it from
    /// a later entity on its id, until the snapshots have it (`settleMade`).
    born: ?u64 = null,
    /// What the host told of it (`description.zig`), until it is made of that;
    /// of one made here first, for when that goes and the host's does not.
    spawned_as: ?[]u8 = null,
    gone_ticks: u32 = 0,
    /// The record its fields were written from this frame (`history`).
    shown_index: ?usize = null,
    /// Where it stood when the snapshots got it back: the difference fades.
    released_at: ?[3]f32 = null,
    /// Its body is dynamic on the host: a prop the player can move.
    dynamic: bool = false,
    /// It belongs to a player slot (anyone's): never a prop.
    player: bool = false,
    history: [remote_history]Received = undefined,
    count: usize = 0,
    /// Last frame's place from the snapshots (before the offset), its velocity
    /// and the render clock then — what the next frame's place is expected
    /// from.
    target: ?Seen = null,
    /// Where it was drawn last frame (target + offset).
    drawn: ?[3]f32 = null,
    /// What is still to be smoothed away of a jump fresher data made.
    offset: [3]f32 = .{ 0, 0, 0 },
    /// The own player's, drawn from the snapshots while its character lies, and
    /// the turn it was ahead of them by.
    led: bool = false,
    turned: math.Quat = math.qidentity,
    // ── a predicted prop ──
    far_ticks: u32 = 0,
    pending: [3]f32 = .{ 0, 0, 0 },
    pending_velocity: [3]f32 = .{ 0, 0, 0 },
    /// The velocity it is given once its dynamic body exists.
    fresh_velocity: ?[3]f32 = null,
    past: ?*[past_len]Past = null,
    last_reconciled: ?u64 = null,

    const Seen = struct { at: [3]f32, velocity: [3]f32, render: f64, carried: bool };

    pub fn deinit(self: *Remote, allocator: Allocator) void {
        for (self.history[0..self.count]) |*received| received.deinit(allocator);
        self.count = 0;
        if (self.past) |ring| allocator.destroy(ring);
        self.past = null;
        if (self.spawned_as) |message| allocator.free(message);
        self.spawned_as = null;
        allocator.free(self.parts);
        self.parts = &.{};
        allocator.free(self.leaves);
        self.leaves = &.{};
    }

    /// Whether the part the host calls `host_id` stays when it goes.
    pub fn leavesPart(self: *const Remote, host_id: Entity) bool {
        return self.leaves_all or std.mem.indexOfScalar(Entity, self.leaves, host_id) != null;
    }

    /// The record its fields were written from this frame.
    pub fn shown(self: *const Remote) ?*const Received {
        const index = self.shown_index orelse return null;
        return if (index < self.count) &self.history[index] else null;
    }

    /// The way it moved between its two newest records (zero for one).
    pub fn heading(self: *const Remote) math.Vec {
        if (self.count < 2) return math.vec3_zero;
        const now = replication.positionOf(self.layout, &self.history[self.count - 1].record) orelse return math.vec3_zero;
        const was = replication.positionOf(self.layout, &self.history[self.count - 2].record) orelse return math.vec3_zero;
        return math.vec3(now[0] - was[0], now[1] - was[1], now[2] - was[2]);
    }

    /// The velocity it went on with after its last record, when it is sent
    /// seldom (`late`) and was gone before its next turn, `snapshot_interval`
    /// more ticks after it: what it did in that time nobody tells. Null when it
    /// stood still then, or has a velocity.
    fn wentOnWith(self: *const Remote, snapshot_interval: u32) ?[3]f32 {
        const until = self.until orelse return null;
        if (self.late == 0 or self.count < 2) return null;
        const newest_record = &self.history[self.count - 1];
        if (until > newest_record.tick + self.late + snapshot_interval) return null;
        const told = replication.velocityOf(self.layout, &newest_record.record);
        if (told[0] != 0 or told[1] != 0 or told[2] != 0) return null;
        const seconds = @as(f32, @floatFromInt(newest_record.tick - self.history[self.count - 2].tick)) * sync.tick_seconds;
        const way = self.heading();
        return .{ way[0] / seconds, way[1] / seconds, way[2] / seconds };
    }

    /// How fast it went up to its record `index`, m/s: what that says, or the
    /// way from the one before.
    fn speedAt(self: *const Remote, index: usize) f32 {
        const received = &self.history[index];
        const told = distance(replication.velocityOf(self.layout, &received.record), .{ 0, 0, 0 });
        if (index == 0) return told;
        const before = &self.history[index - 1];
        const now = replication.positionOf(self.layout, &received.record) orelse return told;
        const was = replication.positionOf(self.layout, &before.record) orelse return told;
        return @max(told, distance(was, now) / (@as(f32, @floatFromInt(received.tick - before.tick)) * sync.tick_seconds));
    }

    /// Somebody else moved it: what it is drawn from starts anew.
    pub fn forgetDrawn(self: *Remote) void {
        self.target = null;
        self.drawn = null;
        self.offset = .{ 0, 0, 0 };
    }

    fn find(self: *const Remote, seq: u32) ?*const Received {
        for (self.history[0..self.count]) |*received| {
            if (received.seq == seq) return received;
        }
        return null;
    }

    fn newest(self: *const Remote) ?*const Received {
        if (self.count == 0) return null;
        return &self.history[self.count - 1];
    }

    /// Keep `new` in the order of the ticks (the oldest goes when full).
    /// There is one a tick: of two the one told later counts, so nothing is
    /// ever divided by the time between them, but a snapshot's always does, for
    /// a later one may be the difference from it. False when it was already there
    /// or is older than everything kept; the caller then still owns it.
    pub fn insert(self: *Remote, allocator: Allocator, new: Received) bool {
        var at: usize = self.count;
        for (self.history[0..self.count], 0..) |*received, index| {
            if (new.seq != null and received.seq == new.seq) return false;
            if (new.tick == received.tick) {
                if (new.seq == null) return false;
                received.deinit(allocator);
                received.* = new;
                return true;
            }
            if (new.tick < received.tick) {
                at = index;
                break;
            }
        }
        if (self.count == remote_history) {
            if (at == 0) return false;
            self.history[0].deinit(allocator);
            std.mem.copyForwards(Received, self.history[0 .. remote_history - 1], self.history[1..remote_history]);
            self.count -= 1;
            at -= 1;
        }
        std.mem.copyBackwards(Received, self.history[at + 1 .. self.count + 1], self.history[at..self.count]);
        self.history[at] = new;
        self.count += 1;
        return true;
    }

    /// **How it was when it was told of**, `told`, which this keeps: what the
    /// first snapshot with news of it is drawn from. What came of it in parts
    /// before it was here goes over that; `plain` is what those began with.
    pub fn begin(self: *Remote, allocator: Allocator, told: Record, plain: *const Record) error{OutOfMemory}!void {
        var new = Received{ .seq = null, .tick = self.from, .record = told };
        errdefer new.deinit(allocator);
        for (self.history[0..self.count]) |*received| {
            const part = if (received.part) |*part| part else continue;
            const over = try state_sync_part.lay(allocator, self.layout, part, plain, &new.record);
            received.record.deinit(allocator);
            received.record = over;
        }
        if (!self.insert(allocator, new)) new.deinit(allocator);
    }
};

/// One tick of prediction as written down (world space, with what is still
/// owed of a correction added).
const Predicted = struct {
    tick: u64 = 0,
    set: bool = false,
    com: [3]f32 = .{ 0, 0, 0 },
    velocity: [3]f32 = .{ 0, 0, 0 },
    parts: [max_owned][3]f32 = undefined,
    part_count: usize = 0,
};

/// A snapshot read whole: its seq, its digest and how many entries (the
/// stream check compares these with what the host sent).
pub const Decoded = struct {
    seq: u32,
    digest: u64,
    entries: u32,
};

pub const Client = struct {
    allocator: Allocator,
    net: *NetSession,
    options: sync.Options,
    local_slot: u8,
    players: u8,
    layouts: replication.LayoutCache,
    defaults: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    /// Ticks this client has run.
    tick: u64 = 0,
    /// Replicated entities by the host's id.
    remotes: std.AutoHashMapUnmanaged(Entity, Remote) = .empty,
    /// The own player's entities (host ids), in id order.
    owned: std.ArrayList(Entity) = .empty,
    /// Host ids of spawned entities whose local id differs.
    to_local: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,
    to_host: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,
    /// This side's frames by tick, as they are sent (`input_frame.Shape.encode`).
    frames: input_frame_mod.FrameBytes(sync.frame_ring) = .{},
    /// The frames a tick runs on, one per slot from 1 (the match's pages).
    inputs: input_frame_mod.Frames(max_players) = .{},
    /// How far behind each frame's tick the others were drawn when it was
    /// pressed, quarter ticks (sent with it: `sync.InputMessage.view_lags`).
    view_lags: [sync.frame_ring]u8 = @splat(0),
    /// A client's pose history answers no `as_seen_by` query: hits are the
    /// host's (`lag_comp.zig`).
    seen: lag_comp.History,
    /// What it is told of the host's world (`client_roster.zig`).
    roster: client_roster.ClientRoster,
    started: bool = false,
    /// Which world the game is in (`scene_record.epochOf`), and how often it
    /// went to another since the match began.
    epoch: u64 = 0,
    loads: u32 = 0,
    /// The scenes that were loaded when this was looked at last: how many, and
    /// what the next one added on top was going to be called.
    scenes: struct { count: usize = 0, next: scene_set.Serial = 0 } = .{},
    /// **In another scene than the host is known to be in**: from its last load
    /// until the host says that what it tells is about that scene, and since
    /// which of the host's ticks it is.
    elsewhere: bool = false,
    since: u64 = 0,
    /// The host is not told of that load yet.
    unsaid: bool = false,
    ack_newest: ?u32 = null,
    ack_mask: u32 = 0,
    /// The newest host tick a snapshot carried, and the clock the others
    /// are drawn at (host ticks).
    newest_tick: u64 = 0,
    render_tick: f64 = 0,
    clock_set: bool = false,
    /// What the host says of its scene's clock.
    scene_clock: scene_clock.Clock = .{},
    history: [history_len]Predicted = @splat(.{}),
    pending_position: [3]f32 = .{ 0, 0, 0 },
    pending_velocity: [3]f32 = .{ 0, 0, 0 },
    last_reconciled: ?u64 = null,
    /// A character of the own player lies or gets up: the host moves it. How
    /// many ticks it has.
    led: bool = false,
    led_ticks: u32 = 0,
    /// Snapshots read whole, oldest first, until someone drains them.
    decoded_log: std.ArrayList(Decoded) = .empty,
    /// Keep `decoded_log` (the harness's stream check); off live.
    log_decoded: bool = false,
    /// What this machine's player started and the host has not settled.
    actions: client_actions.ClientActions,
    /// What the host's game played (`client_cues.zig`).
    cues: client_cues.ClientCues,
    /// A refused action's correction is paid fast until this tick.
    hurry_until: u64 = 0,
    stats: sync.Stats = .{},

    pub fn init(allocator: Allocator, net: *NetSession, local_slot: u8, players: u8, options: sync.Options) Client {
        return .{
            .allocator = allocator,
            .net = net,
            .options = options,
            .local_slot = local_slot,
            .players = @max(players, local_slot),
            .layouts = replication.LayoutCache.init(allocator),
            .seen = .{ .allocator = allocator, .view_only = true },
            .actions = client_actions.ClientActions.init(allocator, local_slot),
            .cues = client_cues.ClientCues.init(allocator),
            .roster = client_roster.ClientRoster.init(allocator),
        };
    }

    /// `session`, when it is still there, lets its scripts go of what the
    /// open predictions hold.
    pub fn deinit(self: *Client, session: ?*Session) void {
        self.actions.deinit(session);
        self.cues.deinit();
        self.frames.deinit();
        self.inputs.deinit();
        self.seen.deinit();
        self.roster.deinit();
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| remote.deinit(self.allocator);
        self.remotes.deinit(self.allocator);
        var defaults = self.defaults.valueIterator();
        while (defaults.next()) |record| record.deinit(self.allocator);
        self.defaults.deinit(self.allocator);
        self.owned.deinit(self.allocator);
        self.to_local.deinit(self.allocator);
        self.to_host.deinit(self.allocator);
        self.decoded_log.deinit(self.allocator);
        self.layouts.deinit();
    }

    /// **Frames of `shape`** (the match's map), before the first tick.
    pub fn widen(self: *Client, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        try self.frames.widen(self.allocator, shape);
        try self.inputs.widen(self.allocator, shape.pages());
    }

    fn localOf(self: *const Client, host_id: Entity) Entity {
        return self.to_local.get(host_id) orelse host_id;
    }

    fn mapToLocal(ctx: ?*anyopaque, host_id: Entity) Entity {
        const self: *const Client = @ptrCast(@alignCast(ctx.?));
        return self.localOf(host_id);
    }

    fn mapToHost(ctx: ?*anyopaque, local: Entity) Entity {
        const self: *const Client = @ptrCast(@alignCast(ctx.?));
        return self.to_host.get(local) orelse local;
    }

    /// The number the host has for `local`; `null_entity` for what is this client's own,
    /// where that number is another thing's on the host.
    pub fn numberOnHost(self: *const Client, local: Entity) Entity {
        if (self.to_host.get(local)) |number| return number;
        return if (self.to_local.contains(local)) sparse_set.null_entity else local;
    }

    pub fn entityMap(self: *Client) replication.EntityMap {
        return .{ .ctx = self, .toLocal = mapToLocal, .toHost = mapToHost };
    }

    /// What a component the snapshots bring begins as: the scene's own. In a
    /// game whose clients do not act at once its defaults, as before.
    fn startOf(self: *Client, session: *const Session) ?replication.ApplyOptions.Start {
        if (!session.actions.from_components) return null;
        return .{ .ctx = &self.actions.shelf, .call = @TypeOf(self.actions.shelf).startOf };
    }

    /// The host's id of an entity of this world (its own, unless mapped).
    pub fn hostOf(self: *const Client, local: Entity) Entity {
        return self.to_host.get(local) orelse local;
    }

    /// The thing an entity of this world stands for, null for none.
    pub fn remoteOf(self: *const Client, local: Entity) ?*Remote {
        const remote = self.remotes.getPtr(self.hostOf(local)) orelse return null;
        return if (remote.local == local) remote else null;
    }

    /// Whether the snapshots put `entity` where it is: what its clip travels is
    /// in them already. One whose `Transform` is not sent (a model below its body)
    /// stays where it is here.
    fn isPlaced(ctx: *anyopaque, entity: Entity) bool {
        const self: *const Client = @ptrCast(@alignCast(ctx));
        if (self.remoteOf(entity)) |remote| return remote.mode == .proxy;
        // What went on the host and is still in the picture.
        for (self.roster.replaced.items) |*old| {
            if (old.remote.local == entity) return old.remote.mode == .proxy;
        }
        return false;
    }

    /// The host refused an action: what it had moved the own player by comes
    /// off in a few frames.
    pub fn hurry(self: *Client) void {
        self.hurry_until = self.tick + hurry_ticks;
    }

    /// One more thing of the own player's.
    pub fn own(self: *Client, host_id: Entity) error{OutOfMemory}!void {
        try self.owned.append(self.allocator, host_id);
        std.mem.sort(Entity, self.owned.items, {}, std.sort.asc(Entity));
    }

    /// A body the snapshots draw again.
    pub fn settleBody(self: *Client, session: *Session, remote: *const Remote) void {
        _ = self;
        if (!remote.dynamic) return;
        if (session.world.getComponentMut(remote.local, components.RigidBody)) |body| sync.proxyBody(body);
    }

    /// How a replicated entity is treated here (tests and the status).
    pub fn modeOf(self: *const Client, host_id: Entity) ?Mode {
        const remote = self.remotes.getPtr(host_id) orelse return null;
        return remote.mode;
    }

    /// **One frame**: read what arrived; with `run_tick`, send the frame,
    /// draw the others, run one tick of the own player.
    ///
    /// What the own player's scripts start by its name is swept away after the
    /// tick: the host starts it (`story_share.sweep`).
    pub fn frame(self: *Client, session: *Session, local: []const InputFrame, run_tick: bool) error{OutOfMemory}!bool {
        if (!self.started) try self.begin(session) else if (scene_record.epochOf(&session.world) != self.epoch) try self.turn(session);
        if (session.scene_set.count != self.scenes.count or session.scene_set.next_serial != self.scenes.next) self.takeScenes(session);
        if (self.unsaid) try self.sayWhere(session);
        try self.receive(session);
        try self.roster.acknowledge(self);
        if (!run_tick) return false;
        // This slot's frame, in its place among the tick's frames.
        const pages = self.inputs.pages;
        const inputs = self.inputs.run(0, max_players);
        @memset(inputs, .{});
        const seated = self.local_slot >= 1 and self.local_slot <= max_players;
        const mine = inputs[if (seated) (self.local_slot - 1) * pages else 0..][0..pages];
        const kept = @min(local.len, pages);
        @memcpy(mine[0..kept], local[0..kept]);
        self.frames.write(@intCast(self.tick % sync.frame_ring), mine);
        if (!seated) @memset(mine, .{});
        self.view_lags[@intCast(self.tick % sync.frame_ring)] = self.viewLag();
        try self.sendInput();
        self.advanceClock();
        // This tick ends a step later than it begins, but for a world that waits: its clock does.
        if (self.clock_set and !tick_ops.worldWaits(session)) session.clock_ahead = self.scene_clock.follow(session.clock_ahead, session.elapsed + Session.fixed_dt, self.render_tick);
        try self.roster.comeAndGo(self, session);
        try self.updateBubble(session);
        try self.leadOwn(session, &session.world);
        try self.drawOthers(session);
        self.actions.overlay(session);
        self.correct(session);
        self.cues.playDue(self, session);
        session.setNetworkFrames(inputs[0 .. @as(usize, @min(self.players, max_players)) * pages], pages);
        session.net_present = self.net.seated();
        // A prop brought to the present gets its velocity once its body exists.
        session.after_physics = .{ .ctx = self, .call = afterPhysicsHook };
        session.placed_elsewhere = .{ .ctx = self, .call = isPlaced };
        const scripts = session.scripts;
        if (scripts) |runtime| runtime.lag_comp = &self.seen;
        session.actions.side = .{ .client = &self.actions };
        session.actions.tick = self.tick;
        self.cues.client = self;
        session.cues.sink = self.cues.sink();
        session.cues.local = self.local_slot;
        const revision = session.world.write_revision;
        session.net_guest = true;
        session.ops().step(1) catch {};
        session.net_guest = false;
        story_share.sweep(&session.world, revision);
        session.cues.sink = null;
        session.cues.local = null;
        self.cues.client = null;
        session.actions.side = .alone;
        session.actions.tick = null;
        if (scripts) |runtime| runtime.lag_comp = null;
        session.after_physics = null;
        session.placed_elsewhere = null;
        self.writeDown(session);
        try self.actions.endFrame(session, self.tick);
        self.tick += 1;
        return true;
    }

    fn begin(self: *Client, session: *Session) error{OutOfMemory}!void {
        self.started = true;
        // Nothing is ever judged here; a query only has to know that it is not.
        self.seen.fair = lag_comp.Fair.of(&session.project.manifest().netSettings(), self.options.snapshot_interval);
        if (self.isServed()) try sync.tellOfRoots(&session.world);
        try self.know(session, true);
    }

    /// Whether the host is a server, nobody's player.
    fn isServed(self: *Client) bool {
        const host_peer = self.net.hostPeer() orelse return false;
        return host_peer.slot == 0;
    }

    /// **This machine's game went to another scene** (docs/NETWORKING.md → "The
    /// next level"). Of the world before nothing is here, so all that the host
    /// told of it is over; what the new scene came with is the host's as at the
    /// start of a match, and the host is asked what became of it since.
    fn turn(self: *Client, session: *Session) error{OutOfMemory}!void {
        self.roster.startAgain();
        self.actions.startAgain();
        self.cues.startAgain();
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| remote.deinit(self.allocator);
        self.remotes.clearRetainingCapacity();
        self.owned.clearRetainingCapacity();
        self.to_local.clearRetainingCapacity();
        self.to_host.clearRetainingCapacity();
        self.history = @splat(.{});
        self.pending_position = .{ 0, 0, 0 };
        self.pending_velocity = .{ 0, 0, 0 };
        self.last_reconciled = null;
        self.scene_clock = .{};
        if (self.isServed()) try sync.tellOfRoots(&session.world);
        try self.know(session, hostRunsAll(session));
        self.loads += 1;
        self.elsewhere = true;
        self.unsaid = true;
    }

    /// **Scenes were added on top or taken away** (`additive`, `swap`,
    /// `unload`). The stories in the new ones are the host's, and in a game whose
    /// host runs every scene, what is not the own player's there is only shown here.
    fn takeScenes(self: *Client, session: *Session) void {
        const world = &session.world;
        const from = self.scenes.next;
        self.noteScenes(session);
        // What went with a scene, before somebody else has its id for long.
        self.actions.shelf.forgetDead(world);
        var index = world.entitiesWith(scene_set.SceneMember).len;
        // From the last one on: who goes has its place taken by the last.
        while (index > 0) {
            index -= 1;
            const entity = world.entitiesWith(scene_set.SceneMember)[index];
            const scene = world.getComponent(entity, scene_set.SceneMember).?.scene;
            if (scene -% from >= self.scenes.next -% from) continue;
            if (sync.ownerSlot(world, entity) == self.local_slot) continue;
            if (hostRunsAll(session)) self.actions.strip(session, entity, world.hasComponent(entity, components.Replicated));
            story_share.giveUp(world, entity);
        }
    }

    fn noteScenes(self: *Client, session: *const Session) void {
        self.scenes = .{ .count = session.scene_set.count, .next = session.scene_set.next_serial };
    }

    /// Whether what has no `Replicated` is the host's to run in a scene that
    /// came after the first too. A game of 1.0.0 runs it on every machine there.
    fn hostRunsAll(session: *const Session) bool {
        return behaviour.of(session.project.manifest()).host_runs_every_scene;
    }

    /// Tell the host which scene this machine's game is in.
    fn sayWhere(self: *Client, session: *const Session) error{OutOfMemory}!void {
        const host_peer = self.net.hostPeer() orelse return;
        const message = sync.LoadedMessage{ .load = self.loads, .key = scene_record.keyOf(session) };
        self.net.send(host_peer.id, .loaded, &message.encode(), true) catch |err| {
            // No room in its window: the next frame says it.
            return if (err == error.OutOfMemory) error.OutOfMemory else {};
        };
        self.unsaid = false;
    }

    /// The scene both sides loaded: every replicated entity is known, the own
    /// player's are predicted, and the rest of them follow the authority rule;
    /// `whole`: everything else in the scene does too.
    fn know(self: *Client, session: *Session, whole: bool) error{OutOfMemory}!void {
        const world = &session.world;
        self.epoch = scene_record.epochOf(world);
        self.noteScenes(session);
        self.cues.began = world.write_revision;
        try self.actions.begin(session);
        try story_share.markScene(world);
        var all: std.ArrayList(Entity) = .empty;
        defer all.deinit(self.allocator);
        var entities = world.entityIterator();
        while (entities.next()) |entity| try all.append(self.allocator, entity);
        try session.nav.placing.remember(world);
        for (all.items) |entity| {
            const owned = sync.ownerSlot(world, entity) == self.local_slot;
            const replicated = world.getComponent(entity, components.Replicated);
            if (replicated) |spec| {
                const layout = self.layouts.get(&session.registry, spec) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("net: entity {d} is not shown as the host has it: {s}", .{ entity, replication.whyNot(err) });
                        continue;
                    },
                };
                const dynamic = if (world.getComponent(entity, components.RigidBody)) |body| body.motion == .dynamic else false;
                try self.remotes.put(self.allocator, entity, .{ .local = entity, .layout = layout, .mode = if (owned) .owned else .proxy, .dynamic = dynamic, .player = sync.ownerSlot(world, entity) != 0, .late = self.laterOf(spec, layout) });
                if (owned) try self.owned.append(self.allocator, entity);
                try awaitWord(world, layout, entity);
            }
            if (!owned and (whole or replicated != null)) self.actions.strip(session, entity, replicated != null);
        }
        for (all.items) |entity| {
            const remote = self.remotes.getPtr(entity) orelse continue;
            var above = world.getParent(entity);
            for (0..max_depth) |_| {
                const parent = above orelse break;
                if (self.remotes.getPtr(parent)) |holder| remote.late = @max(remote.late, holder.late);
                above = world.getParent(parent);
            }
        }
        std.mem.sort(Entity, self.owned.items, {}, std.sort.asc(Entity));
    }

    /// Ticks a thing is drawn behind the others for its own rate. One that
    /// stands nowhere is not: what it says is shown as it is heard.
    pub fn laterOf(self: *const Client, replicated: *const components.Replicated, layout: *const Layout) u32 {
        return if (layout.position == null) 0 else sync.drawnLater(replicated, self.options.snapshot_interval);
    }

    fn receive(self: *Client, session: *Session) error{OutOfMemory}!void {
        defer self.stats.relevant = @intCast(@min(self.remotes.count(), std.math.maxInt(u32)));
        while (self.net.nextMessage()) |message| {
            switch (message.kind) {
                .snapshot => try self.readSnapshot(session, message.bytes),
                .cues => try self.cues.receive(self, message.bytes),
                .cue_names => try self.cues.receiveNames(message.bytes),
                .roster => try self.roster.receive(self, session, message.bytes),
                else => {},
            }
        }
    }

    fn sendInput(self: *Client) error{OutOfMemory}!void {
        const shape = self.frames.shape;
        var message = sync.InputMessage{ .newest_tick = self.tick, .ack_newest = self.ack_newest, .ack_mask = self.ack_mask, .shape = shape };
        message.count = @intCast(@min(sync.redundancyFor(shape), self.tick + 1));
        const first = self.tick + 1 - message.count;
        // The frames one after another, oldest first.
        var frames: [channel_mod.max_message_len]u8 = undefined;
        const len = shape.wireLen();
        for (message.view_lags[0..message.count], 0..) |*lag, offset| {
            const index: usize = @intCast((first + offset) % sync.frame_ring);
            @memcpy(frames[offset * len ..][0..len], self.frames.get(index));
            lag.* = self.view_lags[index];
        }
        message.frames = frames[0 .. message.count * len];
        var buffer: [channel_mod.max_message_len]u8 = undefined;
        const bytes = message.encode(&buffer);
        const host_peer = self.net.hostPeer() orelse return;
        self.net.send(host_peer.id, .sync_input, bytes, false) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    /// How far behind this tick the others are drawn now (the picture the
    /// person pressed this frame's keys looking at), quarter ticks; 0 before
    /// the first snapshot.
    fn viewLag(self: *const Client) u8 {
        if (!self.clock_set) return 0;
        const behind = (@as(f64, @floatFromInt(self.tick)) - self.render_tick) * lag_comp.lag_steps_per_tick;
        if (!(behind > 0)) return 0;
        return @intFromFloat(@min(@round(behind), 255));
    }

    fn isAcknowledged(self: *const Client, seq: u32) bool {
        const newest = self.ack_newest orelse return false;
        if (seq == newest) return true;
        const age = newest -% seq;
        if (age == 0 or age > 32) return false;
        return self.ack_mask & (@as(u32, 1) << @intCast(age - 1)) != 0;
    }

    fn acknowledge(self: *Client, seq: u32) void {
        const newest = self.ack_newest orelse {
            self.ack_newest = seq;
            self.ack_mask = 0;
            return;
        };
        const ahead: i32 = @bitCast(seq -% newest);
        if (ahead > 0) {
            const shift: u32 = @intCast(ahead);
            self.ack_mask = if (shift > 32) 0 else if (shift == 32) (@as(u32, 1) << 31) else (self.ack_mask << @intCast(shift)) | (@as(u32, 1) << @intCast(shift - 1));
            self.ack_newest = seq;
        } else if (ahead < 0) {
            const age: u32 = @intCast(-ahead);
            if (age <= 32) self.ack_mask |= @as(u32, 1) << @intCast(age - 1);
        }
    }

    pub fn defaultFor(self: *Client, layout: *const Layout) error{OutOfMemory}!*const Record {
        const found = try self.defaults.getOrPut(self.allocator, layout.key);
        if (!found.found_existing) {
            found.value_ptr.* = replication.defaultRecord(self.allocator, layout) catch |err| {
                _ = self.defaults.remove(layout.key);
                return err;
            };
        }
        return found.value_ptr;
    }

    fn readSnapshot(self: *Client, session: *Session, bytes: []const u8) error{OutOfMemory}!void {
        var reader = quantize.BitReader.init(bytes);
        const header = readHeader(&reader) catch return;
        if (self.isAcknowledged(header.seq)) return; // a duplicate
        self.stats.snapshots_received += 1;
        // What was refused goes back before the state without it is measured.
        if (header.answers) |*answers| self.actions.answered(session, answers, header.tick);
        // About a scene this machine is not in, or was in before.
        if (self.elsewhere or header.tick < self.since) return self.noteTick(header.tick);
        if (header.seconds) |seconds| self.scene_clock.hear(header.tick, seconds);
        var whole = true;
        // And nothing left out of it: of one not told of here yet, or gone.
        var complete = true;
        var entries: u32 = 0;
        var digest = std.hash.Wyhash.init(header.seq);
        var index: u64 = 0;
        while (index < header.count) : (index += 1) {
            const host_id = std.math.cast(Entity, reader.varint() catch return) orelse return;
            const reference = reader.varint() catch return;
            const bit_count = reader.varint() catch return;
            if (bit_count > reader.remaining()) return;
            var payload = quantize.BitReader.slice(bytes, reader.bit, @intCast(bit_count)) catch return;
            reader.skip(@intCast(bit_count)) catch return;
            const remote = self.roster.ofEntry(self, host_id, header.tick, reference) orelse {
                complete = false;
                self.stats.entries_skipped += 1;
                continue;
            };
            // 0, or which thing it is about: a state with nothing before it.
            const age = sync.host.ageOf(reference) orelse 0;
            const baseline: *const Record = if (age == 0) try self.defaultFor(remote.layout) else blk: {
                const found = remote.find(header.seq -% age) orelse {
                    whole = false;
                    self.stats.entries_skipped += 1;
                    continue;
                };
                break :blk found.asSent();
            };
            var received = self.readEntry(session, remote, &header, &payload, baseline) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    whole = false;
                    self.stats.entries_skipped += 1;
                    continue;
                },
            };
            digest.update(std.mem.asBytes(&host_id));
            const record_digest = received.asSent().digest();
            digest.update(std.mem.asBytes(&record_digest));
            if (!remote.insert(self.allocator, received)) received.deinit(self.allocator);
            entries += 1;
            self.stats.entries_decoded += 1;
        }
        if (whole) {
            self.acknowledge(header.seq);
            if (self.log_decoded and complete) try self.decoded_log.append(self.allocator, .{ .seq = header.seq, .digest = digest.final(), .entries = entries });
        }
        self.noteTick(header.tick);
        // The host's tick `t` is the state after its tick index `t - 1`.
        if (header.tick > 0) {
            self.reconcile(session, header.seq, header.tick - 1);
            self.reconcileProps(session, header.seq, header.tick - 1);
        }
    }

    /// The host got to `tick`.
    fn noteTick(self: *Client, tick: u64) void {
        if (tick > self.newest_tick) self.newest_tick = tick;
        if (self.clock_set) return;
        self.clock_set = true;
        self.render_tick = @as(f64, @floatFromInt(tick)) - self.delayTicks();
    }

    /// One entity's state: whole, or a part of one that goes over what is here of it.
    fn readEntry(self: *Client, session: *Session, remote: *const Remote, header: *const Header, payload: *quantize.BitReader, baseline: *const Record) replication.DecodeError!Received {
        const is_part = payload.flag() catch return error.Truncated;
        var record = try replication.decode(self.allocator, payload, remote.layout, baseline);
        if (!is_part) return .{ .seq = header.seq, .tick = header.tick, .record = record };
        errdefer record.deinit(self.allocator);
        var here: ?Record = null;
        defer if (here) |*found| found.deinit(self.allocator);
        const had: *const Record = if (remote.newest()) |newest| &newest.record else if (remote.mode == .waiting) baseline else blk: {
            here = try replication.capture(self.allocator, remote.layout, &session.world, remote.local, null, self.entityMap());
            break :blk &here.?;
        };
        const over = try state_sync_part.lay(self.allocator, remote.layout, &record, baseline, had);
        return .{ .seq = header.seq, .tick = header.tick, .record = over, .part = record };
    }

    const Header = struct { seq: u32, tick: u64, applied: ?u64, answers: ?actions.Answers, seconds: ?f32, count: u64 };

    fn readHeader(reader: *quantize.BitReader) quantize.ReadError!Header {
        const seq = std.math.cast(u32, try reader.varint()) orelse return error.Truncated;
        const tick = try reader.varint();
        const applied = try reader.varint();
        const answers = try actions.readAnswers(reader);
        const seconds = try scene_clock.read(reader);
        const count = try reader.varint();
        if (tick > roster.max_tick or count > 4096) return error.Truncated;
        return .{ .seq = seq, .tick = tick, .applied = if (applied == 0) null else applied - 1, .answers = answers, .seconds = seconds, .count = count };
    }

    fn delayTicks(self: *const Client) f64 {
        return @as(f64, self.options.interpolation_ms) / (@as(f64, sync.tick_seconds) * 1000);
    }

    fn advanceClock(self: *Client) void {
        if (!self.clock_set) return;
        self.render_tick += 1;
        const target = @as(f64, @floatFromInt(self.newest_tick)) - self.delayTicks();
        const gap = target - self.render_tick;
        if (@abs(gap) > 60) {
            self.render_tick = target;
        } else {
            self.render_tick += std.math.clamp(gap * 0.02, -0.25, 0.25);
        }
        const behind = @as(f64, @floatFromInt(self.newest_tick)) - self.render_tick;
        self.stats.interpolation_ms_sum += behind * @as(f64, sync.tick_seconds) * 1000;
        self.stats.interpolation_frames += 1;
    }

    // ─── The others ─────────────────────────────────────────────────────────

    /// The records around the render clock, and how to read between them.
    const View = struct {
        index: usize,
        options: replication.ApplyOptions,
        /// Ticks past the newest one: carried forward at its velocity.
        carried_ticks: f64 = 0,
    };

    fn viewOf(self: *Client, session: *const Session, remote: *const Remote) View {
        const cap_ticks = self.capTicks();
        const late: f64 = @floatFromInt(remote.late);
        const interval = @as(f64, @floatFromInt(@max(self.options.snapshot_interval, 1))) + late;
        const clock = self.render_tick - late;
        var before: ?usize = null;
        var after: ?usize = null;
        for (remote.history[0..remote.count], 0..) |*received, index| {
            if (@as(f64, @floatFromInt(received.tick)) <= clock) {
                before = index;
            } else if (after == null) {
                after = index;
            }
        }
        var view = View{ .index = before orelse after.?, .options = .{ .map = self.entityMap(), .start = self.startOf(session) } };
        const older = &remote.history[before orelse return view];
        if (after) |index| {
            const newer = &remote.history[index];
            view.options.toward = &newer.record;
            const older_tick: f64 = @floatFromInt(older.tick);
            const newer_tick: f64 = @floatFromInt(newer.tick);
            // Nothing was sent between two records far apart when the
            // older stood still: it waited, then moved in the last
            // interval — rather than creeping the whole way.
            const still = isStill(remote.layout, &older.record);
            const start = if (still and newer_tick - older_tick > 2 * interval) newer_tick - interval else older_tick;
            if (!self.wasPut(remote, view.index, index)) {
                view.options.blend = @floatCast(std.math.clamp((clock - start) / (newer_tick - start), 0, 1));
            }
        } else if (remote.layout.velocity != null or remote.late > 0) {
            const ahead = @min(clock - @as(f64, @floatFromInt(older.tick)), cap_ticks);
            if (ahead > 0.5) view.carried_ticks = ahead;
        }
        return view;
    }

    /// Whether the host **put it elsewhere** between its records `from` and
    /// `to`: a respawn, a portal, a bullet out of its pool. It is drawn here,
    /// then there, and nowhere between. Of a character that lies the host says so
    /// itself.
    fn wasPut(self: *const Client, remote: *const Remote, from: usize, to: usize) bool {
        const older = &remote.history[from];
        const newer = &remote.history[to];
        if (remote.layout.fallIsPut(&older.record, &newer.record)) |is_put| return is_put;
        const was = replication.positionOf(remote.layout, &older.record) orelse return false;
        const now = replication.positionOf(remote.layout, &newer.record) orelse return false;
        const way = distance(was, now);
        if (way <= self.options.correction_jump) return false;
        const speed = @max(remote.speedAt(from), distance(replication.velocityOf(remote.layout, &newer.record), .{ 0, 0, 0 }));
        return self.isTooFar(way, speed, @as(f32, @floatFromInt(newer.tick - older.tick)) * sync.tick_seconds);
    }

    /// Whether `way` metres are more than what goes at `speed` could have made
    /// in `seconds`, there and back.
    fn isTooFar(self: *const Client, way: f32, speed: f32, seconds: f32) bool {
        return way > self.options.correction_jump + 2 * speed * seconds;
    }

    /// **Everything drawn from the snapshots, at the render clock.**
    fn drawOthers(self: *Client, session: *Session) error{OutOfMemory}!void {
        if (!self.clock_set) return;
        const world = &session.world;
        // Host ids of things that went here and not there (`goneEarly`).
        var after_all: [16]Entity = undefined;
        var after_all_count: usize = 0;
        var remotes = self.remotes.iterator();
        while (remotes.next()) |entry| {
            const remote = entry.value_ptr;
            if (remote.mode == .held and self.goneEarly(world, entry.key_ptr.*, remote)) {
                if (remote.gone_ticks >= gone_early_ticks and after_all_count < after_all.len) {
                    after_all[after_all_count] = entry.key_ptr.*;
                    after_all_count += 1;
                }
                continue;
            }
            if (remote.count == 0 or !world.isAlive(remote.local)) continue;
            // Owned entities predict their own Transform/physics, but still take
            // host-authoritative non-transform state (Health, Variables, Animator, etc.).
            if (remote.mode == .owned) {
                remote.shown_index = remote.count - 1;
                const latest = &remote.history[remote.count - 1];
                try replication.apply(world, remote.layout, remote.local, &latest.record, .{
                    .map = self.entityMap(),
                    .skip_transform = true,
                    .skip_fall = remote.layout.fall != null,
                });
                continue;
            }
            if (remote.mode == .held) {
                try self.drawHeld(session, remote);
                continue;
            }
            // A prop near the player moves here, in the present; what else
            // the host says of it (its health, that it broke) is still the
            // host's word.
            if (remote.mode == .predicted) {
                remote.shown_index = remote.count - 1;
                const latest = &remote.history[remote.count - 1];
                self.breakIfBroken(session, remote, &latest.record);
                try replication.apply(world, remote.layout, remote.local, &latest.record, .{
                    .map = self.entityMap(),
                    .skip_transform = true,
                    .skip_fall = remote.layout.fall != null,
                    .start = self.startOf(session),
                });
                const view = self.viewOf(session, remote);
                try tellFall(world, remote, &view, 0);
                if (world.getComponentMut(remote.local, components.RigidBody)) |body| sync.predictedBody(body);
                continue;
            }
            if (remote.mode == .proxy) try self.drawProxy(session, remote);
        }
        // What went on the host and is still in the picture.
        for (self.roster.replaced.items) |*old| {
            if (old.remote.mode == .proxy and old.remote.count > 0 and world.isAlive(old.remote.local)) try self.drawProxy(session, &old.remote);
        }
        for (after_all[0..after_all_count]) |host_id| try self.showAfterAll(session, host_id);
    }

    /// One thing as the snapshots have it at the render clock.
    fn drawProxy(self: *Client, session: *Session, remote: *Remote) error{OutOfMemory}!void {
        const world = &session.world;
        const view = self.viewOf(session, remote);
        remote.shown_index = view.index;
        const record = &remote.history[view.index].record;
        const carried_ticks = view.carried_ticks;
        self.breakIfBroken(session, remote, record);
        try show(world, remote, record, view.options, 0);
        self.runStories(world, remote, &view);
        if (remote.dynamic) {
            if (world.getComponentMut(remote.local, components.RigidBody)) |body| sync.proxyBody(body);
        }
        const went_on = if (carried_ticks > 0) remote.wentOnWith(self.options.snapshot_interval) else null;
        const velocity = went_on orelse replication.velocityOf(remote.layout, record);
        const moving = remote.layout.position != null and (velocity[0] != 0 or velocity[1] != 0 or velocity[2] != 0);
        if (carried_ticks > 0 and moving) {
            self.stats.extrapolated_frames += 1;
            if (world.getComponentMut(remote.local, components.Transform)) |transform| {
                const along = went_on orelse sync.localDirection(world, remote.local, velocity);
                const seconds: f32 = @floatCast(carried_ticks * @as(f64, sync.tick_seconds));
                transform.position += math.vec3(along[0] * seconds, along[1] * seconds, along[2] * seconds);
            }
        }
        self.smooth(world, remote, velocity, carried_ticks > 0 and moving);
    }

    /// An action of the own player moves it: the snapshots write what else
    /// they send, and take it back once they say the same.
    fn drawHeld(self: *Client, session: *Session, remote: *Remote) error{OutOfMemory}!void {
        const view = self.viewOf(session, remote);
        remote.shown_index = view.index;
        const record = &remote.history[view.index].record;
        var options = view.options;
        // One that lies is where the host's body has it, whatever moved it here.
        options.skip_transform = !lies(&session.world, remote.local);
        options.skip = client_actions.ClientActions.movesItself;
        try show(&session.world, remote, record, options, 0);
        self.runStories(&session.world, remote, &view);
        self.actions.handBack(session, remote, replication.placeOf(remote.layout, record, view.options));
    }

    /// The clocks of the stories on it run on from the record it is drawn from.
    fn runStories(self: *const Client, world: *World, remote: *const Remote, view: *const View) void {
        const older = &remote.history[view.index];
        const since = self.render_tick - @as(f64, @floatFromInt(remote.late)) - @as(f64, @floatFromInt(older.tick));
        if (!(since > 0)) return;
        // Of one it was only told of, the first snapshot is a round trip away.
        const alone = if (older.seq == null) story_share.alone_ticks else self.capTicks();
        const most = if (view.index + 1 < remote.count) @as(f64, @floatFromInt(remote.history[view.index + 1].tick - older.tick)) else alone;
        story_share.runClocks(world, remote.layout, remote.local, &older.record, view.options.toward, @min(since, most));
    }

    /// The most ticks a thing is carried past its newest record.
    fn capTicks(self: *const Client) f64 {
        return @as(f64, self.options.extrapolation_ms) / (@as(f64, sync.tick_seconds) * 1000);
    }

    /// What an action made here and the host's are one from now on.
    pub fn settleMade(self: *Client, remote: *Remote) void {
        remote.born = null;
        if (remote.spawned_as) |message| self.allocator.free(message);
        remote.spawned_as = null;
    }

    /// Whether a thing an action made here is gone already (a bullet that
    /// hit), while the host still has its own.
    fn goneEarly(self: *Client, world: *const World, host_id: Entity, remote: *Remote) bool {
        const born = remote.born orelse return false;
        if (remote.local != sparse_set.null_entity) {
            if (world.isAlive(remote.local) and world.entity_table.birth(remote.local) == born) return false;
            // Its id may be somebody else's by now.
            _ = self.to_host.remove(remote.local);
            if (self.to_local.getPtr(host_id)) |local| local.* = sparse_set.null_entity;
            remote.local = sparse_set.null_entity;
        }
        remote.gone_ticks += 1;
        return true;
    }

    /// The host kept what went here: it is there after all, with everything
    /// the snapshots have said of it since.
    fn showAfterAll(self: *Client, session: *Session, host_id: Entity) error{OutOfMemory}!void {
        const remote = self.remotes.getPtr(host_id) orelse return;
        _ = self.to_local.remove(host_id);
        remote.born = null;
        remote.gone_ticks = 0;
        remote.forgetDrawn();
        remote.mode = .waiting;
        try self.roster.make(self, session, host_id, remote);
    }

    // ─── Characters that fall ───────────────────────────────────────────────

    /// From now on it is the host that says whether `entity` falls.
    pub fn awaitWord(world: *World, layout: *const Layout, entity: Entity) error{OutOfMemory}!void {
        if (layout.fall != null) try components.ragdoll_mod.awaitWord(world, entity);
    }

    /// Write `record` on `remote`, and when there is a fall in it say that it
    /// was heard: this machine is `ahead` seconds before it.
    fn show(world: *World, remote: *const Remote, record: *const Record, options: replication.ApplyOptions, ahead: f32) error{OutOfMemory}!void {
        const falls = remote.layout.fall != null;
        if (falls) components.ragdoll_mod.listen(world, remote.local);
        try replication.apply(world, remote.layout, remote.local, record, options);
        if (falls) try components.ragdoll_mod.heard(world, remote.local, ahead);
    }

    /// Put what the host says of a character's `Ragdoll`, and nothing else of
    /// `view`, on a remote this client moves itself.
    fn tellFall(world: *World, remote: *const Remote, view: *const View, ahead: f32) error{OutOfMemory}!void {
        if (remote.layout.fall == null) return;
        var options = view.options;
        options.only = "Ragdoll";
        try show(world, remote, &remote.history[view.index].record, options, ahead);
    }

    /// **The own player's character that lies**: it, what carries it and what
    /// that carries go where the snapshots have them until it stands. What they
    /// were ahead of that fades.
    fn leadOwn(self: *Client, session: *const Session, world: *World) error{OutOfMemory}!void {
        if (!self.clock_set) return;
        // The rise ends here on the tick it ends on there.
        const ahead: f32 = @floatCast((@as(f64, @floatFromInt(self.tick + 1)) - self.render_tick) * @as(f64, sync.tick_seconds));
        var lying: [max_owned]Entity = undefined;
        var count: usize = 0;
        var begun = true;
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            if (remote.layout.fall == null or remote.count == 0 or !world.isAlive(remote.local)) continue;
            const view = self.viewOf(session, remote);
            try tellFall(world, remote, &view, @max(ahead, 0));
            if (count < lying.len and lies(world, remote.local)) {
                lying[count] = components.ragdoll_mod.carrierOf(world, remote.local);
                count += 1;
                const pose = world.getComponent(remote.local, body_pose.BodyPose);
                if (pose == null or pose.?.hold == .none) begun = false;
            }
        }
        if (count == 0 and !self.led) return;
        if (!self.led) {
            self.pending_position = .{ 0, 0, 0 };
            self.pending_velocity = .{ 0, 0, 0 };
        }
        self.led = count > 0;
        self.led_ticks = if (self.led) self.led_ticks +| 1 else 0;
        // Its body begins where it was last drawn, going as it went, a tick
        // after this machine hears of it: until then it goes on by itself.
        const goes_on = !begun and self.led_ticks <= goes_on_for;
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            if (remote.count == 0 or !world.isAlive(remote.local)) continue;
            const fades = remote.led and !goes_on;
            remote.led = isUnder(world, remote.local, lying[0..count]);
            if (remote.led) try self.drawLed(session, world, remote, fades);
        }
    }

    /// Put `remote` where the snapshots have it, and what it was ahead of that,
    /// which `fades` or keeps it where it is.
    fn drawLed(self: *Client, session: *const Session, world: *World, remote: *Remote, fades: bool) error{OutOfMemory}!void {
        if (remote.layout.position == null) return;
        const was = (world.getComponent(remote.local, components.Transform) orelse return).*;
        const view = self.viewOf(session, remote);
        var options = view.options;
        options.only = "Transform";
        try replication.apply(world, remote.layout, remote.local, &remote.history[view.index].record, options);
        const transform = world.getComponentMut(remote.local, components.Transform) orelse return;
        for (&remote.offset, 0..) |*lane, axis| {
            if (fades) lane.* *= smoothing else lane.* = @as([4]f32, was.position)[axis] - @as([4]f32, transform.position)[axis];
        }
        transform.position += math.vec3(remote.offset[0], remote.offset[1], remote.offset[2]);
        if (remote.layout.rotation == null) return;
        // The host turns it at once when it gets up, and so does this one: the
        // body lies where it lies.
        const told = transform.rotation;
        remote.turned = if (fades) replication.nlerp(remote.turned, math.qidentity, 1 - smoothing) else math.qmul(was.rotation, told * math.vec4(-1, -1, -1, 1));
        transform.rotation = math.qmul(remote.turned, told);
    }

    /// Whether the character `entity` is or carries lies or gets up.
    fn lies(world: *const World, entity: Entity) bool {
        const owner = components.ragdoll_mod.below(world, entity) orelse return false;
        const ragdoll = world.getComponent(owner, components.Ragdoll) orelse return false;
        return ragdoll.state != .animated;
    }

    fn isUnder(world: *const World, entity: Entity, tops: []const Entity) bool {
        var at: ?Entity = entity;
        var depth: usize = 0;
        while (at) |candidate| : (depth += 1) {
            if (std.mem.indexOfScalar(Entity, tops, candidate) != null) return true;
            if (depth > 64) return false;
            at = world.getParent(candidate);
        }
        return false;
    }

    fn isStill(layout: *const Layout, record: *const Record) bool {
        const first = layout.velocity orelse return false;
        for (record.values[first .. first + 3]) |value| {
            if (value != 0) return false;
        }
        return true;
    }

    /// A proxy that is a `Breakable` whose body the host took away broke on
    /// the host: shatter this copy too (its pieces are this client's own).
    fn breakIfBroken(self: *Client, session: *Session, remote: *Remote, record: *const Record) void {
        _ = self;
        const world = &session.world;
        if (world.getComponent(remote.local, components.Breakable) == null) return;
        if (world.getComponent(remote.local, components.RigidBody) == null) return;
        for (remote.layout.slots, 0..) |slot, index| {
            if (slot.source != .presence or record.values[index] != 0) continue;
            if (std.mem.eql(u8, slot.meta.name, "RigidBody") or std.mem.eql(u8, slot.meta.name, "MeshRenderer") or std.mem.eql(u8, slot.meta.name, "Collider")) {
                _ = session.ops().breakNow(remote.local) catch 0;
                return;
            }
        }
    }

    /// **Smoothing a jump away.** An entity carried forward last frame (no
    /// snapshot newer than the render clock) that fresher data now puts
    /// somewhere its velocity did not lead to would jump: the jump is not
    /// drawn but goes into a visual offset that fades over a few frames
    /// (`smoothing`), unless it is so far that the host put it elsewhere
    /// (`isTooFar`). `Stats.snap_max_cm` is the largest such jump;
    /// `pop_max_cm` the largest step actually drawn beyond the motion the
    /// entity was making — what a person sees snap. `carried` says whether
    /// this frame carried it forward.
    fn smooth(self: *Client, world: *World, remote: *Remote, velocity: [3]f32, carried: bool) void {
        if (remote.layout.position == null) return;
        const transform = world.getComponentMut(remote.local, components.Transform) orelse return;
        const target: [3]f32 = .{ transform.position[0], transform.position[1], transform.position[2] };
        // Where it was meant to be: forward at its old velocity when it was
        // being carried, else where the snapshots say (interpolation is
        // continuous).
        var expected = target;
        var offset_before = remote.offset;
        if (remote.target) |was| {
            if (was.carried) {
                const seconds: f32 = @floatCast((self.render_tick - was.render) * @as(f64, sync.tick_seconds));
                const was_along = sync.localDirection(world, remote.local, was.velocity);
                for (&expected, was.at, was_along) |*lane, before, speed| lane.* = before + speed * seconds;
                var jump: [3]f32 = undefined;
                for (&jump, target, expected) |*lane, now, meant| lane.* = now - meant;
                const size = distance(jump, .{ 0, 0, 0 });
                const speed = distance(was.velocity, .{ 0, 0, 0 });
                if (self.isTooFar(size, speed, self.options.extrapolation_ms / 1000)) {
                    // The host put it elsewhere: there is nothing to smooth.
                    remote.offset = .{ 0, 0, 0 };
                    offset_before = remote.offset;
                    expected = target;
                } else if (size > 0.005) {
                    for (&remote.offset, jump) |*lane, value| lane.* -= value;
                    self.stats.snap_max_cm = @max(self.stats.snap_max_cm, @as(f64, size) * 100);
                } else expected = target;
            }
        }
        if (remote.released_at) |was| {
            for (&remote.offset, was, target) |*lane, from, to| lane.* = from - to;
            remote.released_at = null;
        }
        for (&remote.offset) |*lane| lane.* *= smoothing;
        var drawn: [3]f32 = undefined;
        for (&drawn, target, remote.offset) |*lane, place, offset| lane.* = place + offset;
        transform.position = math.vec3(drawn[0], drawn[1], drawn[2]);
        if (remote.drawn != null) {
            // The drawn step beyond the motion it was making: the jump that
            // still shows plus how much of the offset faded this frame.
            var visible: [3]f32 = undefined;
            for (&visible, target, expected, remote.offset, offset_before) |*lane, now, meant, after, before| lane.* = (now - meant) + (after - before);
            self.notePop(distance(visible, .{ 0, 0, 0 }));
        }
        remote.drawn = drawn;
        remote.target = .{ .at = target, .velocity = velocity, .render = self.render_tick, .carried = carried };
    }

    fn notePop(self: *Client, metres: f32) void {
        const beyond = metres - 0.005;
        if (beyond > 0) self.stats.pop_max_cm = @max(self.stats.pop_max_cm, @as(f64, metres) * 100);
    }

    // ─── Props near the player ──────────────────────────────────────────────

    /// Bring the props within reach of the own player to the present, and
    /// the far, resting ones back to the snapshots.
    fn updateBubble(self: *Client, session: *Session) error{OutOfMemory}!void {
        if (!self.clock_set or self.options.prediction_radius <= 0 or self.owned.items.len == 0) return;
        const world = &session.world;
        var parts: [max_owned][3]f32 = undefined;
        var part_count: usize = 0;
        for (self.owned.items) |host_id| {
            if (part_count == max_owned) break;
            const remote = self.remotes.getPtr(host_id) orelse continue;
            if (relevance.isForParts(world, remote.local)) continue;
            const at: [4]f32 = world_matrices.positionOf(world, remote.local);
            parts[part_count] = .{ at[0], at[1], at[2] };
            part_count += 1;
        }
        if (part_count == 0) return;
        const radius = self.options.prediction_radius;
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            // Only props: another player's body moves by input this client has not got.
            if (!remote.dynamic or remote.mode == .owned or remote.player or !world.isAlive(remote.local)) continue;
            if (world.getComponent(remote.local, components.RigidBody) == null) continue;
            const at: [4]f32 = world_matrices.positionOf(world, remote.local);
            var nearest = std.math.inf(f32);
            for (parts[0..part_count]) |part| {
                var squared: f32 = 0;
                for (part, 0..) |lane, axis| squared += (lane - at[axis]) * (lane - at[axis]);
                nearest = @min(nearest, @sqrt(squared));
            }
            switch (remote.mode) {
                // Only a prop at rest: one that moves is moved by someone
                // else (a remote player carrying it), whose input this client
                // has not got — brought to the present it would be wrong.
                .proxy => if (nearest < radius and hostAtRest(remote) and !lies(world, remote.local)) try self.promote(session, remote),
                .predicted => if (lies(world, remote.local)) self.demote(world, remote) else {
                    remote.far_ticks = if (nearest > radius * 2) remote.far_ticks + 1 else 0;
                    if (remote.far_ticks > demote_after_ticks and self.atRest(session, remote)) self.demote(world, remote);
                },
                .owned, .held, .ghost, .waiting => {},
            }
        }
    }

    /// Whether the host's newest word on `remote` is that it stands still.
    fn hostAtRest(remote: *const Remote) bool {
        const newest = remote.newest() orelse return true;
        const reported = replication.velocityOf(remote.layout, &newest.record);
        var squared: f32 = 0;
        for (reported) |lane| squared += lane * lane;
        return squared <= rest_speed * rest_speed;
    }

    fn atRest(self: *const Client, session: *Session, remote: *const Remote) bool {
        _ = self;
        const newest = remote.newest() orelse return true;
        const reported = replication.velocityOf(remote.layout, &newest.record);
        var squared: f32 = 0;
        for (reported) |lane| squared += lane * lane;
        if (squared > rest_speed * rest_speed) return false;
        const simulation = session.physics orelse return true;
        const here = sync.wireVelocity(simulation, remote.local) orelse return true;
        return here[0] * here[0] + here[1] * here[1] + here[2] * here[2] <= rest_speed * rest_speed;
    }

    /// A prop to the present: its newest record carried forward to this
    /// client's tick, a dynamic body, simulated here from now on.
    fn promote(self: *Client, session: *Session, remote: *Remote) error{OutOfMemory}!void {
        const world = &session.world;
        const before = currentPosition(world, remote.local);
        if (remote.newest()) |newest| {
            try replication.apply(world, remote.layout, remote.local, &newest.record, .{ .map = self.entityMap(), .start = self.startOf(session) });
            const velocity = replication.velocityOf(remote.layout, &newest.record);
            const age = @min(@as(f64, @floatFromInt(self.tick)) - @as(f64, @floatFromInt(newest.tick)), 30);
            if (age > 0) {
                if (world.getComponentMut(remote.local, components.Transform)) |transform| {
                    const along = sync.localDirection(world, remote.local, velocity);
                    const seconds: f32 = @floatCast(age * @as(f64, sync.tick_seconds));
                    transform.position += math.vec3(along[0] * seconds, along[1] * seconds, along[2] * seconds);
                }
            }
            remote.fresh_velocity = velocity;
        }
        if (world.getComponentMut(remote.local, components.RigidBody)) |body| sync.predictedBody(body);
        if (remote.past == null) remote.past = try self.allocator.create([past_len]Past);
        remote.past.?.* = @splat(.{});
        remote.mode = .predicted;
        remote.far_ticks = 0;
        remote.pending = .{ 0, 0, 0 };
        remote.pending_velocity = .{ 0, 0, 0 };
        remote.last_reconciled = null;
        remote.target = null;
        remote.drawn = null;
        remote.offset = .{ 0, 0, 0 };
        if (before) |was| {
            if (currentPosition(world, remote.local)) |now| self.notePop(distance(was, now));
        }
        self.stats.promotions += 1;
    }

    fn demote(self: *Client, world: *World, remote: *Remote) void {
        if (world.getComponentMut(remote.local, components.RigidBody)) |body| sync.proxyBody(body);
        remote.mode = .proxy;
        remote.target = null;
        remote.drawn = null;
        remote.offset = .{ 0, 0, 0 };
        remote.pending = .{ 0, 0, 0 };
        remote.pending_velocity = .{ 0, 0, 0 };
        self.stats.demotions += 1;
    }

    fn currentPosition(world: *const World, entity: Entity) ?[3]f32 {
        const transform = world.getComponent(entity, components.Transform) orelse return null;
        return .{ transform.position[0], transform.position[1], transform.position[2] };
    }

    /// The host's word on every predicted prop after its tick index `tick`.
    fn reconcileProps(self: *Client, session: *Session, seq: u32, tick: u64) void {
        const world = &session.world;
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .predicted) continue;
            if (remote.last_reconciled) |done| {
                if (tick <= done) continue;
            }
            const ring = remote.past orelse continue;
            const written = &ring[@intCast(tick % past_len)];
            if (!written.set or written.tick != tick) continue;
            const received = remote.find(seq) orelse continue;
            const local_position = replication.positionOf(remote.layout, &received.record) orelse continue;
            const at = sync.worldPoint(world, remote.local, local_position);
            const velocity = replication.velocityOf(remote.layout, &received.record);
            var error_position: [3]f32 = undefined;
            var error_velocity: [3]f32 = undefined;
            for (&error_position, at, written.position) |*lane, host_value, mine| lane.* = host_value - mine;
            for (&error_velocity, velocity, written.velocity) |*lane, host_value, mine| lane.* = host_value - mine;
            const size_cm: f64 = @as(f64, distance(at, written.position)) * 100;
            self.stats.prop_corrections += 1;
            self.stats.prop_correction_max_cm = @max(self.stats.prop_correction_max_cm, size_cm);
            for (&remote.pending, error_position) |*lane, value| lane.* += value;
            for (&remote.pending_velocity, error_velocity) |*lane, value| lane.* += value;
            var later_tick = tick + 1;
            while (later_tick < self.tick) : (later_tick += 1) {
                const later = &ring[@intCast(later_tick % past_len)];
                if (!later.set or later.tick != later_tick) continue;
                for (&later.position, error_position) |*lane, value| lane.* += value;
                for (&later.velocity, error_velocity) |*lane, value| lane.* += value;
            }
            remote.last_reconciled = tick;
        }
    }

    // ─── The own player ─────────────────────────────────────────────────────

    const Centre = struct { com: [3]f32, velocity: [3]f32, parts: [max_owned][3]f32, count: usize, mass: f32 };

    /// The own player's centre of mass and velocity as simulated here.
    fn measure(self: *const Client, session: *Session) ?Centre {
        const world = &session.world;
        const simulation = session.physics orelse return null;
        var centre = Centre{ .com = .{ 0, 0, 0 }, .velocity = .{ 0, 0, 0 }, .parts = undefined, .count = 0, .mass = 0 };
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            if (centre.count == max_owned) break;
            const position = world_matrices.positionOf(world, remote.local);
            centre.parts[centre.count] = .{ position[0], position[1], position[2] };
            centre.count += 1;
            const mass: f32 = if (world.getComponent(remote.local, components.RigidBody)) |body|
                body.mass
            else if (world.getComponent(remote.local, components.CharacterBody)) |character|
                character.mass
            else
                continue;
            const velocity = sync.wireVelocity(simulation, remote.local) orelse continue;
            const at: [4]f32 = position;
            for (&centre.com, 0..) |*lane, axis| lane.* += at[axis] * mass;
            for (&centre.velocity, 0..) |*lane, axis| lane.* += velocity[axis] * mass;
            centre.mass += mass;
        }
        if (!(centre.mass > 0)) return null;
        for (&centre.com) |*lane| lane.* /= centre.mass;
        for (&centre.velocity) |*lane| lane.* /= centre.mass;
        return centre;
    }

    fn writeDown(self: *Client, session: *Session) void {
        if (if (self.led) null else self.measure(session)) |centre| {
            const entry = &self.history[@intCast(self.tick % history_len)];
            entry.* = .{ .tick = self.tick, .set = true, .part_count = centre.count };
            for (&entry.com, centre.com, self.pending_position) |*lane, value, owed| lane.* = value + owed;
            for (&entry.velocity, centre.velocity, self.pending_velocity) |*lane, value, owed| lane.* = value + owed;
            for (entry.parts[0..centre.count], centre.parts[0..centre.count]) |*part, value| {
                for (part, value, self.pending_position) |*lane, at, owed| lane.* = at + owed;
            }
        }
        const simulation = session.physics orelse return;
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .predicted) continue;
            const ring = remote.past orelse continue;
            const position: [4]f32 = world_matrices.positionOf(&session.world, remote.local);
            const velocity = sync.wireVelocity(simulation, remote.local) orelse continue;
            const entry = &ring[@intCast(self.tick % past_len)];
            entry.* = .{ .tick = self.tick, .set = true };
            for (&entry.position, 0..) |*lane, axis| lane.* = position[axis] + remote.pending[axis];
            for (&entry.velocity, 0..) |*lane, axis| lane.* = velocity[axis] + remote.pending_velocity[axis];
        }
    }

    /// **The host's word on the own player** after its tick index `applied`.
    fn reconcile(self: *Client, session: *Session, seq: u32, applied: u64) void {
        if (self.owned.items.len == 0) return;
        if (self.last_reconciled) |done| {
            if (applied <= done) return;
        }
        const predicted = &self.history[@intCast(applied % history_len)];
        if (!predicted.set or predicted.tick != applied) return;
        const world = &session.world;
        // Where one lies says nothing of where it would walk.
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            const state = remote.layout.fall orelse continue;
            const received = remote.find(seq) orelse continue;
            if (received.record.values[state] != 0) return;
        }
        var com: [3]f32 = .{ 0, 0, 0 };
        var velocity: [3]f32 = .{ 0, 0, 0 };
        var mass: f32 = 0;
        var part_worst: f32 = 0;
        var part: usize = 0;
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            if (part == max_owned) break;
            defer part += 1;
            const received = remote.find(seq) orelse return;
            const local_position = replication.positionOf(remote.layout, &received.record) orelse continue;
            const at = sync.worldPoint(world, remote.local, local_position);
            if (part < predicted.part_count) part_worst = @max(part_worst, distance(at, predicted.parts[part]));
            const body_mass: f32 = if (world.getComponent(remote.local, components.RigidBody)) |body|
                body.mass
            else if (world.getComponent(remote.local, components.CharacterBody)) |character|
                character.mass
            else
                continue;
            const moving = replication.velocityOf(remote.layout, &received.record);
            for (&com, at) |*lane, value| lane.* += value * body_mass;
            for (&velocity, moving) |*lane, value| lane.* += value * body_mass;
            mass += body_mass;
        }
        if (!(mass > 0)) return;
        var error_position: [3]f32 = undefined;
        var error_velocity: [3]f32 = undefined;
        var size_squared: f32 = 0;
        for (&error_position, com, predicted.com) |*lane, host_value, mine| {
            lane.* = host_value / mass - mine;
            size_squared += lane.* * lane.*;
        }
        for (&error_velocity, velocity, predicted.velocity) |*lane, host_value, mine| lane.* = host_value / mass - mine;
        const size_cm: f64 = @sqrt(size_squared) * 100;
        self.stats.corrections += 1;
        self.stats.correction_sum_cm += size_cm;
        if (size_cm > self.stats.correction_max_cm) {
            self.stats.correction_max_cm = size_cm;
            self.stats.correction_max_tick = applied;
        }
        self.stats.part_correction_max_cm = @max(self.stats.part_correction_max_cm, @as(f64, part_worst) * 100);
        for (&self.pending_position, error_position) |*lane, value| lane.* += value;
        for (&self.pending_velocity, error_velocity) |*lane, value| lane.* += value;
        // What was written down since was predicted from the old state.
        var tick = applied + 1;
        while (tick < self.tick) : (tick += 1) {
            const later = &self.history[@intCast(tick % history_len)];
            if (!later.set or later.tick != tick) continue;
            for (&later.com, error_position) |*lane, value| lane.* += value;
            for (&later.velocity, error_velocity) |*lane, value| lane.* += value;
            for (later.parts[0..later.part_count]) |*one| {
                for (one, error_position) |*lane, value| lane.* += value;
            }
        }
        self.last_reconciled = applied;
    }

    /// This tick's share of what is owed: `step` metres to move by, `speed` to
    /// add. A little at a time, faster when `hurried`, and all of it when that
    /// is far (`Options.correction_jump`).
    fn share(self: *const Client, owed: *[3]f32, owed_velocity: *[3]f32, hurried: bool, step: *[3]f32, speed: *[3]f32) void {
        const elsewhere = distance(owed.*, .{ 0, 0, 0 }) > self.options.correction_jump;
        const rate = if (elsewhere) 1 else if (hurried) @max(hurry_rate, self.options.correction_rate) else self.options.correction_rate;
        for (step, owed.*) |*lane, value| lane.* = value * rate;
        const length = distance(step.*, .{ 0, 0, 0 });
        if (!elsewhere and !hurried and length > self.options.correction_step_max) {
            for (step) |*lane| lane.* *= self.options.correction_step_max / length;
        }
        for (owed, step.*) |*value, paid| value.* -= paid;
        for (speed, owed_velocity) |*lane, *value| {
            lane.* = value.* * rate;
            value.* -= lane.*;
        }
    }

    /// **Pay this tick's share of what is owed**: every body of the own
    /// player moved by the same step (`PhysicsWorld.shiftBody`: a rigid move,
    /// so the joints and the pose are untouched and no velocity is spent on
    /// friction) and given the same share of the velocity owed.
    fn correct(self: *Client, session: *Session) void {
        const simulation = session.physics orelse return;
        var step: [3]f32 = undefined;
        var speed: [3]f32 = undefined;
        self.share(&self.pending_position, &self.pending_velocity, self.tick < self.hurry_until, &step, &speed);
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            pay(simulation, remote.local, step, speed);
        }
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .predicted) continue;
            var prop_step: [3]f32 = undefined;
            var prop_speed: [3]f32 = undefined;
            self.share(&remote.pending, &remote.pending_velocity, false, &prop_step, &prop_speed);
            pay(simulation, remote.local, prop_step, prop_speed);
        }
    }

    fn pay(simulation: anytype, entity: Entity, step: [3]f32, speed: [3]f32) void {
        if (step[0] != 0 or step[1] != 0 or step[2] != 0) _ = simulation.shiftBody(entity, math.vec3(step[0], step[1], step[2]));
        if (speed[0] != 0 or speed[1] != 0 or speed[2] != 0) _ = simulation.addVelocity(entity, math.vec3(speed[0], speed[1], speed[2]));
    }

    fn afterPhysicsHook(ctx: *anyopaque, session: *Session) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.afterPhysics(session);
    }

    /// Right after the step: a prop brought to the present this tick gets its
    /// velocity (its dynamic body was made by this step's sync).
    fn afterPhysics(self: *Client, session: *Session) void {
        const simulation = session.physics orelse return;
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .predicted) continue;
            if (remote.fresh_velocity) |velocity| {
                if (simulation.getVelocity(remote.local) != null) {
                    _ = simulation.setVelocity(remote.local, math.vec3(velocity[0], velocity[1], velocity[2]));
                    remote.fresh_velocity = null;
                }
            }
        }
    }
};

/// How far `from` is from `to`, in metres.
pub fn distance(from: [3]f32, to: [3]f32) f32 {
    var squared: f32 = 0;
    for (from, to) |start, end| squared += (start - end) * (start - end);
    return @sqrt(squared);
}
