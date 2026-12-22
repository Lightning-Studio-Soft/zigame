//! The command a recording's video is made with, and what is read back from it.
const std = @import("std");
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

test "progress lines are read, and nothing else is one" {
    const halfway = video_maker.parseProgress("progress 150/300\r").?.running;
    try expectEqual(@as(u64, 150), halfway.done);
    try expectEqual(@as(u64, 300), halfway.total);
    try expectEqual(@as(u64, 5), video_maker.parseProgress("progress 9/5").?.running.done);
    for ([_][]const u8{ "", "progress", "progress x/3", "progress 3", "zigame: no GPU" }) |line| {
        try expect(video_maker.parseProgress(line) == null);
    }
}
