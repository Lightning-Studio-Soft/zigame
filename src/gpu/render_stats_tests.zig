//! **What a render drew, counted** (`WorldRenderer.frameStats`): the draw
//! calls and triangles the perf overlay shows, and the heaviest mesh a render
//! budget warning names. On a real
//! device, because the lists it counts are only filled by a real render.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

fn meshEntity(world: *World, name: []const u8, mesh_name: []const u8, x: f32, visible: bool) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = math.vec3(x, 0, 0) });
    var mesh = components.MeshRenderer{};
    mesh.setMesh(mesh_name);
    mesh.visible = visible;
    try world.setComponent(entity, components.MeshRenderer, mesh);
    return entity;
}

test "a render counts its draws and triangles and knows its heaviest mesh" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var world = World.init(allocator);
    defer world.deinit();
    const cube = try meshEntity(&world, "Crate", "cube", -1, true);
    const ball = try meshEntity(&world, "Ball", "sphere", 1, true);
    // Hidden: drawn by nothing, counted by nothing.
    _ = try meshEntity(&world, "Hidden", "torus", 0, false);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera: world_renderer.EntityCamera = .{
        .pos = math.vec3(0, 1, 6),
        .forward = math.vec3(0, 0, -1),
        .up = math.vec3_up,
        .fov_y = math.toRadians(60.0),
        .near = 0.1,
        .far = 100,
    };
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 96, 64, 0, null);
    allocator.free(pixels);

    const stats = renderer.frameStats();
    try std.testing.expectEqual(@as(u32, 2), stats.draw_calls);
    // A cube is twelve triangles; a sphere is many more, so it is the heaviest.
    try std.testing.expect(stats.triangles > 12);
    try std.testing.expectEqual(@as(?Entity, ball), stats.heaviest_entity);
    try std.testing.expectEqual(stats.triangles - 12, stats.heaviest_triangles);
    _ = cube;
}
