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
//! the velocity owed — so a correction is smoothed in rather than snapped. The
//! ticks written down since are shifted by it too, so the next snapshot
//! measures only what is new.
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
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const serialization = @import("../scene/serialization.zig");
const math = @import("../math/vec.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");
const input_frame_mod = @import("input_frame.zig");
const replication = @import("replication.zig");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");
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
/// A predicted prop far from the player this many ticks, and at rest, is
/// drawn from the snapshots again.
pub const demote_after_ticks: u32 = 30;
/// "At rest", m/s.
pub const rest_speed: f32 = 0.2;
/// How much of a smoothed jump is left after a frame: about 15 frames to a tenth.
pub const smoothing: f32 = 0.85;

const Received = struct {
    seq: u32,
    tick: u64,
    record: Record,
};

/// How a client treats a replicated entity.
pub const Mode = enum {
    /// Its own player: simulated here from its own input, corrected.
    owned,
    /// Drawn from the snapshots, in the past.
    proxy,
    /// A prop near the player, simulated here in the present, corrected.
    predicted,
};

/// One tick of a predicted prop as written down.
const Past = struct {
    tick: u64 = 0,
    set: bool = false,
    position: [3]f32 = .{ 0, 0, 0 },
    velocity: [3]f32 = .{ 0, 0, 0 },
};

/// Ticks of a predicted prop written down.
const past_len: usize = 128;

/// One replicated entity as a client knows it.
const Remote = struct {
    local: Entity,
    layout: *const Layout,
    mode: Mode,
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
    // ── a predicted prop ──
    far_ticks: u32 = 0,
    pending: [3]f32 = .{ 0, 0, 0 },
    pending_velocity: [3]f32 = .{ 0, 0, 0 },
    /// The velocity it is given once its dynamic body exists.
    fresh_velocity: ?[3]f32 = null,
    past: ?*[past_len]Past = null,
    last_reconciled: ?u64 = null,

    const Seen = struct { at: [3]f32, velocity: [3]f32, render: f64, carried: bool };

    fn deinit(self: *Remote, allocator: Allocator) void {
        for (self.history[0..self.count]) |*received| received.record.deinit(allocator);
        self.count = 0;
        if (self.past) |ring| allocator.destroy(ring);
        self.past = null;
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

    /// Keep `record` in seq order (the oldest goes when full). False when it
    /// was already there or is older than everything kept; the caller then
    /// still owns it.
    fn insert(self: *Remote, allocator: Allocator, seq: u32, tick: u64, record: Record) bool {
        var at: usize = self.count;
        for (self.history[0..self.count], 0..) |received, index| {
            if (received.seq == seq) return false;
            if (@as(i32, @bitCast(seq -% received.seq)) < 0) {
                at = index;
                break;
            }
        }
        if (self.count == remote_history) {
            if (at == 0) return false;
            self.history[0].record.deinit(allocator);
            std.mem.copyForwards(Received, self.history[0 .. remote_history - 1], self.history[1..remote_history]);
            self.count -= 1;
            at -= 1;
        }
        std.mem.copyBackwards(Received, self.history[at + 1 .. self.count + 1], self.history[at..self.count]);
        self.history[at] = .{ .seq = seq, .tick = tick, .record = record };
        self.count += 1;
        return true;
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
    /// Host ids that left this client's relevance (a spawn of one is its
    /// coming back).
    gone: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    started: bool = false,
    ack_newest: ?u32 = null,
    ack_mask: u32 = 0,
    /// The newest host tick a snapshot carried, and the clock the others
    /// are drawn at (host ticks).
    newest_tick: u64 = 0,
    render_tick: f64 = 0,
    clock_set: bool = false,
    history: [history_len]Predicted = @splat(.{}),
    pending_position: [3]f32 = .{ 0, 0, 0 },
    pending_velocity: [3]f32 = .{ 0, 0, 0 },
    last_reconciled: ?u64 = null,
    /// Snapshots read whole, oldest first, until someone drains them.
    decoded_log: std.ArrayList(Decoded) = .empty,
    /// Keep `decoded_log` (the harness's stream check); off live.
    log_decoded: bool = false,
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
        };
    }

    pub fn deinit(self: *Client) void {
        self.frames.deinit();
        self.inputs.deinit();
        self.seen.deinit();
        self.gone.deinit(self.allocator);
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

    fn entityMap(self: *Client) replication.EntityMap {
        return .{ .ctx = self, .toLocal = mapToLocal, .toHost = mapToHost };
    }

    /// How a replicated entity is treated here (tests and the status).
    pub fn modeOf(self: *const Client, host_id: Entity) ?Mode {
        const remote = self.remotes.getPtr(host_id) orelse return null;
        return remote.mode;
    }

    /// **One frame**: read what arrived; with `run_tick`, send the frame,
    /// draw the others, run one tick of the own player.
    pub fn frame(self: *Client, session: *Session, local: []const InputFrame, run_tick: bool) error{OutOfMemory}!bool {
        if (!self.started) try self.begin(session);
        try self.receive(session);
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
        try self.updateBubble(session);
        try self.drawOthers(session);
        self.correct(session);
        session.setNetworkFrames(inputs[0 .. @as(usize, @min(self.players, max_players)) * pages], pages);
        // A prop brought to the present gets its velocity once its body exists.
        session.after_physics = .{ .ctx = self, .call = afterPhysicsHook };
        const scripts = session.scripts;
        if (scripts) |runtime| runtime.lag_comp = &self.seen;
        session.ops().step(1) catch {};
        if (scripts) |runtime| runtime.lag_comp = null;
        session.after_physics = null;
        self.writeDown(session);
        self.tick += 1;
        return true;
    }

    /// The scene both sides loaded: every replicated entity is known, the own
    /// player's are predicted, and everything else follows the authority rule.
    fn begin(self: *Client, session: *Session) error{OutOfMemory}!void {
        self.started = true;
        const world = &session.world;
        var all: std.ArrayList(Entity) = .empty;
        defer all.deinit(self.allocator);
        var entities = world.entityIterator();
        while (entities.next()) |entity| try all.append(self.allocator, entity);
        for (all.items) |entity| {
            const owned = sync.ownerSlot(world, entity) == self.local_slot;
            const replicated = world.getComponent(entity, components.Replicated);
            if (replicated) |spec| {
                const layout = self.layouts.get(&session.registry, spec) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn("net: entity {d}'s Replicated names what this engine has not", .{entity});
                        continue;
                    },
                };
                const dynamic = if (world.getComponent(entity, components.RigidBody)) |body| body.motion == .dynamic else false;
                try self.remotes.put(self.allocator, entity, .{ .local = entity, .layout = layout, .mode = if (owned) .owned else .proxy, .dynamic = dynamic, .player = sync.ownerSlot(world, entity) != 0 });
                if (owned) try self.owned.append(self.allocator, entity);
            }
            if (!owned) sync.stripForClient(world, &session.registry, entity, replicated != null);
        }
        std.mem.sort(Entity, self.owned.items, {}, std.sort.asc(Entity));
    }

    fn receive(self: *Client, session: *Session) error{OutOfMemory}!void {
        defer self.stats.relevant = @intCast(@min(self.remotes.count(), std.math.maxInt(u32)));
        while (self.net.nextMessage()) |message| {
            switch (message.kind) {
                .snapshot => try self.readSnapshot(session, message.bytes),
                .spawn => try self.spawn(session, message.bytes),
                .despawn => {
                    if (message.bytes.len < 4) continue;
                    const host_id = std.mem.readInt(u32, message.bytes[0..4], .little);
                    if (message.bytes.len >= 5 and message.bytes[4] == sync.despawn_relevance) {
                        self.leave(session, host_id);
                    } else {
                        _ = self.gone.remove(host_id);
                        self.despawn(session, host_id);
                    }
                },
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

    fn defaultFor(self: *Client, layout: *const Layout) error{OutOfMemory}!*const Record {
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
        var whole = true;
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
            const remote = self.remotes.getPtr(host_id) orelse {
                whole = false;
                self.stats.entries_skipped += 1;
                continue;
            };
            const baseline: *const Record = if (reference == 0) try self.defaultFor(remote.layout) else blk: {
                const found = remote.find(header.seq -% @as(u32, @intCast(@min(reference, std.math.maxInt(u32))))) orelse {
                    whole = false;
                    self.stats.entries_skipped += 1;
                    continue;
                };
                break :blk &found.record;
            };
            var record = replication.decode(self.allocator, &payload, remote.layout, baseline) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    whole = false;
                    self.stats.entries_skipped += 1;
                    continue;
                },
            };
            digest.update(std.mem.asBytes(&host_id));
            const record_digest = record.digest();
            digest.update(std.mem.asBytes(&record_digest));
            if (!remote.insert(self.allocator, header.seq, header.tick, record)) record.deinit(self.allocator);
            entries += 1;
            self.stats.entries_decoded += 1;
        }
        if (whole) {
            self.acknowledge(header.seq);
            if (self.log_decoded) try self.decoded_log.append(self.allocator, .{ .seq = header.seq, .digest = digest.final(), .entries = entries });
        }
        if (header.tick > self.newest_tick) self.newest_tick = header.tick;
        if (!self.clock_set) {
            self.clock_set = true;
            self.render_tick = @as(f64, @floatFromInt(header.tick)) - self.delayTicks();
        }
        // The host's tick `t` is the state after its tick index `t - 1`.
        if (header.tick > 0) {
            self.reconcile(session, header.seq, header.tick - 1);
            self.reconcileProps(session, header.seq, header.tick - 1);
        }
    }

    const Header = struct { seq: u32, tick: u64, applied: ?u64, count: u64 };

    fn readHeader(reader: *quantize.BitReader) quantize.ReadError!Header {
        const seq = std.math.cast(u32, try reader.varint()) orelse return error.Truncated;
        const tick = try reader.varint();
        const applied = try reader.varint();
        const count = try reader.varint();
        if (count > 4096) return error.Truncated;
        return .{ .seq = seq, .tick = tick, .applied = if (applied == 0) null else applied - 1, .count = count };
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

    /// **Everything drawn from the snapshots, at the render clock.**
    fn drawOthers(self: *Client, session: *Session) error{OutOfMemory}!void {
        if (!self.clock_set) return;
        const world = &session.world;
        const cap_ticks = @as(f64, self.options.extrapolation_ms) / (@as(f64, sync.tick_seconds) * 1000);
        const interval: f64 = @floatFromInt(@max(self.options.snapshot_interval, 1));
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.count == 0 or !world.isAlive(remote.local)) continue;
            // Owned entities predict their own Transform/physics, but still take
            // host-authoritative non-transform state (Health, Variables, Animator, etc.).
            if (remote.mode == .owned) {
                const latest = &remote.history[remote.count - 1];
                try replication.apply(world, remote.layout, remote.local, &latest.record, .{
                    .map = self.entityMap(),
                    .skip_transform = true,
                });
                continue;
            }
            if (remote.mode != .proxy) continue;
            // The records around the render clock.
            var before: ?*const Received = null;
            var after: ?*const Received = null;
            for (remote.history[0..remote.count]) |*received| {
                if (@as(f64, @floatFromInt(received.tick)) <= self.render_tick) {
                    before = received;
                } else if (after == null) {
                    after = received;
                }
            }
            var options = replication.ApplyOptions{ .map = self.entityMap() };
            var record: *const Record = undefined;
            var carried_ticks: f64 = 0;
            if (before) |older| {
                record = &older.record;
                if (after) |newer| {
                    options.toward = &newer.record;
                    const older_tick: f64 = @floatFromInt(older.tick);
                    const newer_tick: f64 = @floatFromInt(newer.tick);
                    // Nothing was sent between two records far apart when the
                    // older stood still: it waited, then moved in the last
                    // interval — rather than creeping the whole way.
                    const still = isStill(remote.layout, &older.record);
                    const start = if (still and newer_tick - older_tick > 2 * interval) newer_tick - interval else older_tick;
                    options.blend = @floatCast(std.math.clamp((self.render_tick - start) / (newer_tick - start), 0, 1));
                } else if (remote.layout.velocity != null) {
                    const ahead = @min(self.render_tick - @as(f64, @floatFromInt(older.tick)), cap_ticks);
                    if (ahead > 0.5) carried_ticks = ahead;
                }
            } else record = &after.?.record;
            self.breakIfBroken(session, remote, record);
            try replication.apply(world, remote.layout, remote.local, record, options);
            // Proxy transforms are already driven by snapshots; disable root_motion
            // so the animation pass does not double-move the proxy.
            if (world.getComponentMut(remote.local, components.Animator)) |animator| {
                animator.root_motion = false;
            }
            if (world.getComponentMut(remote.local, components.AnimationLayers)) |stack| {
                for (stack.listMut()) |*layer| layer.root_motion = false;
            }
            if (remote.dynamic) {
                if (world.getComponentMut(remote.local, components.RigidBody)) |body| sync.proxyBody(body);
            }
            const velocity = replication.velocityOf(remote.layout, record);
            const moving = velocity[0] != 0 or velocity[1] != 0 or velocity[2] != 0;
            if (carried_ticks > 0 and moving) {
                self.stats.extrapolated_frames += 1;
                if (world.getComponentMut(remote.local, components.Transform)) |transform| {
                    const along = sync.localDirection(world, remote.local, velocity);
                    const seconds: f32 = @floatCast(carried_ticks * @as(f64, sync.tick_seconds));
                    transform.position += math.vec3(along[0] * seconds, along[1] * seconds, along[2] * seconds);
                }
            }
            self.smooth(world, remote, velocity, carried_ticks > 0 and moving);
        }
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
    /// (`smoothing`). `Stats.snap_max_cm` is the largest such jump;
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
        const offset_before = remote.offset;
        if (remote.target) |was| {
            if (was.carried) {
                const seconds: f32 = @floatCast((self.render_tick - was.render) * @as(f64, sync.tick_seconds));
                const was_along = sync.localDirection(world, remote.local, was.velocity);
                for (&expected, was.at, was_along) |*lane, before, speed| lane.* = before + speed * seconds;
                var jump: [3]f32 = undefined;
                for (&jump, target, expected) |*lane, now, meant| lane.* = now - meant;
                const size = distance(jump, .{ 0, 0, 0 });
                if (size > 0.005) {
                    for (&remote.offset, jump) |*lane, value| lane.* -= value;
                    self.stats.snap_max_cm = @max(self.stats.snap_max_cm, @as(f64, size) * 100);
                } else expected = target;
            }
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
                .proxy => if (nearest < radius and hostAtRest(remote)) try self.promote(session, remote),
                .predicted => {
                    remote.far_ticks = if (nearest > radius * 2) remote.far_ticks + 1 else 0;
                    if (remote.far_ticks > demote_after_ticks and self.atRest(session, remote)) self.demote(world, remote);
                },
                .owned => {},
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
        const here = simulation.getVelocity(remote.local) orelse return true;
        const lanes: [4]f32 = here;
        return lanes[0] * lanes[0] + lanes[1] * lanes[1] + lanes[2] * lanes[2] <= rest_speed * rest_speed;
    }

    /// A prop to the present: its newest record carried forward to this
    /// client's tick, a dynamic body, simulated here from now on.
    fn promote(self: *Client, session: *Session, remote: *Remote) error{OutOfMemory}!void {
        const world = &session.world;
        const before = currentPosition(world, remote.local);
        if (remote.newest()) |newest| {
            try replication.apply(world, remote.layout, remote.local, &newest.record, .{ .map = self.entityMap() });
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

    fn distance(a: [3]f32, b: [3]f32) f32 {
        var squared: f32 = 0;
        for (a, b) |x, y| squared += (x - y) * (x - y);
        return @sqrt(squared);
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
            const moving = simulation.getVelocity(remote.local) orelse continue;
            const at: [4]f32 = position;
            const velocity: [4]f32 = moving;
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
        if (self.measure(session)) |centre| {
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
            const moving = simulation.getVelocity(remote.local) orelse continue;
            const velocity: [4]f32 = moving;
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

    /// This tick's share of what is owed, `rate` of it (the position at most
    /// `step_max`): `step` metres to move by, `speed` to add.
    fn share(owed: *[3]f32, owed_velocity: *[3]f32, rate: f32, step_max: f32, step: *[3]f32, speed: *[3]f32) void {
        var length_squared: f32 = 0;
        for (step, owed.*) |*lane, value| {
            lane.* = value * rate;
            length_squared += lane.* * lane.*;
        }
        const length = @sqrt(length_squared);
        if (length > step_max) {
            for (step) |*lane| lane.* *= step_max / length;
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
        share(&self.pending_position, &self.pending_velocity, self.options.correction_rate, self.options.correction_step_max, &step, &speed);
        for (self.owned.items) |host_id| {
            const remote = self.remotes.getPtr(host_id) orelse continue;
            pay(simulation, remote.local, step, speed);
        }
        var remotes = self.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .predicted) continue;
            var prop_step: [3]f32 = undefined;
            var prop_speed: [3]f32 = undefined;
            share(&remote.pending, &remote.pending_velocity, self.options.correction_rate, self.options.correction_step_max, &prop_step, &prop_speed);
            pay(simulation, remote.local, prop_step, prop_speed);
        }
    }

    fn pay(simulation: anytype, entity: Entity, step: [3]f32, speed: [3]f32) void {
        if (step[0] != 0 or step[1] != 0 or step[2] != 0) _ = simulation.shiftBody(entity, math.vec3(step[0], step[1], step[2]));
        if (speed[0] == 0 and speed[1] == 0 and speed[2] == 0) return;
        const velocity = simulation.getVelocity(entity) orelse return;
        _ = simulation.setVelocity(entity, math.vec3(velocity[0] + speed[0], velocity[1] + speed[1], velocity[2] + speed[2]));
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

    // ─── Spawns ─────────────────────────────────────────────────────────────

    fn spawn(self: *Client, session: *Session, bytes: []const u8) error{OutOfMemory}!void {
        if (bytes.len < 9 or self.remotes.count() >= 4096) return;
        const host_id = std.mem.readInt(u32, bytes[0..4], .little);
        if (self.remotes.contains(host_id)) return;
        const parent_plus = std.mem.readInt(u32, bytes[4..8], .little);
        const name_len: usize = bytes[8];
        if (9 + name_len > bytes.len) return;
        const name = bytes[9 .. 9 + name_len];
        const json = bytes[9 + name_len ..];
        const json_depth = @import("../util/json_depth.zig");
        if (json_depth.exceeds(json, json_depth.max_depth)) return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch {
            log.warn("net: a spawn's components did not parse", .{});
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object or !parsed.value.object.contains("Replicated")) return;

        const world = &session.world;
        // The host's own id when it is free here (a scene entity coming back
        // into relevance takes its old id again), else a new one, mapped.
        const local = if (!world.isAlive(host_id) and host_id != sparse_set.null_entity) blk: {
            world.createEntityWithId(host_id) catch break :blk world.createEntity() catch return error.OutOfMemory;
            break :blk host_id;
        } else world.createEntity() catch return error.OutOfMemory;
        var committed = false;
        defer if (!committed) {
            if (local != host_id) {
                _ = self.to_local.remove(host_id);
                _ = self.to_host.remove(local);
            }
            if (world.isAlive(local)) world.destroyEntity(local);
        };
        if (local != host_id) {
            try self.to_local.put(self.allocator, host_id, local);
            try self.to_host.put(self.allocator, local, host_id);
        }
        if (name.len > 0) world.setName(local, name) catch {};
        if (parent_plus != 0) {
            const parent = self.localOf(parent_plus - 1);
            if (world.isAlive(parent)) world.setParent(local, parent) catch {};
        }
        var fields = parsed.value.object.iterator();
        while (fields.next()) |field| {
            const meta = session.registry.getMetaByName(field.key_ptr.*) orelse continue;
            const pointer = world.ensureComponentByMeta(local, meta) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            var diag = serialization.Diag{ .hold_range = true };
            serialization.applyComponentJsonRegistryDiag(&session.registry, meta, pointer, field.value_ptr.*, &diag) catch {};
        }
        const spec = world.getComponent(local, components.Replicated) orelse return;
        const found = self.layouts.get(&session.registry, spec) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const owned = sync.ownerSlot(world, local) == self.local_slot;
        const dynamic = if (world.getComponent(local, components.RigidBody)) |body| body.motion == .dynamic else false;
        try self.remotes.put(self.allocator, host_id, .{ .local = local, .layout = found, .mode = if (owned) .owned else .proxy, .dynamic = dynamic, .player = sync.ownerSlot(world, local) != 0 });
        if (self.gone.remove(host_id)) self.stats.relevance_enters += 1;
        errdefer {
            if (self.remotes.fetchRemove(host_id)) |entry| {
                var removed = entry.value;
                removed.deinit(self.allocator);
            }
        }
        if (owned) {
            try self.owned.append(self.allocator, host_id);
            std.mem.sort(Entity, self.owned.items, {}, std.sort.asc(Entity));
        }
        committed = true;
        if (!owned) sync.stripForClient(world, &session.registry, local, true);
        var ack: [4]u8 = undefined;
        std.mem.writeInt(u32, &ack, host_id, .little);
        if (self.net.hostPeer()) |host_peer| {
            self.net.send(host_peer.id, .spawn_ack, &ack, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        self.stats.spawns_received += 1;
    }

    /// **An entity left this client's relevance** (`relevance.zig`): it is
    /// still in the match, only too far to matter here. Its copy goes, with
    /// whatever under it is not replicated (a replicated child gets its own
    /// despawn), and it comes back whole — a spawn, then its full state —
    /// when it is near again.
    fn leave(self: *Client, session: *Session, host_id: Entity) void {
        if (!self.remotes.contains(host_id)) return;
        const local = self.localOf(host_id);
        if (session.world.isAlive(local)) self.dropUnreplicated(&session.world, local, 0);
        self.despawn(session, host_id);
        self.stats.despawns_received -= 1;
        self.stats.relevance_leaves += 1;
        self.gone.put(self.allocator, host_id, {}) catch {};
    }

    /// Destroy what under `local` is not a replicated entity here, deepest
    /// first; its replicated children are left (orphaned until their own
    /// despawn arrives, in the same batch).
    fn dropUnreplicated(self: *Client, world: *World, local: Entity, depth: usize) void {
        if (depth >= 64) return;
        var skipped: usize = 0;
        while (true) {
            const children = world.getChildren(local) orelse return;
            if (skipped >= children.len) return;
            const child = children[skipped];
            if (self.remotes.contains(self.to_host.get(child) orelse child)) {
                skipped += 1;
                continue;
            }
            self.dropUnreplicated(world, child, depth + 1);
            world.destroyEntity(child);
        }
    }

    fn despawn(self: *Client, session: *Session, host_id: Entity) void {
        var removed = self.remotes.fetchRemove(host_id) orelse return;
        removed.value.deinit(self.allocator);
        if (std.mem.indexOfScalar(Entity, self.owned.items, host_id)) |at| _ = self.owned.orderedRemove(at);
        const local = self.localOf(host_id);
        if (session.world.isAlive(local)) session.world.destroyEntity(local);
        _ = self.to_local.remove(host_id);
        _ = self.to_host.remove(local);
        self.stats.despawns_received += 1;
    }
};
