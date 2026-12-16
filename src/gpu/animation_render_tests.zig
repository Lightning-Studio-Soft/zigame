//! Skinned animation, rendered (docs/RENDERING.md → "Animation"): the Fox
//! fixture posed at two times of its "Walk" clip differs by a clear pixel
//! margin, and freezing playback (`Animator.playing = false` — the render
//! path samples `Animator.time` directly, so `playing` only matters to
//! `animation.tick`, exercised here by ticking twice between renders and
//! checking nothing moved) renders identically across frames. Needs a GPU
//! (a headless adapter); skips without one.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const animation = @import("../animation/animation.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 256;
const height: u32 = 256;

// The Khronos Fox fixture is authored at roughly 100x scale (nose-to-tail
// spans ~155 units) — shrink it to a fox-sized ~1.5 m so it sits comfortably
// inside this test's near/far planes and framing.
const fox_scale: f32 = 0.02;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

/// A temp "project" holding the Fox fixture, with its absolute root (mirrors
/// `assets/cache_tests.zig`'s `AssetDir`).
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

fn foxCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(1.4, 1.1, 2.0), math.vec3(0, 0.6, -0.3));
}

fn foxWorld(clip: []const u8, time: f32, playing: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const fox = try world.createNamedEntity("Fox");
    try world.setComponent(fox, Transform, .{ .scale = math.vec3(fox_scale, fox_scale, fox_scale) });
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/fox.glb");
    try world.setComponent(fox, components.MeshRenderer, renderer);
    var animator = components.Animator{ .speed = 1, .playing = playing, .loop = false, .time = time };
    animator.setClip(clip);
    try world.setComponent(fox, components.Animator, animator);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
    return world;
}

fn renderWorld(device: *headless.HeadlessDevice, root: []const u8, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = foxCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// Pixels (out of `width * height`) whose RGB differs by more than `tolerance`
/// in any channel.
fn differingPixels(a: []const u8, b: []const u8, tolerance: u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < a.len) : (index += 4) {
        for (0..3) |channel| {
            const diff = @abs(@as(i16, a[index + channel]) - @as(i16, b[index + channel]));
            if (diff > tolerance) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "a skinned Fox at two poses of Walk renders visibly differently" {
    const device = try gpuOrSkip();
    var dir = try AssetDir.init();
    defer dir.deinit();

    var rest_world = try foxWorld("Walk", 0.0, false);
    defer rest_world.deinit();
    const rest_pixels = try renderWorld(device, dir.root(), &rest_world);
    defer allocator.free(rest_pixels);

    var mid_world = try foxWorld("Walk", 0.35, false);
    defer mid_world.deinit();
    const mid_pixels = try renderWorld(device, dir.root(), &mid_world);
    defer allocator.free(mid_pixels);

    // Something must actually be drawn at both times (not two empty frames
    // that trivially differ from each other by nothing, or two identical
    // clears that trivially don't).
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    var drawn: usize = 0;
    var index: usize = 0;
    while (index < rest_pixels.len) : (index += 4) {
        if (rest_pixels[index] != clear_r) drawn += 1;
    }
    try std.testing.expect(drawn > 500);

    // Measured on an RTX 4080 SUPER (Vulkan): 10,495 of 65,536 pixels differ —
    // 200 is a conservative floor well under that.
    const diff = differingPixels(rest_pixels, mid_pixels, 12);
    if (diff <= 200) std.debug.print("Walk t=0 vs t=0.35: only {d} differing pixels\n", .{diff});
    try std.testing.expect(diff > 200);
}

test "playing=false: animation.tick does not advance the pose, two frames render identically" {
    const device = try gpuOrSkip();
    var dir = try AssetDir.init();
    defer dir.deinit();

    var world = try foxWorld("Walk", 0.2, false);
    defer world.deinit();

    const first = try renderWorld(device, dir.root(), &world);
    defer allocator.free(first);
    // A tick that would advance a playing clip by a lot — Animator.playing is
    // false, so animation.tick must leave `time` (and so the pose) untouched.
    animation.tick(&world, 1.0);
    const second = try renderWorld(device, dir.root(), &world);
    defer allocator.free(second);

    try std.testing.expectEqual(@as(f32, 0.2), world.getComponent(world.entitiesWith(components.Animator)[0], components.Animator).?.time);
    try reference_picture.expectSame(first, second);
}
