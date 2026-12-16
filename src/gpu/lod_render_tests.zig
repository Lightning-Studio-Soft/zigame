//! **Level of detail on a real device** (docs/RENDERING.md → "Level of
//! detail"): a `Lod` beside a `MeshRenderer` swaps the mesh by the camera's
//! distance and hides it past its cull distance — counted in triangles.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

/// The frame's stats with the camera `distance` metres in front of the entity.
fn statsAt(world: *const World, distance: f32) !world_renderer.FrameStats {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera: world_renderer.EntityCamera = .{
        .pos = .{ 0, 0, distance, 0 },
        .forward = .{ 0, 0, -1, 0 },
        .up = .{ 0, 1, 0, 0 },
        .fov_y = 0.3,
        .near = 0.1,
        .far = 500,
    };
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), 64, 64, 0, null);
    allocator.free(pixels);
    return renderer.frameStats();
}

fn sphereTriangles() !u64 {
    // A bare sphere, measured through the same renderer.
    var bare = World.init(allocator);
    defer bare.deinit();
    const entity = try bare.createEntity();
    try bare.setComponent(entity, Transform, Transform.ident);
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try bare.setComponent(entity, components.MeshRenderer, mesh);
    return (try statsAt(&bare, 5)).triangles;
}

test "a Lod swaps the sphere for a cube at 10 m and hides it past 30 m" {
    var world = World.init(allocator);
    defer world.deinit();
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident);
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    mesh.setMaterial("orange");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    var lod = components.Lod{ .distance1 = 10, .distance2 = 20, .cull_distance = 30 };
    lod.setMesh1("cube");
    try world.setComponent(ball, components.Lod, lod);

    const full = try sphereTriangles();
    try std.testing.expect(full > 12);
    // Near: the sphere itself.
    try std.testing.expectEqual(full, (try statsAt(&world, 5)).triangles);
    // From 10 m: the cube (twelve triangles); an empty level 2 keeps it.
    try std.testing.expectEqual(@as(u64, 12), (try statsAt(&world, 15)).triangles);
    try std.testing.expectEqual(@as(u64, 12), (try statsAt(&world, 25)).triangles);
    // Past 30 m: nothing, and counted as hidden by distance.
    const far = try statsAt(&world, 40);
    try std.testing.expectEqual(@as(u64, 0), far.triangles);
    try std.testing.expectEqual(@as(u32, 1), far.culled.distance);
}
