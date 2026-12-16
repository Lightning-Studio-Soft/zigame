//! **The Phase 21 gate** (docs/NETWORKING.md):
//! two peers at 150 ms latency, 20 ms jitter and 5 % loss on a physics-free
//! two-player scene, scripted random inputs per slot, for ten simulated
//! minutes — 36,000 ticks at 60 Hz — in **lockstep** and in **rollback**:
//! every digest the peers exchange agrees, and the final worlds are one.
//! The report's rollback counts and bytes are printed for the record.
//!
//! The full ten minutes run under `ZIGAME_NET_LONG=1`; the default is one
//! simulated minute per model (3,600 ticks), because the same code runs the
//! same way for ten and a debug build's `test:all` has a budget.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// The gate's wire.
pub const conditions = sim_harness.Options{
    .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 },
    .digest_interval = 60,
    .input_rate = 0.15,
    .seed = 21,
};

/// Ten simulated minutes at 60 Hz.
pub const full_ticks: u64 = 36_000;
/// One simulated minute: the default.
pub const short_ticks: u64 = 3_600;

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return short_ticks;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) full_ticks else short_ticks;
}

fn runGate(model: sim_harness.Model) !void {
    var project = try test_project.create();
    defer project.deinit();
    var options = conditions;
    options.model = model;
    options.ticks = ticksToRun();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, options);
    defer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("gate 21 {s}\n", .{out.written()});
    try expect(report.refusal == null);
    try expect(report.desync == null);
    try expect(report.in_sync);
    try expectEqual(options.ticks, report.peers[0].ticks);
    try expectEqual(options.ticks, report.peers[1].ticks);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    // Digests were really exchanged and compared, roughly one a second.
    try expect(report.digests_compared >= options.ticks / options.digest_interval / 2);
    for (report.peers) |peer| {
        try expectEqual(@as(u64, 0), peer.late_frames);
        try expectEqual(@as(u32, 0), peer.warnings);
        try expect(peer.bytes_sent > 0);
    }
    if (model == .rollback) {
        try expect(report.peers[0].rollbacks > 0);
        try expect(report.peers[0].deepest <= 8);
    }
}

test "gate 21: two peers at 150 ms / 20 ms jitter / 5 % loss keep equal digests in lockstep" {
    try runGate(.lockstep);
}

test "gate 21: two peers at 150 ms / 20 ms jitter / 5 % loss keep equal digests in rollback" {
    try runGate(.rollback);
}
