//! Custom WGSL materials on a real device (docs/RENDERING.md → "Custom
//! materials"): the stripes fixture draws its stripes (and looks like its picture),
//! a shader that does not compile draws magenta with one failure counted and
//! no recompile the next frame, a contract breach is refused the same way, a
//! fixed file reloads through `invalidateAsset`, `pbr_lighting` reproduces
//! the engine's own PBR within 2/255, and a skinned mesh wears the shader.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const render_test_support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 256;
const height: u32 = 256;

const ShaderDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !ShaderDir {
        var dir: ShaderDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets/shaders");
        try dir.write("assets/shaders/stripes.wgsl", toon_fixtures.stripes_wgsl);
        try dir.write("assets/shaders/broken.wgsl", toon_fixtures.broken_wgsl);
        try dir.write("assets/shaders/bound.wgsl", "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n@group(0) @binding(9) var mine: texture_2d<f32>;\n");
        try dir.write("assets/shaders/lit.wgsl", "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n");
        const humanoid = try toon_fixtures.humanoidGlb(allocator);
        defer allocator.free(humanoid);
        try dir.write("assets/humanoid.glb", humanoid);
        return dir;
    }

    fn write(self: *ShaderDir, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn root(self: *const ShaderDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *ShaderDir) void {
        self.tmp.cleanup();
    }
};

/// Above the floor, looking straight down: world X runs across the picture.
fn floorCamera() world_renderer.EntityCamera {
    return .{ .pos = math.vec3(0, 6, 0), .forward = math.vec3(0, -1, 0), .up = math.vec3(0, 0, -1), .fov_y = math.toRadians(40), .near = 0.1, .far = 100 };
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -1, 0.2))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.0, .cast_shadows = false });
}

/// A floor plane wearing `shader` (or none), and the material's other fields.
fn floorWorld(shader: ?[]const u8) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addSun(&world);
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("plane");
    renderer.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, renderer);
    var material = components.MaterialComponent{ .roughness = 0.6 };
    if (shader) |path| material.setShader(path);
    try world.setComponent(floor, components.MaterialComponent, material);
    return world;
}

fn pixelAt(camera: *const world_renderer.EntityCamera, pixels: []const u8, point: Vec) [4]u8 {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const px: u32 = @intFromFloat(std.math.clamp((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)), 0.0, @as(f32, @floatFromInt(width - 1))));
    const py: u32 = @intFromFloat(std.math.clamp((1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)), 0.0, @as(f32, @floatFromInt(height - 1))));
    return render_test_support.pixelAt(pixels, width, px, py);
}

fn render(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    const camera = floorCamera();
    return headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

fn isMagenta(pixel: [4]u8) bool {
    return pixel[0] > 240 and pixel[1] < 15 and pixel[2] > 240;
}

test "the stripes shader draws its stripes: yellow at a quarter, dark at three quarters" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = try floorWorld("assets/shaders/stripes.wgsl");
    defer world.deinit();
    const pixels = try render(&renderer, device, &world);
    defer allocator.free(pixels);
    const camera = floorCamera();
    const yellow = pixelAt(&camera, pixels, math.vec3(0.25, 0, 0.3));
    const dark = pixelAt(&camera, pixels, math.vec3(0.75, 0, 0.3));
    std.debug.print("\n[custom] stripes: {d},{d},{d} at x=0.25, {d},{d},{d} at x=0.75\n", .{ yellow[0], yellow[1], yellow[2], dark[0], dark[1], dark[2] });
    try std.testing.expect(yellow[0] > 200 and yellow[2] < 120);
    try std.testing.expect(dark[0] < 90 and dark[1] < 90 and dark[2] < 90);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    try reference_picture.expect(.render, "custom_stripes", .{ .pixels = pixels, .width = width, .height = height });
}

test "a shader that does not compile draws magenta, fails once, and is not recompiled every frame" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = try floorWorld("assets/shaders/broken.wgsl");
    defer world.deinit();
    const first = try render(&renderer, device, &world);
    defer allocator.free(first);
    const camera = floorCamera();
    try std.testing.expect(isMagenta(pixelAt(&camera, first, math.vec3(0.25, 0, 0.3))));
    try std.testing.expectEqual(@as(u32, 1), renderer.custom_failures);
    const second = try render(&renderer, device, &world);
    defer allocator.free(second);
    try std.testing.expectEqual(@as(u32, 1), renderer.custom_failures);
    try reference_picture.expectSame(first, second);
}

test "a shader that declares a binding breaks the contract: magenta, one failure, no compile" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = try floorWorld("assets/shaders/bound.wgsl");
    defer world.deinit();
    const pixels = try render(&renderer, device, &world);
    defer allocator.free(pixels);
    const camera = floorCamera();
    try std.testing.expect(isMagenta(pixelAt(&camera, pixels, math.vec3(0.25, 0, 0.3))));
    try std.testing.expectEqual(@as(u32, 1), renderer.custom_failures);
}

test "a fixed shader reloads through invalidateAsset: magenta, then the stripes" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    try shaders.write("assets/shaders/edited.wgsl", toon_fixtures.broken_wgsl);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = try floorWorld("assets/shaders/edited.wgsl");
    defer world.deinit();
    const camera = floorCamera();
    const broken = try render(&renderer, device, &world);
    defer allocator.free(broken);
    try std.testing.expect(isMagenta(pixelAt(&camera, broken, math.vec3(0.25, 0, 0.3))));
    try shaders.write("assets/shaders/edited.wgsl", toon_fixtures.stripes_wgsl);
    renderer.invalidateAsset("assets/shaders/edited.wgsl");
    const fixed = try render(&renderer, device, &world);
    defer allocator.free(fixed);
    const yellow = pixelAt(&camera, fixed, math.vec3(0.25, 0, 0.3));
    try std.testing.expect(yellow[0] > 200 and yellow[2] < 120);
}

test "pbr_lighting from a custom material is the engine's PBR within 2/255" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var plain_world = try floorWorld(null);
    defer plain_world.deinit();
    const plain = try render(&renderer, device, &plain_world);
    defer allocator.free(plain);
    var custom_world = try floorWorld("assets/shaders/lit.wgsl");
    defer custom_world.deinit();
    const custom = try render(&renderer, device, &custom_world);
    defer allocator.free(custom);
    var worst: u8 = 0;
    for (plain, custom) |left, right| worst = @max(worst, @as(u8, @intCast(@abs(@as(i16, left) - @as(i16, right)))));
    std.debug.print("\n[custom] pbr_lighting vs PBR: worst channel difference {d}/255\n", .{worst});
    try std.testing.expect(worst <= 2);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
}

test "a skinned mesh wears a custom material" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("assets/humanoid.glb#" ++ toon_fixtures.body_node);
    try world.setComponent(body, components.MeshRenderer, mesh);
    var material = components.MaterialComponent{};
    material.setShader("assets/shaders/stripes.wgsl");
    try world.setComponent(body, components.MaterialComponent, material);
    var animator = components.Animator{ .playing = false, .time = 0.25 };
    animator.setClip("Wave");
    try world.setComponent(body, components.Animator, animator);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 3), math.vec3(0, 1.0, 0));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    var yellow: usize = 0;
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        if (pixels[index] > 200 and pixels[index + 1] > 150 and pixels[index + 2] < 120) yellow += 1;
    }
    std.debug.print("\n[custom] skinned stripes: {d} yellow pixels\n", .{yellow});
    try std.testing.expect(yellow > 100);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
}
