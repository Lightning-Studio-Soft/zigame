//! `loose_json`: what Antigravity CLI takes from a file of settings is found,
//! and read as Go reads it.
const std = @import("std");
const loose_json = @import("loose_json.zig");

const testing = std.testing;

/// The texts behind `name` in `json`, a line each.
fn expectTexts(wanted: []const u8, name: []const u8, json: []const u8) !void {
    var lines: std.Io.Writer.Allocating = .init(testing.allocator);
    defer lines.deinit();
    var texts: loose_json.Texts = .{ .json = json, .name = name };
    while (texts.next()) |text| try lines.writer.print("{s}\n", .{text});
    errdefer std.debug.print("read wrongly: {s}\n", .{json});
    try testing.expectEqualStrings(wanted, lines.written());
}

test "every text behind the key is found, wherever and however often it stands" {
    try expectTexts("a\n", "name", "{\"name\":\"a\"}");
    try expectTexts("a\nb\nc\n", "name", "{\"name\":\"a\",\"other\":\"x\",\"name\" :\n\t\"b\",\"in\":[{\"name\":\"c\"}]}");
    try expectTexts("", "name", "{\"other\":\"name\",\"names\":\"x\",\"nam\":\"x\",\"name\":7,\"more\":\"x\"}");
    try expectTexts("name\n", "name", "{\"name\":\"name\",\"x\":\"y\"}");
    // A quote that is said is no end.
    try expectTexts("a\\\"b\\\\\n", "name", "{\"x\":\"\\\"name\\\":\\\"y\\\"\",\"name\":\"a\\\"b\\\\\",\"z\":\"\"}");
}

test "a comment is passed over, with whatever it says" {
    try expectTexts("a\n", "name", "// \"name\":\"x\n/* \"name\":\"y\" */{\"name\"/* \"one\" */:// \"two\"\n\"a\",}");
    try expectTexts("a\n", "name", "{\"address\":\"https://example.com/*\",\"name\":\"a\"}");
    // One that a carriage return does not end, and one that opens and never closes.
    try expectTexts("", "name", "{\"name\" // x\r:\"a\"}");
    try expectTexts("", "name", "{\"name\"/*/:\"a\"}");
}

test "a key counts in whatever letters Go takes for its own" {
    for ([_][]const u8{ "skill", "SKILL", "sKi\\u006cl", "\u{17f}kill", "\\u017f\u{212a}ill" }) |key| {
        const json = try std.mem.concat(testing.allocator, u8, &.{ "{\"", key, "\":\"a\"}" });
        defer testing.allocator.free(json);
        try expectTexts("a\n", "skill", json);
    }
    try expectTexts("", "skill", "{\"sk\u{131}ll\":\"a\",\"skill \":\"b\"}");
}

test "a file that is cut off, or no JSON at all, ends" {
    try expectTexts("a\n", "name", "{\"name\":\"a");
    try expectTexts("a\\\n", "name", "{\"name\":\"a\\");
    try expectTexts("a\n", "name", "{\"name\":\"a\"} \"more");
    for ([_][]const u8{ "", "\"", "\\", "/", "/*", "//", "\"name\"", "\"name\":", "name:\"a\"", "'name':\"a\"" }) |json| try expectTexts("", "name", json);
}

test "a text is read as Go reads it: what is broken in it is one broken letter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][2][]const u8{
        .{ "people/{user}", "people/{user}" },
        .{ "a\\/b\\\\c\\\"d\\u0065\\n\\t", "a/b\\c\"de\n\t" },
        .{ "\\ud83d\\ude00 \u{1f600} \u{e9}", "\u{1f600} \u{1f600} \u{e9}" },
        .{ "a\\ud83dx", "a\u{fffd}x" },
        .{ "\\ud83d\\u0041\\ude00", "\u{fffd}A\u{fffd}" },
        .{ "a\xffb\xc3", "a\u{fffd}b\u{fffd}" },
        .{ "\xed\xa0\x80", "\u{fffd}\u{fffd}\u{fffd}" },
        .{ "end\\", "end\\" },
        .{ "\\u12", "u12" },
    }) |case| try testing.expectEqualStrings(case[1], try loose_json.plain(arena_state.allocator(), case[0]));
}
