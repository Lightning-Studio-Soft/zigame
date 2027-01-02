//! `frames_ahead.zig`: its rule by itself, and a real window with a card that needs longer than a
//! second for each frame. On Direct3D 12 the window has its own count, elsewhere wgpu holds it back.
const std = @import("std");
const wgpu = @import("wgpu");
const sdl3 = @import("sdl3");
const window_sdl3 = @import("../platform/window_sdl3.zig");
const device_mod = @import("device.zig");
const headless = @import("headless.zig");
const adapter_class = @import("adapter_class.zig");
const FramesAhead = @import("frames_ahead.zig").FramesAhead;
const submit = @import("submit.zig");

const expect = std.testing.expect;
const ms = std.time.ns_per_ms;

fn now() i96 {
    return std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
}

/// Work that keeps the card at it for as long as it is asked to.
const Work = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: wgpu.WGPUComputePipeline,
    buffer: wgpu.WGPUBuffer,
    group: wgpu.WGPUBindGroup,
    rounds: u32 = 1 << 14,

    const code =
        \\struct Work { rounds: u32, values: array<u32, 64> }
        \\@group(0) @binding(0) var<storage, read_write> work: Work;
        \\@compute @workgroup_size(64) fn main(@builtin(local_invocation_index) at: u32) {
        \\    var x = work.values[at] + at;
        \\    for (var round = 0u; round < work.rounds; round++) { x = (x ^ (x >> 7u)) * 1664525u + 1013904223u; }
        \\    work.values[at] = x;
        \\}
    ;

    fn init(gpu: *device_mod.GpuDevice) !Work {
        const wgsl = wgpu.WGPUShaderSourceWGSL{ .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL }, .code = .{ .data = code.ptr, .length = code.len } };
        const module = wgpu.wgpuDeviceCreateShaderModule(gpu.device, &.{ .nextInChain = @ptrCast(@constCast(&wgsl)), .label = .{ .data = "slow", .length = 4 } }) orelse return error.TestUnexpectedResult;
        defer wgpu.wgpuShaderModuleRelease(module);
        const pipeline = wgpu.wgpuDeviceCreateComputePipeline(gpu.device, &.{ .compute = .{ .module = module, .entryPoint = .{ .data = "main", .length = 4 } } }) orelse return error.TestUnexpectedResult;
        const size = 65 * 4;
        const buffer = wgpu.wgpuDeviceCreateBuffer(gpu.device, &.{ .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, .size = size }) orelse return error.TestUnexpectedResult;
        const layout = wgpu.wgpuComputePipelineGetBindGroupLayout(pipeline, 0);
        defer wgpu.wgpuBindGroupLayoutRelease(layout);
        const entry = wgpu.WGPUBindGroupEntry{ .binding = 0, .buffer = buffer, .size = size };
        const group = wgpu.wgpuDeviceCreateBindGroup(gpu.device, &.{ .layout = layout, .entryCount = 1, .entries = &entry }) orelse return error.TestUnexpectedResult;
        return .{ .device = gpu.device, .queue = gpu.queue, .pipeline = pipeline, .buffer = buffer, .group = group };
    }

    fn deinit(self: *Work) void {
        wgpu.wgpuBindGroupRelease(self.group);
        wgpu.wgpuBufferRelease(self.buffer);
        wgpu.wgpuComputePipelineRelease(self.pipeline);
    }

    fn send(self: *Work) void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.buffer, 0, &self.rounds, 4);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null);
        const pass = wgpu.wgpuCommandEncoderBeginComputePass(encoder, null);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        submit.submitEncoder(self.queue, encoder, "slow");
    }

    /// As many rounds as take about `wanted`.
    fn measure(self: *Work, wanted: i96) void {
        while (true) {
            const began = now();
            self.send();
            _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
            const took = now() - began;
            if (took < 150 * ms and self.rounds < 1 << 30) {
                self.rounds *= 2;
                continue;
            }
            self.rounds = @intCast(@min(std.math.maxInt(u32), @divTrunc(@as(i96, self.rounds) * wanted, took)));
            return;
        }
    }
};

/// Draws into the window's image, as every frame does last. ⚠ On Vulkan nothing else has the image
/// wait for the work before it, and the window would get the next one as if the card were free.
fn clear(gpu: *device_mod.GpuDevice, texture: wgpu.WGPUTexture) void {
    const view = wgpu.wgpuTextureCreateView(texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(gpu.device, null);
    const colour = wgpu.WGPURenderPassColorAttachment{ .view = view, .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED, .loadOp = wgpu.WGPULoadOp_Clear, .storeOp = wgpu.WGPUStoreOp_Store, .clearValue = .{ .a = 1 } };
    const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &.{ .colorAttachmentCount = 1, .colorAttachments = &colour });
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    gpu.submit(encoder);
}

/// The test's own count, so that it asks the same of a window that has none.
var drawn: std.atomic.Value(u32) = .init(0);

fn countDrawn(_: wgpu.WGPUQueueWorkDoneStatus, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    _ = drawn.fetchAdd(1, .release);
}

test "frames_ahead: an image is given back after a wait in vain, or in place of one shown after such a wait" {
    const ctx = try headless.sharedDevice();
    const a_wait = 1000 * ms;
    var elsewhere = FramesAhead.init(wgpu.WGPUBackendType_Vulkan);
    defer elsewhere.deinit();
    elsewhere.sending(ctx.queue);
    elsewhere.sending(ctx.queue);
    try expect(!elsewhere.cameTooSoon(ctx.device, a_wait));

    var ahead = FramesAhead.init(wgpu.WGPUBackendType_D3D12);
    defer ahead.deinit();
    const count = ahead.count orelse return error.OutOfMemory;
    try expect(!ahead.cameTooSoon(ctx.device, 0));
    count.sent = 1;
    try expect(!ahead.cameTooSoon(ctx.device, 0));
    count.sent = 2;
    try expect(ahead.cameTooSoon(ctx.device, a_wait));
    // wgpu got this one in time, so its count would be lost.
    try expect(!ahead.cameTooSoon(ctx.device, 500 * ms));
    // Done a moment after the wait: shown, and the next one with two on their way makes up for it, once.
    _ = count.done.fetchAdd(1, .release);
    try expect(!ahead.cameTooSoon(ctx.device, a_wait));
    try expect(!ahead.cameTooSoon(ctx.device, 0));
    count.sent = 3;
    try expect(ahead.cameTooSoon(ctx.device, 0));
    try expect(!ahead.cameTooSoon(ctx.device, 0));
    _ = count.done.fetchAdd(1, .release);
    // And the card tells it of the frames it has drawn.
    ahead.sending(ctx.queue);
    _ = wgpu.wgpuDevicePoll(ctx.device, @intFromBool(true), null);
    try expect(ahead.underWay(ctx.device) == 1);
}

test "frames_ahead: a window whose card needs over a second a frame has no more than two on their way, and answers meanwhile" {
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame frames ahead test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    // A hidden window gets no image there.
    if (gpu.wayland_surface) return error.SkipZigTest;
    const counts = adapter_class.current().backend == wgpu.WGPUBackendType_D3D12;
    try expect((gpu.frames_ahead.count != null) == counts);
    // On Vulkan as many as the window has images.
    const most: u32 = if (counts) FramesAhead.most else 4;
    var work = try Work.init(&gpu);
    defer work.deinit();
    work.measure(1400 * ms);
    defer _ = wgpu.wgpuDevicePoll(gpu.device, @intFromBool(true), null);

    // A card that keeps up is not late, and one that doesn't is.
    for (0..3) |_| if (gpu.currentTexture()) |image| {
        clear(&gpu, image.texture);
        gpu.present();
    };
    try expect(!gpu.late);
    _ = wgpu.wgpuDevicePoll(gpu.device, @intFromBool(true), null);

    drawn.store(0, .release);
    var sent: u32 = 0;
    var skipped: u32 = 0;
    var late: u32 = 0;
    for (0..8) |_| {
        const asked = now();
        const given = gpu.currentTexture();
        // A second for our own earlier work and one for the image, and some for a busy computer.
        try expect(now() - asked < 2900 * ms);
        late += @intFromBool(gpu.late);
        // What every host does with a frame that got no image.
        const image = given orelse {
            skipped += 1;
            gpu.resize(gpu.width, gpu.height);
            continue;
        };
        work.send();
        clear(&gpu, image.texture);
        _ = wgpu.wgpuQueueOnSubmittedWorkDone(gpu.queue, .{ .nextInChain = null, .mode = wgpu.WGPUCallbackMode_AllowSpontaneous, .callback = &countDrawn, .userdata1 = null, .userdata2 = null });
        gpu.present();
        sent += 1;
        _ = wgpu.wgpuDevicePoll(gpu.device, @intFromBool(false), null);
        const under_way = sent - drawn.load(.acquire);
        errdefer std.debug.print("frames ahead: {d} sent, {d} under way, {d} skipped\n", .{ sent, under_way, skipped });
        try expect(under_way <= most);
    }
    // It draws all the same, and a new size meanwhile is no fault.
    try expect(sent >= 3);
    // Elsewhere the wait can be another one: on X11 a driver may wait as it presents.
    if (counts) try expect(late >= 3);
    gpu.resize(80, 64);
    _ = wgpu.wgpuDevicePoll(gpu.device, @intFromBool(true), null);
    try expect(gpu.currentTexture() != null);
    gpu.present();
    std.debug.print("frames ahead: {d} sent and {d} skipped with a card that needs 1.4 s a frame\n", .{ sent, skipped });
}
