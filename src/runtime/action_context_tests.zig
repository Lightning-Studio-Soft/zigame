//! Tests for the input map's contexts (`runtime/action_context.zig`).
const std = @import("std");
const context = @import("action_context.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

fn readText(text: []const u8, contexts: *context.Contexts) !bool {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    return context.read(contexts, parsed.value.array.items);
}

test "a project names its contexts, each with a priority and when it is on" {
    var contexts: context.Contexts = .{};
    try expect(try readText(
        \\[{"name":"on_foot","on":true},{"name":"driving","priority":2,"alone":true},"aiming",{"name":"menu","priority":9,"menus":true}]
    , &contexts));
    try expectEqual(@as(u8, 4), contexts.count);
    try expectEqual(@as(context.Set, 0b0001), contexts.starting());
    try expectEqual(@as(context.Set, 0b0110), contexts.named("Driving, aiming", null));
    var unknown = false;
    try expectEqual(@as(context.Set, 0b0001), contexts.named("on_foot,flying", &unknown));
    try expect(unknown);
}

test "a context that wants to be alone turns off the ones below it, and the menus' follow the screens" {
    var contexts: context.Contexts = .{};
    try expect(try readText(
        \\[{"name":"on_foot","on":true},{"name":"driving","priority":2,"alone":true},{"name":"aiming","priority":3},{"name":"menu","priority":9,"menus":true}]
    , &contexts));
    // On foot, aiming too: both count.
    try expectEqual(@as(context.Set, 0b0101), contexts.settle(0b0101, false));
    // Driving: on foot is off, aiming is above it and stays.
    try expectEqual(@as(context.Set, 0b0110), contexts.settle(0b0111, false));
    // The menu's is the screens' to turn on, whatever the game asked for.
    try expectEqual(@as(context.Set, 0b0001), contexts.settle(0b1001, false));
    try expectEqual(@as(context.Set, 0b1001), contexts.settle(0b0001, true));
    try expectEqual(@as(i32, 2), contexts.priorityOf(0b0011, 0b0010));
    try expectEqual(@as(i32, 0), contexts.priorityOf(0, 0b0010));
}

test "a row that cannot be a context is said, and the others are kept" {
    const bad = [_][]const u8{
        \\[{"name":"a"},{"name":"a"}]
        ,
        \\[{"name":"a"},{"priority":1}]
        ,
        \\[{"name":"a"},{"name":"two words"}]
        ,
        \\[{"name":"a"},7]
        ,
        \\[{"name":"a"},{"name":"b","priority":4000}]
        ,
        \\[{"name":"a"},{"name":"b","on":"yes"}]
        ,
    };
    for (bad) |text| {
        var contexts: context.Contexts = .{};
        try expect(!try readText(text, &contexts));
        try expectEqualStrings("a", contexts.rows[0].name.slice());
    }
    // Past the most a project names: the first sixteen stand.
    var contexts: context.Contexts = .{};
    try expect(!try readText(
        \\["c0","c1","c2","c3","c4","c5","c6","c7","c8","c9","c10","c11","c12","c13","c14","c15","c16"]
    , &contexts));
    try expectEqual(@as(u8, context.max_contexts), contexts.count);
}
