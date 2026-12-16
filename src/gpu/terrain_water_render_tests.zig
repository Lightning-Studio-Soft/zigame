//! **Terrain and water on a real device** (docs/RENDERING.md → "Terrain and
//! water"): a `Terrain` is drawn as its noise field, lit hill by hill; a
//! `Water` rolls with the scene clock and shows what lies under it — each
//! measured in triangles, bytes and luma.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 96;

/// Above the origin and back, looking down at 35 degrees.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 14, 22, 0 },
    .forward = .{ 0, -0.5299, -0.8480, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 300,
};

fn sun(world: *World) !void {
    const entity = try world.createNamedEntity("Sun");
    try world.setComponent(entity, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(entity, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

fn addTerrain(world: *World, terrain: components.Terrain) !Entity {
    const entity = try world.createNamedEntity("Ground");
    try world.setComponent(entity, Transform, Transform.ident);
    try world.setComponent(entity, components.Terrain, terrain);
    return entity;
}

const Frame = struct {
    pixels: []u8,
    stats: world_renderer.FrameStats,
    terrain_builds: u32,
};

fn render(renderer: *world_renderer.WorldRenderer, world: *const World, time: f32) ![]u8 {
    const device = try headless.sharedDevice();
    var view = camera;
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, time, null);
}

/// Standard deviation of luma over the lower two thirds of the frame (the ground).
fn lumaSpread(pixels: []const u8) f64 {
    var sum: f64 = 0;
    var squares: f64 = 0;
    var count: f64 = 0;
    var y: u32 = height / 3;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const pixel = support.pixelAt(pixels, width, x, y);
            const luma = 0.299 * @as(f64, @floatFromInt(pixel[0])) + 0.587 * @as(f64, @floatFromInt(pixel[1])) + 0.114 * @as(f64, @floatFromInt(pixel[2]));
            sum += luma;
            squares += luma * luma;
            count += 1;
        }
    }
    const mean = sum / count;
    return @sqrt(@max(squares / count - mean * mean, 0));
}

test "a terrain draws its noise field: every triangle, lit hill by hill, the same hills every time" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    const ground = try addTerrain(&world, .{ .size = 40, .resolution = 33, .height = 6, .frequency = 0.08, .seed = 3 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const hills = try render(&renderer, &world, 0);
    defer allocator.free(hills);
    // 32 x 32 quads of two triangles each.
    try std.testing.expectEqual(@as(u64, 32 * 32 * 2), renderer.frameStats().triangles);
    // Slopes toward and away from the sun: a spread of light a flat plane has not.
    const spread = lumaSpread(hills);
    errdefer std.debug.print("\n[terrain] luma spread {d:.2}\n", .{spread});
    if (support.printMode()) std.debug.print("\n[terrain] luma spread {d:.2}\n", .{spread});
    try std.testing.expect(spread > 6);

    // Nothing changed: the mesh is not rebuilt, and the frame is the same bytes.
    const builds = renderer.terrain_builds_total;
    const again = try render(&renderer, &world, 0);
    defer allocator.free(again);
    try std.testing.expectEqual(builds, renderer.terrain_builds_total);
    try reference_picture.expectSame(hills, again);

    // Another seed is another landscape, built once.
    const terrain = world.getComponentMut(ground, components.Terrain) orelse return error.NoTerrain;
    terrain.seed = 4;
    const other = try render(&renderer, &world, 0);
    defer allocator.free(other);
    try std.testing.expectEqual(builds + 1, renderer.terrain_builds_total);
    try std.testing.expect(support.differingBytes(hills, other) > 1000);
}

test "height 0 is a flat square, drawn like a plane of the same size and material" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    var terrain_world = World.init(allocator);
    defer terrain_world.deinit();
    try sun(&terrain_world);
    _ = try addTerrain(&terrain_world, .{ .size = 40, .resolution = 9, .height = 0 });
    const flat = try render(&renderer, &terrain_world, 0);
    defer allocator.free(flat);

    // The `plane` primitive is 10 m: scaled by four, the same square.
    var plane_world = World.init(allocator);
    defer plane_world.deinit();
    try sun(&plane_world);
    const plane = try plane_world.createNamedEntity("Plane");
    try plane_world.setComponent(plane, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(4, 1, 4) });
    var plane_mesh = components.MeshRenderer{};
    plane_mesh.setMesh("plane");
    plane_mesh.setMaterial("ground");
    try plane_world.setComponent(plane, components.MeshRenderer, plane_mesh);
    const reference = try render(&renderer, &plane_world, 0);
    defer allocator.free(reference);

    // 128 triangles against 2 interpolate the same plane: at most a rounding step apart.
    var worst: u8 = 0;
    for (flat, reference) |a, b| worst = @max(worst, if (a > b) a - b else b - a);
    errdefer std.debug.print("\n[terrain] flat vs plane: worst byte {d}\n", .{worst});
    try std.testing.expect(worst <= 2);
}

fn addWater(world: *World, water: components.Water) !Entity {
    const entity = try world.createNamedEntity("Lake");
    try world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    try world.setComponent(entity, components.Water, water);
    return entity;
}

test "water rolls with the clock, stands still without waves, and shows the ground under it" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    var floor_mesh = components.MeshRenderer{};
    floor_mesh.setMesh("plane");
    floor_mesh.setMaterial("#ff2020");
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(4, 1, 4) });
    try world.setComponent(floor, components.MeshRenderer, floor_mesh);
    const lake = try addWater(&world, .{ .size = .{ 40, 40, 0, 0 }, .resolution = 65, .wave_height = 0.6, .wave_length = 4, .color = .{ 0.05, 0.3, 0.6, 0.5 } });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const at_zero = try render(&renderer, &world, 0);
    defer allocator.free(at_zero);
    try std.testing.expectEqual(@as(u64, 64 * 64 * 2 + 2), renderer.frameStats().triangles);
    const at_one = try render(&renderer, &world, 1);
    defer allocator.free(at_one);
    const moved = support.differingBytes(at_zero, at_one);
    errdefer std.debug.print("\n[water] bytes moved {d}\n", .{moved});
    try std.testing.expect(moved > 1000);

    // Half-opaque blue over a red floor: the red comes through.
    const centre = support.meanColor(at_zero, width, width / 2 - 3, width / 2 + 3, height * 2 / 3 - 3, height * 2 / 3 + 3);
    errdefer std.debug.print("\n[water] centre {d:.1} {d:.1} {d:.1}\n", .{ centre[0], centre[1], centre[2] });
    if (support.printMode()) std.debug.print("\n[water] bytes moved {d}; centre {d:.1} {d:.1} {d:.1}\n", .{ moved, centre[0], centre[1], centre[2] });
    try std.testing.expect(centre[0] > 60 and centre[2] > 60);

    // Still water: two times, one picture.
    const water = world.getComponentMut(lake, components.Water) orelse return error.NoWater;
    water.wave_height = 0;
    const still_zero = try render(&renderer, &world, 0);
    defer allocator.free(still_zero);
    const still_one = try render(&renderer, &world, 1);
    defer allocator.free(still_one);
    try reference_picture.expectSame(still_zero, still_one);
}
