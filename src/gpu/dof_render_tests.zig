//! Depth of field on a device (docs/RENDERING.md → "Screen-space effects" →
//! "Depth of field"): a checkerboard 3 m away and one 20 m away, rendered with
//! and without `PostProcess.depth_of_field` focused on the near one, and the
//! sharpness of each measured — the mean luma step between neighbouring
//! pixels over a rectangle inside the board. A blur flattens those steps.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 400;
const height: u32 = 300;

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));
}

/// An 8x8 checkerboard of unlit cells `cell` metres wide, centred on
/// `center`, facing the camera.
fn addBoard(world: *World, center: Vec, cell: f32) !void {
    for (0..8) |row| {
        for (0..8) |column| {
            const entity = try world.createNamedEntity("Cell");
            const x = (@as(f32, @floatFromInt(column)) - 3.5) * cell;
            const y = (@as(f32, @floatFromInt(row)) - 3.5) * cell;
            try world.setComponent(entity, Transform, Transform.ident.withScaleVec(math.vec3(cell, cell, 0.01)).translate(center + math.vec3(x, y, 0)));
            var mesh = components.MeshRenderer{ .cast_shadows = false };
            mesh.setMesh("cube");
            mesh.setMaterial(if ((row + column) % 2 == 0) "white" else "black");
            try world.setComponent(entity, components.MeshRenderer, mesh);
            try world.setComponent(entity, components.MaterialComponent, .{ .unlit = true });
        }
    }
}

/// The near board (3 m, left of centre) and the far one (20 m, right).
fn boardsWorld(post: components.PostProcess) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addBoard(&world, math.vec3(-0.5, 0, -3), 0.06);
    try addBoard(&world, math.vec3(4, 0, -20), 0.4);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, post);
    return world;
}

fn render(world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const view = camera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

fn pixelOf(point: Vec) [2]usize {
    const view = camera();
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(view.viewMatrix(), view.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    return .{
        @intFromFloat(std.math.clamp((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)), 0, @as(f32, @floatFromInt(width - 1)))),
        @intFromFloat(std.math.clamp((1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)), 0, @as(f32, @floatFromInt(height - 1)))),
    };
}

fn luma(pixels: []const u8, x: usize, y: usize) f32 {
    const index = (y * width + x) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[index])) + 0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
}

/// Mean horizontal + vertical luma step over the middle half of the board
/// centred on `center` with the given half-width in metres.
fn sharpness(pixels: []const u8, center: Vec, half: f32) f32 {
    const low = pixelOf(center + math.vec3(-half, half, 0));
    const high = pixelOf(center + math.vec3(half, -half, 0));
    var total: f32 = 0;
    var count: f32 = 0;
    for (low[1]..high[1]) |y| {
        for (low[0]..high[0]) |x| {
            total += @abs(luma(pixels, x + 1, y) - luma(pixels, x, y)) + @abs(luma(pixels, x, y + 1) - luma(pixels, x, y));
            count += 1;
        }
    }
    return total / count;
}

test "depth of field blurs the far board and keeps the one in focus sharp" {
    var plain = try boardsWorld(.{});
    defer plain.deinit();
    const plain_pixels = try render(&plain);
    defer allocator.free(plain_pixels);
    var focused = try boardsWorld(.{ .depth_of_field = 1, .focus_distance = 3, .focus_range = 1 });
    defer focused.deinit();
    const focused_pixels = try render(&focused);
    defer allocator.free(focused_pixels);

    const near = math.vec3(-0.5, 0, -3);
    const far = math.vec3(4, 0, -20);
    const near_before = sharpness(plain_pixels, near, 0.12);
    const near_after = sharpness(focused_pixels, near, 0.12);
    const far_before = sharpness(plain_pixels, far, 0.8);
    const far_after = sharpness(focused_pixels, far, 0.8);
    std.debug.print("depth of field: near board sharpness {d:.2} -> {d:.2}, far board {d:.2} -> {d:.2}\n", .{ near_before, near_after, far_before, far_after });
    try std.testing.expect(near_before > 5 and far_before > 5);
    try std.testing.expect(far_after < far_before * 0.5);
    try std.testing.expectApproxEqRel(near_before, near_after, 0.1);
}

test "focusing on the far board swaps which one is blurred" {
    var focused = try boardsWorld(.{ .depth_of_field = 1, .focus_distance = 20, .focus_range = 4 });
    defer focused.deinit();
    const pixels = try render(&focused);
    defer allocator.free(pixels);
    var plain = try boardsWorld(.{});
    defer plain.deinit();
    const plain_pixels = try render(&plain);
    defer allocator.free(plain_pixels);
    const near = math.vec3(-0.5, 0, -3);
    const far = math.vec3(4, 0, -20);
    try std.testing.expect(sharpness(pixels, near, 0.12) < sharpness(plain_pixels, near, 0.12) * 0.5);
    try std.testing.expectApproxEqRel(sharpness(plain_pixels, far, 0.8), sharpness(pixels, far, 0.8), 0.1);
}

test "a board in focus gives none of its light to the blur behind it" {
    // The blur is worked out on a picture of half the size, where the texels
    // along the board's edge are half board and half what is behind it.
    var pixels: [2][]u8 = undefined;
    for (&pixels, [_]f32{ 0, 1 }) |*out, amount| {
        var world = World.init(allocator);
        defer world.deinit();
        const board = try world.createNamedEntity("Board");
        // An odd number of pixels wide, so an edge falls inside a texel.
        try world.setComponent(board, Transform, Transform.ident.withScaleVec(math.vec3(1.01, 1.01, 0.01)).translate(math.vec3(0, 0, -3)));
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("cube");
        mesh.setMaterial("white");
        try world.setComponent(board, components.MeshRenderer, mesh);
        try world.setComponent(board, components.MaterialComponent, .{ .unlit = true });
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .depth_of_field = amount, .focus_distance = 3, .focus_range = 1 });
        out.* = try render(&world);
    }
    defer for (pixels) |one| allocator.free(one);
    var brightest: f32 = 0;
    var dimmed: f32 = 0;
    for (0..width) |x| {
        const before = luma(pixels[0], x, height / 2);
        const after = luma(pixels[1], x, height / 2);
        if (before > 200) dimmed = @max(dimmed, before - after) else brightest = @max(brightest, after - before);
    }
    std.debug.print("depth of field: behind the board {d:.1} brighter at most, the board itself {d:.1} darker\n", .{ brightest, dimmed });
    try std.testing.expect(brightest < 2);
    try std.testing.expect(dimmed < 2);
}
