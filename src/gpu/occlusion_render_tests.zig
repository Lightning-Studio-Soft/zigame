//! **Occlusion culling on a real device** (docs/RENDERING.md → "Occlusion
//! culling"): a wall marked `Occluder` takes what it hides out of the draw
//! lists — counted in `frameStats().culled.occluded` — and the frame is
//! the picture of the same frame drawn whole.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 96;

/// Standing 6 m up the Z axis, eye height 1.5 m, looking down -Z.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 1.5, 6, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

fn addMesh(world: *World, mesh: []const u8, material: []const u8, transform: Transform) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// A lit floor, a 12 x 8 m wall 4 m ahead, and behind it twenty spheres,
/// five sprites and a burst of particles; one more sphere stands past the
/// wall's end, where the camera can see it.
fn courtyard(world: *World, mark_wall: bool) !Entity {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    _ = try addMesh(world, "plane", "ground", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(6, 1, 6) });
    const wall = try addMesh(world, "cube", "white", .{ .position = math.vec3(0, 4, -4), .scale = math.vec3(12, 8, 0.4) });
    if (mark_wall) try world.setComponent(wall, components.Occluder, .{});
    for (0..20) |index| {
        const x: f32 = @as(f32, @floatFromInt(index % 5)) * 2 - 4;
        const z: f32 = -8 - @as(f32, @floatFromInt(index / 5)) * 2;
        _ = try addMesh(world, "sphere", "orange", Transform.ident.translate(math.vec3(x, 1, z)));
    }
    for (0..5) |index| {
        const sprite = try world.createEntity();
        try world.setComponent(sprite, Transform, Transform.ident.translate(math.vec3(@as(f32, @floatFromInt(index)) - 2, 2, -9)));
        try world.setComponent(sprite, components.Sprite, .{ .size = .{ 0.8, 0.8, 0, 0 }, .billboard = true });
    }
    const fountain = try world.createEntity();
    try world.setComponent(fountain, Transform, Transform.ident.translate(math.vec3(0, 1, -12)));
    try world.setComponent(fountain, components.ParticleEmitter, .{ .burst = 30, .rate = 0, .seed = 4, .gravity = .{ 0, 0, 0, 0 }, .speed = 0.5 });
    for (0..3) |_| particles.tick(world, 1.0 / 60.0);
    // Past the wall's end (x = 6; its silhouette reaches x = 9.6 at 16 m), in plain view.
    _ = try addMesh(world, "sphere", "blue", Transform.ident.translate(math.vec3(10.6, 1, -10)));
    return wall;
}

const Pair = struct {
    culled: []u8,
    whole: []u8,
    stats: world_renderer.FrameStats,

    fn deinit(self: Pair) void {
        allocator.free(self.culled);
        allocator.free(self.whole);
    }
};

fn renderBoth(world: *const World) !Pair {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    const culled = try headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
    errdefer allocator.free(culled);
    const stats = renderer.frameStats();
    renderer.culling_enabled = false;
    const whole = try headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
    return .{ .culled = culled, .whole = whole, .stats = stats };
}

test "a wall marked Occluder takes what it hides out of the draw lists, and the frame does not change" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try courtyard(&world, true);
    const pair = try renderBoth(&world);
    defer pair.deinit();
    errdefer std.debug.print("\n[occlusion] occluded {d}, meshes {d}, sprites {d}, particles {d}\n", .{ pair.stats.culled.occluded, pair.stats.culled.meshes, pair.stats.culled.sprites, pair.stats.culled.particles });
    // Twenty spheres, five sprites, thirty particles: all behind the wall.
    try std.testing.expectEqual(@as(u32, 20 + 5 + 30), pair.stats.culled.occluded);
    try reference_picture.expectSame(pair.whole, pair.culled);
    // The sphere past the wall's end is still drawn: the wall, the floor, it.
    try std.testing.expectEqual(@as(u64, 3), pair.stats.instances);
}

test "without an Occluder nothing is occluded, and a sphere wearing one hides nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    const wall = try courtyard(&world, false);
    const plain = try renderBoth(&world);
    defer plain.deinit();
    try std.testing.expectEqual(@as(u32, 0), plain.stats.culled.occluded);

    // A sphere does not fill its box: an Occluder on one is ignored.
    const renderer = world.getComponentMut(wall, components.MeshRenderer) orelse return error.NoWall;
    renderer.setMesh("sphere");
    try world.setComponent(wall, components.Occluder, .{});
    const round = try renderBoth(&world);
    defer round.deinit();
    try std.testing.expectEqual(@as(u32, 0), round.stats.culled.occluded);
    try reference_picture.expectSame(round.whole, round.culled);
}
