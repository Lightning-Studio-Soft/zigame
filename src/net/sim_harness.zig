//! **The simulated network in the harness** (docs/NETWORKING.md → "Verifying
//! netcode"): N Sessions, each its own World on the same project, wired
//! through one `SimNetwork` with the latency, jitter, loss, duplication and
//! reordering asked for, driven tick by tick on the simulated clock with
//! scripted, seeded inputs per slot — in lockstep, rollback or state sync. The report
//! says whether every digest the peers exchanged agreed, where they first
//! disagreed if not, how often each peer rolled back or stalled, and what
//! went over the wire. This is how the agent verifies netcode with no second
//! machine, and what the Phase 21 gate runs (`gate21_tests.zig`).
//!
//! Ten simulated minutes cost the ticks, not the minutes: the clock is the
//! network's, and nothing here waits on anything.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const bot = @import("bot.zig");
const sim_network = @import("sim_network.zig");
const session_mod = @import("session.zig");
const lockstep_mod = @import("lockstep.zig");
const input_frame_mod = @import("input_frame.zig");
const game_id_mod = @import("game_id.zig");
const driver_mod = @import("driver.zig");
const state_sync = @import("state_sync.zig");
const shot_log = @import("shot_log.zig");
const state_sync_host = @import("state_sync_host.zig");
const host_actions = @import("host_actions.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const SimNetwork = sim_network.SimNetwork;
const NetSession = session_mod.NetSession;
const InputFrame = input_frame_mod.InputFrame;
const Driver = driver_mod.Driver;

pub const Model = driver_mod.Model;

pub const Options = struct {
    peers: u8 = 2,
    model: Model = .lockstep,
    conditions: sim_network.Conditions = .{},
    /// Ticks to simulate (60 a second).
    ticks: u64 = 3600,
    /// State sync with `net.fair_hits`: the host's last judged blows to list.
    shots: usize = 0,
    /// Seeds the network's randomness and every slot's input script.
    seed: u64 = 1,
    digest_interval: u32 = lockstep_mod.default_digest_interval,
    /// Lockstep: null picks `Lockstep.delayFor` from the conditions.
    /// Rollback: null follows the measured RTT.
    input_delay: ?u32 = null,
    /// Probability per tick that a slot changes what it presses.
    input_rate: f32 = 0.1,
    /// Project-relative scene; empty is the project's default.
    scene: []const u8 = "",
    /// Simulated milliseconds a rollback run may spend settling at the end
    /// (the last frames landing, the last rollbacks) before it is a failure.
    settle_ms: u64 = 10_000,
    /// Player slots in the match; 0 is one per peer. State sync: the slots
    /// past the peers are nobody's (the game's bots play them).
    players: u8 = 0,
    /// State sync: the host's own slot presses nothing (a bot plays it).
    host_idle: bool = false,
    /// State sync: re-run the frames the host applied in a fresh Session and
    /// compare the state digest after every tick.
    verify_replay: bool = false,
    /// State sync's knobs.
    sync: state_sync.Options = .{},
    /// Lockstep: its ticks a second, overriding the project's `net.tick_rate`
    /// (null reads the project) — how one build measures both rates.
    tick_rate: ?u32 = null,
    /// Trust and native-code policy inherited from the calling Session (D30 (7)).
    session_options: Session.OpenOptions = .{},
    /// State sync, tests: chooses a peer's frame instead of its input script
    /// (a scripted shot), looking at that peer's own world.
    drive: ?Drive = null,
    /// State sync, tests: called after every frame of every peer, to look at
    /// its world (what a client has).
    watch: ?Watch = null,
};

/// A test's hand on a peer's keys: the frame for `slot`'s next `tick`, or
/// null for its input script's.
pub const Drive = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame,
};

/// A test's look at a peer after its frame (`tick`: the ticks it has run).
pub const Watch = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void,
};

pub const PeerReport = struct {
    slot: u8,
    /// Fixed (60 Hz) steps simulated.
    ticks: u64,
    /// Lockstep: its ticks a second, and the frames its input messages
    /// carried (every link together).
    tick_rate: u32 = 60,
    frames_sent: u64 = 0,
    /// Input messages sent (lockstep: one a tick to each link, more while
    /// stalled).
    input_messages_sent: u64 = 0,
    stalls: u64,
    waits: u64,
    rollbacks: u64,
    resimulated: u64,
    deepest: u32,
    predicted: u64,
    late_frames: u64,
    delay: u32,
    digests_compared: u64,
    packets_sent: u64,
    packets_received: u64,
    bytes_sent: u64,
    bytes_received: u64,
    /// What `bytes_sent` was (docs/NETWORKING.md → "Bandwidth"), adding up to
    /// it: the input frames' bodies, the packet and message headers, pings and
    /// pongs, state digests, everything else.
    input_bytes: u64 = 0,
    header_bytes: u64 = 0,
    ping_bytes: u64 = 0,
    digest_bytes: u64 = 0,
    other_bytes: u64 = 0,
    /// Of `other_bytes`: what this peer's player started, on its way to the
    /// host (`actions.zig`).
    action_bytes: u64 = 0,
    /// Of `other_bytes`: the cues the host sent, and their names (`cues.zig`).
    cue_bytes: u64 = 0,
    /// Packets that carried nothing but an ack.
    ack_only_packets: u64 = 0,
    /// Bytes this peer sent a simulated second.
    bytes_sent_per_second: f64 = 0,
    rtt_ms: f32,
    final_digest: u64,
    final_tick: u64,
    /// The last state save's size, and how long saves and restores took.
    snapshot_bytes: usize,
    saves: u64,
    save_us_max: u64,
    save_us_total: u64,
    restores: u64,
    restore_us_max: u64,
    /// What the scripts' half of the save could not carry.
    warnings: u32,
    // ── state sync ──
    /// The host: frames a client's slot needed that had not arrived.
    late_inputs: u64 = 0,
    /// The host: snapshots sent (to every client) and entity entries in them.
    snapshots_sent: u64 = 0,
    entries_sent: u64 = 0,
    /// A client: snapshots received, and entity states rebuilt from them.
    snapshots_received: u64 = 0,
    entries_decoded: u64 = 0,
    /// A client: snapshots read whole and compared with what the host sent,
    /// and the ones that differed (the stream check).
    snapshots_checked: u64 = 0,
    entries_mismatched: u64 = 0,
    /// A client: corrections of its own player (how many, largest, mean, cm)
    /// and the largest of any one part.
    corrections: u64 = 0,
    correction_max_cm: f64 = 0,
    /// The client tick the largest correction was about.
    correction_max_tick: u64 = 0,
    correction_mean_cm: f64 = 0,
    part_correction_max_cm: f64 = 0,
    /// A client: how far behind the newest snapshot it drew the others (mean,
    /// ms), frames it carried one forward, the largest unexplained jump (cm).
    interpolation_ms: f64 = 0,
    extrapolated_frames: u64 = 0,
    pop_max_cm: f64 = 0,
    /// A client: the largest jump fresher data asked of an entity, smoothed
    /// away over a few frames instead of drawn (cm).
    snap_max_cm: f64 = 0,
    /// Bytes this peer received a simulated second.
    bytes_received_per_second: f64 = 0,
    /// Replicated entities spawned and despawned (the host: sent to each
    /// client; a client: received).
    spawns: u64 = 0,
    despawns: u64 = 0,
    /// A client: props it brought to the present near its player, and their
    /// largest correction, cm.
    promotions: u64 = 0,
    prop_correction_max_cm: f64 = 0,
    /// Relevance (`relevance.zig`): replicated entities a client has (the
    /// host: the mean over its clients and the most any has, at the end),
    /// and entities that left a client's relevance and came back.
    relevant: u32 = 0,
    relevant_max: u32 = 0,
    relevance_leaves: u64 = 0,
    relevance_enters: u64 = 0,
    /// The host: lag-compensated queries that looked into the past, and how
    /// many a simulated second.
    rewinds: u64 = 0,
    rewinds_per_second: f64 = 0,
    /// The host, with `net.fair_hits`: how its clients' blows came out.
    hits: shot_log.Tally = .{},
    /// Predicted actions (docs/NETWORKING.md → "Predicted actions"): what this
    /// peer's player started, what was refused here before anyone else heard
    /// of it, and what the host confirmed and refused (the host: of every
    /// client's).
    actions_started: u64 = 0,
    actions_turned_down: u64 = 0,
    actions_confirmed: u64 = 0,
    actions_refused: u64 = 0,
    /// The host: run later than the tick they were started in, and the most
    /// ticks one was.
    actions_late: u64 = 0,
    actions_late_max: u32 = 0,
    /// A client: started and neither confirmed nor refused when the run ended.
    actions_open: u64 = 0,
    /// Cues (docs/NETWORKING.md → "Cues"): what this peer's own game played,
    /// and the host's played here. A client: the host's copies of its own,
    /// which it did not play again, and those that came too late. The host:
    /// those one of its clients was never sent, for there were too many at once.
    cues_played: u64 = 0,
    cues_shown: u64 = 0,
    cues_matched: u64 = 0,
    cues_late: u64 = 0,
    cues_dropped: u64 = 0,
};

pub const Report = struct {
    model: Model,
    peers: []PeerReport,
    /// Fixed (60 Hz) steps the run was asked for.
    ticks: u64,
    /// Lockstep: the ticks a second it ran at (`net.tick_rate`); 60 otherwise.
    tick_rate: u32 = 60,
    /// The peers' own digest exchanges that agreed.
    digests_compared: u64,
    /// The first disagreement any peer found.
    desync: ?lockstep_mod.Desync,
    /// No desync, every peer at the last tick, every final digest the same.
    in_sync: bool,
    /// What of the run rollback could not save (a simulation that outgrew its memory): it
    /// ran to its end, but the guesses made from there on stood.
    refusal: ?[]u8,
    simulated_seconds: f64,
    wall_ms: u64,
    /// Average outgoing bandwidth per peer.
    bytes_per_second: f64,
    /// Of `bytes_per_second`, by what it was for (the peers' averages).
    input_bytes_per_second: f64 = 0,
    header_bytes_per_second: f64 = 0,
    ping_bytes_per_second: f64 = 0,
    digest_bytes_per_second: f64 = 0,
    other_bytes_per_second: f64 = 0,
    /// The host's upload (in a star it relays every client's frames) and the
    /// busiest client's.
    host_bytes_per_second: f64 = 0,
    client_bytes_per_second_max: f64 = 0,
    /// State sync: ticks whose digest a fresh Session re-running the host's
    /// frames compared, and the first that differed.
    replay_ticks_compared: u64 = 0,
    replay_first_mismatch: ?u64 = null,
    /// The host's last judged blows in words (`Options.shots`), null: not asked.
    shots: ?[]u8 = null,

    pub fn deinit(self: *Report, allocator: Allocator) void {
        allocator.free(self.peers);
        if (self.refusal) |text| allocator.free(text);
        if (self.shots) |text| allocator.free(text);
        self.* = undefined;
    }

    /// One JSON object, the shape `zigame net simulate --json` and the
    /// `net_simulate` tool answer.
    pub fn writeJson(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var json: std.json.Stringify = .{ .writer = writer };
        try json.beginObject();
        try json.objectField("model");
        try json.write(@tagName(self.model));
        try json.objectField("in_sync");
        try json.write(self.in_sync);
        try json.objectField("ticks");
        try json.write(self.ticks);
        try json.objectField("tick_rate");
        try json.write(self.tick_rate);
        try json.objectField("simulated_seconds");
        try json.write(self.simulated_seconds);
        try json.objectField("digests_compared");
        try json.write(self.digests_compared);
        try json.objectField("desync");
        if (self.desync) |found| {
            try json.beginObject();
            try json.objectField("tick");
            try json.write(found.tick);
            try json.objectField("mine");
            try json.print("\"{x:0>16}\"", .{found.mine});
            try json.objectField("theirs");
            try json.print("\"{x:0>16}\"", .{found.theirs});
            try json.objectField("peer");
            try json.write(found.peer);
            try json.endObject();
        } else try json.write(null);
        try json.objectField("refusal");
        if (self.refusal) |text| try json.write(text) else try json.write(null);
        try json.objectField("wall_ms");
        try json.write(self.wall_ms);
        try json.objectField("bytes_per_second");
        try json.write(self.bytes_per_second);
        inline for (.{ "input_bytes_per_second", "header_bytes_per_second", "ping_bytes_per_second", "digest_bytes_per_second", "other_bytes_per_second", "host_bytes_per_second", "client_bytes_per_second_max" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        if (self.model == .state_sync) {
            try json.objectField("replay_ticks_compared");
            try json.write(self.replay_ticks_compared);
            try json.objectField("replay_first_mismatch");
            try json.write(self.replay_first_mismatch);
        }
        if (self.shots) |text| {
            try json.objectField("shots");
            try json.write(text);
        }
        try json.objectField("peers");
        try json.beginArray();
        for (self.peers) |peer| {
            try json.beginObject();
            inline for (@typeInfo(PeerReport).@"struct".field_names) |name| {
                try json.objectField(name);
                if (comptime std.mem.eql(u8, name, "final_digest")) {
                    try json.print("\"{x:0>16}\"", .{@field(peer, name)});
                } else {
                    try json.write(@field(peer, name));
                }
            }
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }

    /// A few lines for a person.
    pub fn writeText(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.refusal) |text| {
            try writer.print("net simulate: refused: {s}\n", .{text});
            return;
        }
        var rate_buffer: [16]u8 = undefined;
        const rate = if (self.model == .lockstep) std.fmt.bufPrint(&rate_buffer, " at {d} Hz", .{self.tick_rate}) catch "" else "";
        try writer.print("net simulate: {s}{s}, {d} peers, {d} ticks ({d:.1} s simulated) in {d} ms: {s}\n", .{
            @tagName(self.model),
            rate,
            self.peers.len,
            self.ticks,
            self.simulated_seconds,
            self.wall_ms,
            if (self.in_sync) "in sync" else "OUT OF SYNC",
        });
        if (self.desync) |found| try writer.print("  desync at tick {d}: mine {x:0>16}, peer {d} says {x:0>16}\n", .{ found.tick, found.mine, found.peer, found.theirs });
        if (self.model == .state_sync) return self.writeSyncText(writer);
        try writer.print("  {d} digests compared, {d:.0} bytes/s per peer (the host {d:.0}, a client at most {d:.0})\n", .{ self.digests_compared, self.bytes_per_second, self.host_bytes_per_second, self.client_bytes_per_second_max });
        var bare: u64 = 0;
        for (self.peers) |peer| bare += peer.ack_only_packets;
        try writer.print("  per peer: input {d:.0} B/s, headers {d:.0} ({d} bare acks in all), pings {d:.0}, digests {d:.0}, other {d:.0}\n", .{
            self.input_bytes_per_second, self.header_bytes_per_second, bare, self.ping_bytes_per_second, self.digest_bytes_per_second, self.other_bytes_per_second,
        });
        for (self.peers) |peer| {
            switch (self.model) {
                .lockstep => try writer.print("  slot {d}: {d} ticks, {d} stalls, delay {d}, rtt {d:.0} ms, {d} packets / {d} bytes sent, digest {x:0>16}\n", .{
                    peer.slot, peer.ticks, peer.stalls, peer.delay, peer.rtt_ms, peer.packets_sent, peer.bytes_sent, peer.final_digest,
                }),
                .rollback => try writer.print("  slot {d}: {d} ticks, {d} rollbacks ({d} re-simulated, deepest {d}), {d} waits, delay {d}, rtt {d:.0} ms, save {d} B max {d} us, restore max {d} us, {d} bytes sent, digest {x:0>16}\n", .{
                    peer.slot, peer.ticks, peer.rollbacks, peer.resimulated, peer.deepest, peer.waits, peer.delay, peer.rtt_ms, peer.snapshot_bytes, peer.save_us_max, peer.restore_us_max, peer.bytes_sent, peer.final_digest,
                }),
                .state_sync => unreachable,
            }
            if (peer.late_frames > 0) try writer.print("  slot {d}: {d} frames arrived too late to roll back to\n", .{ peer.slot, peer.late_frames });
            if (peer.warnings > 0) try writer.print("  slot {d}: {d} script values the save could not carry (see the log)\n", .{ peer.slot, peer.warnings });
        }
    }

    /// State sync's lines: the host, then each client.
    fn writeSyncText(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.replay_first_mismatch) |tick| {
            try writer.print("  host replay: a fresh Session given the host's frames DIFFERED at tick {d}\n", .{tick});
        } else {
            try writer.print("  host replay: a fresh Session given the host's frames agreed at all {d} ticks\n", .{self.replay_ticks_compared});
        }
        for (self.peers, 0..) |peer, index| {
            if (index == 0) {
                try writer.print("  host (slot {d}): {d} ticks, input delay {d}, {d} late inputs, {d} snapshots with {d} entries, {d:.0} bytes/s sent\n", .{
                    peer.slot, peer.ticks, peer.delay, peer.late_inputs, peer.snapshots_sent, peer.entries_sent, @as(f64, @floatFromInt(peer.bytes_sent)) / @max(self.simulated_seconds, 1e-9),
                });
                if (peer.relevance_leaves + peer.relevance_enters + peer.rewinds > 0) try writer.print("  host relevance: a client has {d} replicated entities on average (at most {d}); {d} left a client's relevance, {d} came back; {d} lag-compensated queries ({d:.1} a second)\n", .{
                    peer.relevant, peer.relevant_max, peer.relevance_leaves, peer.relevance_enters, peer.rewinds, peer.rewinds_per_second,
                });
                const hits = peer.hits;
                if (hits.both + hits.looked_back + hits.covered + hits.elsewhere > 0) try writer.print("  host hits: {d} where the target was seen and stood, {d} only where it was seen; not counted: {d} on a player long behind cover, {d} only where it stood\n", .{
                    hits.both, hits.looked_back, hits.covered, hits.elsewhere,
                });
                if (peer.actions_confirmed + peer.actions_refused > 0) try writer.print("  host actions: {d} of the clients' done, {d} refused; {d} came late (at most {d} ticks)\n", .{
                    peer.actions_confirmed, peer.actions_refused, peer.actions_late, peer.actions_late_max,
                });
                if (peer.cues_played > 0) try writer.print("  host cues: {d} played, {d:.0} bytes/s to the clients\n", .{
                    peer.cues_played, perSecond(peer.cue_bytes, self.simulated_seconds),
                });
                if (peer.cues_dropped > 0) try writer.print("  host cues that a client never got, too many at once: {d}\n", .{peer.cues_dropped});
                continue;
            }
            if (peer.cues_shown + peer.cues_played + peer.cues_late > 0) try writer.print("  client slot {d} cues: {d} of the host's played, {d} of its own ({d} of them came from the host too, and were not played again), {d} too late\n", .{
                peer.slot, peer.cues_shown, peer.cues_played, peer.cues_matched, peer.cues_late,
            });
            if (peer.actions_started > 0) try writer.print("  client slot {d} actions: {d} started, {d} confirmed, {d} refused and taken back, {d} open at the end, {d:.0} bytes/s to the host\n", .{
                peer.slot, peer.actions_started, peer.actions_confirmed, peer.actions_refused, peer.actions_open, perSecond(peer.action_bytes, self.simulated_seconds),
            });
            try writer.print("  client slot {d}: {d:.0} bytes/s from the host, {d} snapshots ({d} checked, {d} differed), {d} entity states, corrections {d} (max {d:.2} cm at tick {d}, mean {d:.2} cm, a part at most {d:.2} cm), interpolation {d:.0} ms, {d} frames carried forward, largest pop {d:.2} cm (a jump of {d:.2} cm smoothed), {d} props predicted (largest correction {d:.2} cm), rtt {d:.0} ms\n", .{
                peer.slot, peer.bytes_received_per_second, peer.snapshots_received, peer.snapshots_checked, peer.entries_mismatched, peer.entries_decoded, peer.corrections, peer.correction_max_cm, peer.correction_max_tick, peer.correction_mean_cm, peer.part_correction_max_cm, peer.interpolation_ms, peer.extrapolated_frames, peer.pop_max_cm, peer.snap_max_cm, peer.promotions, peer.prop_correction_max_cm, peer.rtt_ms,
            });
        }
        if (self.shots) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| try writer.print("  {s}\n", .{line});
        }
    }
};

pub const RunError = error{
    OutOfMemory,
    /// Fewer than two peers, or more than the session allows (sixteen; eight
    /// in lockstep and rollback, whose input message speaks of eight slots).
    InvalidPeerCount,
    /// The conditions are not a wire (`Conditions.validate`).
    InvalidConditions,
    /// A Session could not open the project, or the scene did not load.
    ProjectFailed,
    /// The sessions could not join each other in time (a bug, not a wire).
    JoinFailed,
};

/// The scripted input of one slot: a seeded walk over the map's actions,
/// the hands a bot client plays with too (`bot.zig`).
const InputScript = bot.Walk;

/// One peer: its game, its link, its sync model, its script.
const Peer = struct {
    allocator: Allocator,
    session: *Session,
    net: NetSession,
    driver: Driver,
    script: InputScript,
    /// What the script holds, and the frame this peer sends: the map's pages
    /// (`input_frame.Shape`), one for an ordinary game.
    walk: input_frame_mod.Frames(1) = .{},
    local: input_frame_mod.Frames(1) = .{},
    /// State sync: this peer presses nothing (the host's bot).
    idle: bool = false,
    /// State sync, a client: snapshots compared with the host's and those
    /// that differed.
    checked: u64 = 0,
    mismatched: u64 = 0,

    fn slot(self: *const Peer) u8 {
        return self.net.local_slot;
    }

    fn tick(self: *const Peer) u64 {
        return self.driver.nextTick();
    }
};

/// **Run it.** Opens `options.peers` sessions on the project at `dir`.
pub fn run(allocator: Allocator, io: std.Io, dir: []const u8, options: Options) RunError!Report {
    if (options.peers < 2 or options.peers > session_mod.max_peers) return error.InvalidPeerCount;
    options.conditions.validate() catch return error.InvalidConditions;
    const started_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;

    // The games.
    const peers = try allocator.alloc(Peer, options.peers);
    defer allocator.free(peers);
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.session.deinit();
    for (peers) |*peer| {
        const session = Session.openWith(allocator, io, dir, options.session_options) catch return error.ProjectFailed;
        peer.* = .{ .allocator = allocator, .session = session, .net = undefined, .driver = undefined, .script = undefined };
        opened += 1;
        _ = gameflow_ops.beginScratch(session);
        if (options.scene.len == 0) {
            session.loadDefaultScene() catch return error.ProjectFailed;
        } else {
            session.ops().loadScene(options.scene) catch return error.ProjectFailed;
        }
    }
    const scene_path = peers[0].session.scene_path orelse "";
    const game_id = game_id_mod.compute(allocator, io, peers[0].session.project.root, scene_path);

    const players: u8 = if (options.players == 0) options.peers else @max(options.players, options.peers);
    if (players > session_mod.max_peers) return error.InvalidPeerCount;
    // Lockstep's and rollback's input message speaks of eight slots.
    if (options.model != .state_sync and players > lockstep_mod.max_players) return error.InvalidPeerCount;
    for (peers) |*peer| peer.session.ops().setPlayState(.playing) catch return error.ProjectFailed;

    // The wire and the sessions.
    const network = SimNetwork.create(allocator, options.peers, options.conditions, options.seed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConditions,
    };
    defer network.destroy();
    var now_us: u64 = 0;
    peers[0].net = NetSession.host(allocator, network.transport(0), game_id, options.peers);
    var index: u8 = 1;
    while (index < options.peers) : (index += 1) {
        peers[index].net = try NetSession.join(allocator, network.transport(index), game_id, .{ .hub = 0 });
    }
    defer for (peers) |*peer| peer.net.deinit();

    // Everyone joins; the host starts; the pings measure the links.
    var join_ms: u64 = 0;
    while (join_ms < 10_000) : (join_ms += 1) {
        try pump(peers, network, &now_us, 1);
        var joined: u8 = 1;
        for (peers[1..]) |*peer| {
            if (peer.net.isJoined()) joined += 1;
        }
        if (joined == options.peers) break;
    } else return error.JoinFailed;
    peers[0].net.match_luck = @truncate(std.hash.int(options.seed));
    peers[0].net.start(now_us / 1000) catch return error.JoinFailed;
    try pump(peers, network, &now_us, 700);
    for (peers) |*peer| {
        while (peer.net.nextEvent()) |_| {}
    }

    // The drivers and the scripts.
    var drivers_made: usize = 0;
    defer for (peers[0..drivers_made]) |*peer| {
        peer.driver.deinit(peer.session);
        peer.walk.deinit();
        peer.local.deinit();
    };
    for (peers, 0..) |*peer, position| {
        peer.driver = try Driver.initWith(allocator, io, &peer.net, options.model, peer.slot(), players, options.input_delay, options.conditions.latency_ms, options.conditions.jitter_ms, options.digest_interval, options.sync);
        peer.driver.tick_rate = options.tick_rate;
        drivers_made += 1;
        peer.script = .init(options.seed ^ (0x9E37_79B9_7F4A_7C15 *% (@as(u64, position) + 1)), options.input_rate);
        peer.idle = options.model == .state_sync and options.host_idle and position == 0;
        const pages = input_frame_mod.Shape.of(&peer.session.input_map).network().pages();
        try peer.walk.widen(allocator, pages);
        try peer.local.widen(allocator, pages);
        if (peer.driver.syncClient()) |sync_client| sync_client.log_decoded = true;
    }
    // State sync: the frames the host ran on and its digest after each tick,
    // for the replay check.
    var recorded: std.ArrayList(InputFrame) = .empty;
    defer recorded.deinit(allocator);
    var recorded_pages: usize = 1;
    var host_digests: std.ArrayList(u64) = .empty;
    defer host_digests.deinit(allocator);
    // …and the view lags its lag-compensated queries rewound by.
    var recorded_lags: std.ArrayList(u8) = .empty;
    defer recorded_lags.deinit(allocator);
    // …and what its clients' players started, as it came.
    var recorded_actions: std.ArrayList(Recorded) = .empty;
    defer recorded_actions.deinit(allocator);
    if (options.verify_replay) {
        if (peers[0].driver.syncHost()) |sync_host| sync_host.actions.write_down = true;
    }

    // The run: a 60 Hz frame for every peer, then a tick of the wire.
    var running = true;
    var settle_left_us: u64 = options.settle_ms * std.time.us_per_ms;
    var overrun: bool = false;
    const max_steps: u64 = options.ticks *| 4 +| (options.settle_ms *| std.time.us_per_ms) / session_mod.tick_us +| 600;
    var steps_run: u64 = 0;
    while (running) {
        steps_run += 1;
        if (steps_run > max_steps) {
            overrun = true;
            break;
        }
        var all_done = true;
        var peer_lost = false;
        for (peers, 0..) |*peer, position| {
            while (peer.net.nextEvent()) |event| {
                if (event == .peer_left) peer_lost = true;
            }
            const ticked = try frame(peer, options);
            if (!peer.driver.done(options.ticks)) all_done = false;
            if (options.model == .state_sync and position == 0 and ticked and options.verify_replay) {
                const offered = &peer.driver.syncHost().?.actions.offered;
                for (offered.items) |one| try recorded_actions.append(allocator, .{ .at = host_digests.items.len, .offered = one });
                offered.clearRetainingCapacity();
                const applied = peer.driver.lastInputs();
                recorded_pages = peer.driver.inputPages();
                try recorded.appendSlice(allocator, applied);
                try recorded.appendNTimes(allocator, .{}, @as(usize, players) * recorded_pages - applied.len);
                try host_digests.append(allocator, peer.session.stateDigest());
                const lags = peer.driver.syncHost().?.applied_lags[0..@min(players, state_sync_host.max_players)];
                try recorded_lags.appendSlice(allocator, lags);
                try recorded_lags.appendNTimes(allocator, 0, players - lags.len);
            }
            if (options.watch) |watch| watch.call(watch.ctx, peer.slot(), peer.tick(), peer.session, &peer.driver);
        }
        if (options.model == .state_sync) checkStreams(peers);
        if (all_done) break;
        if (peer_lost) {
            overrun = true;
            break;
        }
        // Past the target every peer only settles: that has a budget.
        var all_reached = true;
        for (peers) |*peer| {
            if (peer.tick() < options.ticks) all_reached = false;
        }
        if (all_reached) {
            if (settle_left_us < session_mod.tick_us) {
                overrun = true;
                running = false;
            } else settle_left_us -= session_mod.tick_us;
        }
        try pump(peers, network, &now_us, 0);
        network.advanceMicros(session_mod.tick_us);
        now_us += session_mod.tick_us;
    }
    // Take what is still in flight.
    try pump(peers, network, &now_us, 200);
    for (peers) |*peer| try peer.driver.drain(peer.session);
    if (options.model == .state_sync) checkStreams(peers);

    // The report.
    const reports = try allocator.alloc(PeerReport, options.peers);
    errdefer allocator.free(reports);
    var desync: ?lockstep_mod.Desync = null;
    var compared: u64 = 0;
    var bytes_sent: u64 = 0;
    var traffic: session_mod.Traffic = .{};
    const simulated_seconds = @as(f64, @floatFromInt(options.ticks)) / 60.0;
    for (peers, reports) |*peer, *report| {
        const stats = peer.driver.stats();
        const acted = peer.session.actions.stats;
        const sent = peer.net.traffic();
        traffic.add(sent);
        report.* = .{
            .slot = peer.slot(),
            .ticks = stats.ticks,
            .tick_rate = stats.tick_rate,
            .frames_sent = stats.frames_sent,
            .input_messages_sent = stats.input_messages_sent,
            .stalls = stats.stalls,
            .waits = stats.waits,
            .rollbacks = stats.rollbacks,
            .resimulated = stats.resimulated,
            .deepest = stats.deepest,
            .predicted = stats.predicted,
            .late_frames = stats.late_frames,
            .delay = stats.delay,
            .digests_compared = stats.digests_compared,
            .packets_sent = peer.net.stats.packets_sent,
            .packets_received = peer.net.stats.packets_received,
            .bytes_sent = peer.net.stats.bytes_sent,
            .bytes_received = peer.net.stats.bytes_received,
            .input_bytes = sent.input,
            .header_bytes = sent.headers(),
            .ping_bytes = sent.pings,
            .digest_bytes = sent.digests,
            .other_bytes = sent.other + sent.actions + sent.cues,
            .action_bytes = sent.actions,
            .cue_bytes = sent.cues,
            .ack_only_packets = sent.ack_only_packets,
            .bytes_sent_per_second = perSecond(peer.net.stats.bytes_sent, simulated_seconds),
            .rtt_ms = peer.net.worstRttMs(),
            .final_digest = peer.session.stateDigest(),
            .final_tick = peer.tick(),
            .snapshot_bytes = stats.snapshot_bytes,
            .saves = stats.saves,
            .save_us_max = stats.save_us_max,
            .save_us_total = stats.save_us_total,
            .restores = stats.restores,
            .restore_us_max = stats.restore_us_max,
            .warnings = stats.warnings,
            .late_inputs = stats.sync.late_inputs,
            .snapshots_sent = stats.sync.snapshots_sent,
            .entries_sent = stats.sync.entries_sent,
            .snapshots_received = stats.sync.snapshots_received,
            .entries_decoded = stats.sync.entries_decoded,
            .snapshots_checked = peer.checked,
            .entries_mismatched = peer.mismatched,
            .corrections = stats.sync.corrections,
            .correction_max_cm = stats.sync.correction_max_cm,
            .correction_max_tick = stats.sync.correction_max_tick,
            .correction_mean_cm = stats.sync.correctionMeanCm(),
            .part_correction_max_cm = stats.sync.part_correction_max_cm,
            .interpolation_ms = stats.sync.interpolationMs(),
            .extrapolated_frames = stats.sync.extrapolated_frames,
            .pop_max_cm = stats.sync.pop_max_cm,
            .snap_max_cm = stats.sync.snap_max_cm,
            .spawns = stats.sync.spawns_sent + stats.sync.spawns_received,
            .despawns = stats.sync.despawns_sent + stats.sync.despawns_received,
            .promotions = stats.sync.promotions,
            .prop_correction_max_cm = stats.sync.prop_correction_max_cm,
            .relevant = stats.sync.relevant,
            .relevant_max = stats.sync.relevant_max,
            .relevance_leaves = stats.sync.relevance_leaves,
            .relevance_enters = stats.sync.relevance_enters,
            .rewinds = stats.sync.rewinds,
            .rewinds_per_second = perSecond(stats.sync.rewinds, simulated_seconds),
            .hits = stats.sync.hits,
            .actions_started = acted.started,
            .actions_turned_down = acted.turned_down,
            .actions_confirmed = acted.confirmed,
            .actions_refused = acted.refused,
            .actions_late = acted.late,
            .actions_late_max = acted.late_max,
            // A scene load counts from nothing, the answers under way or not.
            .actions_open = if (peer.driver.syncClient() != null) acted.started -| acted.confirmed -| acted.refused else 0,
            .cues_played = if (peer.driver.syncClient()) |client| client.cues.stats.own else peer.session.cues.played,
            .cues_shown = if (peer.driver.syncClient()) |client| client.cues.stats.shown else 0,
            .cues_matched = if (peer.driver.syncClient()) |client| client.cues.stats.matched else 0,
            .cues_late = if (peer.driver.syncClient()) |client| client.cues.stats.late else 0,
            .cues_dropped = if (peer.driver.syncHost()) |host| host.cues.stats.dropped else 0,
            .bytes_received_per_second = if (options.ticks > 0) @as(f64, @floatFromInt(peer.net.stats.bytes_received)) * 60.0 / @as(f64, @floatFromInt(options.ticks)) else 0,
        };
        if (peer.driver.desync()) |found| {
            if (desync == null or found.tick < desync.?.tick) desync = found;
        }
        compared += stats.digests_compared;
        bytes_sent += peer.net.stats.bytes_sent;
    }
    var in_sync = desync == null and !overrun;
    var replay_compared: u64 = 0;
    var replay_mismatch: ?u64 = null;
    if (options.model == .state_sync) {
        // A client's world is a view: its digest is not the host's. What must
        // agree is every snapshot it read, and the host's own replay.
        for (reports) |report| {
            if (report.entries_mismatched != 0 or report.final_tick < options.ticks) in_sync = false;
        }
        if (options.verify_replay) {
            const replayed = try replay(allocator, io, dir, options.scene, options.session_options, .{
                .players = players,
                .peers = options.peers,
                .present = peers[0].session.net_present,
                .pages = recorded_pages,
                .frames = recorded.items,
                .lags = recorded_lags.items,
                .actions = recorded_actions.items,
                .luck = peers[0].net.match_luck,
                .rewind_cap = peers[0].driver.syncHost().?.actions.rewind_cap,
                .snapshot_interval = peers[0].driver.syncHost().?.options.snapshot_interval,
                .digests = host_digests.items,
            });
            replay_compared = replayed.compared;
            replay_mismatch = replayed.first_mismatch;
            if (replay_mismatch != null or replay_compared != host_digests.items.len) in_sync = false;
        }
    } else for (reports[1..]) |report| {
        if (report.final_digest != reports[0].final_digest or report.final_tick != reports[0].final_tick) in_sync = false;
    }
    // Its guesses stood from there on: that is no match, however it ended.
    const refused: ?[]const u8 = for (peers) |*peer| {
        if (peer.driver.refusal().len > 0) break peer.driver.refusal();
    } else null;
    if (refused != null) in_sync = false;
    const refusal = if (refused) |why| try allocator.dupe(u8, why) else null;
    errdefer if (refusal) |text| allocator.free(text);
    var client_max: f64 = 0;
    for (reports[1..]) |report| client_max = @max(client_max, report.bytes_sent_per_second);
    const peer_count: f64 = @floatFromInt(peers.len);
    const ended_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var shots: ?[]u8 = null;
    if (options.model == .state_sync and options.shots > 0) {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const host = peers[0].session;
        shot_log.write(&host.actions.shots, &host.world, .{ .limit = options.shots }, &text.writer) catch return error.OutOfMemory;
        shots = try text.toOwnedSlice();
    }
    return .{
        .shots = shots,
        .model = options.model,
        .peers = reports,
        .ticks = options.ticks,
        .tick_rate = reports[0].tick_rate,
        .digests_compared = compared,
        .desync = desync,
        .in_sync = in_sync,
        .refusal = refusal,
        .simulated_seconds = simulated_seconds,
        .wall_ms = @intCast(@divTrunc(ended_ns - started_ns, std.time.ns_per_ms)),
        .bytes_per_second = perSecond(bytes_sent, simulated_seconds) / peer_count,
        .input_bytes_per_second = perSecond(traffic.input, simulated_seconds) / peer_count,
        .header_bytes_per_second = perSecond(traffic.headers(), simulated_seconds) / peer_count,
        .ping_bytes_per_second = perSecond(traffic.pings, simulated_seconds) / peer_count,
        .digest_bytes_per_second = perSecond(traffic.digests, simulated_seconds) / peer_count,
        .other_bytes_per_second = perSecond(traffic.other + traffic.actions + traffic.cues, simulated_seconds) / peer_count,
        .host_bytes_per_second = reports[0].bytes_sent_per_second,
        .client_bytes_per_second_max = client_max,
        .replay_ticks_compared = replay_compared,
        .replay_first_mismatch = replay_mismatch,
    };
}

/// `bytes` over `seconds`, 0 for no time at all.
fn perSecond(bytes: u64, seconds: f64) f64 {
    if (seconds <= 0) return 0;
    return @as(f64, @floatFromInt(bytes)) / seconds;
}

/// **The stream check** (state sync): every snapshot a client read whole
/// against the digest the host kept of what it sent that client.
fn checkStreams(peers: []Peer) void {
    const sync_host = peers[0].driver.syncHost() orelse return;
    for (peers[1..]) |*peer| {
        const sync_client = peer.driver.syncClient() orelse continue;
        const link = sync_host.linkFor(sync_client.local_slot) orelse continue;
        for (sync_client.decoded_log.items) |decoded| {
            const sent = link.sentDigest(decoded.seq) orelse continue;
            peer.checked += 1;
            if (sent != decoded.digest) peer.mismatched += 1;
        }
        sync_client.decoded_log.clearRetainingCapacity();
    }
}

const Replayed = struct { compared: u64, first_mismatch: ?u64 };

/// An action the host took in before the tick at place `at` of the match.
const Recorded = struct { at: usize, offered: host_actions.Offered };

/// The match as the host ran it: everything its world depends on.
const Match = struct {
    players: u8,
    peers: u8,
    /// The slots with a peer on them, the same all through a run.
    present: u32,
    pages: usize,
    frames: []const InputFrame,
    lags: []const u8,
    actions: []const Recorded,
    luck: u32,
    rewind_cap: u8,
    snapshot_interval: u32,
    digests: []const u64,
};

/// **The host's replay**: a fresh Session of the project given the frames the
/// host applied and the actions it took in, tick by tick, and its digest
/// compared after each.
fn replay(allocator: Allocator, io: std.Io, dir: []const u8, scene: []const u8, session_options: Session.OpenOptions, match: Match) RunError!Replayed {
    const session = Session.openWith(allocator, io, dir, session_options) catch return error.ProjectFailed;
    defer session.deinit();
    _ = gameflow_ops.beginScratch(session);
    if (scene.len == 0) {
        session.loadDefaultScene() catch return error.ProjectFailed;
    } else {
        session.ops().loadScene(scene) catch return error.ProjectFailed;
    }
    session.ops().setPlayState(.playing) catch return error.ProjectFailed;
    var out = Replayed{ .compared = 0, .first_mismatch = null };
    // The same pose history the host kept, so its `as_seen_by` answers too.
    var history = state_sync.lag_comp.History.init(allocator);
    defer history.deinit();
    history.fair = state_sync.lag_comp.Fair.of(&session.project.manifest().netSettings(), match.snapshot_interval);
    try history.record(&session.world, &session.animation_library, 0);
    var players_actions = host_actions.HostActions.init(allocator, 1);
    defer players_actions.deinit();
    players_actions.rewind_cap = match.rewind_cap;
    var slot: u8 = 2;
    while (slot <= match.peers) : (slot += 1) try players_actions.join(slot);
    session.actions.reset();
    session.actions.luck = match.luck;
    var next_action: usize = 0;
    const players = match.players;
    const pages = match.pages;
    for (match.digests, 0..) |expected, tick| {
        const start = tick * players;
        if ((start + players) * pages > match.frames.len or start + players > match.lags.len) break;
        players_actions.tick = tick;
        while (next_action < match.actions.len and match.actions[next_action].at == tick) : (next_action += 1) {
            try players_actions.offerAgain(&session.world, &match.actions[next_action].offered);
        }
        session.setNetworkFrames(match.frames[start * pages .. (start + players) * pages], pages);
        session.net_present = match.present;
        try state_sync_host.stepWithHistory(&history, &players_actions, null, session, match.lags[start .. start + players], tick);
        out.compared += 1;
        if (session.stateDigest() != expected and out.first_mismatch == null) out.first_mismatch = tick;
    }
    return out;
}

/// Every session pumped `milliseconds` times a millisecond apart (0: once,
/// with no time passing).
fn pump(peers: []Peer, network: *SimNetwork, now_us: *u64, milliseconds: u32) error{OutOfMemory}!void {
    var left: u32 = @max(milliseconds, 1);
    while (left > 0) : (left -= 1) {
        for (peers) |*peer| {
            peer.net.update(now_us.* / 1000) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
        if (milliseconds > 0) {
            network.advance(1);
            now_us.* += std.time.us_per_ms;
        }
    }
}

/// One 60 Hz frame of one peer: the scripted frame while ticks are left,
/// the last one held afterwards (the window is still sent). Answers whether
/// a tick ran.
fn frame(peer: *Peer, options: Options) error{OutOfMemory}!bool {
    const running = peer.driver.nextTick() < options.ticks;
    const walked = peer.walk.at(0);
    if (running) peer.script.step(&peer.session.input_map, walked);
    const local = peer.local.at(0);
    @memcpy(local, walked);
    if (peer.idle) @memset(local, .{});
    if (running) {
        if (options.drive) |drive| {
            if (drive.call(drive.ctx, peer.slot(), peer.driver.nextTick(), peer.session)) |chosen| {
                @memset(local, .{});
                local[0] = chosen;
            }
        }
    }
    peer.net.setTick(peer.driver.nextTick());
    return peer.driver.frameWith(peer.session, local, running);
}

test {
    _ = @import("sim_harness_tests.zig");
    _ = @import("bandwidth_tests.zig");
    _ = @import("rollback_bandwidth_tests.zig");
    _ = @import("gate21_tests.zig");
    _ = @import("gate26_tests.zig");
    _ = @import("gate28_tests.zig");
    _ = @import("arena_tests.zig");
    _ = @import("many_actions_net_tests.zig");
    _ = @import("effects_net_tests.zig");
    _ = @import("screen_match_tests.zig");
    _ = @import("screen_match_ways_tests.zig");
    _ = @import("nav_net_tests.zig");
    _ = @import("shapes_match_tests.zig");
}
