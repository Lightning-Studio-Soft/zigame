//! Tests for which words are up (`runtime/subtitles.zig`).
const std = @import("std");
const subtitles = @import("subtitles.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Subtitles = subtitles.Subtitles;

fn steps(now: *Subtitles, count: usize) void {
    for (0..count) |_| now.step();
}

/// The words that are up, one after the other.
fn expectUp(now: *const Subtitles, wanted: []const []const u8) !void {
    try expectEqual(wanted.len, now.slice().len);
    for (now.slice(), wanted) |*row, words| try expectEqualStrings(words, row.text());
}

test "a line stays as long as it was told, or as long as it takes to read" {
    var now: Subtitles = .{};
    now.say(.{ .text = "The gate is open.", .speaker = "Mira", .seconds = 2 }, 60);
    try expectEqualStrings("Mira", now.slice()[0].speaker());
    steps(&now, 119);
    try expectUp(&now, &.{"The gate is open."});
    steps(&now, 1);
    try expectUp(&now, &.{});

    // Two words need the least time there is, a long line its own.
    try expectEqual(@as(f32, 1.5), subtitles.readingSeconds("Go on."));
    const long = subtitles.readingSeconds("We have one night, and the river is already over the bridge.");
    try expect(long > 3 and long < 4.5);
    // One sign of these is a word.
    try expect(subtitles.readingSeconds("我們只有一個晚上了河水已經漫過橋") > subtitles.readingSeconds("sixteen letters."));
    try expectEqual(@as(f32, 10), subtitles.readingSeconds(&@as([190]u8, @splat('w'))));
    now.say(.{ .text = "Go on." }, 60);
    steps(&now, 89);
    try expectUp(&now, &.{"Go on."});
    steps(&now, 1);
    try expectUp(&now, &.{});
}

test "the same words again stay longer, and a fourth line takes the oldest one's place" {
    var now: Subtitles = .{};
    now.say(.{ .text = "[thunder]", .seconds = 1 }, 60);
    now.say(.{ .text = "Run!", .speaker = "Mira", .seconds = 5 }, 60);
    steps(&now, 50);
    now.say(.{ .text = "[thunder]", .seconds = 1 }, 60);
    try expectUp(&now, &.{ "Run!", "[thunder]" });
    steps(&now, 59);
    try expectUp(&now, &.{ "Run!", "[thunder]" });
    steps(&now, 1);
    try expectUp(&now, &.{"Run!"});
    // The same words from somebody else are another line.
    now.say(.{ .text = "Run!", .speaker = "Bo" }, 60);
    try expectUp(&now, &.{ "Run!", "Run!" });
    now.say(.{ .text = "Three" }, 60);
    now.say(.{ .text = "Four" }, 60);
    try expectUp(&now, &.{ "Run!", "Three", "Four" });
    try expectEqualStrings("Bo", now.slice()[0].speaker());
    // Words without any are none.
    now.say(.{ .text = "" }, 60);
    try expectEqual(@as(usize, 3), now.slice().len);
}

test "a person says one thing at a time: their next line takes the place of the one before" {
    var now: Subtitles = .{};
    now.say(.{ .text = "Wait.", .speaker = "Mira", .from = .{ .entity = 4 }, .seconds = 9 }, 60);
    now.say(.{ .text = "Did you hear that?", .speaker = "Mira", .from = .{ .entity = 4 }, .seconds = 9 }, 60);
    // Both said in one step: the game wants both read.
    try expectUp(&now, &.{ "Wait.", "Did you hear that?" });
    now.step();
    now.say(.{ .text = "Run!", .speaker = "Mira", .from = .{ .entity = 4 }, .seconds = 9 }, 60);
    try expectUp(&now, &.{ "Did you hear that?", "Run!" });
    now.clear();
    // Two guards are two people, and what nobody says is not one's.
    now.say(.{ .text = "Halt!", .speaker = "Guard", .from = .{ .entity = 5 } }, 60);
    now.say(.{ .text = "[thunder]" }, 60);
    now.step();
    now.say(.{ .text = "Who is there?", .speaker = "Guard", .from = .{ .entity = 6 } }, 60);
    now.say(.{ .text = "[rain]" }, 60);
    try expectUp(&now, &.{ "[thunder]", "Who is there?", "[rain]" });
}

test "the lines of a sound come one after the other, each in the place of the one before" {
    var now: Subtitles = .{};
    const run = now.newRun();
    now.say(.{ .text = "One", .run = run, .seconds = 9, .source = 7 }, 60);
    now.later(.{ .sound = 0, .line = 1, .from = .nowhere, .source = 7, .run = run, .steps = 30 });
    now.later(.{ .sound = 0, .line = 2, .from = .nowhere, .source = 7, .run = run, .steps = 90 });
    now.say(.{ .text = "[rain]", .seconds = 9 }, 60);
    steps(&now, 29);
    try expect(now.due() == null);
    now.step();
    const next = now.due().?;
    try expectEqual(@as(u32, 1), next.line);
    try expect(now.due() == null);
    now.say(.{ .text = "Two", .run = next.run, .source = next.source }, 60);
    try expectUp(&now, &.{ "[rain]", "Two" });

    // It is stopped halfway: the line it was at and the one to come go.
    now.silence(8);
    try expectUp(&now, &.{ "[rain]", "Two" });
    now.silence(7);
    try expectUp(&now, &.{"[rain]"});
    steps(&now, 200);
    try expect(now.due() == null);
}

test "more lines to come than there is room for are not said, and clearing takes them all" {
    var now: Subtitles = .{};
    for (0..subtitles.max_waiting + 9) |index| now.later(.{ .sound = 0, .line = @intCast(index), .from = .nowhere, .source = null, .run = 1, .steps = 1 });
    now.step();
    var count: usize = 0;
    while (now.due()) |line| : (count += 1) try expectEqual(count, line.line);
    try expectEqual(@as(usize, subtitles.max_waiting), count);
    now.say(.{ .text = "Here" }, 60);
    now.later(.{ .sound = 0, .line = 0, .from = .nowhere, .source = null, .run = 1, .steps = 1 });
    now.clear();
    now.step();
    try expect(now.due() == null);
    try expectUp(&now, &.{});
}
