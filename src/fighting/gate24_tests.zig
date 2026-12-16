//! **The Phase 24 gate** (docs/FIGHTING.md): the
//! Afterimage example, opened as a fresh copy, played by **two rollback peers
//! at 150 ms** over the simulated network with scripted inputs per player —
//! every digest they exchange agrees and the final worlds are one, with real
//! rollbacks along the way — and **every move's frame data matches its
//! measured startup, active and recovery** in both movesets. The overlay
//! screenshot is `gpu/fight_overlay_render_tests.zig` (it needs a device);
//! the live drive on two processes is `zigame net host/join`.
//!
//! One simulated minute by default, the full ten under `ZIGAME_NET_LONG=1`
//! (the Phase 21 gate's rule).
const std = @import("std");
const sim_harness = @import("../net/sim_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A fresh copy of the Afterimage example in a temporary folder.
const Copy = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Copy {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "afterimage" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "afterimage", "Afterimage", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Copy) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return 3_600;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) 36_000 else 3_600;
}

test "gate 24: two rollback peers at 150 ms play Afterimage with equal digests" {
    var copy = try Copy.init();
    defer copy.deinit();
    const options: sim_harness.Options = .{
        .model = .rollback,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 10, .loss_percent = 2 },
        .digest_interval = 60,
        // A fighter's inputs change often: attacks, motions, walking.
        .input_rate = 0.3,
        .seed = 24,
        .ticks = ticksToRun(),
    };
    var report = try sim_harness.run(allocator, std.testing.io, copy.root, options);
    defer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("gate 24 {s}\n", .{out.written()});
    try expect(report.refusal == null);
    try expect(report.desync == null);
    try expect(report.in_sync);
    try expectEqual(options.ticks, report.peers[0].ticks);
    try expectEqual(options.ticks, report.peers[1].ticks);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expect(report.digests_compared >= options.ticks / options.digest_interval / 2);
    // The netcode really rolled back, never past its window.
    for (report.peers) |peer| {
        try expect(peer.rollbacks > 0);
        try expect(peer.deepest <= 8);
        try expectEqual(@as(u32, 0), peer.warnings);
    }
}

test "gate 24: every move of both fighters plays the frame data its file says" {
    var copy = try Copy.init();
    defer copy.deinit();
    const session = try Session.open(allocator, blocking_io.io(), copy.root);
    defer session.deinit();
    for ([_][]const u8{ "assets/fighters/rei.moves.json", "assets/fighters/kai.moves.json" }) |path| {
        const result = try session.ops().fighterFrames(allocator, .{ .path = path });
        defer Session.freeFighterFrames(allocator, result);
        try expectEqual(@as(usize, 11), result.moves.len);
        for (result.moves) |move| {
            errdefer std.debug.print("{s} {s}: file {d}/{d}/{d}, measured {d}/{d}/{d}\n", .{ result.name, move.name, move.startup, move.active, move.recovery, move.measured_startup, move.measured_active, move.measured_recovery });
            try expect(move.agrees);
            try expectEqual(move.startup, move.measured_startup);
            try expectEqual(move.active, move.measured_active);
        }
    }
}
