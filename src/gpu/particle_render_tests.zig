//! What the particle billboard pass actually puts on screen, measured on a
//! real device (docs/RENDERING.md → "Particles"): an emitter draws coloured
//! pixels, a paused one draws none, and additive/alpha composite differently
//! over a non-black background. Same "render twice, change one thing"
//! approach as `material_render_tests.zig`, sampling the centre patch — the
//! camera looks straight down -Z at the origin, so a particle born there
//! always projects to the middle of the frame regardless of the billboard's
//! own orientation.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 128;

fn probeCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 4), math.vec3(0, 0, 0));
}

/// Mean RGB (0..255) of the 5×5 patch at the centre of the frame.
fn centerRgb(pixels: []const u8) [3]f32 {
    const cx = width / 2;
    const cy = height / 2;
    var total = [3]f32{ 0, 0, 0 };
    var samples: f32 = 0;
    var row = cy - 2;
    while (row <= cy + 2) : (row += 1) {
        var column = cx - 2;
        while (column <= cx + 2) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
            samples += 1;
        }
    }
    for (&total) |*channel| channel.* /= samples;
    return total;
}

fn lumaOf(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

fn renderWorld(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

/// Opaque, bright white, big enough that its billboard covers the probe
/// patch regardless of the exact camera-facing basis the shader picks.
fn fountainEmitter(playing: bool) components.ParticleEmitter {
    return .{
        .rate = 0,
        .burst = 1,
        .lifetime = 10.0,
        .lifetime_jitter = 0,
        .speed = 0,
        .speed_jitter = 0,
        // No drift: the probe camera looks straight at the spawn point, so
        // the default downward gravity would carry the particle off-screen
        // well within the 1s the tests simulate.
        .gravity = math.vec3(0, 0, 0),
        .size_start = 3.0,
        .size_end = 3.0,
        .color_start = math.vec4(1, 1, 1, 1),
        .color_end = math.vec4(1, 1, 1, 1),
        .max_particles = 4,
        .playing = playing,
    };
}

/// A world with one fountain at the origin, ticked (CPU simulation) for
/// `seconds` before it is ever rendered — the render itself never advances
/// the simulation, `ops.tickSystems` (or a test) does.
fn fountainWorld(playing: bool, seconds: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Fountain");
    try world.setComponent(entity, Transform, Transform.ident);
    try world.setComponent(entity, components.ParticleEmitter, fountainEmitter(playing));
    var elapsed: f32 = 0;
    const dt: f32 = 1.0 / 60.0;
    while (elapsed < seconds) : (elapsed += dt) particles.tick(&world, dt);
    return world;
}

test "an emitter at the origin adds coloured pixels after 1s of simulation" {
    const device = try gpuOrSkip();

    var world = try fountainWorld(true, 1.0);
    defer world.deinit();
    const pixels = try renderWorld(device, &world);
    defer allocator.free(pixels);

    const luma = lumaOf(centerRgb(pixels));
    // The clear colour (docs comment: display-referred ~(19, 20, 26)) reads
    // well under 30; a white, fully opaque billboard filling the probe patch
    // reads well over 150.
    try std.testing.expect(luma > 150.0);
}

test "playing = false never emits: the scene stays the dark clear colour" {
    const device = try gpuOrSkip();

    var playing_world = try fountainWorld(true, 1.0);
    defer playing_world.deinit();
    var stopped_world = try fountainWorld(false, 1.0);
    defer stopped_world.deinit();

    const playing_pixels = try renderWorld(device, &playing_world);
    defer allocator.free(playing_pixels);
    const stopped_pixels = try renderWorld(device, &stopped_world);
    defer allocator.free(stopped_pixels);

    const playing_luma = lumaOf(centerRgb(playing_pixels));
    const stopped_luma = lumaOf(centerRgb(stopped_pixels));
    try std.testing.expect(playing_luma > 150.0);
    try std.testing.expect(stopped_luma < 40.0);
}

/// A big flat, unlit, bright-green backdrop just behind the origin — alpha
/// and additive blending only diverge over a non-zero background.
fn addGreenBackdrop(world: *World) !void {
    const entity = try world.createNamedEntity("Backdrop");
    try world.setComponent(entity, Transform, .{ .position = math.vec3(0, 0, -3), .scale = math.vec3(10, 10, 0.1) });
    var mesh = components.MeshRenderer{ .cast_shadows = false, .receive_shadows = false };
    mesh.setMesh("cube");
    try world.setComponent(entity, components.MeshRenderer, mesh);
    try world.setComponent(entity, components.MaterialComponent, .{ .base_color = math.vec4(0, 1, 0, 1), .unlit = true });
}

fn translucentRedEmitter(blend: components.ParticleBlend) components.ParticleEmitter {
    var emitter = fountainEmitter(true);
    emitter.color_start = math.vec4(1, 0, 0, 0.5);
    emitter.color_end = math.vec4(1, 0, 0, 0.5);
    emitter.blend = blend;
    return emitter;
}

fn backdropAndParticleWorld(blend: components.ParticleBlend) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addGreenBackdrop(&world);
    const entity = try world.createNamedEntity("Fountain");
    try world.setComponent(entity, Transform, Transform.ident);
    try world.setComponent(entity, components.ParticleEmitter, translucentRedEmitter(blend));
    var elapsed: f32 = 0;
    const dt: f32 = 1.0 / 60.0;
    while (elapsed < 1.0) : (elapsed += dt) particles.tick(&world, dt);
    return world;
}

test "additive and alpha blending composite differently over a lit background" {
    const device = try gpuOrSkip();

    var alpha_world = try backdropAndParticleWorld(.alpha);
    defer alpha_world.deinit();
    var additive_world = try backdropAndParticleWorld(.additive);
    defer additive_world.deinit();

    const alpha_pixels = try renderWorld(device, &alpha_world);
    defer allocator.free(alpha_pixels);
    const additive_pixels = try renderWorld(device, &additive_world);
    defer allocator.free(additive_pixels);

    const alpha_rgb = centerRgb(alpha_pixels);
    const additive_rgb = centerRgb(additive_pixels);
    // Alpha blending attenuates the green backdrop by (1 - 0.5); additive
    // keeps it at full strength and adds red on top, so additive's green
    // channel reads distinctly brighter than alpha's.
    try std.testing.expect(additive_rgb[1] > alpha_rgb[1] + 10.0);
}

/// A temp "project" with one PNG under `assets/`: the left half of a 16×16
/// texture opaque white, the right half fully transparent — so which side of
/// the billboard lights up says which way the quad is turned.
const HalfTextureDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !HalfTextureDir {
        var dir: HalfTextureDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        var pixels: [16 * 16 * 4]u8 = undefined;
        for (0..16) |row| {
            for (0..16) |column| {
                const index = (row * 16 + column) * 4;
                pixels[index + 0] = 255;
                pixels[index + 1] = 255;
                pixels[index + 2] = 255;
                pixels[index + 3] = if (column < 8) 255 else 0;
            }
        }
        const bytes = try png.encodeRgba(allocator, 16, 16, &pixels);
        defer allocator.free(bytes);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/half.png", .data = bytes });
        return dir;
    }

    fn root(self: *const HalfTextureDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *HalfTextureDir) void {
        self.tmp.cleanup();
    }
};

/// Mean luma of the 5×5 patch centred `dx` pixels right of the frame centre.
fn patchLuma(pixels: []const u8, dx: i32) f32 {
    const cx: i32 = @as(i32, @intCast(width / 2)) + dx;
    const cy: i32 = @intCast(height / 2);
    var total: f32 = 0;
    var row: i32 = cy - 2;
    while (row <= cy + 2) : (row += 1) {
        var column: i32 = cx - 2;
        while (column <= cx + 2) : (column += 1) {
            const index: usize = @intCast((row * @as(i32, @intCast(width)) + column) * 4);
            total += lumaOf(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) });
        }
    }
    return total / 25.0;
}

fn spinningWorld(spin_deg: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Pinwheel");
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(true);
    emitter.spin_deg = spin_deg;
    emitter.setTexture("assets/half.png");
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    // One second of simulation at 60 Hz: 180°/s turns the quad half a turn.
    for (0..60) |_| particles.tick(&world, 1.0 / 60.0);
    return world;
}

test "spin: a half-lit particle turned half a turn lights the other side of the billboard" {
    const device = try gpuOrSkip();
    var dir = try HalfTextureDir.init();
    defer dir.deinit();

    var still = try spinningWorld(0);
    defer still.deinit();
    var turned = try spinningWorld(180);
    defer turned.deinit();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = probeCamera();
    const still_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &still, camera.camera(), width, height, 0, null);
    defer allocator.free(still_pixels);
    const turned_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &turned, camera.camera(), width, height, 0, null);
    defer allocator.free(turned_pixels);

    // Unturned: the opaque half is on the left of the screen, the right is
    // the dark clear colour. Turned 180°: exactly the other way round.
    const still_left = patchLuma(still_pixels, -20);
    const still_right = patchLuma(still_pixels, 20);
    const turned_left = patchLuma(turned_pixels, -20);
    const turned_right = patchLuma(turned_pixels, 20);
    try std.testing.expect(still_left > 150.0);
    try std.testing.expect(still_right < 40.0);
    try std.testing.expect(turned_left < 40.0);
    try std.testing.expect(turned_right > 150.0);
}

/// An emitter whose particles are placed by hand at `(0, 0, z)` for each of
/// `depths` — alive for a long time, opaque `color`, blended `blend` — so a
/// test decides exactly which particle is in front of which.
fn placedEmitter(world: *World, name: []const u8, color: math.Vec, blend: components.ParticleBlend, depths: []const f32) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(true);
    emitter.burst = 0;
    emitter.max_particles = 4096;
    emitter.color_start = color;
    emitter.color_end = color;
    emitter.blend = blend;
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    // One tick with nothing to emit builds the (empty) pool.
    particles.tick(world, 0);
    const pool = world.getComponentMut(entity, particles.Pool).?;
    for (depths, 0..) |depth, slot| {
        pool.slots[slot] = .{ .position = math.vec3(0, 0, depth), .lifetime = 100 };
    }
}

fn renderWithStats(device: *headless.HeadlessDevice, world: *const World, draw_calls: *u32) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    draw_calls.* = renderer.frameStats().draw_calls;
    return pixels;
}

test "alpha particles sort across emitters: the nearest particle of either emitter is drawn last" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    // Red first in entity order, with one particle BEHIND blue and one in
    // front of it. Per-emitter order drew red's run, then blue over both.
    try placedEmitter(&world, "Red", math.vec4(1, 0, 0, 1), .alpha, &.{ -1.0, 1.0 });
    try placedEmitter(&world, "Blue", math.vec4(0, 0, 1, 1), .alpha, &.{0.0});

    var draw_calls: u32 = 0;
    const pixels = try renderWithStats(device, &world, &draw_calls);
    defer allocator.free(pixels);
    const rgb = centerRgb(pixels);
    try std.testing.expect(rgb[0] > 150.0);
    try std.testing.expect(rgb[2] < 40.0);
    // Both emitters draw the default dot with the same blend, so the sorted
    // particles are ONE instanced draw however they interleave.
    try std.testing.expectEqual(@as(u32, 1), draw_calls);
}

test "an additive spark behind an alpha particle of another emitter is covered by it" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    try placedEmitter(&world, "Smoke", math.vec4(1, 0, 0, 1), .alpha, &.{1.0});
    try placedEmitter(&world, "Spark", math.vec4(0, 0, 1, 1), .additive, &.{0.0});

    var draw_calls: u32 = 0;
    const pixels = try renderWithStats(device, &world, &draw_calls);
    defer allocator.free(pixels);
    const rgb = centerRgb(pixels);
    // The spark is drawn first and the opaque centre of the smoke over it:
    // no blue added on top.
    try std.testing.expect(rgb[0] > 150.0);
    try std.testing.expect(rgb[2] < 40.0);
    // Two blends: one draw each, in depth order.
    try std.testing.expectEqual(@as(u32, 2), draw_calls);
}

test "past the draw budget, closely interleaved emitters are ordered whole, by mean depth" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    // Two blends interleaved particle by particle: a per-particle order
    // would need 600 draws. B is created first but is, on average, nearer.
    var near_depths: [300]f32 = undefined;
    var far_depths: [300]f32 = undefined;
    for (&near_depths, &far_depths, 0..) |*near, *far, index| {
        far.* = @as(f32, @floatFromInt(index)) * 0.004;
        near.* = far.* + 0.002;
    }
    try placedEmitter(&world, "B", math.vec4(0, 0, 1, 1), .additive, &near_depths);
    try placedEmitter(&world, "A", math.vec4(1, 0, 0, 1), .alpha, &far_depths);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    try std.testing.expectEqual(@as(usize, 2), renderer.particle_draws.items.len);
    try std.testing.expectEqual(@as(u32, 0), renderer.crossSortedParticleDraws());
    // Farther on average first: A (alpha), then B (additive) over it.
    try std.testing.expectEqual(.alpha, renderer.particle_draws.items[0].blend);
    try std.testing.expectEqual(.additive, renderer.particle_draws.items[1].blend);
}

// ─── Mesh particles (docs/RENDERING.md → "Particles" → "Mesh particles") ───

fn meshCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
}

/// The pixel a world point projects to under `meshCamera`.
fn projectToPixel(point: math.Vec) [2]usize {
    const camera = meshCamera();
    const view_proj = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / @as(f32, height)));
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    return .{
        @intFromFloat((ndc_x * 0.5 + 0.5) * @as(f32, width)),
        @intFromFloat((0.5 - ndc_y * 0.5) * @as(f32, height)),
    };
}

/// Mean luma of the 3×3 patch around the pixel `point` projects to.
fn lumaAt(pixels: []const u8, point: math.Vec) f32 {
    const at = projectToPixel(point);
    var total: f32 = 0;
    for (0..3) |dy| {
        for (0..3) |dx| {
            const index = ((at[1] + dy - 1) * width + (at[0] + dx - 1)) * 4;
            total += lumaOf(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) });
        }
    }
    return total / 9.0;
}

/// One still, white, opaque particle 1 m across at the origin, drawn as
/// `render`.
fn meshParticleWorld(render: components.ParticleRender, rotation_deg: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Debris");
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(true);
    emitter.size_start = 1;
    emitter.size_end = 1;
    emitter.render = render;
    emitter.setMesh("cube");
    emitter.spin_axis = math.vec3(0, 0, 1);
    emitter.rotation_deg = rotation_deg;
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    particles.tick(&world, 0);
    return world;
}

const Frame = struct { pixels: []u8, draws: u32, triangles: u64 };

fn renderMeshFrame(device: *headless.HeadlessDevice, world: *const World) !Frame {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = meshCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    const stats = renderer.frameStats();
    return .{ .pixels = pixels, .draws = stats.draw_calls, .triangles = stats.triangles };
}

test "mesh particles: a cube particle fills the corners of its square where a billboard dot is clear" {
    const device = try gpuOrSkip();
    var cube_world = try meshParticleWorld(.mesh, 0);
    defer cube_world.deinit();
    var dot_world = try meshParticleWorld(.billboard, 0);
    defer dot_world.deinit();
    const cube = try renderMeshFrame(device, &cube_world);
    defer allocator.free(cube.pixels);
    const dot = try renderMeshFrame(device, &dot_world);
    defer allocator.free(dot.pixels);

    // Near the corner of the cube's front face (z = 0.5): lit cube, and on
    // the billboard at the same pixel, the soft dot's transparent corner.
    const corner = math.vec3(0.42, 0.42, 0.5);
    try std.testing.expect(lumaAt(cube.pixels, corner) > 50.0);
    try std.testing.expect(lumaAt(dot.pixels, corner) < 35.0);
    // A cube is 12 triangles, drawn by the forward pipeline — no billboard.
    try std.testing.expectEqual(@as(u64, 12), cube.triangles);
    try std.testing.expectEqual(@as(u32, 1), cube.draws);
}

test "mesh particles: a cube turned 45° about the view axis is a diamond" {
    const device = try gpuOrSkip();
    var world = try meshParticleWorld(.mesh, 45);
    defer world.deinit();
    const frame = try renderMeshFrame(device, &world);
    defer allocator.free(frame.pixels);
    // The square's corner is outside the diamond now; its top point is at
    // 0.5·√2 ≈ 0.71 up, well inside at 0.6.
    try std.testing.expect(lumaAt(frame.pixels, math.vec3(0.42, 0.42, 0.5)) < 35.0);
    try std.testing.expect(lumaAt(frame.pixels, math.vec3(0, 0.6, 0.5)) > 50.0);
}

test "opaque mesh particles are one instanced draw however many there are" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Gravel");
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(true);
    emitter.burst = 40;
    emitter.max_particles = 64;
    emitter.shape = .box;
    emitter.shape_size = math.vec3(2, 2, 0.5);
    emitter.size_start = 0.2;
    emitter.size_end = 0.2;
    emitter.render = .mesh;
    emitter.spin_deg = 90;
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    particles.tick(&world, 0);
    particles.tick(&world, 0.25);
    const frame = try renderMeshFrame(device, &world);
    defer allocator.free(frame.pixels);
    try std.testing.expectEqual(@as(u32, 1), frame.draws);
    try std.testing.expectEqual(@as(u64, 40 * 12), frame.triangles);
}

test "translucent mesh particles sort with the translucent meshes, and merge with their equal neighbours like them" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Glass");
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(true);
    emitter.burst = 3;
    emitter.render = .mesh;
    emitter.color_start = math.vec4(1, 1, 1, 0.5);
    emitter.color_end = math.vec4(1, 1, 1, 0.5);
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    particles.tick(&world, 0);
    const frame = try renderMeshFrame(device, &world);
    defer allocator.free(frame.pixels);
    // Each is its own entry in the sorted translucent queue; three copies of
    // one mesh in one material, consecutive in that order, become one
    // instanced draw of three (docs/RENDERING.md -> "Transparency": a GPU
    // blends a draw's instances in order, so the pixels are the same).
    try std.testing.expectEqual(@as(u32, 1), frame.draws);
    try std.testing.expectEqual(@as(u64, 3 * 12), frame.triangles);
}

// ─── Ribbons and trails (docs/RENDERING.md → "Particles" → "Ribbons and trails") ───

/// An emitter carried from x -1 to x +1 over one second, dropping still
/// particles 10 times a second — 0.2 m apart, 0.05 m across: as billboards,
/// dots with gaps between them; as a ribbon, one unbroken band.
fn carriedEmitterWorld(render: components.ParticleRender) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Streamer");
    try world.setComponent(entity, Transform, .{ .position = math.vec3(-1, 0, 0) });
    var emitter = fountainEmitter(true);
    emitter.burst = 0;
    emitter.rate = 10;
    emitter.max_particles = 64;
    emitter.size_start = 0.05;
    emitter.size_end = 0.05;
    emitter.render = render;
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    for (0..61) |step| {
        world.getComponentMut(entity, Transform).?.position = math.vec3(-1 + 2 * @as(f32, @floatFromInt(step)) / 60.0, 0, 0);
        particles.tick(&world, 1.0 / 60.0);
    }
    return world;
}

test "ribbon: one unbroken band through the particles where billboards leave gaps" {
    const device = try gpuOrSkip();
    var ribbon_world = try carriedEmitterWorld(.ribbon);
    defer ribbon_world.deinit();
    var dots_world = try carriedEmitterWorld(.billboard);
    defer dots_world.deinit();
    const band = try renderMeshFrame(device, &ribbon_world);
    defer allocator.free(band.pixels);
    const dots = try renderMeshFrame(device, &dots_world);
    defer allocator.free(dots.pixels);

    // Halfway between two particles: the rate accumulator reaches its first
    // whole particle on the sixth tick, when the emitter is at x -1 + 2·5/60,
    // and every sixth tick after that — 0.2 m apart. The band is lit there,
    // the dots leave it dark.
    var lit_between: usize = 0;
    var dark_between: usize = 0;
    for (0..8) |index| {
        const gap_x = -1 + 2.0 * 5.0 / 60.0 + 0.2 * @as(f32, @floatFromInt(index)) + 0.1;
        if (lumaAt(band.pixels, math.vec3(gap_x, 0, 0)) > 60.0) lit_between += 1;
        if (lumaAt(dots.pixels, math.vec3(gap_x, 0, 0)) < 35.0) dark_between += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), lit_between);
    try std.testing.expectEqual(@as(usize, 8), dark_between);
    // Off the band: dark either way.
    try std.testing.expect(lumaAt(band.pixels, math.vec3(0, 0.3, 0)) < 35.0);
    // One draw for the whole ribbon.
    try std.testing.expectEqual(@as(u32, 1), band.draws);
}

/// One particle shot along +X at 4 m/s from x -1, looked at half a second on.
fn shotWorld(render: components.ParticleRender) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Tracer");
    try world.setComponent(entity, Transform, .{ .position = math.vec3(-1, 0, 0) });
    var emitter = fountainEmitter(true);
    emitter.speed = 4;
    emitter.direction = math.vec3(1, 0, 0);
    emitter.spread_deg = 0;
    emitter.size_start = 0.15;
    emitter.size_end = 0.15;
    emitter.trail_seconds = 0.4;
    emitter.render = render;
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    particles.tick(&world, 0);
    for (0..30) |_| particles.tick(&world, 1.0 / 60.0);
    return world;
}

test "trail: a shot particle drags a fading streak back along its path" {
    const device = try gpuOrSkip();
    var trail_world = try shotWorld(.trail);
    defer trail_world.deinit();
    var dot_world = try shotWorld(.billboard);
    defer dot_world.deinit();
    const trail = try renderMeshFrame(device, &trail_world);
    defer allocator.free(trail.pixels);
    const dot = try renderMeshFrame(device, &dot_world);
    defer allocator.free(dot.pixels);
    // The particle is at x 1; 0.4 s of trail reaches back to x -0.6. Half a
    // metre behind the head the streak is lit and the lone dot is not.
    try std.testing.expect(lumaAt(trail.pixels, math.vec3(0.5, 0, 0)) > 60.0);
    try std.testing.expect(lumaAt(dot.pixels, math.vec3(0.5, 0, 0)) < 35.0);
    // Nearer the tail it has faded and narrowed: dimmer than near the head.
    try std.testing.expect(lumaAt(trail.pixels, math.vec3(-0.4, 0, 0)) < lumaAt(trail.pixels, math.vec3(0.6, 0, 0)));
    // Before the tail, nothing.
    try std.testing.expect(lumaAt(trail.pixels, math.vec3(-0.8, 0, 0)) < 35.0);
}

test "adversarial-gpu: a GPU particle emitter with maxInt(u32) burst and looping rate never overflows emit" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Burst");
    try world.setComponent(entity, Transform, Transform.ident);
    var emitter = fountainEmitter(false);
    emitter.simulation = .gpu;
    emitter.burst = std.math.maxInt(u32);
    emitter.rate = 60;
    emitter.looping = true;
    emitter.max_particles = 16;
    try world.setComponent(entity, components.ParticleEmitter, emitter);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera().camera();
    // Frame 1 (playing=false) clears `state.fresh` while leaving `state.started = false`.
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera, width, height, 0.1, null);
    defer allocator.free(pixels);
    // Frame 2 (playing=true, dt=0.1) runs BOTH burst AND rate on the same update.
    world.getComponentMut(entity, components.ParticleEmitter).?.playing = true;
    const second = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera, width, height, 0.2, null);
    defer allocator.free(second);
}
