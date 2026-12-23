//! What the editor does to words before it draws them, without a window.
const std = @import("std");
const theme_dvui = @import("theme_dvui.zig");

const expectEqualStrings = std.testing.expectEqualStrings;

test "theme_dvui: a text that is too long for a field ends before a letter, never inside one" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "sound", "sound\x00\x00\x00" },
        // Seven letters have room, and the zero after them.
        .{ "sounds", "sounds\x00\x00" },
        .{ "soundtrack", "soundtr\x00" },
        // "é" is two bytes: a fourth one would leave its first behind.
        .{ "ééééé", "ééé\x00\x00" },
        .{ "aéééé", "aééé\x00" },
        .{ "日本語", "日本\x00\x00" },
        .{ "", "\x00\x00\x00\x00\x00\x00\x00\x00" },
    };
    for (cases) |case| {
        var field: [8]u8 = @splat('x');
        theme_dvui.fillField(&field, case[0]);
        try expectEqualStrings(case[1], &field);
    }
}

/// One unit of width a character.
const Letters = struct {
    pub fn of(_: Letters, text: []const u8) f32 {
        return @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
    }
};

test "theme_dvui: a path longer than its line loses folders in its middle, and nothing else changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { f32, []const u8, []const u8 }{
        .{ 40, "Writes .github/workflows/zigame-publish.yml: now", "Writes .github/workflows/zigame-publish.yml: now" },
        .{ 30, "Writes .github/workflows/zigame-publish.yml: now", "Writes .github/…/zigame-publish.yml: now" },
        // Its nearest folders are the ones that tell.
        .{ 24, "in /home/you/games/sky/assets/fox.png", "in /…/sky/assets/fox.png" },
        .{ 14, "in C:\\Users\\You\\sky\\fox.png", "in C:\\…\\fox.png" },
        // Nothing shorter is left: the file's name stays.
        .{ 4, "at a/b/zigame.yml", "at a/…/zigame.yml" },
        // A link is worth nothing without its middle, and a word has none.
        .{ 10, "see https://example.com/a/b/c", "see https://example.com/a/b/c" },
        .{ 10, "and/or somethingverylong a/b", "and/or somethingverylong a/b" },
        // The first frame has no room yet.
        .{ 0, "a/b/c", "a/b/c" },
    };
    for (cases) |case| try expectEqualStrings(case[2], try theme_dvui.shortenPaths(arena.allocator(), case[1], case[0], Letters{}));
}
