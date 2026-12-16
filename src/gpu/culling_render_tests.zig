//! **Frustum culling on a real device** (docs/RENDERING.md → "Culling"):
//! what the camera cannot see is not drawn — counted in `frameStats` — and a
//! culled frame is still the picture of the same frame drawn whole, shadows
//! of the unseen included.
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

fn addMesh(world: *World, mesh: []const u8, material: []const u8, position: math.Vec, cast_shadows: bool) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    var renderer = components.MeshRenderer{ .cast_shadows = cast_shadows };
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// Looking down -Z from 6 m up the Z axis, 1.5 m above the ground.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 1.5, 6, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

const width: u32 = 96;
const height: u32 = 64;

fn render(renderer: *world_renderer.WorldRenderer, world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    return headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// The same world rendered with culling on and off, both frames returned
/// (culled first) and the culled render's stats.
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
    const culled = try render(&renderer, world);
    errdefer allocator.free(culled);
    const stats = renderer.frameStats();
    renderer.culling_enabled = false;
    const whole = try render(&renderer, world);
    return .{ .culled = culled, .whole = whole, .stats = stats };
}

/// Mean luma of the pixel rectangle `[x0, x1) x [y0, y1)`.
fn meanLuma(pixels: []const u8, x0: u32, x1: u32, y0: u32, y1: u32) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const index = (y * width + x) * 4;
            sum += 0.299 * @as(f64, @floatFromInt(pixels[index])) + 0.587 * @as(f64, @floatFromInt(pixels[index + 1])) + 0.114 * @as(f64, @floatFromInt(pixels[index + 2]));
            count += 1;
        }
    }
    return sum / count;
}

test "ten cubes behind the camera draw no triangle; the ten in front draw all of theirs" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    // In front, and behind the camera (z = 6): no shadow, no light to cast
    // one from anyway — nothing about them can reach the picture.
    for (0..10) |index| {
        const x: f32 = @as(f32, @floatFromInt(index)) - 4.5;
        _ = try addMesh(&world, "cube", "blue", math.vec3(x * 0.6, 0.5, -2), false);
        _ = try addMesh(&world, "cube", "red", math.vec3(x * 0.6, 0.5, 12), false);
    }
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try render(&renderer, &world);
    defer allocator.free(pixels);
    const stats = renderer.frameStats();
    try std.testing.expectEqual(@as(u64, 10 * 12), stats.triangles);
    try std.testing.expectEqual(@as(u64, 10), stats.instances);
    try std.testing.expectEqual(@as(u32, 10), stats.culled.meshes);
    try std.testing.expectEqual(@as(u32, 0), stats.culled.shadow_only);
}

test "a culled frame is the picture of the same frame drawn whole" {
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-40)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    _ = try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0), true);
    // Every primitive, some in view, some beside it, some behind.
    const meshes = [_][]const u8{ "cube", "sphere", "cylinder", "cone", "torus" };
    for (meshes, 0..) |mesh, index| {
        const x: f32 = @as(f32, @floatFromInt(index)) * 1.3 - 2.6;
        _ = try addMesh(&world, mesh, "orange", math.vec3(x, 0.5, 0), true);
        _ = try addMesh(&world, mesh, "green", math.vec3(x * 6, 0.5, -1), true);
        _ = try addMesh(&world, mesh, "white", math.vec3(x, 0.5, 20), true);
    }
    const pair = try renderBoth(&world);
    defer pair.deinit();
    try std.testing.expect(pair.stats.culled.meshes > 0);
    try reference_picture.expectSame(pair.whole, pair.culled);
}

test "a caster behind the camera still throws its shadow into the picture" {
    var world = World.init(allocator);
    defer world.deinit();
    // The sun shines FORWARD (along -Z) and down, so a wall behind the camera
    // shades the ground in front of it.
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-35)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    _ = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, .{ .position = math.vec3(0, 2, 8), .scale = math.vec3(12, 4, 0.5) });
    var wall_mesh = components.MeshRenderer{};
    wall_mesh.setMesh("cube");
    try world.setComponent(wall, components.MeshRenderer, wall_mesh);

    const pair = try renderBoth(&world);
    defer pair.deinit();
    // The wall is out of view but casts: kept for the shadow pass only.
    try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.shadow_only);
    try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.meshes);
    try reference_picture.expectSame(pair.whole, pair.culled);

    // And the shadow is really there: without the wall casting, the ground
    // at the bottom of the frame is brighter.
    const shaded = meanLuma(pair.culled, 0, width, height - 12, height);
    const wall_renderer = world.getComponentMut(wall, components.MeshRenderer) orelse return error.NoWall;
    wall_renderer.cast_shadows = false;
    const lit = try renderBoth(&world);
    defer lit.deinit();
    const unshaded = meanLuma(lit.culled, 0, width, height - 12, height);
    try std.testing.expect(unshaded > shaded + 20);
    try std.testing.expectEqual(@as(u32, 0), lit.stats.culled.shadow_only);
}

test "sprites and particles behind the camera are culled, and the frame does not change" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0), true);
    for (0..5) |index| {
        const x: f32 = @as(f32, @floatFromInt(index)) - 2;
        for ([_]f32{ -1, 14 }) |z| {
            const entity = try world.createEntity();
            try world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(x, 1, z)));
            try world.setComponent(entity, components.Sprite, .{ .size = .{ 0.6, 0.6, 0, 0 }, .color = .{ 1, 0.8, 0.2, 1 }, .billboard = index % 2 == 0 });
        }
    }
    for ([_]f32{ -1, 14 }) |z| {
        const fountain = try world.createEntity();
        try world.setComponent(fountain, Transform, Transform.ident.translate(math.vec3(0, 0.5, z)));
        try world.setComponent(fountain, components.ParticleEmitter, .{ .burst = 40, .rate = 0, .seed = 3 });
    }
    for (0..5) |_| particles.tick(&world, 1.0 / 60.0);

    const pair = try renderBoth(&world);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u32, 5), pair.stats.culled.sprites);
    try std.testing.expectEqual(@as(u32, 40), pair.stats.culled.particles);
    try reference_picture.expectSame(pair.whole, pair.culled);
}
