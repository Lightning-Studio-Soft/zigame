//! **One peer's netcode, driven a frame at a time** (docs/NETWORKING.md): the
//! sync model (`lockstep.zig`, `rollback.zig` or `state_sync.zig`), the state saves a rollback
//! restores from, and the one frame loop both the simulated harness
//! (`sim_harness.zig`) and a live session (`live.zig`) run — the same code,
//! so what the harness verified is what a game ships.
//!
//! A frame: hand the model the local slot's frame, take what the session
//! delivered, roll back and re-simulate if a guess was wrong (rollback),
//! exchange digests, then run one tick if the model allows it — or stall,
//! or wait. The Session's ticks take their input from the frames
//! (`Session.setNetworkInputs`), never from the keyboard directly.
//!
//! **The lockstep tick rate** (`project.json` → `net.tick_rate`,
//! docs/NETWORKING.md): at 30 Hz a lockstep tick is two fixed steps. Its first
//! frame sends this slot's frame and takes everyone's; the frame after steps
//! the game again on the same frames, so the game still moves every 60 Hz
//! frame while half the frames and digests cross the wire. The rate is read
//! from the project at the first frame — every peer opened the same files,
//! and the game identity covers them — so no caller can disagree with the
//! game. Every tick count this driver answers (`nextTick`, `stats().ticks`,
//! `done`) is in fixed steps, whatever the rate.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const session_mod = @import("session.zig");
const lockstep_mod = @import("lockstep.zig");
const rollback_mod = @import("rollback.zig");
const input_frame_mod = @import("input_frame.zig");
const state_snapshot = @import("state_snapshot.zig");
const state_sync = @import("state_sync.zig");
const net_settings = @import("../project/net_settings.zig");
const placed = @import("../effects/placed.zig");
const screen_ops = @import("../ops/screen_ops.zig");
const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const NetSession = session_mod.NetSession;
const Lockstep = lockstep_mod.Lockstep;
const Rollback = rollback_mod.Rollback;
const InputFrame = input_frame_mod.InputFrame;
const StateSnapshot = state_snapshot.StateSnapshot;
const Saves = rollback_mod.SaveRing(*StateSnapshot);

/// The sync models (`session.Model`: the hello names one, docs/NETWORKING.md → "Sessions").
pub const Model = session_mod.Model;
pub const Desync = lockstep_mod.Desync;
pub const max_players = lockstep_mod.max_players;
/// The pings a lockstep match keeps up, in milliseconds: every tick's input
/// already proves the link alive (any packet resets the timeout), and the
/// delay was chosen from the round trip before the start, so a ping a second
/// is plenty — the lobby's 250 ms cost about 100 bytes a second a link.
pub const lockstep_keepalive_ms: u64 = 1000;

/// What the model did so far, the two models' numbers in one shape.
pub const Stats = struct {
    /// Fixed (60 Hz) steps simulated.
    ticks: u64 = 0,
    /// Lockstep: its own ticks a second (`net.tick_rate`), and the ticks it
    /// took (`ticks` divided by the steps a tick lasts).
    tick_rate: u32 = net_settings.default_tick_rate,
    net_ticks: u64 = 0,
    /// Lockstep: frames its input messages carried, every link together.
    frames_sent: u64 = 0,
    stalls: u64 = 0,
    waits: u64 = 0,
    rollbacks: u64 = 0,
    resimulated: u64 = 0,
    deepest: u32 = 0,
    predicted: u64 = 0,
    late_frames: u64 = 0,
    delay: u32 = 0,
    digests_compared: u64 = 0,
    input_messages_sent: u64 = 0,
    input_messages_received: u64 = 0,
    /// The saves (rollback): their size and cost.
    snapshot_bytes: usize = 0,
    saves: u64 = 0,
    save_us_max: u64 = 0,
    save_us_total: u64 = 0,
    restores: u64 = 0,
    restore_us_max: u64 = 0,
    /// Script values the last save could not carry.
    warnings: u32 = 0,
    /// State sync's own numbers (the host's or a client's).
    sync: state_sync.Stats = .{},
};

/// One end of a state-sync match.
const Sync = union(enum) {
    host: state_sync.Host,
    client: state_sync.Client,
};

const Which = union(Model) {
    lockstep: Lockstep,
    rollback: Rollback,
    state_sync: Sync,
};

/// What `init` was asked for lockstep, kept for the first frame: the tick
/// rate is the project's, and the delay and the digest interval are counted
/// in its ticks.
const LockstepSetup = struct {
    configured: bool = false,
    /// In lockstep ticks; null picks one from the link.
    delay: ?u32 = null,
    latency_ms: u32 = 0,
    jitter_ms: u32 = 0,
    hops: u32 = 1,
    /// In fixed steps (0: the default, a second).
    digest_interval: u32 = 0,
    local_slot: u8 = 0,
};

pub const Driver = struct {
    allocator: Allocator,
    io: std.Io,
    which: Which,
    players: u8,
    /// The lockstep tick rate to run at, or null for the project's
    /// `net.tick_rate` (read at the first frame). `sim_harness`'s override,
    /// so one build measures both rates.
    tick_rate: ?u32 = null,
    /// Lockstep: fixed steps one of its ticks lasts (2 at 30 Hz).
    steps_per_tick: u32 = 1,
    /// Lockstep: steps of the current tick run so far; 0 at a tick's start.
    step_phase: u32 = 0,
    /// Lockstep and rollback: every button pressed in a frame since a frame
    /// last went out, so a tap between two of lockstep's slower ticks, or in a
    /// frame the match waits in, still reaches the game.
    pressed_since: input_frame_mod.Frames(1) = .{},
    /// The match's frames: their shape, the map's at the first frame
    /// (`shapeFrames`), and the driver's own buffers of them.
    shape: ?input_frame_mod.Shape = null,
    sent: input_frame_mod.Frames(1) = .{},
    inputs: input_frame_mod.Frames(max_players) = .{},
    lockstep_setup: LockstepSetup = .{},
    /// `NetSession.match_luck`.
    luck: u32 = 0,
    saves: Saves = .{},
    saves_taken: u64 = 0,
    save_us_max: u64 = 0,
    save_us_total: u64 = 0,
    restores: u64 = 0,
    restore_us_max: u64 = 0,
    snapshot_bytes: usize = 0,
    warnings: u32 = 0,
    refusal_buffer: [state_snapshot.refusal_len]u8 = undefined,
    refusal_len: usize = 0,

    /// `delay` null: lockstep picks `Lockstep.delayFor` from `latency_ms` and
    /// `jitter_ms`; rollback follows the measured RTT; state sync's host
    /// starts once it holds `state_sync.Host.bufferFor` ticks of each client's frames.
    pub fn init(allocator: Allocator, io: std.Io, net: *NetSession, model: Model, local_slot: u8, players: u8, delay: ?u32, latency_ms: u32, jitter_ms: u32, digest_interval: u32) error{OutOfMemory}!Driver {
        return initWith(allocator, io, net, model, local_slot, players, delay, latency_ms, jitter_ms, digest_interval, .{});
    }

    /// `init` with state sync's knobs (`delay`, when given, is its input delay).
    pub fn initWith(allocator: Allocator, io: std.Io, net: *NetSession, model: Model, local_slot: u8, players: u8, delay: ?u32, latency_ms: u32, jitter_ms: u32, digest_interval: u32, sync_options: state_sync.Options) error{OutOfMemory}!Driver {
        const hops = Lockstep.hopsFor(players);
        var options = sync_options;
        if (delay) |ticks| options.input_delay = ticks;
        if (model == .lockstep) net.keepalive_ms = @max(net.keepalive_ms, lockstep_keepalive_ms);
        return .{
            .allocator = allocator,
            .io = io,
            .players = players,
            .luck = net.match_luck,
            .lockstep_setup = .{ .delay = delay, .latency_ms = latency_ms, .jitter_ms = jitter_ms, .hops = hops, .digest_interval = digest_interval, .local_slot = local_slot },
            .which = switch (model) {
                .lockstep => .{ .lockstep = Lockstep.init(allocator, net, local_slot, players, delay orelse Lockstep.delayFor(latency_ms, jitter_ms, hops, 2), digest_interval) },
                .rollback => .{ .rollback = Rollback.init(allocator, net, local_slot, players, delay, digest_interval) },
                .state_sync => .{ .state_sync = if (net.role == .host)
                    .{ .host = try state_sync.Host.init(allocator, net, local_slot, players, options, latency_ms, jitter_ms) }
                else
                    .{ .client = state_sync.Client.init(allocator, net, local_slot, players, options) } },
            },
        };
    }

    /// Release the saves (`session` is the one they were taken from).
    pub fn deinit(self: *Driver, session: *Session) void {
        for (self.saves.all()) |*save| {
            if (save.*) |snapshot| snapshot.destroy(session);
            save.* = null;
        }
        if (session.audio) |sound| sound.endMatch();
        session.actions.luck = null;
        if (self.which == .rollback) state_snapshot.end(session);
        self.pressed_since.deinit();
        self.sent.deinit();
        self.inputs.deinit();
        switch (self.which) {
            .lockstep => |*model| model.deinit(),
            .rollback => |*model| model.deinit(),
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| sync_host.deinit(),
                .client => |*sync_client| {
                    placed.forgetHost(&session.effects, &session.world);
                    sync_client.deinit(session);
                },
            },
        }
        self.* = undefined;
    }

    pub fn syncModel(self: *const Driver) Model {
        return std.meta.activeTag(self.which);
    }

    /// The next fixed step to simulate (in lockstep at 30 Hz, a tick is two).
    pub fn nextTick(self: *const Driver) u64 {
        return switch (self.which) {
            .lockstep => |*step| if (self.step_phase == 0)
                step.tick * self.steps_per_tick
            else
                (step.tick - 1) * self.steps_per_tick + self.step_phase,
            .rollback => |*roll| roll.tick,
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| sync_host.tick,
                .client => |*sync_client| sync_client.tick,
            },
        };
    }

    /// **The digest at the start of `tick`, for somebody to hold beside another
    /// machine's**; null while it is not certain, or no longer known. In
    /// rollback the newest states stand on guesses about frames still on their
    /// way, so it is the save's, and only once every player's frames before
    /// `tick` are in and played: the one the desync check compares. In the
    /// other models, and in a match that had a tick it could not save (its
    /// guesses stand), the state counts as it is, at `tick` itself.
    pub fn settledDigest(self: *const Driver, session: *const Session, tick: u64) ?u64 {
        switch (self.which) {
            .rollback => |*roll| if (self.refusal_len == 0) {
                if (roll.pending_rollback != null or roll.minConfirmed() < tick) return null;
                const save = self.saves.get(tick) orelse return null;
                return save.digest;
            },
            else => {},
        }
        return if (self.nextTick() == tick) session.stateDigest() else null;
    }

    /// State sync's host, if this is one.
    pub fn syncHost(self: *Driver) ?*state_sync.Host {
        return switch (self.which) {
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| sync_host,
                .client => null,
            },
            else => null,
        };
    }

    /// State sync's client, if this is one.
    pub fn syncClient(self: *Driver) ?*state_sync.Client {
        return switch (self.which) {
            .state_sync => |*end| switch (end.*) {
                .host => null,
                .client => |*sync_client| sync_client,
            },
            else => null,
        };
    }

    /// The frames the last tick ran on, one per slot from 1, each
    /// `inputPages` pages (state sync's host: what a replay of the match
    /// re-runs); empty otherwise.
    pub fn lastInputs(self: *Driver) []const InputFrame {
        const sync_host = self.syncHost() orelse return &.{};
        return sync_host.applied.run(0, sync_host.players);
    }

    /// Pages of the match's frames (1 until the first frame).
    pub fn inputPages(self: *const Driver) usize {
        return self.inputs.pages;
    }

    pub fn desync(self: *const Driver) ?Desync {
        return switch (self.which) {
            .lockstep => |*step| step.desync,
            .rollback => |*roll| roll.desync,
            .state_sync => null,
        };
    }

    pub fn stats(self: *const Driver) Stats {
        var out: Stats = switch (self.which) {
            .lockstep => |*step| .{
                .ticks = self.nextTick(),
                .tick_rate = net_settings.step_rate / self.steps_per_tick,
                .net_ticks = step.stats.ticks,
                .frames_sent = step.stats.frames_sent,
                .stalls = step.stats.stalls,
                .delay = step.delay,
                .digests_compared = step.stats.digests_compared,
                .input_messages_sent = step.stats.input_messages_sent,
                .input_messages_received = step.stats.input_messages_received,
            },
            .rollback => |*roll| .{
                .ticks = roll.stats.ticks,
                .waits = roll.stats.waits,
                .rollbacks = roll.stats.rollbacks,
                .resimulated = roll.stats.resimulated,
                .deepest = roll.stats.deepest,
                .predicted = roll.stats.predicted,
                .late_frames = roll.stats.late_frames,
                .delay = roll.stats.delay,
                .digests_compared = roll.stats.digests_compared,
                .input_messages_sent = roll.stats.input_messages_sent,
                .input_messages_received = roll.stats.input_messages_received,
            },
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| .{ .ticks = sync_host.tick, .delay = sync_host.stats.input_delay, .late_frames = sync_host.stats.late_inputs, .sync = sync_host.stats },
                .client => |*sync_client| .{ .ticks = sync_client.tick, .sync = sync_client.stats },
            },
        };
        out.snapshot_bytes = self.snapshot_bytes;
        out.saves = self.saves_taken;
        out.save_us_max = self.save_us_max;
        out.save_us_total = self.save_us_total;
        out.restores = self.restores;
        out.restore_us_max = self.restore_us_max;
        out.warnings = self.warnings;
        return out;
    }

    /// Whether every tick before `ticks` is run and, in rollback, confirmed
    /// from every slot with nothing left to roll back.
    pub fn done(self: *const Driver, ticks: u64) bool {
        return switch (self.which) {
            .lockstep => self.nextTick() >= ticks,
            .rollback => |*roll| roll.tick >= ticks and roll.minConfirmed() >= ticks and roll.pending_rollback == null,
            .state_sync => self.nextTick() >= ticks,
        };
    }

    /// Take the messages still in the session (digests that landed late).
    pub fn drain(self: *Driver, session: *Session) error{OutOfMemory}!void {
        const result = switch (self.which) {
            .lockstep => |*step| step.update(),
            .rollback => |*roll| roll.update(),
            // A client reads its messages in `frame` (they touch its world).
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| return sync_host.drain(session),
                .client => return,
            },
        };
        result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    /// **One 60 Hz frame.** `local` is what this machine's slot presses now;
    /// with `run_tick` false the frame keeps the wire and the bookkeeping
    /// going and simulates nothing (a picture between two ticks, the run is
    /// over, or the game is paused), and `local` is not read.
    /// Answers whether a fixed step was simulated. A frame of one page: a
    /// map of more actions plays through `frameWith`.
    pub fn frame(self: *Driver, session: *Session, local: InputFrame, run_tick: bool) error{OutOfMemory}!bool {
        return self.frameWith(session, &.{local}, run_tick);
    }

    /// `frame` with what this slot presses as the frame's pages
    /// (`Session.captureInputPages`); pages past the match's are not sent,
    /// and those it lacks are empty.
    pub fn frameWith(self: *Driver, session: *Session, local: []const InputFrame, run_tick: bool) error{OutOfMemory}!bool {
        const players: usize = self.players;
        // Every machine runs the same game here, so no player's screen changes it alone.
        session.screen_state.is_shared = self.which != .state_sync;
        if (self.which == .lockstep) self.configureLockstep(session);
        try self.shapeFrames(session);
        const pages = self.inputs.pages;
        switch (self.which) {
            .lockstep => |*step| {
                if (run_tick) self.notePressed(local);
                // A frame goes out in a tick's first step.
                if (self.step_phase == 0) try self.submit(step, local, run_tick);
                step.update() catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                if (!run_tick) return false;
                if (self.step_phase == 0) {
                    const inputs = self.inputs.run(0, max_players);
                    const tick = step.tick;
                    if (!step.takeInputs(inputs)) return false;
                    step.noteDigest(tick, session.stateDigest()) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                    session.setNetworkFrames(inputs[0 .. players * pages], pages);
                }
                // The tick's later steps run on the frames it took.
                stepAs(session, (step.tick - 1) * self.steps_per_tick + self.step_phase);
                self.step_phase = (self.step_phase + 1) % self.steps_per_tick;
                return true;
            },
            .rollback => |*roll| {
                if (run_tick) self.notePressed(local);
                try self.submit(roll, local, run_tick);
                roll.update() catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                const plan = roll.plan();
                const inputs = self.inputs.run(0, max_players);
                if (plan.rollback_to) |tick| {
                    if (self.saves.get(tick)) |save| {
                        const before = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                        const devices = session.keepDevices();
                        defer if (devices) |*now| session.putDevicesBack(now);
                        save.restore(session) catch {};
                        self.noteRestore(before);
                        roll.beginRollback(tick);
                        session.actions.wentBack(tick);
                        if (session.audio) |sound| sound.goBack(tick, &session.world);
                        defer if (session.audio) |sound| sound.caughtUp();
                        session.resimulating = true;
                        defer session.resimulating = false;
                        var again = tick;
                        while (again < roll.tick) : (again += 1) {
                            roll.inputsFor(again, inputs);
                            try self.saveState(session, again);
                            session.setNetworkFrames(inputs[0 .. players * pages], pages);
                            if (session.audio) |sound| sound.beginTick(again);
                            stepAs(session, again);
                            roll.resimulated();
                        }
                    } else {
                        // The save is gone (older than the ring): unrecoverable.
                        roll.stats.late_frames += 1;
                        roll.pending_rollback = null;
                    }
                }
                roll.exchangeDigests() catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                if (!run_tick) return false;
                if (plan.wait) {
                    roll.noteWait();
                    return false;
                }
                const tick = roll.tick;
                roll.inputsFor(tick, inputs);
                try self.saveState(session, tick);
                session.setNetworkFrames(inputs[0 .. players * pages], pages);
                if (session.audio) |sound| sound.beginTick(tick);
                stepAs(session, tick);
                roll.advanced();
                return true;
            },
            .state_sync => |*end| return switch (end.*) {
                .host => |*sync_host| sync_host.frame(session, local, run_tick),
                .client => |*sync_client| {
                    if (run_tick) self.keepClientAhead(sync_client);
                    return sync_client.frame(session, local, run_tick);
                },
            },
        }
    }

    /// One fixed step, numbered as every machine of the match numbers it (what
    /// a handler reads as the tick its action was started in).
    fn stepAs(session: *Session, tick: u64) void {
        session.actions.tick = tick;
        defer session.actions.tick = null;
        defer if (session.audio) |sound| sound.endTick(&session.world);
        session.ops().step(1) catch {};
        if (session.play_state != .stopped) return;
        // It loaded another scene. A game goes on there from its first tick, at
        // full speed and with the screens it starts with: its program would say
        // so after the frame, some ticks later here perhaps than elsewhere. An
        // editor waits there for Play.
        if (screen_ops.isGame(session)) session.resumeGameAfterLoad() else session.time_scale = 1;
    }

    fn notePressed(self: *Driver, local: []const InputFrame) void {
        const pressed = self.pressed_since.at(0);
        const kept = @min(local.len, pressed.len);
        for (pressed[0..kept], local[0..kept]) |*since, page| since.buttons |= page.buttons;
    }

    /// **What this slot presses goes out for `tick + delay`**, with every
    /// button pressed since a frame last went out. One frame is one tick's: a
    /// picture between two has nothing new, and only sends again what the
    /// others have not said they got.
    fn submit(self: *Driver, model: anytype, local: []const InputFrame, run_tick: bool) error{OutOfMemory}!void {
        if (!run_tick) {
            model.send_due = true;
            return;
        }
        const sent = self.sent.at(0);
        const pressed = self.pressed_since.at(0);
        const kept = @min(local.len, sent.len);
        @memset(sent, .{});
        @memcpy(sent[0..kept], local[0..kept]);
        for (sent, pressed) |*page, since| page.buttons |= since.buttons;
        const filled = model.local_filled;
        model.submitLocal(sent) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        if (model.local_filled != filled) @memset(pressed, .{});
    }

    /// **The match's frames, at its first frame**: the shape of this side's
    /// map (the game id makes it every side's), as much of it as the network
    /// carries (`input_frame.max_pages`); the model and the driver's buffers
    /// make room for its pages, once. An ordinary game's is one page, kept
    /// in place.
    fn shapeFrames(self: *Driver, session: *Session) error{OutOfMemory}!void {
        if (self.shape != null) return;
        // Every machine counts the match's actions from its first tick, and
        // rolls the same for each.
        session.actions.reset();
        session.actions.luck = self.luck;
        if (self.which == .rollback) try state_snapshot.begin(session);
        const whole = input_frame_mod.Shape.of(&session.input_map);
        const shape = whole.network();
        if (!std.meta.eql(whole, shape)) {
            log.warn("net: the input map has {d} digital and {d} axis actions; a network frame carries the first {d} and {d}, the rest play on this machine alone", .{ whole.buttons, whole.axes, shape.buttons, shape.axes });
        }
        self.shape = shape;
        const pages = shape.pages();
        try self.pressed_since.widen(self.allocator, pages);
        try self.sent.widen(self.allocator, pages);
        try self.inputs.widen(self.allocator, pages);
        switch (self.which) {
            .lockstep => |*step| try step.widen(shape),
            .rollback => |*roll| try roll.widen(shape),
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| try sync_host.widen(shape),
                .client => |*sync_client| try sync_client.widen(shape),
            },
        }
    }

    /// **A state-sync client behind the host's clock** (it joined a match
    /// already running: drop-in, and every join to a dedicated server)
    /// moves its tick to where the host will be when its next frame lands:
    /// the newest snapshot's tick, plus the round trip and the host's input
    /// buffer. One tick numbering (client tick k is applied at host tick k),
    /// so without it a late joiner's frames are older than every tick the
    /// host runs and never move its player. A client on time always runs
    /// ahead of the snapshots it reads, so it is never moved.
    fn keepClientAhead(self: *Driver, client: *state_sync.Client) void {
        if (client.newest_tick == 0 or client.tick > client.newest_tick) return;
        const rtt_ms: f64 = @max(client.net.worstRttMs(), 0);
        const rtt_ticks: u64 = @intFromFloat(@ceil(rtt_ms * 60.0 / 1000.0));
        const target = client.newest_tick + rtt_ticks + state_sync.Host.bufferFor(self.lockstep_setup.jitter_ms);
        // The skipped ticks held nothing (the frames the input message
        // repeats from before the jump).
        var tick = @max(client.tick, target -| state_sync.frame_ring);
        while (tick < target) : (tick += 1) @memset(client.frames.at(@intCast(tick % state_sync.frame_ring)), 0);
        log.info("net: joined a match at host tick {d}: this client's clock moves from tick {d} to {d}", .{ client.newest_tick, client.tick, target });
        client.tick = target;
    }

    /// **Lockstep's tick rate, at the first frame**: the override, else the
    /// project's `net.tick_rate`. Below 60 Hz the model is made again with
    /// the delay and the digest interval in its own ticks — nothing has been
    /// sent or taken yet, so no peer saw the first one.
    fn configureLockstep(self: *Driver, session: *Session) void {
        const setup = &self.lockstep_setup;
        if (setup.configured) return;
        setup.configured = true;
        const settings = net_settings.Settings{ .tick_rate = self.tick_rate orelse session.project.manifest().netSettings().tick_rate };
        settings.validate() catch return;
        const steps = settings.stepsPerTick();
        if (steps == 1) return;
        self.steps_per_tick = steps;
        const step = &self.which.lockstep;
        const delay = setup.delay orelse Lockstep.delayForRate(setup.latency_ms, setup.jitter_ms, setup.hops, 2, steps);
        const net = step.session;
        step.deinit();
        step.* = Lockstep.init(self.allocator, net, setup.local_slot, self.players, delay, intervalTicks(setup.digest_interval, steps));
    }

    /// Save the state at the start of `tick` into the ring, timing it, and
    /// record its digest with the model.
    fn saveState(self: *Driver, session: *Session, tick: u64) error{OutOfMemory}!void {
        const before = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const snapshot = StateSnapshot.capture(self.allocator, session) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PhysicsInTheScene => return self.sayWhyNot(session, tick),
            error.SceneChangePending, error.ScriptRunning => return,
        };
        const took: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .awake).nanoseconds - before, std.time.ns_per_us));
        self.saves_taken += 1;
        self.save_us_total += took;
        self.save_us_max = @max(self.save_us_max, took);
        self.snapshot_bytes = snapshot.bytes();
        self.warnings = @intCast(@min(snapshot.warnings().len, std.math.maxInt(u32)));
        if (self.saves.put(tick, snapshot)) |old| old.destroy(session);
        self.which.rollback.recordDigest(tick, snapshot.digest);
    }

    /// This tick cannot be come back to: said once in the log, and in the
    /// match's status from here on.
    fn sayWhyNot(self: *Driver, session: *Session, tick: u64) void {
        if (self.refusal_len > 0) return;
        const why = state_snapshot.physicsRefusal(session, &self.refusal_buffer) orelse return;
        self.refusal_len = why.len;
        log.err("net: tick {d} of the rollback match cannot be saved, so a guess made in it stands: {s}", .{ tick, why });
    }

    /// What of a state-sync game its host cannot keep apart; null while all of
    /// it fits, on a client and in the other models.
    pub fn leftOver(self: *const Driver) ?[]const u8 {
        return switch (self.which) {
            .state_sync => |*end| switch (end.*) {
                .host => |*sync_host| sync_host.leftOver(),
                .client => null,
            },
            else => null,
        };
    }

    /// Why a tick of this rollback match could not be saved, or "" while
    /// every one was.
    pub fn refusal(self: *const Driver) []const u8 {
        return self.refusal_buffer[0..self.refusal_len];
    }

    /// A digest interval in fixed steps as lockstep ticks of `steps` steps
    /// (0, the default, is a second), never below one.
    fn intervalTicks(interval_steps: u32, steps: u32) u32 {
        const wanted = if (interval_steps == 0) lockstep_mod.default_digest_interval else interval_steps;
        return @max(1, (wanted + steps - 1) / steps);
    }

    fn noteRestore(self: *Driver, before_ns: i96) void {
        const took: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .awake).nanoseconds - before_ns, std.time.ns_per_us));
        self.restores += 1;
        self.restore_us_max = @max(self.restore_us_max, took);
    }
};

test {
    _ = @import("tick_rate_tests.zig");
    _ = @import("server_late_join_tests.zig");
    _ = @import("server.zig");
    _ = @import("bot.zig");
}
