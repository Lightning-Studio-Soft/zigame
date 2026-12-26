const std = @import("std");
const settings = @import("physics_settings.zig");
const manifest = @import("manifest.zig");

test "project physics settings validate mode gravity and the whole collision matrix" {
    const allocator = std.testing.allocator;
    var parsed = try manifest.parse(allocator,
        \\{"name":"Game","physics":"2d","gravity":[0,-3,0],"collision":{"layers":["player","ghost"],"ignore":[["player","ghost"],["ghost","default"]]}}
    );
    defer parsed.deinit();
    const value = try parsed.value.physicsSettings();
    try std.testing.expectEqual(settings.Mode.@"2d", value.mode);
    try std.testing.expectEqual([3]f32{ 0, -3, 0 }, value.gravity);
    try std.testing.expectEqual(@as(usize, 3), value.collision.layerCount());
    for ([_][]const u8{
        "{\"name\":\"Game\",\"physics\":\"2D\"}",
        "{\"name\":\"Game\",\"gravity\":[0,1e100,0]}",
        "{\"name\":\"Game\",\"collision\":{\"layers\":[\"player\",\"player\"]}}",
        "{\"name\":\"Game\",\"collision\":{\"layers\":[\"bad\\u0000name\"]}}",
        "{\"name\":\"Game\",\"collision\":{\"ignore\":[[\"default\",\"missing\"]]}}",
    }) |bad| try std.testing.expectError(error.InvalidPhysicsSettings, manifest.parse(allocator, bad));
}

test "project physics settings accept default and non-default layers without truncating names" {
    var value: settings.Settings = .{};
    try value.validate();
    value.collision.layers = &.{ "default", "player" };
    try value.validate();
    try std.testing.expectEqual(@as(usize, 2), value.collision.layerCount());
    value.collision.layers = &.{"a layer name that is too long"};
    try std.testing.expectError(error.InvalidPhysicsSettings, value.validate());
    value = .{};
    value.gravity[1] = std.math.nan(f32);
    try std.testing.expectError(error.InvalidPhysicsSettings, value.validate());
}

test "project physics settings: two changes of the layers are put together" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const Collision = settings.Collision;
    const before: Collision = .{ .layers = &.{ "default", "player", "ghost", "old" }, .ignore = &.{ .{ "player", "ghost" }, .{ "ghost", "default" } } };
    // Here a pair more and a layer more, one pair less; there a layer and its pair more, one layer less.
    const ours: Collision = .{ .layers = &.{ "default", "player", "ghost", "old", "door" }, .ignore = &.{ .{ "ghost", "default" }, .{ "player", "door" }, .{ "old", "door" } } };
    const theirs: Collision = .{ .layers = &.{ "player", "ghost", "wall" }, .ignore = &.{ .{ "ghost", "player" }, .{ "default", "ghost" }, .{ "player", "wall" } } };
    const both = try Collision.merged(arena_state.allocator(), before, ours, theirs);
    try both.validate();
    try std.testing.expectEqual(@as(usize, 5), both.layers.len);
    for ([_][]const u8{ "default", "player", "ghost", "door", "wall" }, both.layers) |wanted, name| try std.testing.expectEqualStrings(wanted, name);
    try std.testing.expectEqual(@as(usize, 3), both.ignore.len);
    for ([_][2][]const u8{ .{ "default", "ghost" }, .{ "door", "player" }, .{ "wall", "player" } }) |pair| try std.testing.expect(both.ignores(pair));
    // Nothing changed there, or nothing here: the other one's.
    const alone = try Collision.merged(arena_state.allocator(), before, ours, before);
    try std.testing.expectEqual(ours.layers.len, alone.layers.len);
    try std.testing.expectEqual(ours.ignore.len, alone.ignore.len);
}
