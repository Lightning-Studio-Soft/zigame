//! `pipeline_share`: a device that opts in compiles each pipeline once
//! (docs/RENDERING.md → "Pipelines made once a device").
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const crowd_draw = @import("crowd_draw.zig");
const custom_module = @import("custom_module.zig");
const forward = @import("forward_pipeline.zig");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const meanwhile = @import("meanwhile.zig");
const pipeline_share = @import("pipeline_share.zig");
const software_surface = @import("software_surface.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

test "a second renderer on the shared device compiles no pipeline and no shader the first one has" {
    // Every `WorldRenderer.init` made its pipelines again, and the driver
    // compiled every one: two thirds of a second a renderer on a desktop
    // GPU's Vulkan driver, paid by each of the twelve hundred renderers a
    // full test run builds.
    const device = try headless.sharedDevice();
    var first = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer first.deinit();
    const one = headless.census(device.instance);
    const asked = pipeline_share.counts(device.device).asked.get(.render_pipeline);

    var second = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer second.deinit();
    const two = headless.census(device.instance);
    try std.testing.expectEqual(one.render_pipelines, two.render_pipelines);
    try std.testing.expectEqual(one.shader_modules, two.shader_modules);
    // …because it asked the share for them.
    try std.testing.expect(pipeline_share.counts(device.device).asked.get(.render_pipeline) > asked);
}

test "what a picture waits for its pipelines is counted, and nothing is for one the device has" {
    const device = try headless.sharedDevice();
    var renderer = try headless.SessionRenderer.initOn(std.testing.allocator, device, "");
    defer renderer.deinit();
    const backend = renderer.renderer();
    const compileNs = backend.vtable.compileNs.?;
    const before = compileNs(backend.ctx);
    const source = "@compute @workgroup_size(1) fn main() {}";

    // One made for the frame that asks: it waits.
    var first = compute.ComputePipeline.init(device.device, "wait_probe", source, "main", &.{});
    defer first.deinit();
    const made = compileNs(backend.ctx);
    try std.testing.expect(made > before);
    // The share has it: nobody waits.
    var second = compute.ComputePipeline.init(device.device, "wait_probe", source, "main", &.{});
    defer second.deinit();
    try std.testing.expectEqual(made, compileNs(backend.ctx));
}

test "what the share keeps for the next renderer is not a test's leak: a renderer made and dropped leaves the census as it was" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    renderer.deinit();
    const after = headless.census(device.instance);
    try std.testing.expectEqual(before.render_pipelines, after.render_pipelines);
    try std.testing.expectEqual(before.shader_modules, after.shader_modules);
}

test "a shader wgpu refuses still reaches the caller's error scope, every time, and is never kept" {
    const device = try headless.sharedDevice();
    const source = "@compute @workgroup_size(1) fn main() { let broken: f32 = ; }";
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    const descriptor = wgpu.WGPUShaderModuleDescriptor{ .nextInChain = @ptrCast(&wgsl), .label = .{ .data = "broken", .length = 6 } };
    const held = pipeline_share.counts(device.device).held.get(.shader_module);
    for (0..2) |_| {
        const scope = compute.ErrorScope.push(device.device, device.instance);
        const module = pipeline_share.shaderModule(device.device, &descriptor);
        try std.testing.expectEqual(@as(usize, 1), scope.pop());
        if (module != null) pipeline_share.releaseShaderModule(module);
    }
    try std.testing.expectEqual(held, pipeline_share.counts(device.device).held.get(.shader_module));
}

/// What a device may have been made on: Windows' software driver, or what a page drawn in software is taken for, and then the rest.
const software_adapters = [_]adapter_class.Adapter{
    .{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 },
    .{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_WebGPU },
};
const other_adapters = [_]adapter_class.Adapter{
    .{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_Vulkan },
    .{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_D3D12 },
    .{ .type = wgpu.WGPUAdapterType_IntegratedGPU, .backend = wgpu.WGPUBackendType_D3D12 },
    .{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_Vulkan },
    .{ .type = wgpu.WGPUAdapterType_IntegratedGPU, .backend = wgpu.WGPUBackendType_Metal },
    .{ .type = wgpu.WGPUAdapterType_Unknown, .backend = wgpu.WGPUBackendType_WebGPU },
};

test "Windows' software driver is given a surface shader of its own, which a device takes, and every other one the shader as it is" {
    const allocator = std.testing.allocator;
    const device = try headless.sharedDevice();
    const real = adapter_class.current();
    const made_on = software_surface.driver.load(.acquire);
    defer {
        adapter_class.note(real);
        software_surface.driver.store(made_on, .release);
    }
    adapter_class.madeOn(other_adapters[0]);
    const custom = try custom_module.compose(allocator, "fn surface(s: Surface) -> vec4f { return vec4f(s.base_color, 1.0); }\n", false, .both);
    defer allocator.free(custom);
    for ([_][]const u8{ forward.main_shader_src, forward.skin_main_shader_src, crowd_draw.main_source, custom }) |source| {
        const older = try software_surface.textOf(allocator, source) orelse return error.NoSurfaceShader;
        defer allocator.free(older);
        adapter_class.madeOn(other_adapters[0]);
        const scope = compute.ErrorScope.push(device.device, device.instance);
        // The share keeps a module by its text, so the same module was the same text.
        const todays = crowd_draw.createShaderModule(device.device, "surface", source);
        defer pipeline_share.releaseShaderModule(todays);
        const software = crowd_draw.createShaderModule(device.device, "surface", older);
        defer pipeline_share.releaseShaderModule(software);
        try std.testing.expectEqual(@as(usize, 0), scope.pop());
        try std.testing.expect(todays != null and software != null and todays != software);
        for (software_adapters ++ other_adapters, 0..) |adapter, index| {
            adapter_class.madeOn(adapter);
            const given = crowd_draw.createShaderModule(device.device, "surface", source);
            defer pipeline_share.releaseShaderModule(given);
            try std.testing.expectEqual(if (index < software_adapters.len) software else todays, given);
        }
    }
}

test "a renderer begun on Windows' software driver draws with its shader, and one begun before the driver is named draws nothing" {
    const allocator = std.testing.allocator;
    const device = try headless.sharedDevice();
    const real = adapter_class.current();
    const made_on = software_surface.driver.load(.acquire);
    defer {
        adapter_class.note(real);
        software_surface.driver.store(made_on, .release);
    }
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .shadow_softness = 0.5 });
    const ball = try world.createNamedEntity("Ball");
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    mesh.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3), math.vec3(0, 0, 0));
    const older = try software_surface.textOf(allocator, forward.main_shader_src) orelse return error.NoSurfaceShader;
    defer allocator.free(older);
    const own = forward.createShaderModule(device.device, "main_shader", older);
    defer pipeline_share.releaseShaderModule(own);

    var target = try world_renderer.ColorTarget.create(device.device, 32, 32);
    defer target.deinit();
    software_surface.driver.store(.unnamed, .release);
    var early: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
    defer early.deinit();
    for ([_]bool{ false, true }) |named| {
        if (named) adapter_class.madeOn(software_adapters[0]);
        try std.testing.expectError(error.BegunOnAnotherDriver, early.renderWithSettings(&world, camera.camera(), &target, 0, .{}));
    }
    // What a test says it draws on is not what the device was made on.
    for ([_]adapter_class.Adapter{ software_adapters[0], other_adapters[1] }) |said| {
        adapter_class.note(said);
        var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
        defer renderer.deinit();
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 32, 32, 0, null));
        for ([_]bool{ false, true }) |probes| try std.testing.expectEqual(own, renderer.pipeline.litModule(.{ .toon = true, .probes = probes, .soft_sun = true }));
    }
}

test "the same description is one object, a different label another, and each caller's reference is its own" {
    const device = try headless.sharedDevice();
    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{.{
        .binding = 0,
        .visibility = wgpu.WGPUShaderStage_Fragment,
        .buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = 16 },
    }};
    const first = pipeline_share.bindGroupLayout(device.device, &.{ .label = .{ .data = "share_probe", .length = 11 }, .entryCount = 1, .entries = &entries });
    const again = pipeline_share.bindGroupLayout(device.device, &.{ .label = .{ .data = "share_probe", .length = 11 }, .entryCount = 1, .entries = &entries });
    const other = pipeline_share.bindGroupLayout(device.device, &.{ .label = .{ .data = "share_probe_2", .length = 13 }, .entryCount = 1, .entries = &entries });
    try std.testing.expect(first != null);
    try std.testing.expectEqual(first, again);
    try std.testing.expect(other != first);
    pipeline_share.releaseBindGroupLayout(first);
    pipeline_share.releaseBindGroupLayout(other);
    // The second reference is still good after the first is given back.
    const layout = pipeline_share.pipelineLayout(device.device, &.{ .bindGroupLayoutCount = 1, .bindGroupLayouts = &again });
    try std.testing.expect(layout != null);
    pipeline_share.releasePipelineLayout(layout);
    pipeline_share.releaseBindGroupLayout(again);
}

test "a device that keeps nothing makes what it is asked for outside the share's lock, so several threads can at once" {
    const shared = try headless.sharedDevice();
    // wgpu speaks of an error while it is making the thing.
    const Told = struct {
        times: u32 = 0,
        locked: bool = false,

        fn hear(_: [*c]const wgpu.WGPUDevice, _: wgpu.WGPUErrorType, _: wgpu.WGPUStringView, userdata: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.times += 1;
            self.locked = self.locked or pipeline_share.isLocked();
        }

        fn take(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, userdata: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const device: *wgpu.WGPUDevice = @ptrCast(@alignCast(userdata));
            if (status == wgpu.WGPURequestDeviceStatus_Success) device.* = received;
        }
    };
    var told = Told{};
    var device: wgpu.WGPUDevice = null;
    _ = wgpu.wgpuAdapterRequestDevice(shared.adapter, &.{
        .label = .{ .data = "own", .length = 3 },
        .uncapturedErrorCallbackInfo = .{ .callback = &Told.hear, .userdata1 = @ptrCast(&told) },
    }, .{ .mode = wgpu.WGPUCallbackMode_AllowProcessEvents, .callback = &Told.take, .userdata1 = @ptrCast(&device) });
    for (0..4096) |_| if (device == null) wgpu.wgpuInstanceProcessEvents(shared.instance);
    try std.testing.expect(device != null);
    defer wgpu.wgpuDeviceRelease(device);

    const source = "@compute @workgroup_size(1) fn main() { let broken: f32 = ; }";
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = .{ .data = "broken", .length = 6 } });
    if (module != null) pipeline_share.releaseShaderModule(module);
    try std.testing.expectEqual(1, told.times);
    try std.testing.expect(!told.locked);
}

/// A compute pipeline with one buffer, whose module and layouts the share keeps.
const Probe = struct {
    const source = "@group(0) @binding(0) var<uniform> number: vec4f; @compute @workgroup_size(1) fn main() { _ = number; }";
    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{.{
        .binding = 0,
        .visibility = wgpu.WGPUShaderStage_Compute,
        .buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = 16 },
    }};

    device: wgpu.WGPUDevice,
    module: wgpu.WGPUShaderModule,
    group: wgpu.WGPUBindGroupLayout,
    layout: wgpu.WGPUPipelineLayout,

    fn init(device: wgpu.WGPUDevice) Probe {
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = .{ .data = source.ptr, .length = source.len },
        };
        const group = pipeline_share.bindGroupLayout(device, &.{ .label = text("lock_probe"), .entryCount = 1, .entries = &entries });
        return .{
            .device = device,
            .module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = text("lock_probe") }),
            .group = group,
            .layout = pipeline_share.pipelineLayout(device, &.{ .label = text("lock_probe"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group }),
        };
    }

    fn deinit(self: *const Probe) void {
        pipeline_share.releasePipelineLayout(self.layout);
        pipeline_share.releaseBindGroupLayout(self.group);
        pipeline_share.releaseShaderModule(self.module);
    }

    fn make(self: *const Probe, label: []const u8, entry: []const u8) wgpu.WGPUComputePipeline {
        return pipeline_share.computePipeline(self.device, &.{
            .label = text(label),
            .layout = self.layout,
            .compute = .{ .module = self.module, .entryPoint = text(entry) },
        });
    }

    fn text(value: []const u8) wgpu.WGPUStringView {
        return .{ .data = value.ptr, .length = value.len };
    }
};

test "one that takes long to compile keeps nobody from another, and who asks for the same one waits for it and has it" {
    const device = try headless.sharedDevice();
    const probe = Probe.init(device.device);
    defer probe.deinit();
    const Slow = struct {
        const io = std.testing.io;
        var begun: std.Io.Event = .unset;
        var may_end: std.Io.Event = .unset;
        var compiled: std.atomic.Value(u32) = .init(0);
        var was_released: std.atomic.Value(bool) = .init(true);

        fn hold(label: []const u8) void {
            if (!std.mem.eql(u8, label, "slow_probe")) return;
            _ = compiled.fetchAdd(1, .monotonic);
            begun.set(io);
            may_end.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } }) catch was_released.store(false, .monotonic);
        }

        fn ask(from: *const Probe, answer: *wgpu.WGPUComputePipeline) void {
            answer.* = from.make("slow_probe", "main");
        }
    };
    pipeline_share.before_compile = &Slow.hold;
    defer pipeline_share.before_compile = null;

    var slow: [2]wgpu.WGPUComputePipeline = @splat(null);
    const maker = try std.Thread.spawn(.{}, Slow.ask, .{ &probe, &slow[0] });
    Slow.begun.waitUncancelable(Slow.io);
    // Another one is there at once…
    const quick = probe.make("quick_probe", "main");
    // …and the same one is not made twice.
    const second = try std.Thread.spawn(.{}, Slow.ask, .{ &probe, &slow[1] });
    for (0..2000) |_| {
        if (pipeline_share.waiting(device.device) == 1) break;
        try std.Io.sleep(Slow.io, .fromMilliseconds(1), .awake);
    }
    const waited = pipeline_share.waiting(device.device);
    Slow.may_end.set(Slow.io);
    maker.join();
    second.join();
    defer for ([_]wgpu.WGPUComputePipeline{ quick, slow[0], slow[1] }) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
    try std.testing.expect(Slow.was_released.load(.monotonic));
    try std.testing.expect(quick != null and slow[0] != null);
    try std.testing.expectEqual(1, waited);
    try std.testing.expectEqual(slow[0], slow[1]);
    try std.testing.expectEqual(1, Slow.compiled.load(.monotonic));
    try std.testing.expectEqual(0, pipeline_share.waiting(device.device));
}

test "a thread with a window answers its system while another one compiles what it asks for" {
    const device = try headless.sharedDevice();
    const probe = Probe.init(device.device);
    defer probe.deinit();
    const Slow = struct {
        const io = std.testing.io;
        var begun: std.Io.Event = .unset;
        var may_end: std.Io.Event = .unset;
        var answers: u32 = 0;
        var was_released: std.atomic.Value(bool) = .init(true);

        /// Not done until the window has answered three times.
        fn hold(label: []const u8) void {
            if (!std.mem.eql(u8, label, "answered_probe")) return;
            begun.set(io);
            may_end.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch was_released.store(false, .monotonic);
        }

        fn answer() void {
            answers += 1;
            if (answers == 3) may_end.set(io);
        }

        fn ask(from: *const Probe, made: *wgpu.WGPUComputePipeline) void {
            made.* = from.make("answered_probe", "main");
        }
    };
    pipeline_share.before_compile = &Slow.hold;
    defer pipeline_share.before_compile = null;
    var there: wgpu.WGPUComputePipeline = null;
    const maker = try std.Thread.spawn(.{}, Slow.ask, .{ &probe, &there });
    Slow.begun.waitUncancelable(Slow.io);
    meanwhile.hook = &Slow.answer;
    defer meanwhile.hook = null;
    const here = probe.make("answered_probe", "main");
    maker.join();
    defer for ([_]wgpu.WGPUComputePipeline{ there, here }) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
    try std.testing.expect(Slow.was_released.load(.monotonic));
    try std.testing.expect(here != null);
    try std.testing.expectEqual(there, here);
}

test "a pipeline wgpu refuses is told to who asked for it, every time, and is never kept" {
    const device = try headless.sharedDevice();
    const probe = Probe.init(device.device);
    defer probe.deinit();
    const held = pipeline_share.counts(device.device).held.get(.compute_pipeline);
    for (0..2) |_| {
        const scope = compute.ErrorScope.push(device.device, device.instance);
        const refused = probe.make("refused_probe", "no_such_entry");
        try std.testing.expectEqual(@as(usize, 1), scope.pop());
        if (refused != null) pipeline_share.releaseComputePipeline(refused);
    }
    try std.testing.expectEqual(held, pipeline_share.counts(device.device).held.get(.compute_pipeline));
    const sound = probe.make("sound_probe", "main");
    defer pipeline_share.releaseComputePipeline(sound);
    try std.testing.expectEqual(held + 1, pipeline_share.counts(device.device).held.get(.compute_pipeline));
}

test "who asks for a pipeline that wgpu refuses hears of it, though another thread makes other things meanwhile" {
    const device = try headless.sharedDevice();
    const probe = Probe.init(device.device);
    defer probe.deinit();
    // Each layout is new to the share, which lays a scope of its own around it.
    const Other = struct {
        var stop: std.atomic.Value(bool) = .init(false);
        var made: std.atomic.Value(u32) = .init(0);

        fn run(for_device: wgpu.WGPUDevice) void {
            for (0..40_000) |number| {
                if (stop.load(.monotonic)) return;
                var buffer: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&buffer, "other_{d}", .{number}) catch return;
                pipeline_share.releaseBindGroupLayout(pipeline_share.bindGroupLayout(for_device, &.{ .label = Probe.text(name), .entryCount = 1, .entries = &Probe.entries }));
                _ = made.fetchAdd(1, .monotonic);
            }
        }
    };
    const other = try std.Thread.spawn(.{}, Other.run, .{device.device});
    var asked: usize = 0;
    var silent: usize = 0;
    while (asked < 200 or (asked < 4000 and Other.made.load(.monotonic) < 40_000)) : (asked += 1) {
        const answer = try forward.ShaderAnswer.create(std.testing.allocator);
        defer answer.release();
        forward.ShaderAnswer.push(device.device);
        const refused = probe.make("refused_beside", "no_such_entry");
        answer.pop(device.device, device.instance);
        silent += @intFromBool(answer.isIn() and answer.problem() == null);
        if (refused != null) pipeline_share.releaseComputePipeline(refused);
    }
    Other.stop.store(true, .monotonic);
    other.join();
    std.debug.print("refused {d} times while another thread made {d} layouts: {d} times nobody heard of it\n", .{ asked, Other.made.load(.monotonic), silent });
    try std.testing.expectEqual(0, silent);
}
