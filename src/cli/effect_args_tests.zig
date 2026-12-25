//! What follows `zigame effect <dir> <action>`.
const std = @import("std");
const effect_args = @import("effect_args.zig");
const args = @import("args.zig");

const testing = std.testing;

test "effects: settings may be given one by one, and none of them is lost" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try args.parse(&.{ "effect", "game", "strip", "fireworks", "--set", "color=#ff3355", "--set", "amount=3 size=2", "--simple" });
    try testing.expectEqual(effect_args.Action.strip, invocation.effect_action.?);
    try testing.expect(invocation.effect.simple);
    try testing.expectEqualStrings("color=#ff3355 amount=3 size=2", try invocation.effect.settings(arena.allocator()));
    const none: effect_args.Options = .{};
    try testing.expectEqualStrings("", try none.settings(arena.allocator()));
    // One too many is said, not dropped.
    var options: effect_args.Options = .{};
    for (0..effect_args.most_sets) |_| try testing.expect(try options.take("set", "size=1"));
    try testing.expectError(error.InvalidOptionValue, options.take("set", "size=1"));
}

test "effects: --sheet says how many frames a bake has, and is a switch for play-look" {
    const bake = try args.parse(&.{ "effect", "game", "bake", "my_fire", "--sheet", "8x4", "--side", "64" });
    try testing.expectEqual([2]?u32{ 8, 4 }, [2]?u32{ bake.effect.columns, bake.effect.rows });
    try testing.expectEqual(@as(?u32, 64), bake.effect.side);
    try testing.expectEqualStrings("my_fire", bake.rest()[0]);
    try testing.expectError(error.MissingOptionValue, args.parse(&.{ "effect", "game", "bake", "my_fire", "--sheet" }));
    for ([_][]const u8{ "8", "8x", "x8", "wide", "8x-1" }) |value| {
        try testing.expectError(error.InvalidOptionValue, args.parse(&.{ "effect", "game", "bake", "my_fire", "--sheet", value }));
    }
    const look = try args.parse(&.{ "play-look", "game", "30", "--sheet", "60" });
    try testing.expect(look.sheet and !look.effect.given(.sheet));
    try testing.expectEqual(@as(usize, 2), look.rest().len);
}

test "effects: a flag of the effects is no option of another command, nor of an action it does nothing for" {
    for ([_][]const []const u8{
        &.{ "scene", "game", "spawn", "Cube", "--light", "night" },
        &.{ "check", "game", "--replace" },
        &.{ "play-look", "game", "30", "--side", "64" },
        &.{"--simple"},
        &.{ "effect", "game", "bake", "my_fire", "--light", "night" },
        &.{ "effect", "game", "strip", "fire", "--like", "portal" },
        &.{ "effect", "game", "ls", "--simple" },
    }) |line| {
        errdefer std.debug.print("taken: {s} {s}\n", .{ line[0], line[line.len - 1] });
        try testing.expectError(error.UnknownOption, args.parse(line));
    }
}
