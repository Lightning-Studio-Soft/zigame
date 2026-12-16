//! The picture ring's file (`picture_ring.zig`). Another process reading a
//! worker's ring is `lanes/workers_e2e_tests.zig`'s.
const std = @import("std");
const builtin = @import("builtin");
const ring = @import("picture_ring.zig");

const testing = std.testing;
const io = testing.io;

fn ringPath(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    var real: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &real);
    return std.fmt.bufPrint(buffer, "{s}/lane.ring", .{real[0..length]});
}

fn fill(pixels: []u8, value: u8) void {
    @memset(pixels, value);
}

test "the reader gets the last whole frame, and nothing it has already seen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try ringPath(&tmp, &path_buffer);

    var writer = try ring.Writer.create(io, path, 8, 4);
    defer writer.close(io);
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(testing.allocator);
    try testing.expectEqual(@as(?ring.Frame, null), try ring.readLatest(io, testing.allocator, path, 0, &pixels));

    var frame: [8 * 4 * 4]u8 = undefined;
    for (1..5) |n| {
        fill(&frame, @intCast(n * 10));
        try testing.expectEqual(@as(u64, n), try writer.publish(io, &frame, 0));
    }
    const got = (try ring.readLatest(io, testing.allocator, path, 0, &pixels)).?;
    try testing.expectEqual(@as(u64, 4), got.sequence);
    try testing.expectEqual(@as(u32, 8), got.width);
    try testing.expectEqual(@as(u32, 4), got.height);
    try testing.expectEqual(@as(u32, 0), got.render_us);
    try testing.expectEqual(@as(usize, 128), pixels.items.len);
    for (pixels.items) |byte| try testing.expectEqual(@as(u8, 40), byte);
    try testing.expectEqual(@as(?ring.Frame, null), try ring.readLatest(io, testing.allocator, path, 4, &pixels));

    // Wrong sizes are refused, on both ends.
    try testing.expectError(error.InvalidSize, writer.publish(io, frame[0..64], 0));
    try testing.expectError(error.InvalidSize, ring.Writer.create(io, path, 0, 4));
    try testing.expectError(error.InvalidSize, ring.Writer.create(io, path, ring.max_width + 1, 4));

    // The file is this user's alone, and three slots past a 64-byte header.
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try testing.expectEqual(ring.header_bytes + 3 * 128, stat.size);
    if (builtin.os.tag != .windows) try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "a slot being rewritten reads as no frame, never as a torn one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try ringPath(&tmp, &path_buffer);
    var writer = try ring.Writer.create(io, path, 2, 2);
    defer writer.close(io);
    var frame: [16]u8 = @splat(7);
    _ = try writer.publish(io, &frame, 0);
    // The writer's first step on frame 4 (same slot as frame 1): the slot's mark cleared.
    var zero: [8]u8 = @splat(0);
    try writer.file.writePositionalAll(io, &zero, 40 + 8 * (1 % ring.slot_count));
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(testing.allocator);
    try testing.expectEqual(@as(?ring.Frame, null), try ring.readLatest(io, testing.allocator, path, 0, &pixels));

    // A file that is not a ring is refused.
    const not_a_ring: [200]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "other.ring", .data = &not_a_ring });
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buffer, "{s}/other.ring", .{std.fs.path.dirname(path).?});
    try testing.expectError(error.IoFailed, ring.readLatest(io, testing.allocator, other, 0, &pixels));
}

test "a ring's default place is memory on Linux, the given folder elsewhere" {
    const path = try ring.defaultPath(testing.allocator, io, "/scratch", "sky", 42);
    defer testing.allocator.free(path);
    if (builtin.os.tag == .linux and if (std.Io.Dir.accessAbsolute(io, "/dev/shm", .{})) |_| true else |_| false)
        try testing.expectEqualStrings("/dev/shm/zigame-lane-42-sky.ring", path)
    else {
        // Joined with this system's separator: the folder is the editor's
        // temp folder, a native path (`C:\...\Temp` on Windows).
        const expected = try std.fs.path.join(testing.allocator, &.{ "/scratch", "zigame-lane-42-sky.ring" });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, path);
    }
}

test "a frame says when its worker published it, on a clock every process on the machine shares" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try ringPath(&tmp, &path_buffer);
    var writer = try ring.Writer.create(io, path, 2, 2);
    defer writer.close(io);
    var frame: [16]u8 = @splat(9);
    const before = ring.now(io);
    _ = try writer.publish(io, &frame, 0);
    const after = ring.now(io);
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(testing.allocator);
    const got = (try ring.readLatest(io, testing.allocator, path, 0, &pixels)).?;
    try testing.expect(got.published_ns >= before and got.published_ns <= after);
    // The editor's side: how old the frame is, from that clock.
    try testing.expect(got.ageNs(after) <= after - before);
    // A ring written before the field existed reads as "not known".
    try testing.expectEqual(@as(i64, -1), (ring.Frame{ .sequence = 1, .width = 1, .height = 1 }).ageNs(after));
}
