//! **Lockstep bandwidth, measured** (docs/NETWORKING.md → "Bandwidth"): the
//! Swarmfall example — Phase 25's lockstep co-op, the game the pitch's "4
//! players on ~5 KB/s" is about — through
//! `net_simulate` with two and four peers at gate 21's wire (150 ms, 20 ms
//! jitter, 5 % loss), and what each peer's bytes a second were for. Every
//! change to the wire is judged by these numbers.
//!
//! Twenty simulated seconds by default; `ZIGAME_NET_LONG=1` runs a minute.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const ops_mod = @import("../ops/ops.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// Gate 21's wire, and gate 25c's.
pub const conditions = sim_network.Conditions{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };

fn ticksToRun() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return 1_200;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) 3_600 else 1_200;
}

/// A fresh copy of the Swarmfall example, as `zigame new --example swarmfall`
/// makes one.
pub const Swarmfall = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn make() !Swarmfall {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "swarmfall" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "swarmfall", "Swarmfall", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    pub fn deinit(self: *Swarmfall) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// `net_simulate` on Swarmfall in lockstep with `peers` peers, gate 25c's
/// seed, digest interval and input rate.
pub fn measure(root: []const u8, peers: u8, ticks: u64) !sim_harness.Report {
    return sim_harness.run(allocator, std.testing.io, root, .{
        .peers = peers,
        .model = .lockstep,
        .conditions = conditions,
        .ticks = ticks,
        .seed = 25,
        .digest_interval = 60,
        .input_rate = 0.15,
    });
}

fn printReport(peers: u8, report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("\nbandwidth, Swarmfall, {d} peers: {s}", .{ peers, out.written() });
}

/// What a run may cost at most, bytes a second: the pitch's "4 players on
/// ~5 KB/s" per peer, and a ceiling for each side under it.
const Ceiling = struct {
    peers: u8,
    /// The peers' average upload.
    per_peer: f64,
    /// The host's upload: in a star it relays every client's frames.
    host: f64,
    /// Any client's upload.
    client: f64,
};

/// The ratchet: 2026-10-02 measured 1,606 / 1,625 / 1,587 (two peers) and
/// 3,451 / 8,495 / 1,778 (four), where the first commit of the stream
/// measured 16,957 / 16,959 / 16,954 and 49,368 / 144,365 / 17,704. Lower
/// these when the wire gets cheaper; never raise them to let a change in.
const ceilings = [_]Ceiling{
    .{ .peers = 2, .per_peer = 2_000, .host = 2_000, .client = 2_000 },
    .{ .peers = 4, .per_peer = 5_000, .host = 9_500, .client = 2_200 },
};

test "lockstep bandwidth: Swarmfall with two and four peers at 150 ms / 5 % loss — bytes a second per peer, what they were for, under the pitch's 5 KB/s" {
    var copy = try Swarmfall.make();
    defer copy.deinit();
    const ticks = ticksToRun();
    for (ceilings) |ceiling| {
        var report = try measure(copy.root, ceiling.peers, ticks);
        defer report.deinit(allocator);
        try printReport(ceiling.peers, &report);
        try expect(report.refusal == null);
        try expect(report.in_sync);
        try expectEqual(@as(u32, 30), report.tick_rate);
        try expectEqual(@as(usize, ceiling.peers), report.peers.len);
        for (report.peers) |peer| {
            try expectEqual(peer.bytes_sent, peer.input_bytes + peer.header_bytes + peer.ping_bytes + peer.digest_bytes + peer.other_bytes);
        }
        try expect(report.bytes_per_second <= ceiling.per_peer);
        try expect(report.host_bytes_per_second <= ceiling.host);
        try expect(report.client_bytes_per_second_max <= ceiling.client);
    }
}
