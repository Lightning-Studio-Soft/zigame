//! `built_names.zig`: the names a line of code puts together, and the files
//! they can mean.
const std = @import("std");
const built_names = @import("built_names.zig");
const WorkClock = @import("../harness/work_clock.zig").WorkClock;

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
        // What a bracket or a function gives is not always the text in it.
        .{ .line = "sprite((x == 1 and \"b\" or \"c\") .. \".png\")", .names = &.{ "b", "*.png" } },
        .{ .line = "folder .. (x == 1 and \"b\" or \"c\") .. \".png\"", .names = &.{ "b", "*.png" } },
        .{ .line = "play(table.concat({ \"a\", name }, \"/\") .. \".wav\")", .names = &.{ "a", "*.wav" } },
        .{ .line = "play(\"a/\" .. table.concat(parts, \"/\") .. \".wav\")", .names = &.{ "a/*", "/*.wav" } },
        .{ .line = "pick(\"assets/\" .. x) .. \"/ship.glb\"", .names = &.{"*/ship.glb"} },
        .{ .line = "return (\"assets/\" .. x) .. \"/ship.glb\"", .names = &.{"assets/*/ship.glb"} },
        .{ .line = "string.format(\"assets/%s/%02d.png\", side, number)", .names = &.{"assets/*/*.png"} },
        .{ .line = "bufPrint(&buffer, \"assets/{s}.glb\", .{name})", .names = &.{"assets/*.glb"} },
        .{ .line = "`assets/${side}.glb` '100% sure' 'a}{'", .names = &.{ "100*ure", "a}{" } },
        .{ .line = "\"assets\\\\levels\\\\1.png\"", .names = &.{"assets/levels/1.png"} },
        // The apostrophe of a comment, and a quote inside one.
        .{ .line = "-- the boss's own: \"assets/boss.glb\"", .names = &.{"assets/boss.glb"} },
        .{ .line = "say(\"a \\\"b\\\" c\", 'd')", .names = &.{ "a /\"b/\" c", "d" } },
        // Lua's long brackets, and what only looks like them.
        .{ .line = "play([[assets/a.wav]], 1)", .names = &.{"assets/a.wav"} },
        .{ .line = "map = [==[assets/]==] .. name .. [[.png]]", .names = &.{"assets/*.png"} },
        .{ .line = "[=[a]]b]=] .. \"c\"", .names = &.{"a]]bc"} },
        .{ .line = "t[1][\"a\"] = [[b", .names = &.{"a"} },
        .{ .line = "[=", .names = &.{} },
        .{ .line = "[[a]", .names = &.{} },
        // What `gsub` gives back is no text of its own; the name goes on behind it.
        .{ .line = "normal = path:gsub(\"%.png$\", \"\") .. \"_n.png\"", .names = &.{ "%.png$", "*_n.png" } },
        .{ .line = "icon = folder .. name:lower():gsub(\" \", \"_\") .. \".png\"", .names = &.{ " ", "*.png" } },
        .{ .line = "\"assets/\" .. path:gsub('a', 'b') .. \".png\"", .names = &.{ "assets/*", "a", "*.png" } },
        // A name with parts that the game puts in itself.
        .{ .line = "(\"assets/cards/SUIT_RANK.png\"):gsub(\"SUIT\", suit):gsub(\"RANK\", rank)", .names = &.{ "assets/cards/*_*.png", "SUIT", "RANK" } },
        .{ .line = "(\"assets/{suit}.png\"):gsub(\"{suit}\", suit)", .names = &.{ "assets/*.png", "*" } },
        .{ .line = "(\"assets/cards/$suit.png\"):gsub(\"%$suit\", suit)", .names = &.{ "assets/*", "%$suit" } },
        .{ .line = "(\"assets/cards/SUIT.png\"):gsub(what, suit)", .names = &.{"assets/*"} },
        .{ .line = "(\"assets/a.png\"):gsub(what, \"b\")", .names = &.{ "assets/*", "b" } },
        .{ .line = "(\"Hello NAME\"):gsub(\"%w+\", name)", .names = &.{ "Hello NAME", "%w+" } },
        // From here is where every name begins.
        .{ .line = "\"./assets/a.wav\" './' [[././b]]", .names = &.{ "assets/a.wav", "", "b" } },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.line});
        var names: built_names.Names = .{ .line = case.line };
        for (case.names) |expected| try testing.expectEqualStrings(expected, names.next() orelse return error.TooFew);
        try testing.expectEqual(null, names.next());
    }
}

test "built names: where there can be another text than the one that is written, both are told" {
    const cases = [_]struct { line: []const u8, name: []const u8, written: []const u8 }{
        .{ .line = "(self.folder or \"assets/foes\") .. \"/\" .. name", .name = "*/*", .written = "assets/foes*/*" },
        .{ .line = "(big and \"assets/boss\" or \"assets/foe\") .. \"/\" .. name", .name = "*/*", .written = "assets/foe*/*" },
        .{ .line = "skin(\"assets/foes/\") .. kind .. \"_\" .. n", .name = "*_*", .written = "assets/foes/*_*" },
        .{ .line = "skin(first(\"assets/\") .. \"foes\") .. \"/ship.glb\"", .name = "*/ship.glb", .written = "assets/*foes*/ship.glb" },
        // Nothing else can stand there, or nothing of it does.
        .{ .line = "(\"assets/\" .. side) .. \"/\" .. name", .name = "assets/*/*", .written = "assets/*/*" },
        .{ .line = "path:gsub(\"%.png$\", \"\") .. \"/\" .. name", .name = "*/*", .written = "*/*" },
        // The bracket that ends is one in the search's, or the search's own.
        .{ .line = "path:gsub(\"hero\", (folder or \"foes\") .. \"/\" .. name)", .name = "*/*", .written = "foes*/*" },
        .{ .line = "path:gsub(\"hero\", (folder or \"foes\")) .. \"/\" .. name", .name = "*/*", .written = "*/*" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.line});
        var names: built_names.Names = .{ .line = case.line };
        while (names.next()) |_| {}
        try testing.expectEqualStrings(case.name, names.name());
        var again: built_names.Names = undefined;
        try testing.expectEqualStrings(case.written, names.withText(&again).name());
    }
}

test "built names: what a text is compared with or looked for in is told from a name" {
    for ([_][]const u8{
        "if path:sub(1, 7) == \"assets/\" then",
        "if (path ~= ('assets/')) then",
        "if \"assets/\" == path then",
        "if path:find(\"assets/\", 1, true) then",
        "if path:find \"assets/\" then",
        "local rest = string.match(path, [[^assets/]])",
        "path = path:gsub(\"assets/\", \"\")",
        "if (std.mem.startsWith(u8, path, \"assets/\")) {",
        "if (path != \"assets/\") {",
    }) |line| {
        errdefer std.debug.print("of {s}\n", .{line});
        var names: built_names.Names = .{ .line = line };
        while (names.next()) |_| try testing.expect(names.isTest());
    }
    for ([_][]const u8{
        "local path = \"assets/\" .. name",
        "local path = folder == 1 and \"assets/\" .. name",
        "play(find(name), \"assets/a.wav\")",
        "return \"assets/\"",
        "local match = \"assets/\"",
        "x = {find(1), \"assets/\"}",
    }) |line| {
        errdefer std.debug.print("of {s}\n", .{line});
        var names: built_names.Names = .{ .line = line };
        while (names.next()) |_| try testing.expect(!names.isTest());
    }
}

test "built names: what a call puts in the place of another text can be a part of a name" {
    const cases = [_]struct { line: []const u8, patterns: []const ?[]const u8 }{
        .{ .line = "path:gsub(\"%.png$\", \"_n.png\")", .patterns = &.{ null, "*_n.png*" } },
        .{ .line = "path:gsub(\"diffuse\", \"normal\")", .patterns = &.{ null, "*normal*" } },
        .{ .line = "path:gsub(\"(%.%a+)$\", \"_n%1\")", .patterns = &.{ null, "*_n*" } },
        .{ .line = "path:gsub(\"%w+\", { hero = \"boss\" })", .patterns = &.{ null, "*boss*" } },
        .{ .line = "path:gsub(\"hero\", (\"boss\" .. rank))", .patterns = &.{ null, "*boss*" } },
        .{ .line = "path:gsub(\"hero\", last and \"boss\" or (\"foe\" .. rank))", .patterns = &.{ null, "*boss*", "*foe*" } },
        .{ .line = "play(path:gsub(\"hero\", kind) or \"assets/a.wav\")", .patterns = &.{ null, null } },
        .{ .line = "string.gsub(path, \"diffuse\", \"normal\")", .patterns = &.{ "*diffuse*", "*normal*" } },
        .{ .line = "std.mem.replaceOwned(u8, gpa, path, \"diffuse\", \"normal\")", .patterns = &.{ "*diffuse*", "*normal*" } },
        // Those are in the name of every other file.
        .{ .line = "name:gsub(\" \", \"_\")", .patterns = &.{ null, null } },
        .{ .line = "name:gsub(\"%d\", \"1\")", .patterns = &.{ null, null } },
        .{ .line = "name:gsub(\"a\", \"\")", .patterns = &.{ null, null } },
        .{ .line = "play(\"assets/a.wav\", \"loud\")", .patterns = &.{ null, null } },
        .{ .line = "return \"assets/a.wav\"", .patterns = &.{null} },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.line});
        var names: built_names.Names = .{ .line = case.line };
        for (case.patterns) |expected| {
            _ = names.next() orelse return error.TooFew;
            var buffer: [built_names.Names.max_put_in]u8 = undefined;
            const pattern = names.putIn(&buffer);
            if (expected) |text| try testing.expectEqualStrings(text, pattern orelse return error.NoPattern) else try testing.expectEqual(null, pattern);
        }
        try testing.expectEqual(null, names.next());
    }
    // The longest one has room.
    var buffer: [built_names.Names.max_put_in]u8 = undefined;
    const before = "path:gsub(1, \"";
    var line: [before.len + buffer.len - 1]u8 = @splat('x');
    line[0..before.len].* = before.*;
    line[line.len - 1] = '"';
    var names: built_names.Names = .{ .line = &line };
    try testing.expectEqual(buffer.len - 2, (names.next() orelse return error.TooFew).len);
    try testing.expectEqual(buffer.len, (names.putIn(&buffer) orelse return error.NoPattern).len);
}

test "built names: the files in a text that is no file's name" {
    const cases = [_]struct { text: []const u8, files: []const []const u8 }{
        .{ .text = "Take <img src=assets/key.png> to the door.", .files = &.{"assets/key.png"} },
        .{ .text = "<img src='assets/icons/*.png'>x*", .files = &.{"assets/icons/*.png"} },
        .{ .text = "loading */*.png", .files = &.{"*/*.png"} },
        .{ .text = "first a.png;b.ogg, and assets/c.glb?", .files = &.{ "a.png", "b.ogg", "assets/c.glb" } },
        // It can be a file's name itself, with a space in it.
        .{ .text = "assets/my crate.png", .files = &.{} },
        .{ .text = "assets/a.png;assets/b.png", .files = &.{ "assets/a.png", "assets/b.png" } },
        .{ .text = "look in assets/ or */* at 3.5", .files = &.{} },
        // One word is what the whole text is.
        .{ .text = "assets/a.png", .files = &.{} },
        .{ .text = "", .files = &.{} },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.text});
        var words = built_names.wordsOf(case.text);
        for (case.files) |expected| try testing.expectEqualStrings(expected, words.next() orelse return error.TooFew);
        try testing.expectEqual(null, words.next());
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

/// What it takes to read a line of `part` over and over, `bytes` long: the
/// quickest of a few times, for another program can have the processor
/// meanwhile. One that takes less than `enough` is the last.
fn reading(part: []const u8, bytes: usize, enough: u64) !u64 {
    const line = try testing.allocator.alloc(u8, bytes);
    defer testing.allocator.free(line);
    for (line, 0..) |*byte, at| byte.* = part[at % part.len];
    line[0] = '"';
    var clock: WorkClock = .init(.{ .real = testing.io });
    defer clock.deinit();
    var quickest: u64 = std.math.maxInt(u64);
    for (0..8) |_| {
        const began = clock.clock().now();
        var names: built_names.Names = .{ .line = line };
        while (names.next()) |_| {
            var again: built_names.Names = undefined;
            std.mem.doNotOptimizeAway(names.withText(&again).name());
            var buffer: [built_names.Names.max_put_in]u8 = undefined;
            std.mem.doNotOptimizeAway(names.putIn(&buffer));
            std.mem.doNotOptimizeAway(names.isTest());
        }
        quickest = @min(quickest, @as(u64, @intCast(clock.clock().now() - began)));
        if (quickest < enough) break;
    }
    return @max(quickest, 1);
}

test "built names: a line of nothing but quotes or braces is read in a time that goes by its length" {
    for ([_][]const u8{ "\\\"", "\\'", "\"", "'", "{", "${", "%", "\"{", "\\\"{", "[", "[=", "[[", "\"(", "a\"", "assets/a\"):gsub(\"", "a\") .. \"/\", x(\"" }) |part| {
        const short = try reading(part, 4 * 1024, 0);
        // 32 times as long. Read to its end once for each, it is 1,000 times.
        const most = 200 * short;
        const long = try reading(part, 128 * 1024, most);
        errdefer std.debug.print("of {s}: 4 KB takes {d} ns, 128 KB {d} ns\n", .{ part, short, long });
        try testing.expect(long < most);
    }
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
