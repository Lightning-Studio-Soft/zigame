//! A Lua file read as its words: what is a name, a number, a text and a sign,
//! on which line, with every comment left out.
const std = @import("std");
const lua_words = @import("lua_words.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectWords(source: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const words = try lua_words.read(arena.allocator(), source, "net-ok");
    try expectEqual(expected.len, words.list.len);
    for (expected, words.list) |text, word| try expectEqualStrings(text, word.text);
}

test "names, numbers, texts and signs are told apart, comments are left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const words = try lua_words.read(arena.allocator(),
        \\local x_1 = self:get("Health").current -- the wound
        \\if x_1 <= .5 then --[[ a long
        \\  one ]] x_1 = 0x1F .. 'it''s' end
        \\local page = [==[ first ]]
        \\second ]==] return
    , "net-ok");
    const Expected = struct { lua_words.Kind, []const u8, u32 };
    const all = [_]Expected{
        .{ .name, "local", 1 },   .{ .name, "x_1", 1 },                .{ .sign, "=", 1 },      .{ .name, "self", 1 },   .{ .sign, ":", 1 },
        .{ .name, "get", 1 },     .{ .sign, "(", 1 },                  .{ .text, "Health", 1 }, .{ .sign, ")", 1 },      .{ .sign, ".", 1 },
        .{ .name, "current", 1 }, .{ .name, "if", 2 },                 .{ .name, "x_1", 2 },    .{ .sign, "<=", 2 },     .{ .number, ".5", 2 },
        .{ .name, "then", 2 },    .{ .name, "x_1", 3 },                .{ .sign, "=", 3 },      .{ .number, "0x1F", 3 }, .{ .sign, "..", 3 },
        .{ .text, "it", 3 },      .{ .text, "s", 3 },                  .{ .name, "end", 3 },    .{ .name, "local", 4 },  .{ .name, "page", 4 },
        .{ .sign, "=", 4 },       .{ .text, " first ]]\nsecond ", 4 }, .{ .name, "return", 5 },
    };
    try expectEqual(all.len, words.list.len);
    for (all, words.list) |expected, word| {
        try expectEqual(expected[0], word.kind);
        try expectEqualStrings(expected[1], word.text);
        try expectEqual(expected[2], word.line);
    }
    // A word nobody wrote is nothing, and a text is never a keyword.
    try expect(!words.at(1000).is("end"));
    try expect(!(lua_words.Word{ .kind = .text, .text = "end", .line = 1 }).is("end"));
}

test "what a file leaves open ends with its line or with the file" {
    try expectWords("local a = \"open\nend", &.{ "local", "a", "=", "open", "end" });
    try expectWords("x = 'half\\", &.{ "x", "=", "half\\" });
    try expectWords("y = [[to the end", &.{ "y", "=", "to the end" });
    try expectWords("--[==[ never closed ]] end", &.{});
    try expectWords("t[1] = a[b[2]]", &.{ "t", "[", "1", "]", "=", "a", "[", "b", "[", "2", "]", "]" });
    try expectWords("'\\'' \"", &.{ "\\'", "" });
    try expectWords("", &.{});
}

test "a comment speaks for its own line, and for the one below it when it has its line to itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const words = try lua_words.read(arena.allocator(), "a()\n-- net-ok: a toy\nb()\nc() -- net-ok\nd()\n\ne()", "net-ok");
    const noted = [_]bool{ false, true, true, true, false, false, false };
    for (noted, 1..) |expected, line| try expectEqual(expected, words.isMeant(@intCast(line)));
    try expectEqual(@as(usize, 0), (try lua_words.read(arena.allocator(), "-- a toy\nb()", "net-ok")).meant.len);
}
