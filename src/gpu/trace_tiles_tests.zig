//! The small pictures rays read (`gpu/trace_tiles.zig`), on a real device: each
//! keeps its own source's colour while the array grows under it, and a tile
//! nobody wears goes to another one.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const texture_mod = @import("../assets/texture.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const support = @import("trace_test_support.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");

const testing = std.testing;
const allocator = testing.allocator;

fn solid(device: *const headless.HeadlessDevice, colour: [4]u8, space: texture_mod.ColorSpace) texture_mod.Texture {
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |pixel| pixels[pixel * 4 ..][0..4].* = colour;
    return .init(device.device, device.queue, 16, 16, &pixels, space);
}

test "trace_tiles: every picture keeps its colour as more of them come and the array grows" {
    const device = try headless.sharedDevice();
    // One picture a layer, so each new one asks for another layer.
    var scene = try support.sceneWith(allocator, .{ .tile = 1024, .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &plane));
    const greys = [_]u8{ 10, 60, 110, 160, 210, 255 };
    var rays: [greys.len]support.Ray = undefined;
    var ids: [greys.len]trace_scene.InstanceId = undefined;
    for (greys, &rays, &ids, 0..) |grey, *ray, *id, number| {
        var texture = solid(device, .{ grey, 0, 255 - grey, 255 }, .linear);
        const across: f32 = @floatFromInt(number * 2);
        id.* = try scene.place(mesh, zm.translation(across, 0, 0), .{ .base = .{ 1, 1, 1 }, .base_tile = try scene.tiles.tileOf(&texture) });
        try scene.commit();
        // The source goes: its tile was made in the commit.
        texture.deinit();
        ray.* = .{ .origin = .{ across + 0.1, 1, 0.1 }, .direction = .{ 0, -1, 0 } };
    }
    try testing.expect(scene.tiles.layers >= greys.len);
    const answers = try support.ask(allocator, &scene, &rays, support.Wanted.nearest);
    defer allocator.free(answers);
    for (greys, answers) |grey, answer| {
        const share = @as(f32, @floatFromInt(grey)) / 255;
        try testing.expectApproxEqAbs(share, answer.base[0], 0.01);
        try testing.expectApproxEqAbs(1 - share, answer.base[2], 0.01);
    }

    // Two go, and after a while their places are free for others.
    const held = scene.tiles.count();
    for (ids[1..3]) |id| scene.remove(id);
    for (0..300) |_| try scene.commit();
    try testing.expectEqual(held - 2, scene.tiles.count());
    const layers = scene.tiles.layers;
    var late = solid(device, .{ 188, 188, 188, 255 }, .srgb);
    defer late.deinit();
    const tile = try scene.tiles.tileOf(&late);
    try testing.expect(tile == 1 or tile == 2);
    try scene.repaint(ids[0], .{ .base = .{ 1, 1, 1 }, .base_tile = tile });
    try scene.commit();
    try testing.expectEqual(layers, scene.tiles.layers);
    const repainted = try support.ask(allocator, &scene, rays[0..1], support.Wanted.nearest);
    defer allocator.free(repainted);
    // An sRGB source is read as light: 188 is half of it.
    try testing.expectApproxEqAbs(@as(f32, 0.5), repainted[0].base[1], 0.01);
}

test "trace_tiles: a tile is a place of its own in the array" {
    var tiles: trace_tiles.Tiles = .init(allocator, undefined, undefined, 64);
    defer tiles.deinit();
    try testing.expectEqual(@as(u32, 16), tiles.across());
    try testing.expectEqual([3]u32{ 0, 0, 0 }, tiles.placeOf(0));
    try testing.expectEqual([3]u32{ 960, 960, 0 }, tiles.placeOf(255));
    try testing.expectEqual([3]u32{ 64, 0, 1 }, tiles.placeOf(257));
    try testing.expectEqual(trace_tiles.no_tile, try tiles.tileOf(null));
}
