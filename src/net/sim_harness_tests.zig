//! The harness itself: two real Sessions on a loopback agree in lockstep and
//! in rollback; a scene with physics plays under both; the report says what
//! happened, in JSON and in words.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "two sessions on a loopback stay in sync in lockstep, and the report says so" {
    var project = try test_project.create();
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{ .model = .lockstep, .ticks = 120, .digest_interval = 30 });
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    try expect(report.in_sync);
    try expect(report.desync == null);
    try expectEqual(@as(usize, 2), report.peers.len);
    try expectEqual(@as(u64, 120), report.peers[0].ticks);
    try expectEqual(@as(u64, 120), report.peers[1].ticks);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expect(report.digests_compared >= 3);
    try expect(report.peers[0].bytes_sent > 0);
    try expect(report.bytes_per_second > 0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    try expect(std.mem.indexOf(u8, out.written(), "in sync") != null);
    try expect(std.mem.indexOf(u8, out.written(), "slot 2") != null);
    out.clearRetainingCapacity();
    try report.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("in_sync").?.bool);
    try expectEqual(@as(usize, 2), parsed.value.object.get("peers").?.array.items.len);
}

test "the report says what every byte was for: input, headers, pings, digests and the rest add up to what each peer sent" {
    var project = try test_project.create();
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .lockstep,
        .ticks = 240,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 10, .loss_percent = 5 },
        .seed = 11,
    });
    defer report.deinit(allocator);
    try expect(report.in_sync);
    var input: f64 = 0;
    for (report.peers) |peer| {
        try expect(peer.bytes_sent > 0);
        try expectEqual(peer.bytes_sent, peer.input_bytes + peer.header_bytes + peer.ping_bytes + peer.digest_bytes + peer.other_bytes);
        try expect(peer.input_bytes > 0);
        try expect(peer.header_bytes > 0);
        try expect(peer.ping_bytes > 0);
        try expect(peer.digest_bytes > 0);
        try expect(peer.bytes_sent_per_second > 0);
        input += @floatFromInt(peer.input_bytes);
    }
    // The averages are the peers' bytes over the simulated seconds.
    const seconds = @as(f64, @floatFromInt(report.ticks)) / 60.0;
    try std.testing.expectApproxEqRel(input / 2.0 / seconds, report.input_bytes_per_second, 1e-9);
    const parts = report.input_bytes_per_second + report.header_bytes_per_second + report.ping_bytes_per_second + report.digest_bytes_per_second + report.other_bytes_per_second;
    try std.testing.expectApproxEqRel(report.bytes_per_second, parts, 1e-9);
    try expectEqual(report.peers[0].bytes_sent_per_second, report.host_bytes_per_second);
    try expectEqual(report.peers[1].bytes_sent_per_second, report.client_bytes_per_second_max);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    try expect(std.mem.indexOf(u8, out.written(), "per peer: input") != null);
    out.clearRetainingCapacity();
    try report.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("input_bytes_per_second") != null);
    try expect(parsed.value.object.get("peers").?.array.items[0].object.get("header_bytes") != null);
}

test "a project whose net.tick_rate is 30 plays lockstep at 30 Hz: half the input messages, the game stepped every frame, in sync" {
    var project = try test_project.create();
    defer project.deinit();
    try test_project.setTickRate(&project, 30);
    const options = sim_harness.Options{
        .model = .lockstep,
        .ticks = 600,
        .digest_interval = 60,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 10, .loss_percent = 5 },
        .seed = 13,
    };
    var at_60 = blk: {
        var forced = options;
        forced.tick_rate = 60;
        break :blk try sim_harness.run(allocator, std.testing.io, project.root, forced);
    };
    defer at_60.deinit(allocator);
    var at_30 = try sim_harness.run(allocator, std.testing.io, project.root, options);
    defer at_30.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try at_60.writeText(&out.writer);
    try at_30.writeText(&out.writer);
    std.debug.print("\n{s}", .{out.written()});
    try expect(at_60.in_sync);
    try expect(at_30.in_sync);
    try expectEqual(@as(u32, 60), at_60.tick_rate);
    try expectEqual(@as(u32, 30), at_30.tick_rate);
    try expect(std.mem.indexOf(u8, out.written(), "lockstep at 30 Hz") != null);
    for (at_30.peers, at_60.peers) |slow, fast| {
        // Every fixed step ran, whatever the rate: the ticks are 60 Hz steps.
        try expectEqual(@as(u64, 600), slow.ticks);
        try expectEqual(@as(u64, 600), fast.ticks);
        try expectEqual(@as(u32, 30), slow.tick_rate);
        // An input message a tick: about half as many, and half the frames.
        try expect(@as(f64, @floatFromInt(slow.input_messages_sent)) <= 0.6 * @as(f64, @floatFromInt(fast.input_messages_sent)));
        try expect(@as(f64, @floatFromInt(slow.input_bytes)) <= 0.6 * @as(f64, @floatFromInt(fast.input_bytes)));
    }
    // A digest a second at either rate.
    try expect(at_30.digests_compared >= 16);
    try expect(at_30.bytes_per_second < at_60.bytes_per_second);
}

test "a lockstep match pings once a second: its input already keeps the link alive" {
    var project = try test_project.create();
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .lockstep,
        .ticks = 1200,
        .digest_interval = 60,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 10, .loss_percent = 5 },
        .seed = 17,
    });
    defer report.deinit(allocator);
    try expect(report.in_sync);
    std.debug.print("\nlockstep pings: {d:.0} bytes/s per peer\n", .{report.ping_bytes_per_second});
    // A ping and a pong a second each way (16 bytes and a 4-byte message
    // header each), plus the lobby's before the start: where four a second
    // were 130.
    try expect(report.ping_bytes_per_second <= 60);
    try expect(report.ping_bytes_per_second > 0);
    for (report.peers) |peer| try expect(peer.rtt_ms > 0);
}

test "two sessions through latency and loss stay in sync in rollback, with rollbacks to show for it" {
    var project = try test_project.create();
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 240,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 100, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.3,
        .seed = 7,
    });
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    if (!report.in_sync) {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try report.writeText(&out.writer);
        std.debug.print("{s}", .{out.written()});
    }
    try expect(report.in_sync);
    try expect(report.desync == null);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expect(report.peers[0].rollbacks + report.peers[1].rollbacks > 0);
    try expect(report.peers[0].saves >= 240);
    try expect(report.peers[0].snapshot_bytes > 0);
    try expectEqual(@as(u64, 0), report.peers[0].late_frames);
    try expectEqual(@as(u32, 0), report.peers[0].warnings);
}

test "a scene with physics runs under rollback and under lockstep" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "phys" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "top_down_2d", "phys", .{ .git = false });
    project.deinit();
    var rollback = try sim_harness.run(allocator, std.testing.io, root, .{ .model = .rollback, .ticks = 60, .digest_interval = 20, .conditions = .{ .latency_ms = 50 }, .input_delay = 1 });
    defer rollback.deinit(allocator);
    try expect(rollback.refusal == null);
    try expect(rollback.in_sync);
    try expect(rollback.peers[0].resimulated > 0);
    var lockstep = try sim_harness.run(allocator, std.testing.io, root, .{ .model = .lockstep, .ticks = 60, .digest_interval = 20 });
    defer lockstep.deinit(allocator);
    try expect(lockstep.refusal == null);
    try expect(lockstep.in_sync);
}

test "the options are checked: one peer, nine peers, an impossible wire" {
    var project = try test_project.create();
    defer project.deinit();
    try std.testing.expectError(error.InvalidPeerCount, sim_harness.run(allocator, std.testing.io, project.root, .{ .peers = 1, .ticks = 1 }));
    try std.testing.expectError(error.InvalidPeerCount, sim_harness.run(allocator, std.testing.io, project.root, .{ .peers = 9, .ticks = 1 }));
    try std.testing.expectError(error.InvalidConditions, sim_harness.run(allocator, std.testing.io, project.root, .{ .conditions = .{ .loss_percent = 150 }, .ticks = 1 }));
    try std.testing.expectError(error.ProjectFailed, sim_harness.run(allocator, std.testing.io, "C:/nowhere/at/all", .{ .ticks = 1 }));
}
