//! The lines the editor's views send a lane's worker (`workers.pictureLine`,
//! `workers.cameraLine`) read back as the worker reads them (`worker.zig`).
const std = @import("std");
const testing = std.testing;
const api = @import("../ops/api.zig");
const workers = @import("workers.zig");
const worker = @import("worker.zig");

fn body(line: []const u8, word: []const u8) []const u8 {
    std.debug.assert(std.mem.startsWith(u8, line, word));
    return std.mem.trimEnd(u8, line[word.len..], "\n");
}

test "lane_views: a view's picture request reads back as the worker reads it, and a zero width stops it" {
    var buffer: [512]u8 = undefined;
    const line = try workers.pictureLine(&buffer, .{ .ring_path = "/dev/shm/zigame lane 7.ring", .width = 790, .height = 604, .interval_ms = 33 });
    const picture = worker.parsePicture(body(line, "picture ")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/dev/shm/zigame lane 7.ring", picture.path[0..picture.path_len]);
    try testing.expectEqual(@as(u32, 790), picture.width);
    try testing.expectEqual(@as(u32, 604), picture.height);
    try testing.expectEqual(@as(u32, 33), picture.interval_ms);

    const off = try workers.pictureLine(&buffer, .{ .ring_path = "/dev/shm/x.ring", .width = 0, .height = 604, .interval_ms = 33 });
    try testing.expectEqualStrings("picture off\n", off);
    try testing.expectEqual(@as(u32, 0), (worker.parsePicture(body(off, "picture ")) orelse return error.TestUnexpectedResult).width);
}

test "lane_views: a view's own camera reads back as the worker reads it; game goes back to the game's camera" {
    var buffer: [256]u8 = undefined;
    const pose: api.CameraPose = .{
        .position = .{ 4.5, 3.25, -6 },
        .forward = .{ -0.5, -0.25, 0.8 },
        .up = .{ 0, 1, 0 },
        .orthographic = true,
        .ortho_size = 12.5,
    };
    const line = try workers.cameraLine(&buffer, pose);
    const parsed = worker.parseCamera(body(line, "camera ")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualDeep(worker.CameraChoice{ .pose = pose }, parsed);

    const game = try workers.cameraLine(&buffer, null);
    try testing.expectEqualStrings("camera game\n", game);
    try testing.expectEqual(worker.CameraChoice.game, worker.parseCamera(body(game, "camera ")).?);

    // A stranger's line is refused whole: too few numbers, a word, a NaN.
    try testing.expect(worker.parseCamera("1 2 3") == null);
    try testing.expect(worker.parseCamera("1 2 3 0 0 1 0 1 0 0 x") == null);
    try testing.expect(worker.parseCamera("nan 2 3 0 0 1 0 1 0 0 10") == null);
    try testing.expect(worker.parseCamera("1 2 3 0 0 1 0 1 0 0 10 11") == null);
}
