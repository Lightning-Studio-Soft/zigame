//! `pipeline_share`: a device that opts in compiles each pipeline once
//! (docs/RENDERING.md → "Pipelines made once a device").
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const pipeline_share = @import("pipeline_share.zig");
const world_renderer = @import("world_renderer.zig");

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
