//! `built_names.zig`: the names a line of code puts together, and the files
//! they can mean.
const std = @import("std");
const built_names = @import("built_names.zig");

const testing = std.testing;

test "built names: what is on a line, and a star for what is not" {
    const cases = [_]struct { line: []const u8, names: []const []const u8 }{
        .{ .line = "play(\"assets/a.wav\", 1 + x)", .names = &.{"assets/a.wav"} },
        .{ .line = "map = \"assets/level_\" .. number .. \".png\"", .names = &.{"assets/level_*.png"} },
        .{ .line = "map = 'assets/' .. \"levels/\" .. number", .names = &.{"assets/levels/*"} },
        .{ .line = "return folder .. \"/\" .. name .. '.png'", .names = &.{"*/*.png"} },
        .{ .line = "return folder ..", .names = &.{} },
        .{ .line = "const path = root ++ \"/ship.glb\";", .names = &.{"*/ship.glb"} },
        .{ .line = "path = (\"assets/\" .. side) .. \"/ship.glb\"", .names = &.{"assets/*/ship.glb"} },
        // Two names, and one with a choice in it: as wide as they can be.
        .{ .line = "swap(\"a/\" .. x, \"b/\" .. y)", .names = &.{ "a/*", "b/*" } },
        .{ .line = "\"a/\" .. (x == 1 and \"b\" or \"c\") .. \".png\"", .names = &.{ "a/*", "b", "c*.png" } },
        .{ .line = "string.format(\"assets/%s/%02d.png\", side, number)", .names = &.{"assets/*/*.png"} },
        .{ .line = "bufPrint(&buffer, \"assets/{s}.glb\", .{name})", .names = &.{"assets/*.glb"} },
        .{ .line = "`assets/${side}.glb` '100% sure' 'a}{'", .names = &.{ "100*ure", "a}{" } },
        .{ .line = "\"assets\\\\levels\\\\1.png\"", .names = &.{"assets/levels/1.png"} },
        // The apostrophe of a comment, and a quote inside one.
        .{ .line = "-- the boss's own: \"assets/boss.glb\"", .names = &.{"assets/boss.glb"} },
        .{ .line = "say(\"a \\\"b\\\" c\", 'd')", .names = &.{ "a /\"b/\" c", "d" } },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.line});
        var names: built_names.Names = .{ .line = case.line };
        for (case.names) |expected| try testing.expectEqualStrings(expected, names.next() orelse return error.TooFew);
        try testing.expectEqual(null, names.next());
    }
}

test "built names: one longer than any path is cut, and fits what it began as" {
    const long: [400]u8 = @splat('x');
    var buffer: [512]u8 = undefined;
    var names: built_names.Names = .{ .line = try std.fmt.bufPrint(&buffer, "\"assets/{s}.png\"", .{&long}) };
    const name = names.next().?;
    try testing.expect(name.len < 300);
    try testing.expectStringEndsWith(name, "x*");
}

test "built names: which of them are files, and which files they fit" {
    for ([_][]const u8{ "assets/a", "a.png", "hop.wav", "*.ogg", "title.ttf", "levels/level_*", "*/track_*", "packages/x/y", "assets/a.glb#Hat" }) |name| {
        errdefer std.debug.print("of {s}\n", .{name});
        try testing.expect(built_names.isFile(name));
    }
    for ([_][]const u8{ "", "*", "*/*", "HP: *", "hero", "levels/one", "* / *" }) |name| {
        errdefer std.debug.print("of {s}\n", .{name});
        try testing.expect(!built_names.isFile(name));
    }
    const fitting = [_]struct { pattern: []const u8, path: []const u8, fits: bool }{
        .{ .pattern = "assets/levels/level_*.png", .path = "assets/levels/level_12.png", .fits = true },
        .{ .pattern = "assets/levels/level_*.png", .path = "assets/levels/level_12.png.bak", .fits = false },
        .{ .pattern = "levels/level_*.png", .path = "assets/levels/level_12.png", .fits = true },
        .{ .pattern = "level_*.png", .path = "assets/levels/level_12.png", .fits = true },
        .{ .pattern = "level_*.png", .path = "assets/levels/my_level_12.png", .fits = false },
        .{ .pattern = "*/ship.glb", .path = "assets/red/ship.glb", .fits = true },
        .{ .pattern = "*/ship.glb", .path = "assets/red/airship.glb", .fits = false },
        .{ .pattern = "*a*ab*", .path = "assets/aab", .fits = true },
        .{ .pattern = "assets/*", .path = "assets/any/thing.ogg", .fits = true },
        .{ .pattern = "music/*", .path = "assets/any/music/thing.ogg", .fits = false },
        .{ .pattern = "", .path = "assets/a.png", .fits = false },
    };
    for (&fitting) |*case| {
        errdefer std.debug.print("of {s} and {s}\n", .{ case.pattern, case.path });
        try testing.expectEqual(case.fits, built_names.fits(case.pattern, case.path));
    }
}
