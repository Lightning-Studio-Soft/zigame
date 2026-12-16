//! Skinned draws that stress the *shared* GPU state a skinned frame needs —
//! the joint storage buffer every skinned draw reads through its own dynamic
//! offset, and the pipeline variant the post-processing HDR path selects.
//! Both are frame-wide resources, so both break in ways one animated
//! character never shows (`gpu/animation_render_tests.zig` covers the single
//! character). Needs a GPU (a headless adapter); skips without one.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const constants = @import("constants.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const Vec = math.Vec;
const allocator = std.testing.allocator;

/// Wide and short: twelve foxes in one row need horizontal pixels, not
/// vertical ones.
const width: u32 = 512;
const height: u32 = 256;

/// More than `constants.INITIAL_JOINT_DRAW_CAPACITY` (8), so the shared joint
/// buffer must grow during the frame that draws them.
const fox_count: usize = 12;
const fox_spacing: f32 = 1.6;
/// The Khronos Fox is authored at ~100x scale (see `animation_render_tests`).
const fox_scale: f32 = 0.02;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

/// A temp "project" holding the Fox fixture, with its absolute root.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/fox.glb", .data = fox_bytes });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

fn rowCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 11), math.vec3(0, 0.5, 0));
}

fn foxX(index: usize) f32 {
    const centred = @as(f32, @floatFromInt(index)) - (@as(f32, fox_count) - 1.0) * 0.5;
    return centred * fox_spacing;
}

/// `fox_count` animated foxes in a row plus a sun. Each fox sits at a
/// different point of the Walk clip so no two poses are accidentally equal.
fn foxRowWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    for (0..fox_count) |index| {
        const fox = try world.createEntity();
        try world.setComponent(fox, Transform, .{
            .position = math.vec3(foxX(index), 0, 0),
            .scale = math.vec3(fox_scale, fox_scale, fox_scale),
        });
        var renderer = components.MeshRenderer{ .cast_shadows = false };
        renderer.setMesh("assets/fox.glb");
        try world.setComponent(fox, components.MeshRenderer, renderer);
        var animator = components.Animator{
            .speed = 1,
            .playing = false,
            .loop = true,
            .time = 0.05 * @as(f32, @floatFromInt(index)),
        };
        animator.setClip("Walk");
        try world.setComponent(fox, components.Animator, animator);
    }
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
    return world;
}

fn renderWorld(device: *headless.HeadlessDevice, root: []const u8, world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// Screen column of a world point, through the same view-projection the
/// renderer uses (so the probe survives a camera tweak).
fn columnOf(camera: *const world_renderer.EntityCamera, point: Vec) usize {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const px = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    return @intFromFloat(std.math.clamp(px, 0.0, @as(f32, @floatFromInt(width - 1))));
}

/// Pixels in the vertical band `[column - half, column + half]` that are not
/// the clear colour — i.e. how much geometry landed there.
fn drawnInBand(pixels: []const u8, column: usize, half: usize) usize {
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    const clear_g: u8 = @intFromFloat(@round(world_renderer.clear_color[1] * 255.0));
    const clear_b: u8 = @intFromFloat(@round(world_renderer.clear_color[2] * 255.0));
    const low = if (column > half) column - half else 0;
    const high = @min(column + half, width - 1);
    var count: usize = 0;
    for (0..height) |row| {
        for (low..high + 1) |col| {
            const index = (row * width + col) * 4;
            const same = @abs(@as(i16, pixels[index]) - clear_r) <= 2 and
                @abs(@as(i16, pixels[index + 1]) - clear_g) <= 2 and
                @abs(@as(i16, pixels[index + 2]) - clear_b) <= 2;
            if (!same) count += 1;
        }
    }
    return count;
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "every skinned draw past the joint buffer's initial capacity still renders" {
    const device = try gpuOrSkip();
    var dir = try AssetDir.init();
    defer dir.deinit();

    // The premise of the test: this scene must actually outgrow the buffer.
    try std.testing.expect(fox_count > constants.INITIAL_JOINT_DRAW_CAPACITY);

    var world = try foxRowWorld();
    defer world.deinit();
    const camera = rowCamera();
    const pixels = try renderWorld(device, dir.root(), &world, camera);
    defer allocator.free(pixels);

    // Positive control: the LAST fox is drawn after the buffer has grown, so
    // it renders either way — it fixes the "how many pixels is a fox" scale
    // the earlier ones are judged against, instead of a guessed constant.
    const last_column = columnOf(&camera, math.vec3(foxX(fox_count - 1), 0.5, 0));
    const last_drawn = drawnInBand(pixels, last_column, 16);
    try std.testing.expect(last_drawn > 100);

    // Every fox before it must be there too. Growing the shared joint buffer
    // mid-frame releases the buffer the earlier poses were written into, so
    // before the fix the first 8 foxes read an all-zero joint matrix and
    // collapsed to a point (0 pixels), while these last 4 drew fine.
    const floor = last_drawn / 4;
    for (0..fox_count) |index| {
        const column = columnOf(&camera, math.vec3(foxX(index), 0.5, 0));
        const drawn = drawnInBand(pixels, column, 16);
        if (drawn <= floor) {
            std.debug.print("fox {d} (column {d}): only {d} drawn pixels, last fox has {d}\n", .{ index, column, drawn, last_drawn });
        }
        try std.testing.expect(drawn > floor);
    }
}

test "the joint buffer grew once, to a capacity that covers the whole frame" {
    const device = try gpuOrSkip();
    var dir = try AssetDir.init();
    defer dir.deinit();

    var world = try foxRowWorld();
    defer world.deinit();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    var target = try world_renderer.ColorTarget.create(renderer.device, width, height);
    defer target.deinit();
    const camera = rowCamera();
    const requests_before = renderer.pipeline.joint_capacity_requests;
    try renderer.render(&world, camera.camera(), &target, 0);

    // THE invariant: the frame sized the shared joint buffer exactly once,
    // with the final count — not once per skinned draw from inside the
    // collect loop, which is what threw the first 8 poses away.
    try std.testing.expectEqual(@as(u32, 1), renderer.pipeline.joint_capacity_requests - requests_before);

    // One slot per skinned draw, all of them live at submit time.
    try std.testing.expectEqual(@as(u32, fox_count), renderer.joint_draw_count);
    try std.testing.expect(renderer.pipeline.joint_buffer_capacity >= fox_count);
    // Every staged offset is a distinct, stride-aligned slot inside the
    // buffer that was finally created — the property the mid-frame regrow
    // silently broke.
    const stride: u32 = @intCast(constants.JOINT_DRAW_STRIDE_BYTES);
    const capacity_bytes = renderer.pipeline.joint_buffer_capacity * stride;
    for (renderer.joint_uploads.items, 0..) |upload, index| {
        try std.testing.expectEqual(@as(u32, @intCast(index)) * stride, upload.offset);
        try std.testing.expect(upload.offset + stride <= capacity_bytes);
        try std.testing.expect(upload.joints.len <= constants.MAX_JOINTS_PER_DRAW);
    }

    // A second frame reuses the grown buffer: no further growth, same slots.
    const capacity_after_first = renderer.pipeline.joint_buffer_capacity;
    const requests_after_first = renderer.pipeline.joint_capacity_requests;
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(capacity_after_first, renderer.pipeline.joint_buffer_capacity);
    try std.testing.expectEqual(@as(u32, 1), renderer.pipeline.joint_capacity_requests - requests_after_first);
    try std.testing.expectEqual(@as(u32, fox_count), renderer.joint_draw_count);
}

test "a skinned mesh under a default PostProcess renders through the HDR path" {
    const device = try gpuOrSkip();
    var dir = try AssetDir.init();
    defer dir.deinit();

    // One fox, framed close, with and without an active `PostProcess`. A
    // default component is a mathematical no-op, so the two must match — but
    // only if the skinned draw went into the HDR intermediate LINEAR
    // (`fs_main_hdr`). Rendering the LDR entry point into the HDR target
    // instead tone-maps and gamma-encodes the fox twice (the composite pass
    // does it again), which lands tens of levels off, nowhere near this
    // tolerance.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(1.4, 1.1, 2.0), math.vec3(0, 0.6, -0.3));

    var pixels: [2][]u8 = undefined;
    for ([_]bool{ false, true }, 0..) |post, index| {
        var world = World.init(allocator);
        defer world.deinit();
        const fox = try world.createNamedEntity("Fox");
        try world.setComponent(fox, Transform, .{ .scale = math.vec3(fox_scale, fox_scale, fox_scale) });
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("assets/fox.glb");
        try world.setComponent(fox, components.MeshRenderer, mesh);
        var animator = components.Animator{ .speed = 1, .playing = false, .loop = false, .time = 0.35 };
        animator.setClip("Walk");
        try world.setComponent(fox, components.Animator, animator);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
        const camera_entity = try world.createNamedEntity("Camera");
        try world.setComponent(camera_entity, components.CameraComponent, .{ .active = true });
        if (post) try world.setComponent(camera_entity, components.PostProcess, .{});

        pixels[index] = try renderWorld(device, dir.root(), &world, camera);
    }
    defer for (pixels) |buffer| allocator.free(buffer);

    // The fox has to be on screen at all, or "identical" is trivially true.
    const centre = columnOf(&camera, math.vec3(0, 0.6, 0));
    try std.testing.expect(drawnInBand(pixels[0], centre, 40) > 500);

    var max_diff: u32 = 0;
    for (pixels[0], pixels[1]) |without, with| {
        const diff: u32 = @abs(@as(i32, without) - @as(i32, with));
        if (diff > max_diff) max_diff = diff;
    }
    if (max_diff > 2) std.debug.print("skinned default PostProcess: max channel diff {d}\n", .{max_diff});
    // Same tolerance `post_render_tests.zig` (a) uses for the unskinned case:
    // a hair for the RGBA16Float round-trip.
    try std.testing.expect(max_diff <= 2);
}

test "a quantized rig draws the same picture with no Animator as at its clip's first frame" {
    const device = try gpuOrSkip();
    const rest_pose = @import("../assets/gltf_rest_pose_tests.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const bytes = try (rest_pose.Rig{}).file();
    defer allocator.free(bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/tube.gltf", .data = bytes });

    var frames: [2][]u8 = undefined;
    for ([_]bool{ false, true }, &frames) |animated, *frame| {
        var world = World.init(allocator);
        defer world.deinit();
        const tube = try world.createEntity();
        try world.setComponent(tube, Transform, Transform.ident);
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("assets/tube.gltf");
        try world.setComponent(tube, components.MeshRenderer, mesh);
        if (animated) {
            var animator = components.Animator{ .playing = false };
            animator.setClip("bend");
            try world.setComponent(tube, components.Animator, animator);
        }
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(3, 3, 9), math.vec3(0, 2, 0));
        frame.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    }
    defer for (frames) |frame| allocator.free(frame);
    const drawn = [2]usize{ drawnInBand(frames[0], width / 2, width / 2 - 2), drawnInBand(frames[1], width / 2, width / 2 - 2) };
    errdefer std.debug.print("{d} pixels drawn with no Animator, {d} with one\n", .{ drawn[0], drawn[1] });
    try std.testing.expect(drawn[1] > 400 and drawn[1] < width * height / 2);
    const gap = if (drawn[0] > drawn[1]) drawn[0] - drawn[1] else drawn[1] - drawn[0];
    try std.testing.expect(gap <= drawn[1] / 50);
}

test "a skin of 156 joints (a character with hair bones) is posed, not drawn at rest" {
    const device = try gpuOrSkip();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    // CharLab's characters: 44 body joints and 112 hair bones.
    const bytes = try anim_fixtures.walkerGlbWith(allocator, 152);
    defer allocator.free(bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });

    var world = World.init(allocator);
    defer world.deinit();
    const walker = try world.createEntity();
    try world.setComponent(walker, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("assets/walker.glb");
    try world.setComponent(walker, components.MeshRenderer, mesh);
    var animator = components.Animator{ .time = 0.5, .playing = false };
    animator.setClip("Walk");
    try world.setComponent(walker, components.Animator, animator);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.8, 4), math.vec3(0, 0.7, 0));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    // Evaluated: the skin was within a draw's slice of the joint buffer.
    // Past it, the draw falls back to the rest pose and evaluates nothing.
    try std.testing.expectEqual(@as(u32, 1), renderer.pose_evaluations);
}

test "a skin past the joint cap draws at rest and warns once per model and skin, not per frame or entity" {
    const device = try gpuOrSkip();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    // One joint past the cap (4 + 253 = 257), as two files.
    const bytes = try anim_fixtures.walkerGlbWith(allocator, constants.MAX_JOINTS_PER_DRAW - 3);
    defer allocator.free(bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/other.glb", .data = bytes });

    var world = World.init(allocator);
    defer world.deinit();
    // Two entities of one model, one of the other.
    for ([_][]const u8{ "assets/walker.glb", "assets/walker.glb", "assets/other.glb" }, 0..) |path, index| {
        const walker = try world.createEntity();
        try world.setComponent(walker, Transform, .{ .position = math.vec3(@as(f32, @floatFromInt(index)) - 1, 0, 0) });
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh(path);
        try world.setComponent(walker, components.MeshRenderer, mesh);
        var animator = components.Animator{ .time = 0.5, .playing = false };
        animator.setClip("Walk");
        try world.setComponent(walker, components.Animator, animator);
    }

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.8, 4), math.vec3(0, 0.7, 0));
    for (0..2) |_| {
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        allocator.free(pixels);
    }
    // Nothing evaluated: every draw fell back to the rest pose.
    try std.testing.expectEqual(@as(u32, 0), renderer.pose_evaluations);
    // One warning per model and skin over two frames and three entities.
    try std.testing.expectEqual(@as(u32, 2), renderer.skins_over_cap.count());
}
