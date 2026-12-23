//! The render scale on a device (docs/RENDERING.md → "Render scale"): off, the
//! frame is the frame it always was; on, the scene is drawn with the pixels
//! asked for, comes out as the picture the screen's own size would have shown,
//! and what is drawn over it stays at the screen's.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const yard_scene = @import("yard_scene.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const overlay_batch = @import("overlay_batch.zig");
const picture_error = @import("picture_error.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;
const Yard = yard_scene.Yard;

const width: u32 = 384;
const height: u32 = 216;

/// The yard once through a renderer of its own.
fn once(yard: *const Yard, scale: ?f32) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    return yard.draw(&renderer, device, width, height, .{ .resolution = if (scale) |value| .{ .scale = value } else null });
}

test "render_scale: a scale of 1 draws the bytes a project without one draws, and makes nothing" {
    const device = try headless.sharedDevice();
    for ([_]?components.PostProcess{ null, .{ .bloom = 0.3, .ssao = 0.5, .fxaa = true } }) |post| {
        var yard = try Yard.init(.{ .post = post });
        defer yard.deinit();
        const plain = try once(&yard, null);
        defer allocator.free(plain);
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        const one = try yard.draw(&renderer, device, width, height, .{ .resolution = .{ .scale = 1, .upscaler = .spatial } });
        defer allocator.free(one);
        try reference_picture.expectExact(device.repeats, plain, one);
        try std.testing.expect(renderer.upscaler == null and renderer.temporal == null);
    }
}

test "render_scale: a smaller scene is drawn with fewer pixels and shown as the same picture" {
    const device = try headless.sharedDevice();
    for ([_]?components.PostProcess{ null, .{} }) |post| {
        var yard = try Yard.init(.{ .post = post });
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        const truth = try yard.reference(&renderer, device, width, height, 4);
        defer allocator.free(truth);
        const native = try once(&yard, null);
        defer allocator.free(native);
        try picture_error.dump("reference", truth, width, height);
        try picture_error.dump("native", native, width, height);
        for ([_]f32{ 0.5, 0.67 }) |scale| {
            const picture = try yard.draw(&renderer, device, width, height, .{ .resolution = .{ .scale = scale } });
            defer allocator.free(picture);
            try picture_error.dump(if (scale == 0.5) "half" else "two-thirds", picture, width, height);
            try std.testing.expectEqual(@as(u32, @round(@as(f32, height) * scale)), wgpu.wgpuTextureGetHeight(renderer.pipeline.depth_texture));
            const asked = picture_error.rms(truth, picture);
            const full = picture_error.rms(truth, native);
            if (support.printMode()) std.debug.print("render scale {d}, {s}: {d:.2} of 255 off the reference, native {d:.2}\n", .{ scale, if (post == null) "straight" else "post", asked, full });
            // The same picture: what it cannot show is the finest detail.
            try std.testing.expect(asked < full * 1.6);
            for (0..3) |channel| {
                const share = support.meanColor(picture, width, 0, width, 0, height)[channel] - support.meanColor(truth, width, 0, width, 0, height)[channel];
                try std.testing.expect(@abs(share) < 2.5);
            }
        }
    }
}

test "render_scale: twice the pixels, averaged, come nearer the truth than one sample a pixel" {
    const device = try headless.sharedDevice();
    for ([_]?components.PostProcess{ null, .{} }) |post| {
        var yard = try Yard.init(.{ .post = post });
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        const truth = try yard.reference(&renderer, device, width, height, 4);
        defer allocator.free(truth);
        const native = try once(&yard, null);
        defer allocator.free(native);
        const double = try once(&yard, 2);
        defer allocator.free(double);
        const one = picture_error.rms(truth, native);
        const four = picture_error.rms(truth, double);
        if (support.printMode()) std.debug.print("render scale 2, {s}: {d:.2} of 255 off the reference, native {d:.2}\n", .{ if (post == null) "straight" else "post", four, one });
        try std.testing.expect(four < one * 0.6);
    }
}

/// How much the picture's middle varies.
fn contrast(pixels: []const u8) f64 {
    var sum: f64 = 0;
    var squares: f64 = 0;
    const count = width / 2 * height / 2;
    for (height / 4..height * 3 / 4) |row| for (width / 4..width * 3 / 4) |column| {
        const green: f64 = @floatFromInt(pixels[(row * width + column) * 4 + 1]);
        sum += green;
        squares += green * green;
    };
    return @sqrt(squares / count - (sum / count) * (sum / count));
}

test "render_scale: a smaller scene reads its textures as sharply as the screen's own size would" {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .post = null, .alive = false });
    defer yard.deinit();
    // A paved wall, near enough that its texture is a little finer than the
    // screen: one level down at the screen's size, two at half of it.
    var world = World.init(allocator);
    defer world.deinit();
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, .{ .scale = math.vec3(4, 4, 0.1) });
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("assets/paving.png");
    try world.setComponent(wall, components.MeshRenderer, mesh);
    try world.setComponent(wall, components.MaterialComponent, .{ .unlit = true, .uv_scale = .{ 3, 3, 0, 0 } });
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    var measured: [2]f64 = undefined;
    for (&measured, [_]f32{ 1, 0.5 }) |*value, scale| {
        const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null, .{ .resolution = .{ .scale = scale } });
        defer allocator.free(pixels);
        value.* = contrast(pixels);
    }
    if (support.printMode()) std.debug.print("render scale 0.5: the paving varies by {d:.2}, at the screen's size {d:.2}\n", .{ measured[1], measured[0] });
    // At the mip level the smaller picture would pick by itself it is 0.78.
    try std.testing.expect(measured[1] > measured[0] * 0.85);
}

/// A crate at the origin, and lines the editor draws over it.
fn crateWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, Transform.ident.withScale(2));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("black");
    try world.setComponent(crate, components.MeshRenderer, mesh);
    return world;
}

test "render_scale: the editor's lines are drawn at the screen's size, behind what hides them" {
    const device = try headless.sharedDevice();
    var world = try crateWorld();
    defer world.deinit();
    var batch = overlay_batch.Batch.init(allocator);
    defer batch.deinit();
    const white = [4]f32{ 1, 1, 1, 1 };
    // One bar in front of the crate, and one that passes behind it.
    try batch.addLine(math.vec3(-3, 0.5, 1.5), math.vec3(3, 0.5, 1.5), white);
    try batch.addLine(math.vec3(-3, -0.3, -1.5), math.vec3(3, -0.3, -1.5), white);
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]f32{ 1, 0.5 }) |*picture, scale| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.overlay_batch = &batch;
        picture.* = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null, .{ .resolution = .{ .scale = scale } });
    }
    defer for (pictures) |picture| allocator.free(picture);
    // The lines are the same pixels, shown and hidden alike, away from where
    // they go behind the crate; what shows through them is the crate's edge,
    // which half the pixels place half as finely.
    try picture_error.dump("lines", pictures[0], width, height);
    try picture_error.dump("lines-half", pictures[1], width, height);
    var compared: usize = 0;
    for (0..height) |row| for (0..width) |column| {
        const index = (row * width + column) * 4;
        const full = pictures[0][index..][0..3];
        if (full[0] < 40) continue;
        const near_edge = for ([_]i32{ -2, 2 }) |aside| {
            const other = (row * width + @as(usize, @intCast(std.math.clamp(@as(i32, @intCast(column)) + aside, 0, width - 1)))) * 4;
            if (@abs(@as(i32, pictures[0][other]) - full[0]) > 60) break true;
        } else false;
        if (near_edge) continue;
        compared += 1;
        for (full, pictures[1][index..][0..3]) |left, right| try std.testing.expect(@abs(@as(i32, left) - right) <= 6);
    };
    try std.testing.expect(compared > 300);
}
