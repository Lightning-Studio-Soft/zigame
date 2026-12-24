//! The four scenes of air: they load with nothing left over, and they hold the
//! lamps and the air they are made for.
const std = @import("std");
const air_scenes = @import("air_scenes.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;

test "every scene of air loads, with its lamps, and with the air on" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    for ([_][]const u8{ air_scenes.street_path, air_scenes.valley_path, air_scenes.church_path, air_scenes.cave_path }) |path| {
        const text = (try air_scenes.sceneJson(allocator, path)).?;
        defer allocator.free(text);
        var world = World.init(allocator);
        defer world.deinit();
        try serialization.worldFromJson(allocator, &world, &registry, text);
        try std.testing.expect(components.environment_mod.active(&world).?.air);
        if (std.mem.eql(u8, path, air_scenes.street_path)) {
            // And the moon.
            try std.testing.expectEqual(@as(usize, air_scenes.street_lamps + 1), world.entitiesWith(components.LightComponent).len);
        }
    }
    try std.testing.expect(try air_scenes.sceneJson(allocator, "scenes/other.json") == null);
}

test "the valley is low in its middle and high at its sides" {
    var middle: f32 = 0;
    var sides: f32 = 0;
    for (0..64) |index| {
        const z = @as(f32, @floatFromInt(index)) / 63;
        middle += air_scenes.ground(0.5, z) / 64;
        sides += (air_scenes.ground(0.03, z) + air_scenes.ground(0.97, z)) / 128;
    }
    try std.testing.expect(middle < 0.12);
    try std.testing.expect(sides > 0.4);
}
