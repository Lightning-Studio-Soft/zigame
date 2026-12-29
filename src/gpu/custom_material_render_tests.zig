//! Custom WGSL materials on a real device (docs/RENDERING.md → "Custom
//! materials"): the stripes fixture draws its stripes (and looks like its picture),
//! a shader that does not compile draws magenta with one failure counted and
//! no recompile the next frame, one that a browser has not answered for is not
//! drawn with until it has, a contract breach is refused the same way, a
//! fixed file reloads through `invalidateAsset`, `pbr_lighting` reproduces
//! the engine's own PBR within 2/255, and a skinned mesh wears the shader. A
//! file may take the names the engine has got since 1.0.0, and the shaders of
//! the museum's games still compile.
const std = @import("std");
const museum = @import("museum");
const museum_paths = @import("museum_paths");
const custom_module = @import("custom_module.zig");
const wgsl = @import("wgsl.zig");
const shader_check = @import("../project/shader_check.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const render_test_support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const log = @import("../util/log.zig");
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
        try dir.write("assets/shaders/half.wgsl", "fn surface(in: Surface) -> vec4<f32> { if (in.world_position.x < 0.0) { discard; } return vec4<f32>(pbr_lighting(in), in.alpha); }\n");
        try dir.write("assets/shaders/helpers.wgsl", helpers_wgsl);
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

/// `stripes_wgsl` by helpers the engine's part has a name of too: `skin_matrix`
/// and `vs_main`'s structure, and `clamp`, which it calls; and names the lit
/// shader has got since for the weather, one of each sort.
const helpers_wgsl =
    \\const clamp = 0.5;
    \\struct VertexIn { edge: f32 }
    \\const ENV_SNOW = 0.5;
    \\const LIT_WEATHER = 1.0;
    \\struct Weathered { edge: f32 }
    \\fn env_weathered(edge: f32) -> Weathered { return Weathered(edge * LIT_WEATHER * ENV_SNOW * 2.0); }
    \\fn skin_matrix(x: f32) -> bool { let stripe = VertexIn(env_weathered(clamp).edge); return fract(x) < stripe.edge; }
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    return vec4<f32>(select(vec3<f32>(0.03, 0.03, 0.03), vec3<f32>(1.0, 0.85, 0.05), skin_matrix(in.world_position.x)), 1.0);
    \\}
;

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

test "what a shader throws away shows what is behind it" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = try floorWorld("assets/shaders/half.wgsl");
    defer world.deinit();
    const pixels = try render(&renderer, device, &world);
    defer allocator.free(pixels);
    var without = World.init(allocator);
    defer without.deinit();
    try addSun(&without);
    const behind = try render(&renderer, device, &without);
    defer allocator.free(behind);
    var gone: usize = 0;
    var kept: usize = 0;
    for (0..height) |y| for (0..width) |x| {
        const at = (y * width + x) * 4;
        const same = std.mem.eql(u8, pixels[at..][0..4], behind[at..][0..4]);
        if (x < width / 2 - 1) gone += @intFromBool(same) else if (x > width / 2) kept += @intFromBool(!same);
    };
    // Every pixel left of the middle, and right of it the floor.
    try std.testing.expectEqual(@as(usize, height * (width / 2 - 1)), gone);
    try std.testing.expect(kept > 1000);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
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

/// The floor, and a mirror ball over it in the box of a reflection probe.
fn mirrorWorld(shader: ?[]const u8) !World {
    var world = try floorWorld(shader);
    errdefer world.deinit();
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 1, 0) });
    var mirror = components.MeshRenderer{ .cast_shadows = false };
    mirror.setMesh("sphere");
    mirror.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, mirror);
    try world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.05 });
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = math.vec3(8, 8, 8), .resolution = 32 });
    return world;
}

/// The first picture of a renderer that is told of a shader at once.
fn firstPicture(device: *headless.HeadlessDevice, shaders: *const ShaderDir, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    return render(&renderer, device, world);
}

test "a shader that the browser has not answered for is not drawn with: its surface is, and then the shader, in a mirror too" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var plain_world = try mirrorWorld(null);
    defer plain_world.deinit();
    const plain = try firstPicture(device, &shaders, &plain_world);
    defer allocator.free(plain);
    var world = try mirrorWorld("assets/shaders/stripes.wgsl");
    defer world.deinit();
    const striped = try firstPicture(device, &shaders, &world);
    defer allocator.free(striped);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.shaders_unheard = true;
    for (0..2) |_| {
        const before = try render(&renderer, device, &world);
        defer allocator.free(before);
        try reference_picture.expectSame(plain, before);
    }
    try std.testing.expect(renderer.shaders_waiting);
    renderer.shaders_unheard = false;
    for (0..2) |_| {
        const after = try render(&renderer, device, &world);
        defer allocator.free(after);
        try reference_picture.expectSame(striped, after);
    }
    try std.testing.expect(!renderer.shaders_waiting);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    // The mirror saw the floor once without its shader and once with it.
    try std.testing.expectEqual(@as(u32, 2), renderer.probe_captures_total);
}

test "a mirror takes its picture once more when a browser answers for several shaders one after another" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const paths = [_][]const u8{ "assets/shaders/stripes.wgsl", "assets/shaders/lit.wgsl", "assets/shaders/helpers.wgsl" };
    var world = try mirrorWorld(paths[0]);
    defer world.deinit();
    for (paths[1..], [_]f32{ -2, 2 }) |path, x| {
        const tile = try world.createNamedEntity(path);
        try world.setComponent(tile, Transform, .{ .position = math.vec3(x, 0.2, 1.5) });
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("cube");
        mesh.setMaterial("white");
        try world.setComponent(tile, components.MeshRenderer, mesh);
        var material = components.MaterialComponent{ .roughness = 0.6 };
        material.setShader(path);
        try world.setComponent(tile, components.MaterialComponent, material);
    }
    const at_once = try firstPicture(device, &shaders, &world);
    defer allocator.free(at_once);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.shaders_unheard = true;
    allocator.free(try render(&renderer, device, &world));
    try std.testing.expectEqual(@as(u32, 1), renderer.probe_captures_total);
    // One answer a frame, as a browser gives them.
    for (paths) |path| renderer.custom_pipelines.get(path).?.unskinned.?.asked.?.answer.due += 1;
    renderer.shaders_unheard = false;
    for (paths) |path| {
        renderer.custom_pipelines.get(path).?.unskinned.?.asked.?.answer.due -= 1;
        const picture = try render(&renderer, device, &world);
        defer allocator.free(picture);
        // With the last one, all of it is what a renderer that knew them at once draws.
        if (!renderer.shaders_waiting) try reference_picture.expectSame(at_once, picture);
    }
    try std.testing.expect(!renderer.shaders_waiting);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    try std.testing.expectEqual(@as(u32, 2), renderer.probe_captures_total);
}

test "a shader that the browser refuses is magenta once it has said so, and is told once" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const path = "assets/shaders/broken.wgsl";
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.shaders_unheard = true;
    var world = try floorWorld(path);
    defer world.deinit();
    const camera = floorCamera();
    const point = math.vec3(0.25, 0, 0.3);
    var line_buffer: [1024]u8 = undefined;

    const before = try render(&renderer, device, &world);
    defer allocator.free(before);
    try std.testing.expect(!isMagenta(pixelAt(&camera, before, point)));
    // For a skinned mesh too: one file, whoever says it first.
    try std.testing.expect(renderer.customFor(path, true, false) == .waiting);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);

    _ = log.last.take(&line_buffer);
    renderer.shaders_unheard = false;
    const after = try render(&renderer, device, &world);
    defer allocator.free(after);
    try std.testing.expect(isMagenta(pixelAt(&camera, after, point)));
    const line = log.last.take(&line_buffer);
    errdefer std.debug.print("\n[custom] logged: {s}\n", .{line});
    try std.testing.expect(std.mem.startsWith(u8, line, path ++ ":2: "));
    try std.testing.expect(std.mem.endsWith(u8, line, "; drawing magenta"));
    try std.testing.expect(renderer.customFor(path, true, false) == .failed);
    try std.testing.expectEqual(@as(u32, 1), renderer.custom_failures);
    try std.testing.expect(!renderer.shaders_waiting);

    // Mended: it is asked about again, and gone before the answer is heard.
    try shaders.write(path, toon_fixtures.stripes_wgsl);
    renderer.invalidateAsset(path);
    renderer.shaders_unheard = true;
    const again = try render(&renderer, device, &world);
    defer allocator.free(again);
    try reference_picture.expectSame(before, again);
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

/// The humanoid's body in the middle of its wave, wearing `shader`.
fn renderBody(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, shader: []const u8) ![]u8 {
    return renderBodyWithPost(renderer, device, shader, null);
}

fn renderBodyWithPost(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, shader: []const u8, post: ?components.PostProcess) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    if (post) |settings| {
        const eye = try world.createEntity();
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, settings);
    }
    try addSun(&world);
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("assets/humanoid.glb#" ++ toon_fixtures.body_node);
    try world.setComponent(body, components.MeshRenderer, mesh);
    var material = components.MaterialComponent{};
    material.setShader(shader);
    try world.setComponent(body, components.MaterialComponent, material);
    var animator = components.Animator{ .playing = false, .time = 0.25 };
    animator.setClip("Wave");
    try world.setComponent(body, components.Animator, animator);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 3), math.vec3(0, 1.0, 0));
    return headless.renderToPixels(allocator, renderer, device.instance, &world, camera.camera(), width, height, 0, null);
}

const mirror_shader =
    \\fn surface(s: Surface) -> vec4f { return s.color; }
    \\fn mirror(s: Surface) -> Mirror {
    \\    return Mirror(s.normal, 0.1, s.color.rgb, vec3f(0));
    \\}
;

test "custom_mirror: the skinned reflection pass uses the same pose as the main pass" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const path = "assets/shaders/body.wgsl";
    try shaders.write(path, mirror_shader);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    const pixels = try renderBodyWithPost(&renderer, device, path, .{ .ssr = 1 });
    defer allocator.free(pixels);
    try std.testing.expectEqual(0, renderer.custom_failures);
    try std.testing.expect(renderer.reflections != null and renderer.reflections.?.runs == 1);
    try std.testing.expect(renderer.custom_pipelines.get(path).?.skinned != null);
}

test "double_sided: a custom shader draws the inside of a sphere only when requested" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const file = "assets/shaders/inside.wgsl";
    try shaders.write(file, "fn surface(s: Surface) -> vec4<f32> { return vec4<f32>(0.0, 1.0, 0.0, 1.0); }\n");
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = World.init(allocator);
    defer world.deinit();
    const globe = try world.createEntity();
    try world.setComponent(globe, Transform, .{ .position = floorCamera().pos, .scale = math.vec3(8, 8, 8) });
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("sphere");
    try world.setComponent(globe, components.MeshRenderer, mesh);
    var material = components.MaterialComponent{};
    material.setShader(file);
    for ([_]bool{ false, true, false }) |both| {
        material.double_sided = both;
        try world.setComponent(globe, components.MaterialComponent, material);
        const pixels = try render(&renderer, device, &world);
        defer allocator.free(pixels);
        const pixel = render_test_support.pixelAt(pixels, width, width / 2, height / 2);
        try std.testing.expectEqual(both, pixel[1] > 170 and pixel[0] < 40 and pixel[2] < 40);
    }
}

test "ModelScatter: a custom shader sees COLOR_0 on both copies of a model" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    try shaders.write("assets/shaders/paint.wgsl",
        \\fn surface(s: Surface) -> vec4<f32> {
        \\    return vec4<f32>(select(vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 1.0, 0.0), s.color.b > s.color.r + 0.4), 1.0);
        \\}
    );
    var records: [92]u8 = @splat(0);
    @memcpy(records[0..12], "ZPLC\x01\x00\x00\x00\x02\x00\x00\x00");
    for ([_]f32{ -0.65, 0.65 }, 0..) |x, index| {
        for ([_]f32{ x, 0, 0, 0, 0, 0, 1, 1, 1, 1 }, 0..) |number, field| {
            std.mem.writeInt(u32, records[12 + index * 40 + field * 4 ..][0..4], @bitCast(number), .little);
        }
    }
    try shaders.write("assets/two.places", &records);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var world = World.init(allocator);
    defer world.deinit();
    const body = try world.createEntity();
    try world.setComponent(body, Transform, Transform.ident);
    const name = "assets/humanoid.glb#" ++ toon_fixtures.body_node;
    const path = "assets/two.places";
    const fixed = @import("../ecs/component_meta.zig").fixedString;
    try world.setComponent(body, components.ModelScatter, .{
        .mesh = comptime fixed(256, name),
        .mesh_len = name.len,
        .places = comptime fixed(256, path),
        .places_len = path.len,
    });
    var material = components.MaterialComponent{};
    material.setShader("assets/shaders/paint.wgsl");
    try world.setComponent(body, components.MaterialComponent, material);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 3), math.vec3(0, 1.0, 0));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    var green = [2]usize{ 0, 0 };
    var red: usize = 0;
    for (std.mem.bytesAsSlice([4]u8, pixels), 0..) |pixel, index| {
        if (pixel[1] > 200 and pixel[0] < 30) green[(index % width) / (width / 2)] += 1;
        if (pixel[0] > 200 and pixel[1] < 30) red += 1;
    }
    try std.testing.expect(green[0] > 50 and green[1] > 50 and red > 100);
    try std.testing.expectEqual(0, renderer.custom_failures);

    // Camera motion comes from main depth. Moving the scatter owner still
    // draws vectors for both copies, even in a project with no render scale.
    const eye = try world.createEntity();
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    try renderer.render(&world, camera.camera(), &target, 0);
    const aside = world_renderer.EntityCamera.lookingAt(math.vec3(0.1, 1.2, 3), math.vec3(0.1, 1.0, 0));
    try renderer.render(&world, aside.camera(), &target, 0.1);
    try std.testing.expect(renderer.mesh_velocity == null);
    try std.testing.expect(renderer.velocity != null and !renderer.velocity.?.drew);
    world.getComponentMut(body, Transform).?.position = math.vec3(0.25, 0, 0);
    try renderer.render(&world, aside.camera(), &target, 0.2);
    try std.testing.expect(renderer.velocity.?.drew);
    try std.testing.expectEqual(2, renderer.velocity.?.moved.items.len);

    // One instanced reflection draw, with the model's colour slot as before.
    try shaders.write("assets/shaders/paint.wgsl", mirror_shader);
    renderer.invalidateAsset("assets/shaders/paint.wgsl");
    try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    const reflected = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(reflected);
    try std.testing.expectEqual(0, renderer.custom_failures);
    try std.testing.expect(renderer.reflections != null and renderer.reflections.?.runs == 1);
}

test "ModelScatter: an unchanged view keeps the instances and selection across a cell sweep" {
    try checkKeptModels(.still);
}

test "ModelScatter: replacing a places file or a model rewrites its rows" {
    try checkKeptModels(.reload);
}

test "ModelScatter: a moving owner uses ordinary draw submission with previous matrices" {
    try checkKeptModels(.moving);
}

test "ModelScatter: a full gather falls back and draws the same mirrored copy" {
    try checkKeptModels(.full);
}

test "ModelScatter: repeated screenshots keep temporal anti-aliasing without a resolution override" {
    try checkKeptModels(.shots);
}

test "ModelScatter: an animated material returns to kept rows once it settles" {
    try checkKeptModels(.animated);
}

test "ModelScatter: a custom shader keeps its rows while its picture's levels come, and gets every one" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const streaming = @import("texture_stream_render_tests.zig");
    try streaming.writePicture(shaders.tmp.dir, "noise", 7, false);
    try shaders.write("assets/shaders/shown.wgsl",
        \\fn surface(s: Surface) -> vec4<f32> {
        \\    return vec4<f32>(textureSampleLevel(normal_map_texture, material_sampler, s.world_position.xy * 0.4, 0.0).rgb, 1.0);
        \\}
    );
    var records: [92]u8 = @splat(0);
    @memcpy(records[0..12], "ZPLC\x01\x00\x00\x00\x02\x00\x00\x00");
    for ([_]f32{ -0.65, 0.65 }, 0..) |x, index| {
        for ([_]f32{ x, 0, 0, 0, 0, 0, 1, 1, 1, 1 }, 0..) |number, field| {
            std.mem.writeInt(u32, records[12 + index * 40 + field * 4 ..][0..4], @bitCast(number), .little);
        }
    }
    try shaders.write("assets/two.places", &records);
    var world = World.init(allocator);
    defer world.deinit();
    const body = try world.createEntity();
    try world.setComponent(body, Transform, Transform.ident);
    const name = "assets/humanoid.glb#" ++ toon_fixtures.body_node;
    const path = "assets/two.places";
    const fixed = @import("../ecs/component_meta.zig").fixedString;
    try world.setComponent(body, components.ModelScatter, .{
        .mesh = comptime fixed(256, name),
        .mesh_len = name.len,
        .places = comptime fixed(256, path),
        .places_len = path.len,
    });
    var material = components.MaterialComponent{};
    material.setShader("assets/shaders/shown.wgsl");
    material.setNormalTexture("assets/noise.png");
    try world.setComponent(body, components.MaterialComponent, material);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 3), math.vec3(0, 1, 0));
    // Behind the eye, more pictures than the budget holds: with room for all of
    // them nothing is ever given up, asked for or not.
    inline for (.{ "one", "two", "three", "four" }, 0..) |other, index| {
        try streaming.writePicture(shaders.tmp.dir, other, 20 + index, false);
        try streaming.Yard.hang(&world, other, "cube", "assets/" ++ other ++ ".png", "", .{ 1, 1 }, .{ .position = math.vec3(@as(f32, @floatFromInt(index)) * 2, 1, 40) });
    }
    var tight = @import("../project/rendering_settings.zig").Settings{};
    tight.textures = .{ .budget_mb = 4 };

    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    var pictures: [2][]u8 = undefined;
    var taken: usize = 0;
    defer for (pictures[0..taken]) |picture| allocator.free(picture);
    for ([_]@import("../assets/texture_cook.zig").Mode{ .exact, .cook }) |mode| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(shaders.root());
        renderer.setInstance(device.instance);
        renderer.setAssetUse(.measured);
        renderer.assets.setTextures(mode);
        tight.textures.?.streaming = mode == .cook;
        // Long enough for what nobody asks for to be let go.
        for (0..3 * @import("texture_stream.zig").patience) |_| {
            try renderer.renderWithSettings(&world, camera.camera(), &target, 0, tight);
            if (mode == .cook) try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
        }
        // Both copies are rows that stay, not draws made anew in each frame.
        try std.testing.expectEqual(2, renderer.height_scatter.models.written);
        try std.testing.expect(renderer.height_scatter.growth.picks.items.len >= 2);
        pictures[taken] = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        taken += 1;
        try std.testing.expectEqual(0, renderer.custom_failures);
        const held = for (renderer.assets.textureMaps()) |map| {
            if (map.get("assets/noise.png")) |slot| if (slot) |there| break there;
        } else return error.PictureNotLoaded;
        try std.testing.expectEqual(mode == .cook, held.stream != null);
        if (mode == .cook) try std.testing.expect(!renderer.assets.stream.?.sum.whole);
        try std.testing.expectEqual(0, held.top);
    }
    try reference_picture.expectSame(pictures[0], pictures[1]);
}

fn checkKeptModels(which: enum { still, reload, moving, full, shots, animated }) !void {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    const path = "assets/two.places";
    const name = "assets/humanoid.glb#" ++ toon_fixtures.body_node;
    var records: [92]u8 = @splat(0);
    @memcpy(records[0..12], "ZPLC\x01\x00\x00\x00\x02\x00\x00\x00");
    for ([_]f32{ -0.65, 0.65 }, 0..) |x, index| {
        for ([_]f32{ x, 0, 0, 0, 0, 0, 1, if (index == 0) -1 else 1, 1, 1 }, 0..) |number, field| {
            std.mem.writeInt(u32, records[12 + index * 40 + field * 4 ..][0..4], @bitCast(number), .little);
        }
    }
    try shaders.write(path, &records);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    renderer.setAssetUse(.measured);
    var world = World.init(allocator);
    defer world.deinit();
    const body = try world.createEntity();
    try world.setComponent(body, Transform, Transform.ident);
    const fixed = @import("../ecs/component_meta.zig").fixedString;
    try world.setComponent(body, components.ModelScatter, .{
        .mesh = comptime fixed(256, name),
        .mesh_len = name.len,
        .places = comptime fixed(256, path),
        .places_len = path.len,
    });
    var material = components.MaterialComponent{ .double_sided = true };
    material.setShader("assets/shaders/stripes.wgsl");
    try world.setComponent(body, components.MaterialComponent, material);
    if (which == .moving or which == .shots) {
        const eye = try world.createEntity();
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    }
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.2, 3), math.vec3(0, 1, 0));
    if (which == .shots) {
        const first = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(first);
        const next = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(next);
        try std.testing.expect(renderer.velocity != null);
        try std.testing.expect(!std.mem.eql(u8, first, next));
        return;
    }
    const cache = &renderer.height_scatter.models;
    const pool = &renderer.height_scatter.growth;
    // Sweep on the third frame. The model rows survive without any terrain.
    if (which == .still) renderer.height_scatter.frame = 61;
    try renderer.render(&world, camera.camera(), &target, 0);
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(2, cache.written);
    try std.testing.expect(pool.picks.items.len >= 2);
    switch (which) {
        .shots => unreachable,
        .still => {
            try renderer.render(&world, camera.camera(), &target, 0);
            const selected = cache.selected;
            const uploads = pool.gather.?.pick_uploads;
            try renderer.render(&world, camera.camera(), &target, 0);
            try std.testing.expectEqual(uploads, pool.gather.?.pick_uploads);
            try std.testing.expectEqual(2, cache.written);
            try std.testing.expectEqual(selected, cache.selected);
            try std.testing.expect(cache.reused > 0);
        },
        .reload => {
            std.mem.writeInt(u32, records[12..16], @bitCast(@as(f32, -60)), .little);
            try shaders.write(path, &records);
            renderer.invalidateAsset(path);
            try renderer.render(&world, camera.camera(), &target, 0);
            try renderer.render(&world, camera.camera(), &target, 0);
            try std.testing.expectEqual(4, cache.written);
            renderer.invalidateAsset("assets/humanoid.glb");
            try renderer.render(&world, camera.camera(), &target, 0);
            try renderer.render(&world, camera.camera(), &target, 0);
            try std.testing.expectEqual(6, cache.written);
        },
        .moving => {
            const selected = cache.selected;
            const aside = world_renderer.EntityCamera.lookingAt(math.vec3(0.1, 1.2, 3), math.vec3(0.1, 1, 0));
            try renderer.render(&world, aside.camera(), &target, 0.1);
            try std.testing.expect(cache.selected > selected);
            try std.testing.expectEqual(2, cache.written);
            try std.testing.expect(renderer.velocity != null and !renderer.velocity.?.drew);
            world.getComponentMut(body, Transform).?.position = math.vec3(0.25, 0, 0);
            try renderer.render(&world, aside.camera(), &target, 0.2);
            try std.testing.expectEqual(0, pool.picks.items.len);
            try std.testing.expect(renderer.velocity.?.drew);
            try std.testing.expectEqual(2, renderer.velocity.?.moved.items.len);
            try renderer.render(&world, aside.camera(), &target, 0.3);
            try std.testing.expectEqual(4, cache.written);
        },
        .animated => {
            for ([_]f32{ 0.25, 0.75, 0.125 }) |red| {
                world.getComponentMut(body, components.MaterialComponent).?.base_color = .{ red, 1, 1, 1 };
                try renderer.render(&world, camera.camera(), &target, 0);
            }
            try std.testing.expectEqual(0, pool.picks.items.len);
            try std.testing.expectEqual(4, cache.written);
            try renderer.render(&world, camera.camera(), &target, 0);
            try std.testing.expect(pool.picks.items.len >= 2);
            try std.testing.expectEqual(6, cache.written);
        },
        .full => {
            const before = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
            defer allocator.free(before);
            pool.most_picks = 1;
            try renderer.render(&world, camera.camera(), &target, 0);
            try std.testing.expectEqual(0, pool.picks.items.len);
            const after = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
            defer allocator.free(after);
            try std.testing.expectEqualSlices(u8, before, after);
        },
    }
}

test "a skinned mesh wears a custom material" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    const pixels = try renderBody(&renderer, device, "assets/shaders/stripes.wgsl");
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

test "a file that calls its helpers what the engine calls its own draws what it says" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    // On the floor and on a skinned mesh, whose modules hold other names.
    var stripes_world = try floorWorld("assets/shaders/stripes.wgsl");
    defer stripes_world.deinit();
    const stripes = try render(&renderer, device, &stripes_world);
    defer allocator.free(stripes);
    var helpers_world = try floorWorld("assets/shaders/helpers.wgsl");
    defer helpers_world.deinit();
    const helpers = try render(&renderer, device, &helpers_world);
    defer allocator.free(helpers);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    try reference_picture.expectSame(stripes, helpers);

    const striped_body = try renderBody(&renderer, device, "assets/shaders/stripes.wgsl");
    defer allocator.free(striped_body);
    const helped_body = try renderBody(&renderer, device, "assets/shaders/helpers.wgsl");
    defer allocator.free(helped_body);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    try reference_picture.expectSame(striped_body, helped_body);
}

test "a shader that an editor saved with a byte order mark draws what it does without one" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    try shaders.write("assets/shaders/marked.wgsl", "\xef\xbb\xbf" ++ helpers_wgsl);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    var plain_world = try floorWorld("assets/shaders/helpers.wgsl");
    defer plain_world.deinit();
    const plain = try render(&renderer, device, &plain_world);
    defer allocator.free(plain);
    var marked_world = try floorWorld("assets/shaders/marked.wgsl");
    defer marked_world.deinit();
    const marked = try render(&renderer, device, &marked_world);
    defer allocator.free(marked);
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
    try reference_picture.expectSame(plain, marked);
}

test "what the compiler says of a shader is logged with the file's line, its names and the reason" {
    const device = try headless.sharedDevice();
    var shaders = try ShaderDir.init();
    defer shaders.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(shaders.root());
    renderer.setInstance(device.instance);
    const cases = [_]struct { file: []const u8, place: []const u8, says: []const []const u8 }{
        // Both have a name that the engine's part calls, so the module calls the file's another.
        .{
            .file = "const half = 0.5;\nconst clamp: vec2<f32> = 1.0;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(clamp, half, 1.0); }\n",
            .place = "edited.wgsl:2: ",
            .says = &.{ "`clamp`", "vec2<f32>" },
        },
        .{
            .file = "fn sqrt(x: f32) -> vec2<f32> {\n    return x;\n}\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(sqrt(1.0), 0.0, 1.0); }\n",
            .place = "edited.wgsl:1: ",
            .says = &.{ "'sqrt' is invalid: ", "return" },
        },
        // The engine's part finds this one, past the file's last line.
        .{
            .file = "fn surface(in: Surface) -> vec3<f32> { return in.base_color; }\n",
            .place = "edited.wgsl: ",
            .says = &.{"field accessor"},
        },
    };
    for (cases) |case| {
        try shaders.write("assets/shaders/edited.wgsl", case.file);
        renderer.invalidateAsset("assets/shaders/edited.wgsl");
        var world = try floorWorld("assets/shaders/edited.wgsl");
        defer world.deinit();
        var line_buffer: [1024]u8 = undefined;
        _ = log.last.take(&line_buffer);
        const pixels = try render(&renderer, device, &world);
        defer allocator.free(pixels);
        const line = log.last.take(&line_buffer);
        errdefer std.debug.print("\n[custom] logged: {s}\n", .{line});
        try std.testing.expect(std.mem.startsWith(u8, line, "assets/shaders/"));
        try std.testing.expect(std.mem.startsWith(u8, line["assets/shaders/".len..], case.place));
        for (case.says) |words| try std.testing.expect(std.mem.indexOf(u8, line, words) != null);
        try std.testing.expect(std.mem.endsWith(u8, line, "; drawing magenta"));
        for ([_][]const u8{ "zg1_", "Validation Error", "\n" }) |words| try std.testing.expect(std.mem.indexOf(u8, line, words) == null);
    }
    try std.testing.expectEqual(@as(u32, cases.len), renderer.custom_failures);
}

/// Fail unless `source` compiles for both kinds of mesh, saying what the compiler does.
fn expectCompiles(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, name: []const u8, source: []const u8) !void {
    // And for both kinds of picture, on every card.
    const sparing = renderer.pipeline.sparing;
    renderer.pipeline.sparing = false;
    defer renderer.pipeline.sparing = sparing;
    for ([_]bool{ false, true }) |skinned| {
        var build = try renderer.pipeline.buildCustomPipelines(allocator, source, skinned, false, device.instance);
        defer build.deinit();
        try std.testing.expect(build.answer.isIn());
        const text = build.answer.problem() orelse continue;
        std.debug.print("\n[custom] {s} ({s}), line {?d}: {s}\n", .{ name, if (skinned) "skinned" else "not skinned", custom_module.errorLine(text, skinned), text });
        return error.ShaderDoesNotCompile;
    }
}

test "the engine's shaders compile with every one of their names changed" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // A file that takes them all, `Surface` apart, which its one function is
    // handed: so whatever name we add to a shader, a file may have it.
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color, PI + clamp); }\nconst clamp = 1.0;\n");
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]bool{ false, true }) |skinned| {
        const engine: custom_module.Engine = .of(skinned);
        for ([_][]const u8{ engine.before, engine.after }) |text| {
            var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
            while (each.next()) |one| {
                if (std.mem.eql(u8, one.name, "Surface") or (try names.getOrPut(arena, one.name)).found_existing) continue;
                try source.appendSlice(arena, try std.fmt.allocPrint(arena, "const {s} = 1.0;\n", .{one.name}));
            }
        }
    }
    try std.testing.expect(names.count() > 140);
    try expectCompiles(&renderer, device, "a file with all of the engine's names", source.items);
}

test "every shader of the games older versions made still compiles" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var found: usize = 0;
    for (museum.games) |game| {
        const folder = try std.fs.path.join(arena, &.{ std.fs.path.dirname(museum_paths.games_file).?, game.version, game.name, "assets", "shaders" });
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var files = dir.iterate();
        while (try files.next(io)) |file| {
            const name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ game.name, file.name });
            const source = try dir.readFileAlloc(io, file.name, arena, .limited(shader_check.max_bytes));
            if (shader_check.check(source)) |finding| {
                std.debug.print("\n[custom] {s}:{d}: {f}\n", .{ name, finding.line, finding });
                return error.ShaderRefused;
            }
            try expectCompiles(&renderer, device, name, source);
            found += 1;
        }
    }
    try std.testing.expect(found != 0);
}
