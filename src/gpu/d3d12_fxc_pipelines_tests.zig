//! **Every pipeline the renderer builds, built on Direct3D 12 through FXC**
//! (docs/RENDERING.md -> "Traps"). On Direct3D 12 wgpu turns each WGSL entry
//! point into HLSL and hands it to a compiler when the pipeline is made; on a
//! machine without `dxcompiler.dll` that compiler is FXC (`d3dcompiler_47`),
//! which has bugs of its own: two `discard`s in a row in `pbr.wgsl` made it
//! answer "internal error: argument pulled into unrelated predicate", so the
//! main pipeline was never built and the uncaptured error took the process
//! down. Vulkan, Metal and DXC compile the same WGSL without a word, so only a
//! device made this way can tell.
//!
//! The device is this file's own: Direct3D 12 alone, FXC asked for by name
//! (whatever DLLs the machine has), a hardware adapter or else WARP, and it
//! keeps every error it raises (`Recorder`), so a shader FXC refuses is a
//! failure named after its build step rather than an aborted test binary.
//! Off Windows, or with no Direct3D 12 adapter, the test is skipped.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const passes = @import("passes.zig");
const world_renderer = @import("world_renderer.zig");
const forward = @import("forward_pipeline.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const surface_layers = @import("../assets/surface_layers.zig");
const post_effects = @import("post_effects.zig");
const post_reflections = @import("post_reflections.zig");
const velocity_pass = @import("velocity_pass.zig");
const window_corners = @import("window_corners.zig");
const overlay_surface = @import("overlay_surface.zig");
const surface_present = @import("surface_present.zig");
const surface_format = @import("surface_format.zig");
const sdf_compute = @import("../procgen/gpu/sdf_compute.zig");
const mesh_compute = @import("../procgen/gpu/mesh_compute.zig");
const texture_mod = @import("../assets/texture.zig");
const trace_tiles = @import("trace_tiles.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const crowd = @import("../crowd/crowd.zig");

const allocator = std.testing.allocator;
const max_polls: u32 = 100_000;

/// A Direct3D 12 instance that compiles every shader with FXC, and the first
/// adapter and device it gives, its errors going to `recorder`.
fn openFxcDevice(recorder: *Recorder) ?headless.HeadlessDevice {
    var extras = std.mem.zeroes(wgpu.WGPUInstanceExtras);
    extras.chain = .{ .next = null, .sType = wgpu.WGPUSType_InstanceExtras };
    extras.backends = wgpu.WGPUInstanceBackend_DX12;
    extras.flags = wgpu.WGPUInstanceFlag_Default;
    extras.dx12ShaderCompiler = wgpu.WGPUDx12Compiler_Fxc;
    const instance_desc = wgpu.WGPUInstanceDescriptor{
        .nextInChain = @ptrCast(&extras.chain),
        .requiredFeatureCount = 0,
        .requiredFeatures = null,
        .requiredLimits = null,
    };
    const instance = wgpu.wgpuCreateInstance(&instance_desc) orelse return null;
    const adapter = requestAdapter(instance, false) orelse requestAdapter(instance, true) orelse {
        wgpu.wgpuInstanceRelease(instance);
        return null;
    };
    const device = requestDevice(instance, adapter, recorder) orelse {
        wgpu.wgpuAdapterRelease(adapter);
        wgpu.wgpuInstanceRelease(instance);
        return null;
    };
    return .{ .instance = instance, .adapter = adapter, .device = device, .queue = wgpu.wgpuDeviceGetQueue(device) };
}

fn requestAdapter(instance: wgpu.WGPUInstance, fallback: bool) wgpu.WGPUAdapter {
    const Reply = struct { adapter: wgpu.WGPUAdapter = null, settled: bool = false };
    var reply: Reply = .{};
    const options = wgpu.WGPURequestAdapterOptions{
        .nextInChain = null,
        .compatibleSurface = null,
        .powerPreference = wgpu.WGPUPowerPreference_HighPerformance,
        .backendType = wgpu.WGPUBackendType_D3D12,
        .forceFallbackAdapter = @intFromBool(fallback),
    };
    _ = wgpu.wgpuInstanceRequestAdapter(instance, &options, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(status: wgpu.WGPURequestAdapterStatus, received: wgpu.WGPUAdapter, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                if (status == wgpu.WGPURequestAdapterStatus_Success) out.adapter = received;
                out.settled = true;
            }
        }.cb,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!reply.settled and polls < max_polls) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return reply.adapter;
}

fn requestDevice(instance: wgpu.WGPUInstance, adapter: wgpu.WGPUAdapter, recorder: *Recorder) wgpu.WGPUDevice {
    const Reply = struct { device: wgpu.WGPUDevice = null, settled: bool = false };
    var reply: Reply = .{};
    const features = passes.Features.of(adapter);
    const desc = wgpu.WGPUDeviceDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "zigame_fxc", .length = 10 },
        .requiredFeatureCount = features.len,
        .requiredFeatures = features.ptr(),
        .requiredLimits = null,
        .defaultQueue = .{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "default", .length = 7 } },
        .deviceLostCallbackInfo = .{ .nextInChain = null, .mode = wgpu.WGPUCallbackMode_AllowSpontaneous, .callback = null, .userdata1 = null, .userdata2 = null },
        .uncapturedErrorCallbackInfo = .{ .nextInChain = null, .callback = &Recorder.onError, .userdata1 = @ptrCast(recorder), .userdata2 = null },
    };
    _ = wgpu.wgpuAdapterRequestDevice(adapter, &desc, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                if (status == wgpu.WGPURequestDeviceStatus_Success) out.device = received;
                out.settled = true;
            }
        }.cb,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!reply.settled and polls < max_polls) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return reply.device;
}

/// **Every error the device raises, kept** — its uncaptured-error callback.
/// The engine's devices pass none, and wgpu-native then panics, ending the
/// process. A shader FXC refuses is an INTERNAL error, and the pinned
/// wgpu-native has no scope for one (pushing `WGPUErrorFilter_Internal`
/// panics: "invalid error filter"), so this callback is what turns it into a
/// failure with a name. The first error of a step keeps its message.
const Recorder = struct {
    count: std.atomic.Value(usize) = .init(0),
    text: [8192]u8 = undefined,
    len: usize = 0,

    fn onError(_: [*c]const wgpu.WGPUDevice, _: wgpu.WGPUErrorType, message: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const self: *Recorder = @ptrCast(@alignCast(userdata1));
        if (self.count.fetchAdd(1, .acq_rel) != 0) return;
        const text: []const u8 = if (message.data) |data| data[0..message.length] else "(no message)";
        self.len = @min(text.len, self.text.len);
        @memcpy(self.text[0..self.len], text[0..self.len]);
    }
};

/// Counts the build steps that raised an error, printing the first line of
/// what wgpu said and every line of it that names an error (FXC's own
/// warnings come before its error).
const Checker = struct {
    recorder: *Recorder,
    instance: wgpu.WGPUInstance,
    steps: usize = 0,
    failures: usize = 0,
    began: std.Io.Timestamp = undefined,

    fn open(self: *Checker) void {
        self.recorder.count.store(0, .release);
        self.began = .now(std.testing.io, .awake);
    }

    fn close(self: *Checker, comptime what: []const u8, args: anytype) void {
        wgpu.wgpuInstanceProcessEvents(self.instance);
        self.steps += 1;
        // What the first use of it costs whoever plays on such a machine.
        const took = self.began.durationTo(.now(std.testing.io, .awake)).toMilliseconds();
        if (took >= 1000) std.debug.print("FXC: " ++ what ++ ": {d} ms\n", args ++ .{took});
        const errors = self.recorder.count.load(.acquire);
        if (errors == 0) return;
        self.failures += 1;
        std.debug.print("FXC: " ++ what ++ ": {d} error(s)\n", args ++ .{errors});
        var lines = std.mem.splitScalar(u8, self.recorder.text[0..self.recorder.len], '\n');
        var first = true;
        while (lines.next()) |line| {
            if (first or std.mem.indexOf(u8, line, "error") != null) std.debug.print("    {s}\n", .{line[0..@min(line.len, 400)]});
            first = false;
        }
    }
};

/// A draw that asks for the layered pipelines of `layers` only: `prepare`
/// reads its variant and its layers, never its buffers.
fn layeredDraw(layers: surface_layers.LayerSet) forward.DrawCommand {
    return .{
        .vertex_buffer = null,
        .vertex_count = 0,
        .index_buffer = null,
        .index_count = 0,
        .instance_buffer = null,
        .instance_offset = 0,
        .instance_count = 0,
        .layers = layers,
        .toon = false,
        .holes = false,
    };
}

/// A frame with what is built only once a world asks for it: an outlined
/// ball, a crowd and a GPU-simulated emitter over a lit ground.
fn frameWorld(world: *World) !void {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
    var floor = components.MeshRenderer{};
    floor.setMesh("plane");
    floor.setMaterial("white");
    try world.setComponent(ground, components.MeshRenderer, floor);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(2, 1, 0)));
    var ball_mesh = components.MeshRenderer{};
    ball_mesh.setMesh("sphere");
    ball_mesh.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, ball_mesh);
    try world.setComponent(ball, components.Outline, .{});
    const swarm = try world.createNamedEntity("Swarm");
    try world.setComponent(swarm, Transform, .{ .position = math.vec3(-3, 0, 0) });
    var settings = components.Crowd{ .capacity = 256, .spawn_at_start = 32, .spawn_radius = 2, .region_size = 40, .radius = 0.4, .unit_height = 1 };
    const material = "red";
    @memcpy(settings.material[0..material.len], material);
    settings.material[material.len] = 0;
    settings.material_len = material.len;
    try world.setComponent(swarm, components.Crowd, settings);
    const sparks = try world.createNamedEntity("Sparks");
    try world.setComponent(sparks, Transform, Transform.ident.translate(math.vec3(0, 1, 2)));
    try world.setComponent(sparks, components.ParticleEmitter, .{ .simulation = .gpu, .rate = 60, .lifetime = 0.5, .max_particles = 64 });
}

/// What bounced light and the path tracer add: the surfaces that ask the
/// probes, the pictures rays read, a frame of `world` in which the probes
/// learn, and one made by following light's paths.
fn checkBouncedLight(checker: *Checker, gpu: *const headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *World, camera: world_renderer.EntityCamera) !void {
    checker.open();
    renderer.pipeline.useProbes(true);
    checker.close("warmUp with light probes", .{});
    for ([_]bool{ false, true }) |choice| {
        // All the layers together have every line one of them has.
        checker.open();
        layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{layeredDraw(.full)}, choice);
        checker.close("layered pipeline with light probes, hdr {}", .{choice});
        var message: [512]u8 = undefined;
        checker.open();
        const build = try renderer.pipeline.buildCustomPipelines(allocator, custom_surface, choice, gpu.instance, &message);
        checker.close("custom material with light probes, skinned {}", .{choice});
        switch (build) {
            .built => |built| {
                var pipelines = built;
                pipelines.deinit();
            },
            .failed => |text| {
                checker.failures += 1;
                std.debug.print("FXC: custom material with light probes, skinned {}: {s}\n", .{ choice, text });
            },
        }
    }
    renderer.pipeline.useProbes(false);

    checker.open();
    var picture = texture_mod.Texture.init(gpu.device, gpu.queue, 2, 2, &@as([16]u8, @splat(255)), .srgb);
    defer picture.deinit();
    var tiles = trace_tiles.Tiles.init(allocator, gpu.device, gpu.queue, 16);
    defer tiles.deinit();
    _ = try tiles.tileOf(&picture);
    try tiles.bake();
    checker.close("the pictures rays read", .{});

    // As a window draws it: for a picture that is read back the probes learn
    // until they rest, minutes of rays on WARP. The reflections' surfaces ask
    // the probes too.
    const surroundings = try world.createNamedEntity("Surroundings");
    try world.setComponent(surroundings, components.Environment, .{ .bounced_light = .low });
    try world.setComponent(surroundings, components.PostProcess, .{ .ssr = 1, .ssr_max_roughness = 1 });
    var target = try world_renderer.ColorTarget.create(gpu.device, 96, 64);
    defer target.deinit();
    checker.open();
    // The probes learn once the trees of what is around them are there.
    var frames: usize = 0;
    while (frames < 2000) : (frames += 1) {
        try renderer.renderWithSettings(world, camera.camera(), &target, 0.25, .{});
        if (renderer.bounced.live.?.probes.groups_traced > 0) break;
    }
    checker.close("a frame with bounced light and reflections", .{});
    try std.testing.expect(renderer.bounced.live.?.probes.groups_traced > 0);

    world.getComponentMut(surroundings, components.Environment).?.bounced_light = .off;
    checker.open();
    renderer.path_traced = .{ .samples = 1 };
    allocator.free(try headless.renderToPixels(allocator, renderer, gpu.instance, world, camera.camera(), 96, 64, 0.25, null));
    checker.close("a path-traced picture", .{});
}

const custom_surface = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + in.emissive, in.alpha); }\n";
const sphere_sdf = "fn sdf_distance(p: vec3f) -> f32 { return length(p) - 1.0; }\n";

test "on Direct3D 12 through FXC every pipeline the renderer builds compiles" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var recorder: Recorder = .{};
    var gpu = openFxcDevice(&recorder) orelse {
        std.debug.print("no Direct3D 12 adapter; skipping\n", .{});
        return error.SkipZigTest;
    };
    defer gpu.deinit();
    var checker = Checker{ .recorder = &recorder, .instance = gpu.instance };

    checker.open();
    var renderer = world_renderer.WorldRenderer.init(allocator, gpu.device, gpu.queue);
    defer renderer.deinit();
    renderer.setInstance(gpu.instance);
    checker.close("the renderer's own pipelines", .{});

    // Every lit variant a draw can ask for, the second UV layout and the
    // occlusion map included (`warmUp` leaves those two to the first model
    // that needs one), with light probes and without. One at a time, so each
    // failure names its variant.
    const Bits = @typeInfo(forward.LitVariant).@"struct".backing_integer.?;
    for (0..std.math.maxInt(Bits) + 1) |bits| {
        const variant: forward.LitVariant = @bitCast(@as(Bits, @intCast(bits)));
        if (variant.translucent and !variant.holes) continue;
        // What the probes add has nothing to do with these two.
        if (variant.probes and (variant.uv1 or variant.occlusion_map)) continue;
        checker.open();
        renderer.pipeline.ensureLit(variant);
        checker.close("lit pipeline {any}", .{variant});
    }
    checker.open();
    renderer.warmUp();
    checker.close("warmUp", .{});

    // Each surface layer alone and all of them together, LDR and HDR, with
    // and without the discards.
    const each_layer = comptime std.enums.values(surface_layers.Layer);
    var layer_sets: [each_layer.len + 1]surface_layers.LayerSet = undefined;
    for (each_layer, 0..) |layer, index| layer_sets[index] = .initOne(layer);
    layer_sets[each_layer.len] = .full;
    for (layer_sets) |layers| {
        for ([_]bool{ false, true }) |hdr| {
            checker.open();
            layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{layeredDraw(layers)}, hdr);
            checker.close("layered pipeline {any}, hdr {}", .{ layers.bits.mask, hdr });
        }
    }

    // A custom material, plain and skinned.
    for ([_]bool{ false, true }) |skinned| {
        var message: [512]u8 = undefined;
        checker.open();
        const build = try renderer.pipeline.buildCustomPipelines(allocator, custom_surface, skinned, gpu.instance, &message);
        checker.close("custom material, skinned {}", .{skinned});
        switch (build) {
            .built => |built| {
                var pipelines = built;
                pipelines.deinit();
            },
            .failed => |text| {
                checker.failures += 1;
                std.debug.print("FXC: custom material, skinned {}: {s}\n", .{ skinned, text });
            },
        }
    }

    // The passes a frame builds on first use.
    checker.open();
    var effects = post_effects.PostEffects.init(gpu.device, gpu.queue);
    defer effects.deinit();
    var reflections = post_reflections.Reflections.init(gpu.device, gpu.queue);
    defer reflections.deinit();
    var velocity = velocity_pass.VelocityPass.init(gpu.device, gpu.queue);
    defer velocity.deinit();
    var corners = window_corners.Corners.init(gpu.device, gpu.queue, surface_format.offscreen_format);
    defer corners.deinit();
    var overlay = overlay_surface.OverlaySurface.init(gpu.device, surface_format.offscreen_format);
    defer overlay.deinit();
    var copy = surface_present.Presenter.init(gpu.device, gpu.queue, .{ .surface_format = surface_format.bgra8_unorm, .route = .present_pass });
    defer copy.deinit();
    var decode = surface_present.Presenter.init(gpu.device, gpu.queue, .{ .surface_format = surface_format.bgra8_unorm_srgb, .route = .present_pass, .decode_srgb = true });
    defer decode.deinit();
    renderer.particle_pipeline.ensureStrips();
    _ = renderer.particle_pipeline.ensureGpu();
    checker.close("the passes a frame builds on first use", .{});

    // The procedural-terrain compute pipelines.
    checker.open();
    if (sdf_compute.SdfEvaluator.init(gpu.device, gpu.queue, gpu.instance, allocator, sphere_sdf)) |built| {
        var evaluator = built;
        evaluator.deinit();
    } else |err| {
        checker.failures += 1;
        std.debug.print("FXC: the SDF evaluator: {s}\n", .{@errorName(err)});
    }
    var extractor = mesh_compute.MeshExtractor.init(gpu.device, gpu.queue, gpu.instance);
    extractor.deinit();
    checker.close("the terrain's compute pipelines", .{});

    // One frame: the outline, the crowd's passes and the GPU particles.
    var world = World.init(allocator);
    defer world.deinit();
    try frameWorld(&world);
    var crowds = crowd.Crowds.init(allocator, std.testing.io);
    defer crowds.deinit();
    crowds.threads = 1;
    try crowds.sync(&world);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 8, 8), math.vec3(0, 0, 0));
    checker.open();
    const pixels = try headless.renderToPixels(allocator, &renderer, gpu.instance, &world, camera.camera(), 96, 64, 0.25, null);
    allocator.free(pixels);
    checker.close("a frame with an outline, a crowd and GPU particles", .{});

    try checkBouncedLight(&checker, &gpu, &renderer, &world, camera);

    std.debug.print("FXC: {d} build steps, {d} failed\n", .{ checker.steps, checker.failures });
    try std.testing.expectEqual(@as(usize, 0), checker.failures);
}
