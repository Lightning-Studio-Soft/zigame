//! **The Phase 26 gate** (docs/NETWORKING.md →
//! "State sync"): Knockabout, four players — two simulated clients and two
//! bots (the host's own slot, which nobody at the host presses, and slot 4,
//! which nobody joined) — at 150 ms latency, 20 ms jitter and 2 % loss, in
//! host-authoritative **state sync**, for one simulated minute (ten under
//! `ZIGAME_NET_LONG=1`, like gate 21):
//!
//! - **no correction over 10 cm on a client**: each client predicts its own
//!   worker from its own input, and every snapshot that tells it where the
//!   host had that worker after the same input measures the difference at the
//!   worker's centre of mass — the correction, smoothed in, whose size is
//!   the number held here;
//! - **every client's replay is bit-identical to the host's**, which means two
//!   things, both checked:
//!   1. *the host's*: the frames the host applied, tick by tick, re-run in a
//!      fresh Session of the same project reproduce the host's state digest
//!      at every tick — the authoritative simulation is a function of its
//!      recorded inputs;
//!   2. *each client's*: every entity state a client rebuilt from the
//!      snapshots it received — deltas against acknowledged baselines, through
//!      loss, jitter and reordering — equals, bit for bit, the quantised state
//!      the host put into that snapshot for that client.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const project_mod = @import("../project/project.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// The gate's wire and players.
pub const options = sim_harness.Options{
    .model = .state_sync,
    .peers = 3,
    .players = 4,
    .host_idle = true,
    .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 2 },
    .input_rate = 0.1,
    .seed = 26,
    .verify_replay = true,
};

/// Ten simulated minutes at 60 Hz.
pub const full_ticks: u64 = 36_000;
/// One simulated minute: the default.
pub const short_ticks: u64 = 3_600;

/// The most a correction of a client's own worker may be.
pub const max_correction_cm: f64 = 10;

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return short_ticks;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) full_ticks else short_ticks;
}

test "gate 26: Knockabout's four players at 150 ms / 20 ms jitter / 2 % loss: no correction over 10 cm, every replay bit-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "knockabout" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "knockabout", "knockabout", .{ .git = false });
    project.deinit();

    var run = options;
    run.ticks = ticksToRun();
    var report = try sim_harness.run(allocator, std.testing.io, root, run);
    defer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("gate 26 {s}\n", .{out.written()});

    try expect(report.refusal == null);
    try expect(report.in_sync);
    try expectEqual(@as(usize, 3), report.peers.len);
    // The host ran every tick, and a fresh Session given its frames agreed at
    // every one of them.
    try expectEqual(run.ticks, report.peers[0].ticks);
    try expectEqual(run.ticks, report.replay_ticks_compared);
    try expect(report.replay_first_mismatch == null);
    for (report.peers[1..]) |client| {
        // It predicted, and every correction was small.
        try expect(client.corrections > run.ticks / 60);
        try expect(client.correction_max_cm <= max_correction_cm);
        // It rebuilt thousands of entity states and every one was the host's.
        try expect(client.entries_decoded > run.ticks);
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        // Nothing it drew snapped further than the correction allows either
        // ("no visible pop over 10 cm on a client").
        try expect(client.pop_max_cm <= max_correction_cm);
        // It drew the others from the past, about 100 ms of it.
        try expect(client.interpolation_ms > 50 and client.interpolation_ms < 250);
        try expect(client.bytes_received > 0);
    }
}
