//! **Rollback bandwidth, measured** (docs/NETWORKING.md → "Bandwidth"): the
//! Afterimage example — Phase 24's fighter, the game rollback at 150 ms is the
//! contract of — with two peers, and the
//! physics-free net test project with four, through `net_simulate --model
//! rollback` at gate 21's wire (150 ms, 20 ms jitter, 5 % loss), and what each
//! peer's bytes a second were for. Rollback predicts and confirms every 60 Hz
//! frame, so it cannot drop its rate the way lockstep did; what it can drop is
//! repetition. Every change to its wire is judged by these numbers, and the
//! prediction numbers beside them (rollbacks, re-simulated ticks, the deepest
//! rollback) say the change cost the game nothing.
//!
//! Twenty simulated seconds by default; `ZIGAME_NET_LONG=1` runs a minute.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const bandwidth_tests = @import("bandwidth_tests.zig");
const gate21_tests = @import("gate21_tests.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return 1_200;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) 3_600 else 1_200;
}

/// A fresh copy of the Afterimage example, as `zigame new --example
/// afterimage` makes one.
pub const Afterimage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn make() !Afterimage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "afterimage" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "afterimage", "Afterimage", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    pub fn deinit(self: *Afterimage) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// `net_simulate --model rollback` with `peers` peers at gate 21's wire.
/// Afterimage plays with gate 24's seed and input rate (a fighter's inputs
/// change often), the net test project with gate 21's.
pub fn measure(root: []const u8, peers: u8, ticks: u64, seed: u64, input_rate: f32) !sim_harness.Report {
    return sim_harness.run(allocator, std.testing.io, root, .{
        .peers = peers,
        .model = .rollback,
        .conditions = bandwidth_tests.conditions,
        .ticks = ticks,
        .seed = seed,
        .digest_interval = 60,
        .input_rate = input_rate,
    });
}

fn printReport(what: []const u8, report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("\nbandwidth, rollback, {s}: {s}", .{ what, out.written() });
}

/// What a run may cost at most, bytes a second.
const Ceiling = struct {
    /// The peers' average upload.
    per_peer: f64,
    /// The host's upload: in a star it sends every client the other slots.
    host: f64,
    /// Any client's upload.
    client: f64,
};

/// The ratchet: lower these when the wire gets cheaper; never raise them to
/// let a change in. 2026-10-03 on Afterimage: 3,636 B/s a peer (the host
/// 3,572, the client 3,700) with frames repeated until acknowledged and
/// run-length coded (protocol 3), where the last twelve 20-byte frames of one
/// slot in every message were 16,974 (16,972 / 16,976) — the same rollbacks,
/// re-simulated ticks and digest at the same seed.
const afterimage_ceiling = Ceiling{ .per_peer = 3_800, .host = 3_800, .client = 3_900 };
/// The same day, four peers: 7,833 B/s a peer (the host 19,655, a client at
/// most 3,953), where the twelve frames relayed verbatim were 53,872
/// (157,273 / 19,408).
const four_peer_ceiling = Ceiling{ .per_peer = 8_200, .host = 20_500, .client = 4_200 };

fn check(report: *const sim_harness.Report, peers: u8, ceiling: Ceiling) !void {
    try expect(report.refusal == null);
    try expect(report.in_sync);
    try expect(report.desync == null);
    try expectEqual(@as(usize, peers), report.peers.len);
    for (report.peers) |peer| {
        try expectEqual(peer.bytes_sent, peer.input_bytes + peer.header_bytes + peer.ping_bytes + peer.digest_bytes + peer.other_bytes);
        try expectEqual(@as(u64, 0), peer.late_frames);
        try expect(peer.rollbacks > 0);
        try expect(peer.deepest <= 8);
    }
    try expect(report.bytes_per_second <= ceiling.per_peer);
    try expect(report.host_bytes_per_second <= ceiling.host);
    try expect(report.client_bytes_per_second_max <= ceiling.client);
}

test "rollback bandwidth: Afterimage with two peers at 150 ms / 5 % loss — bytes a second per peer and what they were for" {
    var copy = try Afterimage.make();
    defer copy.deinit();
    var report = try measure(copy.root, 2, ticksToRun(), 24, 0.3);
    defer report.deinit(allocator);
    try printReport("Afterimage, 2 peers", &report);
    try check(&report, 2, afterimage_ceiling);
}

test "rollback bandwidth: the net test project with four peers at 150 ms / 5 % loss — the host re-sends every other slot" {
    var project = try test_project.create();
    defer project.deinit();
    var report = try measure(project.root, 4, ticksToRun(), gate21_tests.conditions.seed, gate21_tests.conditions.input_rate);
    defer report.deinit(allocator);
    try printReport("net test project, 4 peers", &report);
    try check(&report, 4, four_peer_ceiling);
}
