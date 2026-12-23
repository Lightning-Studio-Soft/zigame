//! **The Phase 25 gate: Swarmfall in lockstep co-op** (docs/SCALE.md → "Swarmfall", docs/NETWORKING.md → "Lockstep").
//! Written before the example it plays.
//!
//! Two headless peers on the Swarmfall example, each its own Session on its
//! own copy of the project, wired through the simulated network at 150 ms
//! latency, 20 ms jitter and 5 % loss, in **lockstep**:
//!
//! 1. **Played**: player one presses start, both players fly their builders
//!    about, build turrets on the grid and fire into the swarm while the
//!    waves come — scripted frames per slot, the same on every run. Every
//!    digest the peers exchange agrees, the final worlds are one, and the
//!    game really happened on both: waves sent, units killed, turrets built
//!    by BOTH players.
//! 2. **`net_simulate`**: the agent's door (`sim_harness.run`) on the same
//!    project with its seeded random walk over the actions — in sync.
//!
//! One simulated minute each by default; `ZIGAME_NET_LONG=1` runs ten
//! (36,000 ticks at 60 Hz, gate 21's pattern — run it in ReleaseFast). The
//! crowd steps at 30 Hz inside the 60 Hz lockstep tick (its `tick_rate`), so
//! a minute is 1,800 crowd steps per peer. The other half of the gate — the
//! 250,000-unit step within 8 ms — is gate 25a's first test, re-run.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const net = @import("../net/net.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const InputFrame = net.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// The gate's wire (gate 21's).
pub const conditions = net.Conditions{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };
/// Ten simulated minutes at 60 Hz.
pub const full_ticks: u64 = 36_000;
/// One simulated minute: the default.
pub const short_ticks: u64 = 3_600;
const digest_interval: u32 = 60;
const peer_count: u8 = 2;

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return short_ticks;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) full_ticks else short_ticks;
}

/// A fresh copy of the Swarmfall example in a temporary folder, the way
/// `zigame new --example swarmfall` makes one.
const Copy = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn make(name: []const u8) !Copy {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], name });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "swarmfall", "Swarmfall", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Copy) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// What one slot presses on `tick`: a person's game, as frames. Player one
/// presses start a second in; both fly a slow figure over the valley, build a
/// turret every few seconds where they are, and fire in bursts.
fn scripted(session: *const Session, slot: u8, tick: u64) InputFrame {
    const map = &session.input_map;
    var frame = InputFrame{};
    const offset: u64 = if (slot == 1) 0 else 97;
    const local = tick + offset;
    if (slot == 1 and tick >= 60 and tick < 64) press(&frame, map, "start");
    if (tick < 90) return frame;
    // A slow loop: east, north, west, south, a phase every 3 s.
    const phase = (local / 180) % 4;
    switch (phase) {
        0 => frame.setAxis(map, "move_x", 1),
        1 => frame.setAxis(map, "move_y", 1),
        2 => frame.setAxis(map, "move_x", -1),
        else => frame.setAxis(map, "move_y", -1),
    }
    // A turret every five seconds (a 4-tick press), and the blaster in bursts.
    if (local % 300 >= 150 and local % 300 < 154) press(&frame, map, "build");
    if (local % 120 < 40) press(&frame, map, "fire");
    return frame;
}

fn press(frame: *InputFrame, map: anytype, name: []const u8) void {
    const bit = InputFrame.buttonIndex(map, name) orelse return;
    frame.buttons |= @as(u64, 1) << bit;
}

const Peer = struct {
    session: *Session,
    net: net.NetSession,
    driver: net.Driver,
};

fn pumpAll(peers: []Peer, network: *net.SimNetwork, now_us: *u64, milliseconds: u32) !void {
    var left: u32 = @max(milliseconds, 1);
    while (left > 0) : (left -= 1) {
        for (peers) |*peer| peer.net.update(now_us.* / 1000) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        if (milliseconds > 0) {
            network.advance(1);
            now_us.* += std.time.us_per_ms;
        }
    }
}

/// How many entities are called `name`.
fn countNamed(session: *const Session, name: []const u8) u32 {
    var found: u32 = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) found += 1;
    }
    return found;
}

test "gate 25c: two lockstep peers PLAY Swarmfall at 150 ms / 5 % loss — waves, turrets from both players, one digest" {
    const ticks = ticksToRun();
    var copies: [peer_count]Copy = undefined;
    var made: usize = 0;
    defer for (copies[0..made]) |*copy| copy.deinit();
    for (&copies, 0..) |*copy, index| {
        copy.* = try Copy.make(if (index == 0) "host" else "guest");
        made += 1;
    }

    const io = blocking_io.io();
    var peers: [peer_count]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.session.deinit();
    for (&peers, &copies) |*peer, *copy| {
        peer.session = try Session.open(allocator, io, copy.root);
        opened += 1;
        try peer.session.loadDefaultScene();
    }
    // The game identity is the game, not the copy: two copies meet.
    const game_id = net.game_id.compute(allocator, io, copies[0].root, peers[0].session.scene_path orelse "");
    try expectEqual(game_id, net.game_id.compute(allocator, io, copies[1].root, peers[1].session.scene_path orelse ""));
    for (&peers) |*peer| try peer.session.ops().setPlayState(.playing);

    const network = try net.SimNetwork.create(allocator, peer_count, conditions, 25);
    defer network.destroy();
    var now_us: u64 = 0;
    peers[0].net = net.NetSession.host(allocator, network.transport(0), game_id, peer_count);
    peers[1].net = try net.NetSession.join(allocator, network.transport(1), game_id, .{ .hub = 0 });
    defer for (&peers) |*peer| peer.net.deinit();
    var waited: u32 = 0;
    while (!peers[1].net.isJoined()) : (waited += 1) {
        if (waited > 10_000) return error.JoinFailed;
        try pumpAll(&peers, network, &now_us, 1);
    }
    try peers[0].net.start(now_us / 1000);
    try pumpAll(&peers, network, &now_us, 700);
    for (&peers) |*peer| {
        while (peer.net.nextEvent()) |_| {}
    }
    for (&peers) |*peer| {
        peer.driver = try net.Driver.init(allocator, io, &peer.net, .lockstep, peer.net.local_slot, peer_count, null, conditions.latency_ms, conditions.jitter_ms, digest_interval);
    }
    defer for (&peers) |*peer| peer.driver.deinit(peer.session);

    const clock = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var guard: u64 = 0;
    while (true) : (guard += 1) {
        var all_done = true;
        for (&peers) |*peer| {
            const next = peer.driver.nextTick();
            const running = next < ticks;
            const local = scripted(peer.session, peer.net.local_slot, if (running) next else ticks);
            peer.net.setTick(next);
            _ = try peer.driver.frame(peer.session, local, running);
            if (!peer.driver.done(ticks)) all_done = false;
        }
        if (all_done) break;
        // Lockstep stalls on loss; it never needs more than a few frames a tick.
        if (guard > ticks * 4 + 6_000) return error.GateDidNotFinish;
        try pumpAll(&peers, network, &now_us, 0);
        network.advanceMicros(net.session.tick_us);
        now_us += net.session.tick_us;
    }
    try pumpAll(&peers, network, &now_us, 200);
    for (&peers) |*peer| try peer.driver.drain(peer.session);
    const wall_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - clock, std.time.ns_per_ms);

    // In sync: every exchanged digest agreed, and the final worlds are one.
    var compared: u64 = 0;
    for (&peers) |*peer| {
        if (peer.driver.desync()) |found| {
            std.debug.print("gate 25c: desync at tick {d}: {x:0>16} against {x:0>16}\n", .{ found.tick, found.mine, found.theirs });
            return error.Desync;
        }
        compared += peer.driver.stats().digests_compared;
        try expectEqual(ticks, peer.driver.stats().ticks);
    }
    const digest = peers[0].session.stateDigest();
    try expectEqual(digest, peers[1].session.stateDigest());
    try expect(compared >= ticks / digest_interval / 2);

    // …and the game happened, the same on both.
    const swarm = peers[0].session.findEntityByName("Swarm").?;
    const stats = try peers[0].session.ops().crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    const sim = &peers[0].session.crowds.instanceOf(swarm).?.sim;
    const turrets = countNamed(peers[0].session, "Turret");
    const by_two = countNamed(peers[0].session, "Turret 2");
    const gate = peers[0].session.findEntityByName("West Gate").?;
    const wave = peers[0].session.world.getComponent(gate, components.CrowdWaves).?.wave;
    std.debug.print(
        "\ngate 25c: lockstep, {d} ticks ({d:.0} s simulated) in {d} ms: in sync, {d} digests compared, digest {x:0>16}\n" ++
            "  waves sent at the west gate {d}; units alive {d}, spawned {d}, killed {d}; turrets {d} (player two's {d}); stalls {d}/{d}; {d}/{d} bytes sent\n",
        .{
            ticks,  @as(f64, @floatFromInt(ticks)) / 60.0, wall_ms,                        compared,                      digest,
            wave,   sim.aliveCount(),                      sim.spawned_total,              sim.deaths_total,              turrets + by_two,
            by_two, peers[0].driver.stats().stalls,        peers[1].driver.stats().stalls, peers[0].net.stats.bytes_sent, peers[1].net.stats.bytes_sent,
        },
    );
    // …with no script failing on either machine.
    for (&peers) |*peer| {
        const failures = try peer.session.ops().events(allocator, .{ .kind = "script_error", .max = 10 });
        defer Session.freeEventRecords(allocator, failures);
        for (failures) |row| std.debug.print("gate 25c: script error: {s}\n", .{row.detail_json});
        try expectEqual(@as(usize, 0), failures.len);
    }
    try expect(wave >= 2);
    try expect(sim.spawned_total > 0);
    try expect(sim.deaths_total > 0);
    try expect(turrets >= 1);
    try expect(by_two >= 1);
    try expectEqual(stats.crowds[0].alive, sim.aliveCount());
}

test "gate 25c: net_simulate on Swarmfall — two lockstep peers at 150 ms / 5 % loss, a random walk over the actions, in sync" {
    var copy = try Copy.make("swarmfall");
    defer copy.deinit();
    var report = try net.sim_harness.run(allocator, blocking_io.io(), copy.root, .{
        .peers = 2,
        .model = .lockstep,
        .conditions = conditions,
        .ticks = ticksToRun(),
        .seed = 25,
        .digest_interval = digest_interval,
        .input_rate = 0.15,
    });
    defer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("gate 25c {s}\n", .{out.written()});
    try expect(report.refusal == null);
    try expect(report.desync == null);
    try expect(report.in_sync);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expect(report.digests_compared >= report.ticks / digest_interval / 2);
}
