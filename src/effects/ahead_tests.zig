//! The effects a script's text plays are known before it runs.
const std = @import("std");
const ahead = @import("ahead.zig");
const Library = @import("library.zig").Library;

const testing = std.testing;

test "effects: the names a script plays are found in its text, whole or as they begin" {
    var calls: ahead.Calls = .{ .rest =
        \\local effects = zigame.effects
        \\function on_start(self)
        \\  zigame.effects.play("dust", self)
        \\  effects.play('heal', { at = {0, 1, 0} })
        \\  zigame.effects.play( "hit_" .. surface, hit.point)
        \\  zigame.effects.play(self.state.name)
        \\  zigame.effects.playing(handle)
        \\  zigame.effects.play("no end
    };
    try testing.expectEqualDeep(ahead.Named{ .text = "dust", .begins = false }, calls.next().?);
    try testing.expectEqualDeep(ahead.Named{ .text = "heal", .begins = false }, calls.next().?);
    try testing.expectEqualDeep(ahead.Named{ .text = "hit_", .begins = true }, calls.next().?);
    try testing.expectEqual(null, calls.next());
}

test "effects: what a game's own module called effects plays is not ours" {
    var library: Library = .init(testing.allocator, "");
    defer library.deinit();
    for ([_][]const u8{
        "local effects = require(\"scripts/effects\") effects.play(\"explosion\")",
        "local effects = zigame.require(\"scripts/effects.lua\")\nfunction on_start(self) effects.play('fire') end",
        "game.effects.play(\"smoke\")",
        "effects.play(\"hit_\" .. kind)",
    }, 0..) |script, number| {
        var path: [16]u8 = undefined;
        ahead.expectIn(&library, try std.fmt.bufPrint(&path, "scripts/{d}.lua", .{number}), script);
        errdefer std.debug.print("{s}\n", .{script});
        try testing.expectEqual(0, library.entries.count());
    }
    // One that gives the engine, or its effects, a name of its own.
    ahead.expectIn(&library, "scripts/mine.lua", "local engine = zigame\nengine.effects.play(\"dust\")");
    ahead.expectIn(&library, "scripts/short.lua", "local effects = zigame.effects\neffects.play(\"nova\")");
    try testing.expect(library.entries.contains("dust") and library.entries.contains("nova"));
}

test "effects: what a script plays is read before it does, and what is not there is not told yet" {
    var library: Library = .init(testing.allocator, "");
    defer library.deinit();
    ahead.expectIn(&library, "scripts/a.lua", "zigame.effects.play('dust') zigame.effects.play('gone') zigame.effects.play('hit_' .. kind)");
    try testing.expect(library.entries.contains("dust") and library.entries.contains("hit_metal") and library.entries.contains("hit_ice"));
    try testing.expect(!library.entries.contains("fire") and library.failed.count() == 0);
    const read = library.read_count;
    try testing.expectEqual(library.entries.count(), read);
    // Twice is once.
    ahead.expectIn(&library, "scripts/b.lua", "zigame.effects.play('dust')");
    try testing.expectEqual(read, library.read_count);
    try testing.expect(library.get("gone") == null and library.failed.count() == 1);
}
