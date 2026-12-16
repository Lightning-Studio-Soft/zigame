//! The order opaque meshes are drawn in (docs/RENDERING.md → "Batching"):
//! front to back, so a pixel is shaded once, and a 2D game's in world order.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const world_instances = @import("world_instances.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const size: u32 = 128;

fn addCube(world: *World, material: []const u8, position: [3]f32, scale: f32) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.withScale(scale).translate(.{ position[0], position[1], position[2], 0 }));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, mesh);
    return entity;
}

/// How many pixels the main pass shaded for `world`, and how many draws it
/// took.
fn shadedPixels(device: *headless.HeadlessDevice, world: *const World) !struct { pixels: u64, draws: usize } {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.warmUp();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2, 5, 1 }, .{ 0, 0, -5, 1 });
    renderer.frame_clock.begin(allocator, device.device, device.queue);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), size, size, 0, null);
    allocator.free(pixels);
    renderer.frame_clock.end();
    renderer.frame_clock.finish();
    const frame = renderer.frame_clock.latest() orelse return error.NoPassTimes;
    for (frame.slice()) |*pass| {
        if (std.mem.eql(u8, pass.name.slice(), "main")) return .{ .pixels = pass.fragments, .draws = renderer.draws.items.len };
    }
    return error.NoMainPass;
}

test "draw order: opaque meshes are drawn front to back, so a pixel is shaded once" {
    const device = try headless.sharedDevice();
    if (wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUNativeFeature_PipelineStatisticsQuery) == 0) return error.SkipZigTest;
    // Six walls, each wider than the picture, over a floor: the worst order
    // for the picture is the one the world holds them in, floor first and then
    // the farthest wall. Every other wall is double sided, so there are two
    // batches, each with walls in front of the other's and behind them.
    var world = World.init(allocator);
    defer world.deinit();
    _ = try addCube(&world, "#808080", .{ 0, -103, 0 }, 200);
    for (0..6) |index| {
        const back: f32 = @floatFromInt(5 - index);
        const wide = 70 + 60 * back;
        const wall = try addCube(&world, "#ff0000", .{ 0, wide / 2 - 3, -40 - 100 * back }, wide);
        if (index % 2 == 0) try world.setComponent(wall, components.MaterialComponent, .{ .double_sided = true });
    }
    const shaded = try shadedPixels(device, &world);
    std.debug.print("\n[draw order] {d} of {d} pixels shaded in {d} draws\n", .{ shaded.pixels, size * size, shaded.draws });
    try std.testing.expect(shaded.pixels >= size * size);
    try std.testing.expect(shaded.pixels <= size * size * 11 / 10);
    // Still one draw for each batch.
    try std.testing.expectEqual(@as(usize, 2), shaded.draws);
}

test "draw order: a 2D game's draws at one depth stay in world order, whatever else shares their batch" {
    // Two tiles overlap at one depth, so the first in the world wins. A coin
    // nearer the camera is in the later tile's batch, and must not bring the
    // whole batch in front.
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 10, 1 }, .{ 0, 0, 0, 1 });
    camera.mode = .orthographic;
    var world = World.init(allocator);
    defer world.deinit();
    _ = try addCube(&world, "#0000ff", .{ 0, 0, 0 }, 4);
    for ([_][3]f32{ .{ 0.5, 0, 0 }, .{ -4, 0, 3 } }, [_]f32{ 4, 1 }) |position, scale| {
        const red = try addCube(&world, "#ff0000", position, scale);
        try world.setComponent(red, components.MaterialComponent, .{ .double_sided = true });
    }
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(pixels);
    const middle = pixels[(size / 2 * size + size / 2) * 4 ..][0..3];
    std.debug.print("\n[draw order] where two tiles overlap: {any}\n", .{middle.*});
    try std.testing.expect(middle[2] > middle[0] +| 50);
}

test "draw order: a depth step grows with the depth, eight to the doubling, and no depth breaks it" {
    const step = world_instances.depthStep;
    try std.testing.expectEqual(@as(u8, 0), step(0.25));
    try std.testing.expectEqual(@as(u8, 8), step(0.5));
    try std.testing.expectEqual(@as(u8, 16), step(1));
    try std.testing.expectEqual(step(97), step(103));
    try std.testing.expect(step(120) > step(100));
    for ([_]f32{ 0, -5, -std.math.inf(f32), std.math.nan(f32) }) |nothing| try std.testing.expectEqual(@as(u8, 0), step(nothing));
    try std.testing.expectEqual(@as(u8, 255), step(std.math.inf(f32)));
    var last: u8 = 0;
    var depth: f32 = 0.1;
    while (depth < 1e6) : (depth *= 1.05) {
        try std.testing.expect(step(depth) >= last);
        last = step(depth);
    }
}
