//! Screen-space ambient occlusion on a device (docs/RENDERING.md →
//! "Screen-space effects" → "SSAO"): a cube standing on a floor, rendered with
//! and without `PostProcess.ssao`, and the luma measured where the floor meets
//! the cube (a crease: hidden by the cube's face), on open floor, and on the
//! cube's flat top (nothing near hides either). Probes are world points
//! projected through the renderer's own view-projection.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 240;

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(1.2, 2.2, 3.2), math.vec3(0, 0.3, 0));
}

/// Where `point` is in the picture, at least a pixel from its border.
fn pixelOf(point: Vec) struct { column: usize, row: usize } {
    const view = camera();
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(view.viewMatrix(), view.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    return .{
        .column = @intFromFloat(std.math.clamp((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)), 1, @as(f32, @floatFromInt(width - 2)))),
        .row = @intFromFloat(std.math.clamp((1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)), 1, @as(f32, @floatFromInt(height - 2)))),
    };
}

fn lumaAt(pixels: []const u8, point: Vec) f32 {
    const at = pixelOf(point);
    var total: f32 = 0;
    for (at.row - 1..at.row + 2) |y| {
        for (at.column - 1..at.column + 2) |x| {
            const index = (y * width + x) * 4;
            total += 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
                0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
                0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
        }
    }
    return total / 9.0;
}

/// A white floor, a 1 m white cube on it, a sun straight overhead casting no
/// shadow (so only occlusion can darken the crease), and the active camera
/// carrying `post`.
fn cubeWorld(post: components.PostProcess) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident);
    var floor_mesh = components.MeshRenderer{ .cast_shadows = false };
    floor_mesh.setMesh("plane");
    floor_mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, floor_mesh);
    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    var cube_mesh = components.MeshRenderer{ .cast_shadows = false };
    cube_mesh.setMesh("cube");
    cube_mesh.setMaterial("white");
    try world.setComponent(cube, components.MeshRenderer, cube_mesh);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-70)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.0, .cast_shadows = false });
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

test "SSAO darkens the floor where it meets a cube and leaves open surfaces alone" {
    var plain = try cubeWorld(.{});
    defer plain.deinit();
    const plain_pixels = try render(&plain);
    defer allocator.free(plain_pixels);
    var occluded = try cubeWorld(.{ .ssao = 1.0, .ssao_radius = 0.5 });
    defer occluded.deinit();
    const occluded_pixels = try render(&occluded);
    defer allocator.free(occluded_pixels);

    // The floor 5 cm in front of the cube's face (the crease), the floor 1.5 m
    // from anything, the middle of the cube's top.
    const crease = math.vec3(0, 0, 0.55);
    const open_floor = math.vec3(1.8, 0, 1.2);
    const top = math.vec3(0, 1, 0);
    const crease_before = lumaAt(plain_pixels, crease);
    const crease_after = lumaAt(occluded_pixels, crease);
    const open_before = lumaAt(plain_pixels, open_floor);
    const open_after = lumaAt(occluded_pixels, open_floor);
    const top_before = lumaAt(plain_pixels, top);
    const top_after = lumaAt(occluded_pixels, top);
    std.debug.print("ssao: crease {d:.1} -> {d:.1}, open floor {d:.1} -> {d:.1}, cube top {d:.1} -> {d:.1}\n", .{ crease_before, crease_after, open_before, open_after, top_before, top_after });
    try std.testing.expect(crease_after < crease_before - 20);
    try std.testing.expectApproxEqAbs(open_before, open_after, 2.0);
    try std.testing.expectApproxEqAbs(top_before, top_after, 2.0);
}

test "SSAO leaves no light line on the floor beside a cube's edge" {
    // The occlusion is worked out for one pixel in four and spread over the
    // rest, and the texels along the cube's upright edge are its open front as
    // well as the dark floor beside it. A floor pixel takes the floor's.
    var plain = try cubeWorld(.{});
    defer plain.deinit();
    const before = try render(&plain);
    defer allocator.free(before);
    var occluded = try cubeWorld(.{ .ssao = 1.0, .ssao_radius = 0.5 });
    defer occluded.deinit();
    const after = try render(&occluded);
    defer allocator.free(after);
    var lighter: f32 = 0;
    for (1..9) |step| {
        // Up the front's left edge, where the floor behind it is nearly as far.
        const edge = pixelOf(math.vec3(-0.5, 0.02 * @as(f32, @floatFromInt(step)), 0.5));
        var open: [6]f32 = undefined;
        for (&open, 1..) |*kept, out| {
            const index = (edge.row * width + edge.column - out) * 4;
            kept.* = @as(f32, @floatFromInt(after[index + 1])) / @as(f32, @floatFromInt(before[index + 1]));
        }
        lighter = @max(lighter, open[0] - std.mem.min(f32, &open));
    }
    std.debug.print("ssao: the pixel beside the edge is {d:.3} lighter than the darkest of the six out from it\n", .{lighter});
    try std.testing.expect(lighter < 0.01);
}

test "SSAO leaves hills kilometres away as they are" {
    // A camera that sees 100 km keeps metres, not centimetres, that far off:
    // the steps between two depths read as creases, in specks and long lines.
    const eye = blk: {
        var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 200, 0), math.vec3(0, 200, -100));
        view.near = 0.1;
        view.far = 100_000;
        break :blk view;
    };
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]f32{ 0, 1 }) |*picture, ssao| {
        var world = try cubeWorld(.{ .ssao = ssao, .ssao_radius = 1.0 });
        defer world.deinit();
        for ([_]f32{ 400, 1500, 6000 }, 0..) |away, i| {
            const hill = try world.createEntity();
            var place = Transform.ident.translate(math.vec3((@as(f32, @floatFromInt(i)) - 1) * away * 0.6, 0, -away)).withRotation(math.vec3_up, 0.6);
            place.scale = math.vec3(away * 0.4, away * 0.4, away * 0.4);
            try world.setComponent(hill, Transform, place);
            var mesh = components.MeshRenderer{ .cast_shadows = false };
            mesh.setMesh("cone");
            mesh.setMaterial("white");
            try world.setComponent(hill, components.MeshRenderer, mesh);
        }
        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, eye.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    var changed: usize = 0;
    var most: u8 = 0;
    for (pictures[0], pictures[1]) |before, after| {
        const off = if (before > after) before - after else after - before;
        most = @max(most, off);
        if (off > 2) changed += 1;
    }
    std.debug.print("ssao: {d} of {d} values changed on far hills, the most by {d}\n", .{ changed, pictures[0].len, most });
    try std.testing.expectEqual(@as(usize, 0), changed);
}

test "SSAO darkens corners under an orthographic camera, however far away it stands" {
    const pos = math.vec3(1.2, 2.2, 3.2) * math.splat3(20);
    var view = world_renderer.EntityCamera.lookingAt(pos, math.vec3(0, 0.3, 0));
    view.mode = .orthographic;
    view.ortho_size = 1.5;
    // It draws the cube as large from 80 m as from 4: nothing fades with that distance.
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]f32{ 0, 1 }) |*picture, ssao| {
        var world = try cubeWorld(.{ .ssao = ssao, .ssao_radius = 0.5 });
        defer world.deinit();
        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    var darker: usize = 0;
    for (pictures[0], pictures[1]) |before, after| darker += @intFromBool(before > after +| 20);
    std.debug.print("ssao: {d} of {d} values darker under an orthographic camera\n", .{ darker, pictures[0].len });
    try std.testing.expect(darker > 1000);
}

test "a PostProcess with ssao 0 renders exactly as one without the field" {
    var plain = try cubeWorld(.{});
    defer plain.deinit();
    const plain_pixels = try render(&plain);
    defer allocator.free(plain_pixels);
    var zero = try cubeWorld(.{ .ssao = 0, .ssao_radius = 2 });
    defer zero.deinit();
    const zero_pixels = try render(&zero);
    defer allocator.free(zero_pixels);
    try reference_picture.expectSame(plain_pixels, zero_pixels);
}
