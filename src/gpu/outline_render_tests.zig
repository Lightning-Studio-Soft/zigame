//! Outlines on a real device (docs/RENDERING.md → "Outlines"): the inverted
//! hull draws a line of the asked width in pixels, the width follows the
//! vertex colour's alpha on the humanoid (its legs' line half its torso's),
//! a skinned mesh keeps its line, and an outline that is off (or absent)
//! leaves the picture alone.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const reference_picture = @import("reference_picture.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

/// 720 tall: a width authored at 1080p lands at two thirds of it here.
const width: u32 = 1280;
const height: u32 = 720;
const scale: f32 = @as(f32, height) / 1080.0;

const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const humanoid = try toon_fixtures.humanoidGlb(allocator);
        defer allocator.free(humanoid);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/humanoid.glb", .data = humanoid });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

fn columnOf(camera: *const world_renderer.EntityCamera, point: Vec) usize {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const px = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    return @intFromFloat(std.math.clamp(px, 0.0, @as(f32, @floatFromInt(width - 1))));
}

fn rowOf(camera: *const world_renderer.EntityCamera, point: Vec) usize {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const py = (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
    return @intFromFloat(std.math.clamp(py, 0.0, @as(f32, @floatFromInt(height - 1))));
}

fn isInk(pixels: []const u8, x: usize, y: usize) bool {
    const index = (y * width + x) * 4;
    return pixels[index] < 24 and pixels[index + 1] < 24 and pixels[index + 2] < 24;
}

/// Walking `row` from `from_x` toward +X, the length of the first run of ink
/// pixels — the line's width where a silhouette crosses the row.
fn inkRun(pixels: []const u8, row: usize, from_x: usize) usize {
    var x = from_x;
    while (x < width and !isInk(pixels, x, row)) x += 1;
    var run: usize = 0;
    while (x < width and isInk(pixels, x, row)) : (x += 1) run += 1;
    return run;
}

fn inkCount(pixels: []const u8) usize {
    var count: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            if (isInk(pixels, x, y)) count += 1;
        }
    }
    return count;
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -0.8, -0.6))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
}

fn renderWorld(device: *headless.HeadlessDevice, world: *const World, camera: *const world_renderer.EntityCamera, root: ?[]const u8) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (root) |path| renderer.setAssetRoot(path);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// A white ball, optionally outlined.
fn ballWorld(outline: ?components.Outline) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addSun(&world);
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.withScale(2).translate(math.vec3(0, 1, 0)));
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("sphere");
    renderer.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, renderer);
    if (outline) |line| try world.setComponent(ball, components.Outline, line);
    return world;
}

test "an Outline draws ink around the ball, as wide as asked in 1080p pixels" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 4), math.vec3(0, 1, 0));
    var plain_world = try ballWorld(null);
    defer plain_world.deinit();
    const plain = try renderWorld(device, &plain_world, &camera, null);
    defer allocator.free(plain);
    var lined_world = try ballWorld(.{ .width = 12, .color = .{ 0, 0, 0, 1 } });
    defer lined_world.deinit();
    const lined = try renderWorld(device, &lined_world, &camera, null);
    defer allocator.free(lined);
    const plain_ink = inkCount(plain);
    const lined_ink = inkCount(lined);
    // The line where the ball's left silhouette crosses its centre row.
    const row = rowOf(&camera, math.vec3(0, 1, 0));
    const start = columnOf(&camera, math.vec3(-1.6, 1, 0));
    const run = inkRun(lined, row, start);
    const want: f32 = 12.0 * scale;
    std.debug.print("\n[outline] ink pixels {d} -> {d}; line {d} px wide (asked {d:.1})\n", .{ plain_ink, lined_ink, run, want });
    try std.testing.expect(lined_ink > plain_ink + 500);
    try std.testing.expect(@as(f32, @floatFromInt(run)) >= want - 2.5 and @as(f32, @floatFromInt(run)) <= want + 2.5);
}

test "an Outline that is off, or of width 0, leaves the picture alone" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 4), math.vec3(0, 1, 0));
    var plain_world = try ballWorld(null);
    defer plain_world.deinit();
    const plain = try renderWorld(device, &plain_world, &camera, null);
    defer allocator.free(plain);
    var off_world = try ballWorld(.{ .width = 12, .enabled = false });
    defer off_world.deinit();
    const off = try renderWorld(device, &off_world, &camera, null);
    defer allocator.free(off);
    try reference_picture.expectSame(plain, off);
    var zero_world = try ballWorld(.{ .width = 0 });
    defer zero_world.deinit();
    const zero = try renderWorld(device, &zero_world, &camera, null);
    defer allocator.free(zero);
    try reference_picture.expectSame(plain, zero);
}

/// A thin flat-shaded slab (a cube scaled 2 x 2 x 0.2) at (0, 1, 0), outlined.
/// Its side faces are 2 px slivers from the front whatever the hull does;
/// the line has to come from the hull's back face reaching past the
/// silhouette — which only smoothed corner normals give it.
fn slabWorld(outline: components.Outline) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addSun(&world);
    const slab = try world.createNamedEntity("Slab");
    try world.setComponent(slab, Transform, .{ .position = math.vec3(0, 1, 0), .scale = math.vec3(2, 2, 0.2) });
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("cube");
    renderer.setMaterial("white");
    try world.setComponent(slab, components.MeshRenderer, renderer);
    try world.setComponent(slab, components.Outline, outline);
    return world;
}

test "a flat-shaded slab gets a continuous line: the hull follows the smoothed corner normals" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 5), math.vec3(0, 1, 0));
    var world = try slabWorld(.{ .width = 12 });
    defer world.deinit();
    const pixels = try renderWorld(device, &world, &camera, null);
    defer allocator.free(pixels);
    // Walk the centre row into the left silhouette (x = -1).
    const run = inkRun(pixels, rowOf(&camera, math.vec3(0, 1, 0.1)), columnOf(&camera, math.vec3(-1.8, 1, 0.1)));
    const asked = 12.0 * scale;
    std.debug.print("\n[outline] slab: left line {d} px (asked {d:.1}; a corner's diagonal push reads {d:.1} straight across)\n", .{ run, asked, asked / std.math.sqrt2 });
    // A corner normal (-1, +-1, +-1)/sqrt(3) projects diagonally, so the
    // line measured straight across is asked / sqrt(2), give or take a pixel
    // and a half. With the shading normals it was a 1-2 px sliver.
    try std.testing.expect(@as(f32, @floatFromInt(run)) >= asked / std.math.sqrt2 - 1.5);
    try std.testing.expect(@as(f32, @floatFromInt(run)) <= asked + 1.5);
}

/// The humanoid at rest, both nodes on one entity, outlined.
fn humanoidWorld(outline: components.Outline, animate: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addSun(&world);
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/humanoid.glb");
    try world.setComponent(body, components.MeshRenderer, renderer);
    try world.setComponent(body, components.Outline, outline);
    if (animate) {
        var animator = components.Animator{ .playing = false, .time = 0.5 };
        animator.setClip("Wave");
        try world.setComponent(body, components.Animator, animator);
    }
    return world;
}

test "vertex_alpha_width: the legs' line is half the torso's on the humanoid" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3.2), math.vec3(0, 1, 0));
    var world = try humanoidWorld(.{ .width = 18, .vertex_alpha_width = true }, false);
    defer world.deinit();
    const pixels = try renderWorld(device, &world, &camera, assets.root());
    defer allocator.free(pixels);
    // The torso's left silhouette (x = -0.2 at y 1.3) and the left leg's (x = 0.05 at y 0.5, the leg nearer the centre).
    const torso_run = inkRun(pixels, rowOf(&camera, math.vec3(0, 1.3, 0.12)), columnOf(&camera, math.vec3(-0.5, 1.3, 0.12)));
    const leg_run = inkRun(pixels, rowOf(&camera, math.vec3(0, 0.5, 0.1)), columnOf(&camera, math.vec3(-0.5, 0.5, 0.1)));
    std.debug.print("\n[outline] torso line {d} px, leg line {d} px (alpha {d:.2})\n", .{ torso_run, leg_run, toon_fixtures.leg_outline_alpha });
    // 12 px asked at 720 tall; a box corner's diagonal push reads 12/sqrt(2)
    // = 8.5 straight across. With the shading normals it was a 4 px sliver.
    try std.testing.expect(torso_run >= 7);
    // Half, within a pixel either way of rounding.
    const half = @as(f32, @floatFromInt(torso_run)) * toon_fixtures.leg_outline_alpha;
    try std.testing.expect(@as(f32, @floatFromInt(leg_run)) >= half - 2 and @as(f32, @floatFromInt(leg_run)) <= half + 2);
    // Without the flag both are the full width.
    var flat_world = try humanoidWorld(.{ .width = 18, .vertex_alpha_width = false }, false);
    defer flat_world.deinit();
    const flat = try renderWorld(device, &flat_world, &camera, assets.root());
    defer allocator.free(flat);
    const flat_leg = inkRun(flat, rowOf(&camera, math.vec3(0, 0.5, 0.1)), columnOf(&camera, math.vec3(-0.5, 0.5, 0.1)));
    try std.testing.expect(flat_leg >= torso_run - 2);
}

test "a skinned mesh keeps its outline, following the pose" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3.2), math.vec3(0, 1, 0));
    var rest = try humanoidWorld(.{ .width = 6 }, false);
    defer rest.deinit();
    const rest_pixels = try renderWorld(device, &rest, &camera, assets.root());
    defer allocator.free(rest_pixels);
    var waving = try humanoidWorld(.{ .width = 6 }, true);
    defer waving.deinit();
    const wave_pixels = try renderWorld(device, &waving, &camera, assets.root());
    defer allocator.free(wave_pixels);
    // Mid-Wave the right arm (the character's right, -X) is swung 150°
    // out and up, its centre near x = -0.48 at y = 1.85: ink appears beside
    // the head where at rest there is background.
    var raised: usize = 0;
    var rest_raised: usize = 0;
    const row = rowOf(&camera, math.vec3(0, 1.85, 0));
    const from = columnOf(&camera, math.vec3(-0.7, 1.85, 0));
    const to = columnOf(&camera, math.vec3(-0.2, 1.85, 0));
    for (from..to) |x| {
        if (isInk(wave_pixels, x, row)) raised += 1;
        if (isInk(rest_pixels, x, row)) rest_raised += 1;
    }
    std.debug.print("\n[outline] ink beside the raised arm: waving {d}, at rest {d}\n", .{ raised, rest_raised });
    try std.testing.expect(raised > 0);
    try std.testing.expect(raised > rest_raised);
}
