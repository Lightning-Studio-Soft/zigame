//! What may be typed in a field: `src/ui/text_rules.zig`.
const std = @import("std");
const text_rules = @import("text_rules.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn expectAllowed(allow: []const u8, allowed: []const u8, refused: []const u8) !void {
    for ([_]struct { []const u8, bool }{ .{ allowed, true }, .{ refused, false } }) |case| {
        var letters = (try std.unicode.Utf8View.init(case[0])).iterator();
        while (letters.nextCodepoint()) |letter| {
            errdefer std.debug.print("allow \"{s}\", letter {u}\n", .{ allow, letter });
            try expectEqual(case[1], text_rules.allows(allow, letter));
        }
    }
}

fn expectMatch(pattern: []const u8, right: []const []const u8, wrong: []const []const u8) !void {
    try expectEqual(@as(?[]const u8, null), text_rules.problem(pattern));
    for ([_]struct { []const []const u8, bool }{ .{ right, true }, .{ wrong, false } }) |case| {
        for (case[0]) |text| {
            errdefer std.debug.print("pattern \"{s}\", text \"{s}\"\n", .{ pattern, text });
            try expectEqual(case[1], text_rules.matches(pattern, text));
        }
    }
}

test "allow says which characters may be typed" {
    try expectAllowed("", "aZ9 é!", "");
    try expectAllowed("0-9", "0459", "a -é");
    try expectAllowed("a-zA-Z0-9_", "az09_", "-é ");
    try expectAllowed("^<>", "a-é ", "<>");
    try expectAllowed("\\w\\s", "aé9_ ש字", "-!<");
    // A dash at the end is a dash, and a lone ^ is one.
    try expectAllowed("0-9.-", "0.-", "a");
    try expectAllowed("^", "^", "a");
    try expectAllowed("à-ÿ", "éñ", "az");
    try expectAllowed("\\]\\\\", "]\\", "[");
}

test "a pattern is held against the whole of what was typed" {
    try expectMatch("", &.{ "", "anything" }, &.{});
    try expectMatch("\\w{3,16}", &.{ "abc", "Zoë_99", "abcdefghijklmnop" }, &.{ "", "ab", "abcdefghijklmnopq", "a b" });
    try expectMatch("[A-Z]{4}", &.{"ROOM"}, &.{ "ROO", "ROOMS", "room" });
    try expectMatch(".+@.+\\..+", &.{ "a@b.c", "a.b@c.d.e" }, &.{ "a@b", "@b.c", "a@b." });
    try expectMatch("\\d{1,3}|max", &.{ "7", "120", "max" }, &.{ "", "1200", "maximum", "7max" });
    try expectMatch("[^ ]*", &.{ "", "none" }, &.{"a b"});
    try expectMatch("a{2,}b?", &.{ "aa", "aaaab" }, &.{ "a", "aabb" });
    try expectMatch("[]x]+", &.{"]x]"}, &.{"y"});
    try expectMatch("a|", &.{ "a", "" }, &.{"b"});
}

test "a pattern that is none says what is wrong with it, and lets everything through" {
    for ([_][]const u8{ "[a-z", "*a", "a{x}", "a{3,2}", "a{0}", "(a)", "a{300}", "a{", "ab|+", "a{200}b{200}c{200}" }) |bad| {
        errdefer std.debug.print("pattern \"{s}\"\n", .{bad});
        try expect(text_rules.problem(bad) != null);
        try expect(text_rules.matches(bad, "whatever"));
    }
}

test "no pattern makes a game wait, whatever is typed" {
    // The kind a backtracking matcher never comes back from.
    const text: [16 * 1024]u8 = @splat('a');
    try expect(!text_rules.matches("a*a*a*a*a*a*a*a*a*a*b", &text));
    try expect(text_rules.matches("a*a*a*a*a*a*a*a*a*a*", &text));
}
