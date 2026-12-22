//! The command a recording's video is made with, and what is read back from it.
const std = @import("std");
const builtin = @import("builtin");
const Patience = @import("../harness/patience.zig").Patience;
const video_maker = @import("video_maker.zig");
const args = @import("../cli/args.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn lineFor(trusted: bool, size: *[32]u8, rate: *[8]u8, out: *[video_maker.max_arguments][]const u8) ![]const []const u8 {
    return video_maker.arguments("/opt/zigame", .{
        .root = "/projects/my game",
        .replay = "replays/a.replay",
        .video = ".zigame/videos/a.mp4",
        .width = 1002,
        .height = 720,
        .trusted = trusted,
    }, size, rate, out);
}

test "the video maker's command line is one zigame reads" {
    var size: [32]u8 = undefined;
    var rate: [8]u8 = undefined;
    var out: [video_maker.max_arguments][]const u8 = undefined;
    const line = try lineFor(true, &size, &rate, &out);
    const invocation = try args.parse(line[1..]);
    try expectEqual(args.Command.capture, invocation.command);
    try expectEqualStrings("/projects/my game", invocation.dir.?);
    try expectEqualStrings("replays/a.replay", invocation.replay.?);
    try expectEqualStrings(".zigame/videos/a.mp4", invocation.out.?);
    try expectEqual(@as(?u32, 1002), invocation.width);
    try expectEqual(@as(?u32, 720), invocation.height);
    try expect(invocation.progress and invocation.trust);
}

test "an untrusted project's video is made without --trust" {
    var size: [32]u8 = undefined;
    var rate: [8]u8 = undefined;
    var out: [video_maker.max_arguments][]const u8 = undefined;
    for (try lineFor(false, &size, &rate, &out)) |argument| try expect(!std.mem.eql(u8, argument, "--trust"));
}

test "a video that is stopped, as closing the editor does, ends the ffmpeg that was making it" {
    // On Windows a job object holds them (`agent/process_tree_tests.zig`).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    // Stands in for the zigame that makes it: it starts a program that would go on until `go` is there.
    try tmp.dir.writeFile(io, .{
        .sub_path = "zigame",
        .data = "#!/bin/sh\n(echo progress 1/2; while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\nwait\n",
    });
    try tmp.dir.setFilePermissions(io, "zigame", @fromBackingInt(@intCast(0o755)), .{});
    const exe = try std.fs.path.join(std.testing.allocator, &.{ root, "zigame" });
    defer std.testing.allocator.free(exe);
    var made: video_maker.ProcessMaker = .{ .allocator = std.testing.allocator, .exe_path = exe };
    const maker = made.maker();
    try expect(maker.start(.{ .root = root, .replay = "a.replay", .video = "a.mp4", .width = 1280, .height = 720, .trusted = false }));
    var patience: Patience = .start(io, "the program that makes the video to start");
    while (maker.poll().running.total == 0) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    maker.stop();
    try tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "survived", .{}));
}

test "progress lines are read, and nothing else is one" {
    const halfway = video_maker.parseProgress("progress 150/300\r").?.running;
    try expectEqual(@as(u64, 150), halfway.done);
    try expectEqual(@as(u64, 300), halfway.total);
    try expectEqual(@as(u64, 5), video_maker.parseProgress("progress 9/5").?.running.done);
    for ([_][]const u8{ "", "progress", "progress x/3", "progress 3", "zigame: no GPU" }) |line| {
        try expect(video_maker.parseProgress(line) == null);
    }
}
