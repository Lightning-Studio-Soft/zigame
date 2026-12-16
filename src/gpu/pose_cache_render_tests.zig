//! The pose cache (docs/RENDERING.md → "Animation" → "The pose cache"): a
//! skin pose is evaluated once per frame per state — shared by the
//! primitives of one skin and by every entity in the same state — and every
//! draw that shares it still renders. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const allocator = std.testing.allocator;
const width: u32 = 512;
const height: u32 = 192;

/// A temp "project" holding `assets/walker.glb`, with its absolute root.
pub const WalkerDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    pub fn init() !WalkerDir {
        var dir: WalkerDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try anim_fixtures.walkerGlb(allocator);
        defer allocator.free(bytes);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });
        return dir;
    }

    pub fn root(self: *const WalkerDir) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn deinit(self: *WalkerDir) void {
        self.tmp.cleanup();
    }
};

const walker_count: usize = 8;

fn walkerX(index: usize) f32 {
    return (@as(f32, @floatFromInt(index)) - (@as(f32, walker_count) - 1) * 0.5) * 0.6;
}

/// `walker_count` walkers in a row playing Idle — at one shared time, or each
/// at its own.
fn walkerRow(shared_time: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    for (0..walker_count) |index| {
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{ .position = math.vec3(walkerX(index), 0, 0) });
        var renderer = components.MeshRenderer{ .cast_shadows = false };
        renderer.setMesh("assets/walker.glb");
        try world.setComponent(entity, components.MeshRenderer, renderer);
        var animator = components.Animator{ .time = if (shared_time) 0.25 else 0.1 * @as(f32, @floatFromInt(index)) };
        animator.setClip("Idle");
        try world.setComponent(entity, components.Animator, animator);
    }
    return world;
}

fn rowCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.8, 4.2), math.vec3(0, 0.7, 0));
}

const Rendered = struct {
    pixels: []u8,
    evaluations: u32,
    draws: u32,
};

fn renderRow(device: *headless.HeadlessDevice, dir: *const WalkerDir, world: *const World) !Rendered {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = rowCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    return .{ .pixels = pixels, .evaluations = renderer.pose_evaluations, .draws = renderer.frameStats().draw_calls };
}

test "one walker: its two primitives share one skin, so the pose is evaluated once" {
    const device = try headless.sharedDevice();
    var dir = try WalkerDir.init();
    defer dir.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var animator = components.Animator{};
    animator.setClip("Walk");
    try world.setComponent(entity, components.Animator, animator);

    const rendered = try renderRow(device, &dir, &world);
    defer allocator.free(rendered.pixels);
    try std.testing.expectEqual(@as(u32, 2), rendered.draws);
    try std.testing.expectEqual(@as(u32, 1), rendered.evaluations);
}

/// Whether the torso triangle of walker `index` is on screen: the mean of a
/// small patch at its projected centre is far from the clear colour.
fn torsoVisible(pixels: []const u8, index: usize) bool {
    const camera = rowCamera();
    const view_proj = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / @as(f32, height)));
    const clip = math.mul(math.vec4(walkerX(index), 0.93, 0, 1), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const px: usize = @intFromFloat((ndc_x * 0.5 + 0.5) * @as(f32, width));
    const py: usize = @intFromFloat((0.5 - ndc_y * 0.5) * @as(f32, height));
    var red: f32 = 0;
    for (0..3) |dy| {
        for (0..3) |dx| {
            const index_px = ((py + dy - 1) * width + (px + dx - 1)) * 4;
            red += @floatFromInt(pixels[index_px]);
        }
    }
    // The torso material is (0.9, 0.3, 0.2): strongly red against the dark
    // blue-grey clear colour (red channel ~19).
    return red / 9.0 > 80.0;
}

test "walkers in the same state share one evaluation, and every one of them still draws" {
    const device = try headless.sharedDevice();
    var dir = try WalkerDir.init();
    defer dir.deinit();

    var shared = try walkerRow(true);
    defer shared.deinit();
    const same = try renderRow(device, &dir, &shared);
    defer allocator.free(same.pixels);
    try std.testing.expectEqual(@as(u32, 1), same.evaluations);
    for (0..walker_count) |index| try std.testing.expect(torsoVisible(same.pixels, index));

    var distinct = try walkerRow(false);
    defer distinct.deinit();
    const apart = try renderRow(device, &dir, &distinct);
    defer allocator.free(apart.pixels);
    try std.testing.expectEqual(@as(u32, walker_count), apart.evaluations);
    for (0..walker_count) |index| try std.testing.expect(torsoVisible(apart.pixels, index));
}
