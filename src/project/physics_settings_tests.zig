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
