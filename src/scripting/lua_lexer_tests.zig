const std = @import("std");
const lua_lexer = @import("lua_lexer.zig");

fn expectWords(expected: []const []const u8, text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const tokens = try lua_lexer.all(arena_state.allocator(), text);
    for (expected, 0..) |word, index| {
        try std.testing.expect(index < tokens.len);
        try std.testing.expectEqualStrings(word, tokens[index].of(text));
    }
    try std.testing.expectEqual(expected.len + 1, tokens.len);
}

test "lua_syntax lexer: names, numbers and signs, and no comment" {
    try expectWords(&.{ "local", "a", "=", "b", ".", "c", "..", "d", "...", "~=", "-", "3.5e-2", "//", "0x1p+4", "::", "x1", "::" }, "local a = b.c..d ... ~= -3.5e-2 // 0x1p+4 ::x1:: -- the rest");
    try expectWords(&.{ "a", "b" }, "a --[[ one\ntwo ]] b --[==[ ]] ]==]");
    try expectWords(&.{ "a", "[", "b", "]" }, "a[b] --[ not a long one\n");
    try expectWords(&.{ "1", "..", "2" }, "1 ..2");
}

test "lua_syntax lexer: a string's words, its lines and its escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = "'a\\'b' \"plain\" [==[two\nlines]]]==] \"x\\z\n   y\" last";
    const tokens = try lua_lexer.all(arena_state.allocator(), text);
    try std.testing.expectEqual(@as(?[]const u8, null), tokens[0].says(text));
    try std.testing.expectEqualStrings("plain", tokens[1].says(text).?);
    try std.testing.expectEqualStrings("two\nlines]]", tokens[2].says(text).?);
    try std.testing.expectEqual(@as(usize, 2), tokens[3].line);
    try std.testing.expectEqualStrings("last", tokens[4].of(text));
    try std.testing.expectEqual(@as(usize, 3), tokens[4].line);
}

test "lua_syntax lexer: a line ends as Lua ends it, whatever the file was saved with" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each of the five breaks is one line: after a comment, inside a long one
    // and a long string, after a backslash, and passed over by `\z`.
    const script = "a -- b\n --[[\n]] [[\n]] \"\\\n\\z\n \" last";
    for ([_][]const u8{ "\n", "\r\n", "\n\r", "\r" }) |line_end| {
        const text = try std.mem.replaceOwned(u8, arena, script, "\n", line_end);
        const tokens = try lua_lexer.all(arena, text);
        try std.testing.expectEqual(5, tokens.len);
        try std.testing.expectEqualStrings("last", tokens[3].of(text));
        try std.testing.expectEqual(6, tokens[3].line);
    }
    // Two of the same are two lines, and a string on one line has none in it.
    try std.testing.expectEqual(4, (try lua_lexer.all(arena, "\n\n\r\r x"))[0].line);
    try std.testing.expectError(error.NotLua, lua_lexer.all(arena, "'open\rx'"));
}

test "lua_syntax lexer: a text that is no Lua ends in an error, never in a loop" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "\"open", "'open\nx'", "[[open", "--[[ open", "a ? b", "\"x\\", "\x00", "[=[ x ]]" }) |text| {
        try std.testing.expectError(error.NotLua, lua_lexer.all(arena_state.allocator(), text));
    }
}
