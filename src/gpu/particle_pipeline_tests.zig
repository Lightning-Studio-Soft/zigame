//! Smoke tests for `ParticlePipeline`: it builds on a real device and the
//! procedural dot texture comes out the requested size. The picture itself
//! is verified end to end in `particle_render_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "ParticlePipeline builds both blend variants and a real default texture" {
    const device = try gpuOrSkip();

    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();

    try std.testing.expect(renderer.particle_pipeline.alpha_pipeline != null);
    try std.testing.expect(renderer.particle_pipeline.additive_pipeline != null);
    try std.testing.expectEqual(@as(u32, 32), renderer.particle_pipeline.default_dot_texture.width);
    try std.testing.expectEqual(@as(u32, 32), renderer.particle_pipeline.default_dot_texture.height);
}

test "createInstanceBuffer never asks the device for a zero-size buffer" {
    const device = try gpuOrSkip();

    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();

    const buffer = renderer.particle_pipeline.createInstanceBuffer(0);
    defer wgpu.wgpuBufferRelease(buffer);
    try std.testing.expect(buffer != null);
}

const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");

fn emitterWorld(emitter: components.ParticleEmitter) !World {
    var world = World.init(std.testing.allocator);
    errdefer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.ParticleEmitter, emitter);
    particles.tick(&world, 0);
    particles.tick(&world, 0.5);
    return world;
}

fn renderOnce(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *const World) !void {
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 4), math.vec3(0, 0, 0));
    const pixels = try headless.renderToPixels(std.testing.allocator, renderer, device.instance, world, camera.camera(), 64, 64, 0.5, null);
    std.testing.allocator.free(pixels);
}

test "strip and GPU pipelines are built the first frame that needs them, never at start-up" {
    // A browser compiles every pipeline it is handed, so eight pipelines a
    // scene never draws cost the web gate its frames (42-46 steps a second
    // against 48-53 without them, 2026-09-26). A renderer that has drawn only
    // billboards must have built none of them.
    const device = try gpuOrSkip();
    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    var dots = try emitterWorld(.{ .rate = 20, .max_particles = 64 });
    defer dots.deinit();
    try renderOnce(device, &renderer, &dots);
    const billboards_only = headless.census(device.instance).render_pipelines;

    var ribbon = try emitterWorld(.{ .rate = 20, .max_particles = 64, .render = .ribbon });
    defer ribbon.deinit();
    try renderOnce(device, &renderer, &ribbon);
    const with_strips = headless.census(device.instance).render_pipelines;
    try std.testing.expectEqual(billboards_only + 4, with_strips);

    var gpu = try emitterWorld(.{ .rate = 20, .max_particles = 64, .simulation = .gpu });
    defer gpu.deinit();
    try renderOnce(device, &renderer, &gpu);
    try std.testing.expectEqual(with_strips + 4, headless.census(device.instance).render_pipelines);
    // …and a second ribbon frame builds nothing more.
    try renderOnce(device, &renderer, &ribbon);
    try std.testing.expectEqual(with_strips + 4, headless.census(device.instance).render_pipelines);
}
