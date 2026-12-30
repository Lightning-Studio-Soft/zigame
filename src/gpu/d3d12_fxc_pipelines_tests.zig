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
const water_chops = @import("water_chops.zig");
const water_pipeline = @import("water_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const forward = @import("forward_pipeline.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const decal_surface = @import("decal_surface.zig");
const gpu_types = @import("gpu_types.zig");
const surface_layers = @import("../assets/surface_layers.zig");
const post_effects = @import("post_effects.zig");
const post_reflections = @import("post_reflections.zig");
const light_picture = @import("light_picture.zig");
const shadow_contact = @import("shadow_contact.zig");
const velocity_pass = @import("velocity_pass.zig");
const effects_ahead = @import("effects_ahead.zig");
const post_pipeline = @import("post_pipeline.zig");
const mesh_velocity = @import("mesh_velocity.zig");
const small_particles = @import("small_particles.zig");
const layer_change = @import("layer_change.zig");
const upscaler = @import("upscaler.zig");
const temporal_upscaler = @import("temporal_upscaler.zig");
const window_corners = @import("window_corners.zig");
const overlay_surface = @import("overlay_surface.zig");
const surface_present = @import("surface_present.zig");
const screen_shader = @import("screen_shader.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_format = @import("surface_format.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const sdf_compute = @import("../procgen/gpu/sdf_compute.zig");
const mesh_compute = @import("../procgen/gpu/mesh_compute.zig");
const texture_mod = @import("../assets/texture.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const crowd = @import("../crowd/crowd.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const view_tests = @import("frame_views_tests.zig");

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
    // With a size: the blocks of its map have pipelines of their own.
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .shadow_softness = 0.5 });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(2, 1, 0)));
    var ball_mesh = components.MeshRenderer{};
    ball_mesh.setMesh("sphere");
    ball_mesh.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, ball_mesh);
    try world.setComponent(ball, components.Outline, .{});
    const pond = try world.createNamedEntity("Pond");
    try world.setComponent(pond, Transform, Transform.ident.translate(math.vec3(3, 0.2, 2)));
    try world.setComponent(pond, components.Water, .{ .size = .{ 2, 2, 0, 0 }, .resolution = 2, .clarity = 2 });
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

/// All that a screen shader can read, a loop of few steps with a derivative in it, which this compiler unrolls, and one
/// that counts its steps (`shader_steps.zig`).
const screen_look =
    \\fn screen(in: Screen) -> vec3<f32> {
    \\    var sum = in.color + screen_color(in.uv + in.pixel_size) + screen_normal(in.uv) * in.normal;
    \\    for (var i = 0; i < 4; i++) { sum += dpdx(sum) * f32(i) + textureSample(shader_texture1, shader_sampler, in.uv * f32(i + 1)).rgb; }
    \\    var along = in.distance;
    \\    while (along < screen_distance(in.uv * 0.5)) { along += max(in.values[3], 0.1); }
    \\    if (in.sky) { sum += in.ray * in.sun_direction + in.sun_light; }
    \\    sum += textureSampleLevel(shader_texture2, shader_sampler, in.world_position.xz, 0.0).rgb * sin(in.time);
    \\    return mix(sum, in.fog_color.rgb, saturate(along * in.fog_params.z)) + in.camera_position * in.fog_params2.x;
    \\}
;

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
        var worn = layeredDraw(.empty);
        worn.surface = .full;
        checker.open();
        surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{worn}, choice);
        checker.close("surface pipeline with light probes, hdr {}", .{choice});
        checker.open();
        var build = try renderer.pipeline.buildCustomPipelines(allocator, custom_surface, choice, false, gpu.instance);
        defer build.deinit();
        checker.close("custom material with light probes, skinned {}", .{choice});
        if (build.answer.problem()) |text| {
            checker.failures += 1;
            std.debug.print("FXC: custom material with light probes, skinned {}: {s}\n", .{ choice, text });
        }
    }
    var reflections = post_reflections.Reflections.init(gpu.device, gpu.queue);
    defer reflections.deinit();
    const smooth = [_]gpu_types.InstanceData{std.mem.zeroes(gpu_types.InstanceData)};
    for ([_]surface_pipeline.PartSet{ .empty, .full }) |parts| {
        var mirror = layeredDraw(.empty);
        mirror.surface = parts;
        mirror.instance_count = 1;
        checker.open();
        _ = reflections.surfaces.prepare(&renderer.pipeline, &.{mirror}, &smooth, 1, true);
        checker.close("what a mirror with parts {any} shows with light probes", .{parts.bits.mask});
    }
    renderer.pipeline.useProbes(false);

    checker.open();
    var picture = texture_mod.Texture.init(gpu.device, gpu.queue, 2, 2, &@as([16]u8, @splat(255)), .srgb);
    defer picture.deinit();
    var tiles = trace_tiles.Tiles.init(allocator, gpu.device, gpu.queue, 16);
    defer tiles.deinit();
    _ = try tiles.tileOf(&picture);
    tiles.bake();
    checker.close("the pictures rays read", .{});

    // As a window draws it: for a picture that is read back the probes learn
    // until they rest, minutes of rays on WARP. The reflections' surfaces and
    // the fog ask the probes too.
    const surroundings = try world.createNamedEntity("Surroundings");
    try world.setComponent(surroundings, components.Environment, .{ .bounced_light = .low, .air = true, .sky = .atmosphere, .atmosphere_model = .full });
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
    checker.close("a frame with bounced light, reflections and fog", .{});
    try std.testing.expect(renderer.bounced.live.?.probes.groups_traced > 0);

    world.getComponentMut(surroundings, components.Environment).?.bounced_light = .off;
    checker.open();
    renderer.path_traced = .{ .samples = 1 };
    allocator.free(try headless.renderToPixels(allocator, renderer, gpu.instance, world, camera.camera(), 96, 64, 0.25, null));
    checker.close("a path-traced picture", .{});
}

const custom_surface = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + in.emissive, in.alpha); }\n";
const asking_surface =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    var bed = in;
    \\    bed.world_position -= in.view_dir;
    \\    return vec4<f32>(direct_light(bed), in.alpha);
    \\}
;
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
    // Both kinds of a custom material at once, too.
    renderer.pipeline.sparing = false;
    checker.close("the renderer's own pipelines", .{});

    // Every lit variant a draw can ask for, the second UV layout and the
    // occlusion map included (`warmUp` leaves those two to the first model
    // that needs one), with light probes and without, and those of a scene with
    // a `Weather`, which no blended draw asks for. One at a time, so each failure
    // names its variant. Three ways to be weathered and two kinds of sun, in the
    // highest bits.
    for (0..2 << 11) |bits| {
        if (bits >> 9 & 3 == 3) continue;
        const variant: forward.LitVariant = @bitCast(@as(u12, @intCast(bits)));
        const weathered = variant.weather != .none;
        // Nor do its toon steps, its weather or its maps change what a soft sun reads.
        if (variant.soft_sun and (weathered or variant.uv1 or variant.occlusion_map or variant.double_sided or !variant.toon)) continue;
        if (variant.translucent and (!variant.holes or weathered)) continue;
        // The maps' own switches change nothing the weather's code reads.
        if (weathered and variant.uv1 != variant.occlusion_map) continue;
        // Nor what the probes add; and those two together are tried with what
        // a scene in the weather draws most.
        if (variant.probes and (variant.uv1 or variant.occlusion_map)) continue;
        if (variant.probes and weathered and (!variant.holes or variant.double_sided or !variant.hdr)) continue;
        if (variant.probes and variant.soft_sun and (variant.skinned or !variant.hdr)) continue;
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

    // Depth, detail and the rest a surface can have beyond its maps, each part
    // and all of them, the same way.
    var part_sets: [surface_pipeline.part_count + 1]surface_pipeline.PartSet = @splat(.full);
    for (std.enums.values(surface_pipeline.Part), part_sets[1..]) |part, *set| set.* = .initOne(part);
    for (part_sets) |parts| {
        for ([_]bool{ false, true }) |hdr| {
            var draw = layeredDraw(.empty);
            draw.surface = parts;
            checker.open();
            surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{draw}, hdr);
            checker.close("surface pipeline {any}, hdr {}", .{ parts.bits.mask, hdr });
        }
    }

    // Every layer together and every part, out in a weather; the first of them under a soft sun.
    defer renderer.pipeline.soft_sun = false;
    for ([_]forward.Weathering{ .plain, .full, .full }, [_]bool{ true, false, true }) |weathered, hdr| {
        renderer.pipeline.weathered = weathered;
        renderer.pipeline.soft_sun = weathered == .plain;
        checker.open();
        layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{layeredDraw(.full)}, hdr);
        checker.close("layered pipeline in a weather ({t}), hdr {}", .{ weathered, hdr });
        var draw = layeredDraw(.empty);
        draw.surface = .full;
        checker.open();
        surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{draw}, hdr);
        checker.close("surface pipeline in a weather ({t}), hdr {}", .{ weathered, hdr });
    }

    // A custom material, plain and skinned, with a weather and without.
    for ([_]forward.Weathering{ .plain, .full, .full, .none, .none }, [_]bool{ false, false, true, false, true }) |weathered, skinned| {
        renderer.pipeline.weathered = weathered;
        renderer.pipeline.soft_sun = weathered == .plain;
        checker.open();
        var build = try renderer.pipeline.buildCustomPipelines(allocator, custom_surface, skinned, false, gpu.instance);
        defer build.deinit();
        checker.close("custom material, skinned {}, weather {t}", .{ skinned, weathered });
        if (build.answer.problem()) |text| {
            checker.failures += 1;
            std.debug.print("FXC: custom material, skinned {}, weather {t}: {s}\n", .{ skinned, weathered, text });
        }
    }

    // A camera's screen shader, for the display and for linear light.
    checker.open();
    const screens = try screen_shader.makeBoth(&renderer, screen_look);
    defer for (screens) |made| if (made != null) pipeline_share.releaseRenderPipeline(made);
    checker.close("screen shader", .{});

    // And one that asks how much sun comes to another place than it draws, which has the rays once more (`sun_asks.zig`).
    for ([_]bool{ false, true }) |skinned| {
        renderer.pipeline.weathered = .none;
        renderer.pipeline.soft_sun = !skinned;
        checker.open();
        var build = try renderer.pipeline.buildCustomPipelines(allocator, asking_surface, skinned, false, gpu.instance);
        defer build.deinit();
        checker.close("custom material that asks for another place, skinned {}", .{skinned});
        if (build.answer.problem()) |text| {
            checker.failures += 1;
            std.debug.print("FXC: custom material that asks for another place, skinned {}: {s}\n", .{ skinned, text });
        }
    }

    // The passes a frame builds on first use.
    checker.open();
    var effects = post_effects.PostEffects.init(gpu.device, gpu.queue);
    defer effects.deinit();
    for ([_]bool{ false, true }) |follows_all| _ = effects.movingPasses(follows_all);
    var reflections = post_reflections.Reflections.init(gpu.device, gpu.queue);
    defer reflections.deinit();
    for ([_]bool{ false, true }) |small_things| _ = reflections.tracePipeline(small_things);
    _ = reflections.settlingPipeline();
    var velocity = velocity_pass.VelocityPass.init(std.testing.allocator, gpu.device, gpu.queue);
    defer velocity.deinit();
    var corners = window_corners.Corners.init(gpu.device, gpu.queue, surface_format.offscreen_format);
    defer corners.deinit();
    var overlay = overlay_surface.OverlaySurface.init(gpu.device, surface_format.offscreen_format);
    defer overlay.deinit();
    var copy = surface_present.Presenter.init(gpu.device, gpu.queue, .{ .surface_format = surface_format.bgra8_unorm, .route = .present_pass });
    defer copy.deinit();
    var decode = surface_present.Presenter.init(gpu.device, gpu.queue, .{ .surface_format = surface_format.bgra8_unorm_srgb, .route = .present_pass, .decode_srgb = true });
    defer decode.deinit();
    var contact = shadow_contact.ContactPass.init(gpu.device, gpu.queue, surface_format.offscreen_format);
    defer contact.deinit();
    for ([_]bool{ false, true }) |probes| for ([_]bool{ true, false }) |soft_sun| {
        renderer.pipeline.probes = probes;
        renderer.pipeline.soft_sun = soft_sun;
        for ([_]bool{ false, true }) |hdr| _ = contact.ensure(&renderer.pipeline, hdr);
    };
    var met = trace_scene.TraceScene.init(std.testing.allocator, gpu.device, gpu.queue, .{});
    defer met.deinit();
    var light = light_picture.LightPicture.init(&renderer.pipeline, met.layout);
    defer light.deinit();
    // Windows' software driver draws without some of them, and they have to compile there as well.
    light.finds_far = true;
    for ([_]bool{ false, true }) |apart| light.ensurePipelines(&renderer.pipeline, true, apart);
    renderer.particle_pipeline.ensureStrips();
    _ = renderer.particle_pipeline.ensureGpu();
    checker.close("the passes a frame builds on first use", .{});

    // What the effects have, kind by kind, onto a picture and onto light.
    inline for (comptime std.meta.fieldNames(effects_ahead.Needs)) |kind| {
        for ([_]wgpu.WGPUTextureFormat{ surface_format.offscreen_format, post_pipeline.hdr_format }) |format| {
            var needs: effects_ahead.Needs = .{};
            @field(needs, kind) = true;
            checker.open();
            needs.make(&renderer.effect_draw, format);
            needs.bounces = true;
            needs.make(&renderer.effect_draw, format);
            checker.close("effects, {s}, onto format {d}", .{ kind, format });
        }
    }

    // What the reflections and the decals ask of the surfaces under them: of a
    // plain one, of each part alone and of all of them.
    var under = decal_surface.DecalSurface.init(gpu.device, gpu.queue);
    defer under.deinit();
    const smooth = [_]gpu_types.InstanceData{std.mem.zeroes(gpu_types.InstanceData)};
    for (0..part_sets.len + 1) |index| {
        var draw = layeredDraw(.empty);
        draw.surface = if (index == 0) .empty else part_sets[index - 1];
        draw.instance_count = 1;
        checker.open();
        _ = reflections.surfaces.prepare(&renderer.pipeline, &.{draw}, &smooth, 1, true);
        _ = under.pass.prepare(&renderer.pipeline, &.{draw}, &smooth, 0, true);
        checker.close("what the surface with parts {any} is", .{draw.surface.bits.mask});
    }
    {
        renderer.pipeline.weathered = .full;
        defer renderer.pipeline.weathered = .none;
        var draw = layeredDraw(.empty);
        draw.surface = .full;
        draw.instance_count = 1;
        checker.open();
        _ = reflections.surfaces.prepare(&renderer.pipeline, &.{draw}, &smooth, 1, true);
        checker.close("what the surface with every part is in a weather", .{});
    }
    checker.open();
    renderer.decal_pipeline.makeAll(&renderer.pipeline.builder);
    checker.close("decals, lit and unlit", .{});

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

    // The views of what a picture costs, over one of everything there is to draw.
    checker.open();
    const drawn = view_tests.drawThroughEveryPipeline(&renderer);
    checker.close("the views of what a picture costs", .{});
    try drawn;

    // The motion vectors, whose pipelines a frame makes one by one as things
    // move in new ways (the crowd's layout is the frame's above), and where
    // what has no surface changed.
    checker.open();
    velocity.warmUp(renderer.pipeline.joint_bind_group_layout, renderer.crowd_draw.render_layout.?, renderer.pipeline.material_bind_group_layout);
    var meshes = mesh_velocity.MeshVelocity.init(gpu.device, gpu.queue);
    defer meshes.deinit();
    var layers = layer_change.LayerChange.init(gpu.device, gpu.queue);
    defer layers.deinit();
    checker.close("the motion vectors and the layers' change", .{});

    checker.open();
    var scaler = upscaler.Upscaler.init(gpu.device, gpu.queue, surface_format.offscreen_format);
    defer scaler.deinit();
    scaler.warmUp();
    var temporal = temporal_upscaler.TemporalUpscaler.init(gpu.device, gpu.queue, surface_format.offscreen_format);
    defer temporal.deinit();
    var small = small_particles.SmallParticles.init(gpu.device, gpu.queue);
    defer small.deinit();
    small.warmUp(&renderer.particle_pipeline);
    checker.close("a scene of another size than the screen", .{});

    // What lays out the draws that are kept, and leaves out the hidden ones.
    checker.open();
    try kept_tests.drawThroughEveryPipeline(&renderer);
    checker.close("frames of kept draws, some of them hidden", .{});

    try checkBouncedLight(&checker, &gpu, &renderer, &world, camera);
    // What falls, each way it is shown: with the scene, over a picture smoothed
    // over time, over one that was enlarged and over one that was rebuilt; as
    // light and as what the screen shows. And the ground it lies on.
    const sky = try world.createNamedEntity("Weather");
    try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere });
    try world.setComponent(sky, components.Clouds, .{});
    const roof = try world.createNamedEntity("Roof");
    try world.setComponent(roof, Transform, Transform.ident.translate(math.vec3(0, 3, 0)));
    var tiles = components.MeshRenderer{};
    tiles.setMesh("cube");
    tiles.setMaterial("white");
    try world.setComponent(roof, components.MeshRenderer, tiles);
    var window = try world_renderer.ColorTarget.create(gpu.device, 96, 64);
    defer window.deinit();
    for ([_]struct { []const u8, rendering_settings.Settings }{
        .{ "with the scene", .{} },
        .{ "with the scene, as light", .{ .post_process = .{ .bloom = 0.4 } } },
        .{ "over a smoothed picture", .{ .post_process = .{ .taa = true } } },
        .{ "over a smoothed picture, as light", .{ .post_process = .{ .taa = true, .bloom = 0.4 } } },
        .{ "over an enlarged picture", .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } } },
        .{ "over an enlarged picture, as light", .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial }, .post_process = .{ .bloom = 0.4 } } },
        .{ "over a rebuilt picture", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal } } },
        .{ "over a rebuilt picture, as light", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal }, .post_process = .{ .bloom = 0.4 } } },
    }) |way| for ([_]struct { []const u8, [4]f32 }{
        .{ "rain and lightning", .{ 1, 0, 0, 1 } },
        .{ "snow", .{ 0, 1, 0, 0 } },
        .{ "sand", .{ 0, 0, 1, 0 } },
    }) |what| {
        try world.setComponent(sky, components.Weather, .{ .kind = .storm, .begun = true, .heading = .storm, .change = 1, .wetness = 1, .now_sky = .{ 1, 0.3, 0.6, 0 }, .now_fall = what[1], .now_wind = .{ 4, 0, 0, 0 } });
        var settings = way[1];
        settings.weather_quality = .high;
        checker.open();
        for (0..3) |frame| try renderer.renderWithSettings(&world, camera.camera(), &window, 0.3 + @as(f32, @floatFromInt(frame)) / 60.0, settings);
        checker.close("{s} {s}", .{ what[0], way[0] });
    };

    // Air that light shines through, with blocks of the maps of a sun and a lamp.
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 4, 0)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 5, .cast_shadows = true });
    world.getComponentMut(sky, components.Environment).?.air = true;
    checker.open();
    try renderer.renderWithSettings(&world, camera.camera(), &window, 0.4, .{});
    checker.close("the lit air", .{});

    std.debug.print("FXC: {d} build steps, {d} failed\n", .{ checker.steps, checker.failures });
    try std.testing.expectEqual(@as(usize, 0), checker.failures);
}

/// A compiler that hangs never gives the test back, so this ends the process instead.
fn endAfter(seconds: i64) void {
    std.testing.io.sleep(.fromSeconds(seconds), .awake) catch return;
    std.debug.panic("FXC has not come back for {d} seconds", .{seconds});
}

// The fur's pipelines are here and not in the test above, so that a change to a
// hair has its answer in minutes. Pipelines are made and nothing is submitted: the
// card draws nothing.
test "on Direct3D 12 through FXC a coat of fur compiles, with bounced light and without" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var limit = try std.testing.io.concurrent(endAfter, .{20 * 60});
    defer limit.cancel(std.testing.io);
    var recorder: Recorder = .{};
    var gpu = openFxcDevice(&recorder) orelse {
        std.debug.print("no Direct3D 12 adapter; skipping\n", .{});
        return error.SkipZigTest;
    };
    defer gpu.deinit();
    var checker = Checker{ .recorder = &recorder, .instance = gpu.instance };
    checker.open();
    var pipeline = forward.ForwardPipeline.init(gpu.device, gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 16, 16, .{});
    defer pipeline.deinit();
    var velocity = velocity_pass.VelocityPass.init(allocator, gpu.device, gpu.queue);
    defer velocity.deinit();
    checker.close("what a coat stands on", .{});
    // Both colour targets write depth. Pair each with one of the two
    // shadow shaders so every entry point is compiled once per mesh type.
    for ([_]bool{ false, true }) |bounces| {
        pipeline.probes = bounces;
        for ([_]bool{ false, true }) |skin| for ([_]bool{ false, true }) |hdr| {
            checker.open();
            pipeline.fur.ask(&pipeline, skin, hdr, if (hdr) 6 else 2);
            checker.close("fur colour, depth and shadows, bounced light {}, skinned {}, hdr {}, detailed shadows {}", .{ bounces, skin, hdr, hdr });
        };
    }
    for ([_]bool{ false, true }) |skin| {
        checker.open();
        velocity.askFur(&pipeline, skin);
        checker.close("fur motion, skinned {}", .{skin});
    }
    // Nothing was put off: each of them is there. A shadow has no bounced light.
    for (pipeline.fur.variants, 0..) |lit, bounces| for (lit) |row| for (row, 0..) |slot, pass| {
        try std.testing.expectEqual(bounces == 0 or pass < 2, slot.pipeline != null);
    };
    std.debug.print("FXC: the fur in {d} build steps, {d} failed\n", .{ checker.steps, checker.failures });
    try std.testing.expectEqual(0, checker.failures);
}

// The water one sees into is here for the same reason: each of its pipelines holds the
// whole lit shader and more.
test "on Direct3D 12 through FXC water_detail compiles at every picture quality, from over it and from in it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var limit = try std.testing.io.concurrent(endAfter, .{10 * 60});
    defer limit.cancel(std.testing.io);
    var recorder: Recorder = .{};
    var gpu = openFxcDevice(&recorder) orelse {
        std.debug.print("no Direct3D 12 adapter; skipping\n", .{});
        return error.SkipZigTest;
    };
    defer gpu.deinit();
    var checker = Checker{ .recorder = &recorder, .instance = gpu.instance };
    checker.open();
    var pipeline = forward.ForwardPipeline.init(gpu.device, gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 16, 16, .{});
    defer pipeline.deinit();
    checker.close("what the water stands on", .{});
    // Windows' software driver is given one of them alone, and all have to compile there as well.
    pipeline.misreads_rays = false;
    checker.open();
    var chops = water_chops.Chops.create(gpu.device);
    defer chops.deinit();
    checker.close("the picture of the small waves", .{});
    // The lower qualities have a hard sun, and are drawn into a picture of light.
    for (std.enums.values(rendering_settings.WaterDetail)) |detail| for ([_]bool{ true, false }) |hdr| {
        if (detail != .full and !hdr) continue;
        pipeline.water.detail = detail;
        pipeline.soft_sun = hdr and detail == .full;
        for (std.enums.values(water_pipeline.Side)) |side| {
            checker.open();
            const made = pipeline.water.own(&pipeline, side, hdr);
            checker.close("water, {t}, {t}, hdr {}, under a soft sun {}", .{ side, detail, hdr, pipeline.soft_sun });
            try std.testing.expect(made != null);
        }
    };
    std.debug.print("FXC: the water in {d} build steps, {d} failed\n", .{ checker.steps, checker.failures });
    try std.testing.expectEqual(0, checker.failures);
}
