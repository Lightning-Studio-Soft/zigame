const std = @import("std");
const button_run = @import("button_run.zig");
const font_metrics = @import("font_metrics.zig");
const text_lines = @import("text_lines.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Every character 6 pixels wide at a size of 10.
const mono = font_metrics.builtin(true, false);

fn expectLines(text: []const u8, room: f32, wanted: []const []const u8) !void {
    var lines: std.ArrayList(text_lines.Line) = .empty;
    defer lines.deinit(allocator);
    try text_lines.wrap(allocator, mono, text, 10, room, &lines);
    try expectEqual(wanted.len, lines.items.len);
    for (wanted, lines.items) |line, found| {
        try expectEqualStrings(line, found.of(text));
        try std.testing.expectApproxEqAbs(mono.width(line, 10), found.width, 0.001);
        try expect(found.width <= room);
    }
}

test "a paragraph breaks at spaces, and a word too long breaks where it must" {
    try expectLines("the old mill", 60, &.{ "the old", "mill" });
    try expectLines("the old mill", 72, &.{"the old mill"});
    try expectLines("unbreakable", 36, &.{ "unbrea", "kable" });
    try expectLines("a unbreakable", 36, &.{ "a", "unbrea", "kable" });
    try expectLines("one\ntwo\n\nthree", 600, &.{ "one", "two", "", "three" });
    try expectLines("spaces    here", 40, &.{ "spaces", "here" });
    try expectLines("", 60, &.{});
    // Narrower than one letter: a letter a line, never an endless loop.
    var lines: std.ArrayList(text_lines.Line) = .empty;
    defer lines.deinit(allocator);
    try text_lines.wrap(allocator, mono, "abc", 10, 1, &lines);
    try expectEqual(@as(usize, 3), lines.items.len);
    // Between two characters, never inside one.
    lines.clearRetainingCapacity();
    try text_lines.wrap(allocator, mono, "éééé", 10, 13, &lines);
    try expectEqual(@as(usize, 2), lines.items.len);
    try expectEqualStrings("éé", lines.items[0].of("éééé"));
}

test "a button drawn in a line is never broken in two, whatever stands on it" {
    var buffer: [button_run.max_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try button_run.write(&writer, .{ .shape = .key, .legend = "Num Lock" });
    const key = writer.buffered();
    const text = try std.fmt.allocPrint(allocator, "press {s} now", .{key});
    defer allocator.free(text);
    // Room for the button alone, and then for the word behind it as well.
    const alone = mono.width(key, 10);
    try expect(alone > mono.width("press", 10) and alone < mono.width("Num Lock", 10));
    try expectLines(text, alone, &.{ "press", key, "now" });
    try expectLines(text, alone + 25, &.{ "press", text[6..] });
    try expectLines(text, 600, &.{text});
}

test "a text is as tall as its lines, and a line says where the one after it begins" {
    try std.testing.expectApproxEqAbs(@as(f32, 26), try text_lines.height(allocator, mono, "the old mill", 10, 60), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 13), try text_lines.height(allocator, mono, "", 10, 60), 0.001);
    var lines: std.ArrayList(text_lines.Line) = .empty;
    defer lines.deinit(allocator);
    // Past the spaces at a break, past a `\n`, and at a break inside a word.
    try text_lines.wrap(allocator, mono, "the old  mill\nunbreakable", 10, 50, &lines);
    try expectEqual(@as(usize, 4), lines.items.len);
    try expectEqual([2]u32{ 7, 9 }, .{ lines.items[0].end, lines.items[0].next });
    try expectEqual([2]u32{ 13, 14 }, .{ lines.items[1].end, lines.items[1].next });
    try expectEqual(lines.items[2].end, lines.items[2].next);
    try expectEqual([2]u32{ 25, 25 }, .{ lines.items[3].end, lines.items[3].next });
}
