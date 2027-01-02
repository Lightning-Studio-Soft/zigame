//! **A device that compiles every shader with FXC**, for the tests that build
//! the renderer's pipelines on it: `d3d12_fxc_lit_tests.zig`,
//! `d3d12_fxc_surface_tests.zig`, `d3d12_fxc_water_tests.zig`,
//! `d3d12_fxc_fur_tests.zig` and `d3d12_fxc_frame_tests.zig`
//! (docs/RENDERING.md -> "Traps"). Each is a file of its own because WARP's
//! machines take over an hour for all of them, and a file is what they share out.
//!
//! On Direct3D 12 wgpu turns each WGSL entry
//! point into HLSL and hands it to a compiler when the pipeline is made; on a
//! machine without `dxcompiler.dll` that compiler is FXC (`d3dcompiler_47`),
//! which has bugs of its own: two `discard`s in a row in `pbr.wgsl` made it
//! answer "internal error: argument pulled into unrelated predicate", so the
//! main pipeline was never built and the uncaptured error took the process
//! down. Vulkan, Metal and DXC compile the same WGSL without a word, so only a
//! device made this way can tell.
//!
//! The device is each test's own: Direct3D 12 alone, FXC asked for by name
//! (whatever DLLs the machine has), a hardware adapter or else WARP, and it
//! keeps every error it raises (`Recorder`), so a shader FXC refuses is a
//! failure named after its build step rather than an aborted test binary.
//! Off Windows, or with no Direct3D 12 adapter, the test is skipped.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const passes = @import("passes.zig");
const software_surface = @import("software_surface.zig");
const world_renderer = @import("world_renderer.zig");
const forward = @import("forward_pipeline.zig");
const surface_layers = @import("../assets/surface_layers.zig");

const allocator = std.testing.allocator;
const max_polls: u32 = 100_000;

/// The device of one test and what counts its errors. Filled in where it
/// stands, because the device keeps the address of `recorder` and `guard` that of
/// `checker`.
pub const Rig = struct {
    recorder: Recorder,
    gpu: headless.HeadlessDevice,
    checker: Checker,
    guard: std.Io.Future(void),
    /// The adapter the process drew on before, and what its device was made on.
    before: adapter_class.Adapter,
    driver_before: software_surface.Driver,

    pub fn init(self: *Rig) !void {
        if (builtin.os.tag != .windows) return error.SkipZigTest;
        self.recorder = .{};
        self.gpu = openFxcDevice(&self.recorder) orelse {
            std.debug.print("no Direct3D 12 adapter; skipping\n", .{});
            return error.SkipZigTest;
        };
        self.checker = .{ .recorder = &self.recorder, .instance = self.gpu.instance };
        errdefer self.gpu.deinit();
        self.guard = try std.testing.io.concurrent(Checker.guard, .{&self.checker});
        // Of a driver with faults the renderer asks less (`misreads_rays`), and here every form has to compile,
        // whatever a test before this one drew on.
        self.before = adapter_class.current();
        self.driver_before = software_surface.driver.load(.acquire);
        adapter_class.madeOn(.{ .type = wgpu.WGPUAdapterType_Unknown, .backend = wgpu.WGPUBackendType_Undefined });
    }

    pub fn deinit(self: *Rig) void {
        self.guard.cancel(std.testing.io);
        adapter_class.note(self.before);
        software_surface.driver.store(self.driver_before, .release);
        self.gpu.deinit();
    }

    /// A renderer on the device; the caller ends it.
    pub fn start(self: *Rig, renderer: *world_renderer.WorldRenderer) void {
        self.checker.open("the renderer's own pipelines", .{});
        renderer.* = .init(allocator, self.gpu.device, self.gpu.queue);
        renderer.setInstance(self.gpu.instance);
        // Both kinds of a custom material at once, too.
        renderer.pipeline.sparing = false;
        self.checker.close();
    }

    /// A renderer that draws; the caller ends it. It is begun on the driver there is, as in a game, and not on one of no known kind like
    /// that of `start`: with some shaders Windows' software driver never ends a frame, and a renderer makes its first as it begins.
    pub fn draw(self: *Rig, renderer: *world_renderer.WorldRenderer) !void {
        var info: wgpu.WGPUAdapterInfo = .{};
        if (wgpu.wgpuAdapterGetInfo(self.gpu.adapter, &info) != wgpu.WGPUStatus_Success) return error.NoAdapterInfo;
        defer wgpu.wgpuAdapterInfoFreeMembers(info);
        adapter_class.madeOn(.{ .type = info.adapterType, .backend = info.backendType });
        self.start(renderer);
    }

    /// Fail unless every step so far compiled.
    pub fn finish(self: *const Rig, comptime what: []const u8) !void {
        std.debug.print("FXC: " ++ what ++ " in {d} build steps, {d} failed\n", .{ self.checker.steps, self.checker.failures });
        try std.testing.expectEqual(@as(usize, 0), self.checker.failures);
    }
};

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
        const text: []const u8 = if (message.data) |data| data[0..message.length] else "(no message)";
        if (gpu_errors.Aside.heard(text)) return;
        if (self.count.fetchAdd(1, .acq_rel) != 0) return;
        self.len = @min(text.len, self.text.len);
        @memcpy(self.text[0..self.len], text[0..self.len]);
    }
};

/// The most a build step may take. The longest known, all the decals, takes five
/// minutes on WARP, and on a slow night up to three times as long.
const most_minutes = 30;

/// Counts the build steps that raised an error, printing the first line of
/// what wgpu said and every line of it that names an error (FXC's own
/// warnings come before its error).
pub const Checker = struct {
    recorder: *Recorder,
    instance: wgpu.WGPUInstance,
    steps: usize = 0,
    failures: usize = 0,
    /// What the step is called, there before it begins.
    text: [512]u8 = undefined,
    len: usize = 0,
    /// The millisecond in which it began; 0 between two of them.
    began: std.atomic.Value(i64) = .init(0),

    pub fn open(self: *Checker, comptime what: []const u8, args: anytype) void {
        self.recorder.count.store(0, .release);
        self.len = if (std.fmt.bufPrint(&self.text, what, args)) |whole| whole.len else |_| self.text.len;
        self.began.store(now(), .release);
    }

    pub fn close(self: *Checker) void {
        wgpu.wgpuInstanceProcessEvents(self.instance);
        self.steps += 1;
        // What the first use of it costs whoever plays on such a machine.
        const took = now() - self.began.swap(0, .acq_rel);
        if (took >= 1000) std.debug.print("FXC: {s}: {d} ms\n", .{ self.name(), took });
        const errors = self.recorder.count.load(.acquire);
        if (errors == 0) return;
        self.failures += 1;
        std.debug.print("FXC: {s}: {d} error(s)\n", .{ self.name(), errors });
        var lines = std.mem.splitScalar(u8, self.recorder.text[0..self.recorder.len], '\n');
        var first = true;
        while (lines.next()) |line| {
            if (first or std.mem.indexOf(u8, line, "error") != null) std.debug.print("    {s}\n", .{line[0..@min(line.len, 400)]});
            first = false;
        }
    }

    pub fn name(self: *const Checker) []const u8 {
        return self.text[0..self.len];
    }

    /// Beside the test, until it is over. A compiler or a driver that hangs
    /// never gives a step back, and what a test has printed is seen once it has
    /// ended: so this ends the process, which says what it was at.
    fn guard(self: *Checker) void {
        while (true) {
            std.testing.io.sleep(.fromSeconds(1), .awake) catch return;
            const began = self.began.load(.acquire);
            if (began == 0 or now() - began < most_minutes * std.time.ms_per_min) continue;
            std.debug.panic("FXC: {s}: not done after {d} minutes, step {d}", .{ self.name(), most_minutes, self.steps + 1 });
        }
    }

    fn now() i64 {
        return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    }
};

/// A draw that asks for the layered pipelines of `layers` only: `prepare`
/// reads its variant and its layers, never its buffers.
pub fn layeredDraw(layers: surface_layers.LayerSet) forward.DrawCommand {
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
