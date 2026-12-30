//! **How far under water a place is**: under the surface of a `Water` one sees into,
//! as its large waves lift it at that moment. A function of the world and the
//! scene's clock and of nothing else.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Surface = @import("surface.zig").Surface;

/// Metres of water over `place` at `time`; 0 in the dry, and under the floor of a
/// water that is not that deep (`Water.depth`).
pub fn over(world: *const World, place: [3]f32, time: f32) f32 {
    var most: f32 = 0;
    for (world.entitiesWith(components.Water)) |entity| {
        const water = world.getComponent(entity, components.Water) orelse continue;
        if (!water.isDeep()) continue;
        const surface = Surface.of(world, entity, time) orelse continue;
        if (!(surface.plane.within(place)[1] > -surface.depth)) continue;
        const here = surface.at(place) orelse continue;
        most = @max(most, here.depth);
    }
    return most;
}

test "ripples: a place is as deep as the water over it, by its waves, and no deeper than the water goes" {
    const math = @import("../math/vec.zig");
    const Transform = @import("../math/transform.zig").Transform;
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const lake = try world.createEntity();
    try world.setComponent(lake, Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(lake, components.Water, .{ .size = .{ 10, 10, 0, 0 }, .wave_height = 0, .clarity = 3, .depth = 4 });
    try std.testing.expectEqual(@as(f32, 1.5), over(&world, .{ 1, 0.5, 0 }, 0));
    try std.testing.expectEqual(@as(f32, 0), over(&world, .{ 1, 2.5, 0 }, 0));
    try std.testing.expectEqual(@as(f32, 0), over(&world, .{ 6, 0.5, 0 }, 0));
    try std.testing.expectEqual(@as(f32, 0), over(&world, .{ 1, -2.5, 0 }, 0));
    try std.testing.expectEqual(@as(f32, 0), over(&world, .{ std.math.nan(f32), 0, 0 }, 0));
    // A wave comes and goes over a place at its rest.
    world.getComponentMut(lake, components.Water).?.wave_height = 0.5;
    var highest: f32 = 0;
    for (0..60) |step| highest = @max(highest, over(&world, .{ 0, 2, 0 }, @as(f32, @floatFromInt(step)) * 0.1));
    try std.testing.expect(highest > 0.1 and highest <= 0.25);
    // The flat water of 1.0 is a picture and no more.
    world.getComponentMut(lake, components.Water).?.clarity = 0;
    try std.testing.expectEqual(@as(f32, 0), over(&world, .{ 1, 0.5, 0 }, 0));
}
