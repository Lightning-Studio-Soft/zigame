//! GPU-simulated particles on a real device (docs/RENDERING.md → "Particles"
//! → "GPU simulation"): how many are alive (the storage buffer read back and
//! counted), what they draw, and that none of it is in the world.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const reference_picture = @import("reference_picture.zig");
const refused_stills = @import("refused_stills.zig");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const gpu_particles = @import("gpu_particles.zig");

const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 128;

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 4), math.vec3(0, 0, 0));
}

fn centreLuma(pixels: []const u8) f32 {
    var total: f32 = 0;
    for (0..5) |dy| {
        for (0..5) |dx| {
            const index = ((height / 2 - 2 + dy) * width + (width / 2 - 2 + dx)) * 4;
            total += 0.2126 * @as(f32, @floatFromInt(pixels[index])) + 0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
        }
    }
    return total / 25.0;
}

/// A GPU fountain: 60 a second, each living exactly half a second.
fn streamEmitter() components.ParticleEmitter {
    return .{
        .simulation = .gpu,
        .rate = 60,
        .burst = 0,
        .lifetime = 0.5,
        .lifetime_jitter = 0,
        .speed = 1,
        .spread_deg = 180,
        .gravity = math.vec3(0, 0, 0),
        .max_particles = 256,
        .blend = .additive,
    };
}

const Scene = struct {
    world: World,
    entity: u32,

    fn init(emitter: components.ParticleEmitter) !Scene {
        var world = World.init(allocator);
        errdefer world.deinit();
        const entity = try world.createNamedEntity("Sparks");
        try world.setComponent(entity, Transform, Transform.ident);
        try world.setComponent(entity, components.ParticleEmitter, emitter);
        return .{ .world = world, .entity = entity };
    }

    fn deinit(self: *Scene) void {
        self.world.deinit();
    }
};

fn renderAt(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *const World, time: f32) ![]u8 {
    const view = camera();
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, time, null);
}

test "GPU simulation: 60 a second living half a second is 30 alive, on the GPU and not in the world" {
    const device = try headless.sharedDevice();
    var scene = try Scene.init(streamEmitter());
    defer scene.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    for (0..61) |frame| {
        // The world ticks too — and a GPU emitter must be invisible to it.
        particles.tick(&scene.world, 1.0 / 60.0);
        const pixels = try renderAt(device, &renderer, &scene.world, @as(f32, @floatFromInt(frame)) / 60.0);
        allocator.free(pixels);
    }
    const alive = try renderer.gpu_particles.aliveCount(device.instance, scene.entity);
    try std.testing.expect(alive >= 29 and alive <= 31);
    try std.testing.expect(scene.world.getComponent(scene.entity, particles.Pool) == null);

    // The clock runs backwards (Stop): the buffer is emptied.
    const reset = try renderAt(device, &renderer, &scene.world, 0);
    allocator.free(reset);
    try std.testing.expectEqual(@as(u32, 0), try renderer.gpu_particles.aliveCount(device.instance, scene.entity));
}

test "GPU simulation: a paused clock births nothing new, and a GPU particle draws like a CPU one" {
    const device = try headless.sharedDevice();
    var emitter = streamEmitter();
    emitter.rate = 0;
    emitter.burst = 1;
    emitter.speed = 0;
    emitter.speed_jitter = 0;
    emitter.lifetime = 10;
    emitter.size_start = 3;
    emitter.size_end = 3;
    emitter.color_start = math.vec4(1, 1, 1, 1);
    emitter.color_end = math.vec4(1, 1, 1, 1);
    emitter.blend = .alpha;
    var scene = try Scene.init(emitter);
    defer scene.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    const first = try renderAt(device, &renderer, &scene.world, 0);
    defer allocator.free(first);
    // The start burst is born and drawn in the same frame.
    try std.testing.expect(centreLuma(first) > 150.0);
    try std.testing.expectEqual(@as(u32, 1), try renderer.gpu_particles.aliveCount(device.instance, scene.entity));
    // The same time again (a paused game renders the same instant): nothing moves.
    const again = try renderAt(device, &renderer, &scene.world, 0);
    defer allocator.free(again);
    try reference_picture.expectSame(first, again);
    try std.testing.expectEqual(@as(u32, 1), try renderer.gpu_particles.aliveCount(device.instance, scene.entity));
}

test "GPU simulation: playing = false births nothing" {
    const device = try headless.sharedDevice();
    var emitter = streamEmitter();
    emitter.playing = false;
    emitter.burst = 5;
    var scene = try Scene.init(emitter);
    defer scene.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    for (0..30) |frame| {
        const pixels = try renderAt(device, &renderer, &scene.world, @as(f32, @floatFromInt(frame)) / 60.0);
        allocator.free(pixels);
    }
    try std.testing.expectEqual(@as(u32, 0), try renderer.gpu_particles.aliveCount(device.instance, scene.entity));
}

/// Where the first particle of `entity` is, read back from the GPU.
fn placeOf(device: *headless.HeadlessDevice, renderer: *const world_renderer.WorldRenderer, entity: u32) ![3]f32 {
    const state = renderer.gpu_particles.stateOf(entity) orelse return error.NoEmitter;
    const size: u64 = @as(u64, state.capacity) * @sizeOf(gpu_particles.GpuParticle);
    const readback = compute.createReadbackBuffer(device.device, "particles_gpu_readback", size);
    defer wgpu.wgpuBufferRelease(readback);
    const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "particles_gpu_copy", .length = 18 } };
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &encoder_desc);
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, state.particles, 0, readback, 0, size);
    if (!submit.submitEncoderChecked(device.queue, encoder, "particles_gpu_copy")) return error.ReadbackFailed;
    const mapped = compute.mapBufferSync(device.instance, readback, size) orelse return error.ReadbackFailed;
    defer wgpu.wgpuBufferUnmap(readback);
    const slots: [*]const gpu_particles.GpuParticle = @ptrCast(@alignCast(mapped));
    if (!(slots[0].lifetime > 0)) return error.NoParticle;
    return slots[0].position;
}

test "GPU simulation: the weather's wind carries a particle as far as it does on the CPU" {
    const device = try headless.sharedDevice();
    for ([_]bool{ false, true }) |local_space| {
        var ends: [2][3]f32 = undefined;
        for (&ends, [_]components.particle_emitter_mod.ParticleSimulation{ .cpu, .gpu }) |*end, simulation| {
            var emitter = streamEmitter();
            emitter.simulation = simulation;
            emitter.rate = 0;
            emitter.burst = 1;
            emitter.speed = 0;
            emitter.speed_jitter = 0;
            emitter.lifetime = 10;
            emitter.drag = 2;
            emitter.local_space = local_space;
            var scene = try Scene.init(emitter);
            defer scene.deinit();
            try scene.world.setComponent(scene.entity, Transform, .{ .position = math.vec3(3, 1, -2), .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0) });
            try scene.world.setComponent(try scene.world.createNamedEntity("Weather"), components.Weather, .{ .kind = .overcast, .wind = 12 });
            var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
            defer renderer.deinit();
            for (0..61) |frame| {
                // A burst on the CPU moves in the tick it is born in, one on the GPU in the frame after.
                if (frame > 0) particles.tick(&scene.world, 1.0 / 60.0);
                allocator.free(try renderAt(device, &renderer, &scene.world, @as(f32, @floatFromInt(frame)) / 60.0));
            }
            if (simulation == .gpu) {
                end.* = try placeOf(device, &renderer, scene.entity);
            } else {
                const place: [4]f32 = scene.world.getComponent(scene.entity, particles.Pool).?.slots[0].position;
                end.* = place[0..3].*;
            }
        }
        errdefer std.debug.print("a second of the wind, {s} space: on the CPU at {any}, on the GPU at {any}\n", .{ if (local_space) "local" else "world", ends[0], ends[1] });
        const start: [3]f32 = if (local_space) .{ 0, 0, 0 } else .{ 3, 1, -2 };
        const along: usize = if (local_space) 2 else 0;
        try std.testing.expect(@abs(ends[0][along] - start[along]) > 1);
        for (ends[0], ends[1]) |cpu, gpu| try std.testing.expectApproxEqAbs(cpu, gpu, 0.05);
    }
}

test "a still has a GPU emitter's particles, whichever piece of its work is refused" {
    const device = try headless.sharedDevice();
    var emitter = streamEmitter();
    emitter.burst = 200;
    emitter.shape = .sphere;
    emitter.shape_size = math.vec3(1.5, 0, 0);
    var scene = try Scene.init(emitter);
    defer scene.deinit();
    const stills: refused_stills.Scene = .{ .device = device, .world = &scene.world, .camera = camera() };
    try stills.expectWhole();
}
