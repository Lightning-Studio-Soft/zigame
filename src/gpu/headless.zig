//! Rendering without a window: a wgpu device with no surface (software adapter
//! allowed), a world rendered through `WorldRenderer` into an RGBA8 target, and
//! the readback of that target into CPU memory. `zigame screenshot` and the
//! `screenshot` op use it; the editor reuses `readback` on its live device.
//!
//! HUD text is part of the picture: `renderToPixels` takes an optional
//! `HudOverlay` and draws the world's `Label`s over the target before reading
//! it back, so the agent's own screenshots show what a player would see.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const device_mod = @import("device.zig");
const sdl3 = @import("sdl3");
const platform = @import("../platform/window_sdl3.zig");
const World = @import("../ecs/world.zig").World;
const gltf = @import("../assets/gltf.zig");
const world_renderer = @import("world_renderer.zig");
const bounced_light = @import("bounced_light.zig");
const hud_dvui = @import("hud_dvui.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const perf_mod = @import("../harness/perf.zig");
const passes = @import("passes.zig");
const path_job = @import("path_job.zig");
const path_tracer = @import("path_tracer.zig");
const pipeline_share = @import("pipeline_share.zig");

const WorldRenderer = world_renderer.WorldRenderer;
const ColorTarget = world_renderer.ColorTarget;
const adapter_class = @import("adapter_class.zig");
const driver_waits = @import("driver_waits.zig");
const log = @import("../util/log.zig").scoped(.headless);
const frame_past = @import("frame_past.zig");
const gpu_errors = @import("gpu_errors.zig");
const effects_bake = @import("effects_bake.zig");
const submit = @import("submit.zig");

/// Bytes-per-row alignment wgpu requires for texture→buffer copies.
pub const copy_row_alignment: u32 = 256;

pub const DeviceError = error{
    FailedToCreateInstance,
    NoGpuAdapter,
    FailedToGetDevice,
    /// `ZIGAME_ADAPTER` names no kind of adapter this build knows.
    UnknownAdapterChoice,
    /// `ZIGAME_CARD` says neither `own` nor `shared` (`adapter_class.Taken`).
    UnknownCard,
};

/// **Which adapter a headless device takes**: `ZIGAME_ADAPTER` (docs/TESTING.md
/// → "CI"). The backend is `ZIGAME_BACKEND`'s, as before.
pub const AdapterChoice = enum {
    /// Unset: a hardware adapter, else wgpu's fallback (software) one.
    any,
    /// Prefer the power-saving GPU for measurements on hybrid machines.
    low_power,
    /// `software`: wgpu's fallback adapter alone, Mesa's lavapipe on Vulkan and
    /// WARP on Direct3D 12, so a machine with a GPU renders as CI's runners do.
    software,

    /// The choice a value of `ZIGAME_ADAPTER` names; null for a value it does
    /// not know, which `init` refuses rather than reading it as unset.
    pub fn parse(value: ?[]const u8) ?AdapterChoice {
        const name = value orelse return .any;
        if (std.mem.eql(u8, name, "low-power")) return .low_power;
        if (std.mem.eql(u8, name, "software")) return .software;
        return null;
    }

    /// The `forceFallbackAdapter` answers to request an adapter with, in order.
    pub fn fallbacks(choice: AdapterChoice) []const bool {
        return switch (choice) {
            .any => &.{ false, true },
            .low_power => &.{false},
            .software => &.{true},
        };
    }
};

/// One request for an adapter.
pub const Ask = struct { backend: wgpu.WGPUBackendType, fallback: bool, low_power: bool = false };

/// **What `HeadlessDevice.init` asks wgpu for, in order**: the drivers the window asks for
/// (`device.adapterPreference`), so a picture is drawn by the one that draws the window. Asked
/// for "any", wgpu takes a card's OpenGL before Mesa's software Vulkan, and draws no 3D scene.
pub fn asks(choice: AdapterChoice, preference: device_mod.AdapterPreference, buffer: *[4]Ask) []const Ask {
    var count: usize = 0;
    for (choice.fallbacks()) |fallback| for (preference.slice()) |backend| {
        buffer[count] = .{ .backend = backend, .fallback = fallback, .low_power = choice == .low_power };
        count += 1;
    };
    return buffer[0..count];
}

fn adapterEnv() ?[]const u8 {
    const env = std.c.getenv("ZIGAME_ADAPTER") orelse return null;
    return std.mem.sliceTo(env, 0);
}

fn cardEnv() ?[]const u8 {
    const env = std.c.getenv("ZIGAME_CARD") orelse return null;
    return std.mem.sliceTo(env, 0);
}

/// A wgpu instance/adapter/device/queue with no surface.
pub const HeadlessDevice = struct {
    instance: wgpu.WGPUInstance,
    adapter: wgpu.WGPUAdapter,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Whether the adapter is a software one (wgpu's CPU type: lavapipe, WARP,
    /// llvmpipe), as CI's runners have.
    software: bool = false,
    /// Whether it draws the same draws to the same bytes every time. An Apple
    /// GPU doesn't (`reference_picture.expectExact`).
    repeats: bool = true,

    /// Pick an adapter (honouring `ZIGAME_BACKEND=vulkan|d3d12` like the windowed
    /// device, and `ZIGAME_ADAPTER`: `AdapterChoice`): a GPU, falling back to a
    /// software adapter when no hardware one answers.
    pub fn init() DeviceError!HeadlessDevice {
        const choice = AdapterChoice.parse(adapterEnv()) orelse return error.UnknownAdapterChoice;
        _ = adapter_class.take(adapter_class.Taken.parse(cardEnv()) orelse return error.UnknownCard);
        driver_waits.ask();
        const instance_desc = wgpu.WGPUInstanceDescriptor{
            .nextInChain = null,
            .requiredFeatureCount = 0,
            .requiredFeatures = null,
            .requiredLimits = null,
        };
        const instance = wgpu.wgpuCreateInstance(&instance_desc) orelse return error.FailedToCreateInstance;
        errdefer wgpu.wgpuInstanceRelease(instance);

        var ask_buffer: [4]Ask = undefined;
        const wanted = asks(choice, device_mod.adapterPreference(builtin.os.tag, device_mod.backendEnv()), &ask_buffer);
        const adapter = for (wanted) |ask| {
            if (requestAdapter(instance, ask)) |found| break found;
        } else return error.NoGpuAdapter;
        errdefer wgpu.wgpuAdapterRelease(adapter);

        var software = false;
        var repeats = true;
        var info: wgpu.WGPUAdapterInfo = .{};
        if (wgpu.wgpuAdapterGetInfo(adapter, &info) == wgpu.WGPUStatus_Success) {
            defer wgpu.wgpuAdapterInfoFreeMembers(info);
            software = info.adapterType == wgpu.WGPUAdapterType_CPU;
            repeats = info.backendType != wgpu.WGPUBackendType_Metal;
            adapter_class.madeOn(.{ .type = info.adapterType, .backend = info.backendType });
            log.info("adapter: {s} ({s}), backend {d}{s}", .{
                info.device.data[0..info.device.length],
                info.description.data[0..info.description.length],
                info.backendType,
                if (software) ", software" else "",
            });
            if (device_mod.backendWarning(info.backendType)) |words| log.warn("{s}", .{words});
        }

        const device = requestDevice(instance, adapter) orelse return error.FailedToGetDevice;
        const queue = wgpu.wgpuDeviceGetQueue(device);
        return .{ .instance = instance, .adapter = adapter, .device = device, .queue = queue, .software = software, .repeats = repeats };
    }

    pub fn deinit(self: *HeadlessDevice) void {
        wgpu.wgpuQueueRelease(self.queue);
        wgpu.wgpuDeviceRelease(self.device);
        wgpu.wgpuAdapterRelease(self.adapter);
        wgpu.wgpuInstanceRelease(self.instance);
        self.* = undefined;
    }
};

/// **The GPU a host renders on, as a bench baseline's header records it**
/// (docs/TESTING.md): the adapter's name, and its
/// driver as wgpu describes it behind the backend's name
/// (`Vulkan: 581.57`). Written into the caller's buffers; empty strings when
/// wgpu cannot say.
pub const AdapterDescription = struct {
    name: []const u8,
    driver: []const u8,
};

/// See `AdapterDescription`.
pub fn describeAdapter(adapter: wgpu.WGPUAdapter, name_buffer: []u8, driver_buffer: []u8) AdapterDescription {
    var info: wgpu.WGPUAdapterInfo = .{};
    if (wgpu.wgpuAdapterGetInfo(adapter, &info) != wgpu.WGPUStatus_Success) return .{ .name = "", .driver = "" };
    defer wgpu.wgpuAdapterInfoFreeMembers(info);
    const device_name = stringView(info.device);
    const description = stringView(info.description);
    const name_length = @min(device_name.len, name_buffer.len);
    @memcpy(name_buffer[0..name_length], device_name[0..name_length]);
    const driver = std.fmt.bufPrint(driver_buffer, "{s}: {s}", .{ backendName(info.backendType), description }) catch driver_buffer[0..0];
    return .{ .name = name_buffer[0..name_length], .driver = driver };
}

/// A wgpu string view as a slice: empty for null, NUL-terminated for
/// `WGPU_STRLEN`.
fn stringView(view: wgpu.WGPUStringView) []const u8 {
    if (view.length == 0 or view.data == null) return "";
    if (view.length == std.math.maxInt(usize)) return std.mem.span(view.data);
    return view.data[0..view.length];
}

fn backendName(backend: wgpu.WGPUBackendType) []const u8 {
    return switch (backend) {
        wgpu.WGPUBackendType_Vulkan => "Vulkan",
        wgpu.WGPUBackendType_D3D12 => "D3D12",
        wgpu.WGPUBackendType_D3D11 => "D3D11",
        wgpu.WGPUBackendType_Metal => "Metal",
        wgpu.WGPUBackendType_OpenGL => "OpenGL",
        wgpu.WGPUBackendType_OpenGLES => "OpenGLES",
        wgpu.WGPUBackendType_WebGPU => "WebGPU",
        else => "unknown backend",
    };
}

/// **What wgpu-native is still holding, per registry** — the only instrument
/// that sees a GPU object nothing else can.
///
/// `wgpuGenerateReport` walks the instance's own registries and answers how
/// many objects of each kind are alive. That matters because a
/// `wgpuTextureDestroy` without the matching `wgpuTextureRelease` frees the
/// texture's memory and keeps the OBJECT: dvui's maps are clean, every
/// allocator's leak check is clean, and the count here climbs. 549 of them —
/// three per `WorldRenderer`, a 2048x2048 cascade map and a 512x512x48 cube
/// array among them — is what took `zig build test:all` down with
/// *"wgpuDeviceCreateTexture, label = 'dvui_target': Not enough memory left"*
/// (docs/TESTING.md).
///
/// Reading it allocates nothing, polls nothing and submits nothing, so it
/// cannot change what it measures. Every `HeadlessDevice` has its OWN
/// instance, so ask the instance the resources were made on — the shared one
/// for anything built on `sharedDevice`.
pub const Census = struct {
    devices: usize,
    textures: usize,
    texture_views: usize,
    buffers: usize,
    bind_groups: usize,
    render_pipelines: usize,
    /// Render pipelines and shader modules leave out what `pipeline_share`
    /// keeps that no caller holds, so a test counts what its code holds, as
    /// it would on a device without the share.
    shader_modules: usize,
    /// Command encoders and the command buffers they finish into: wgpu-native
    /// keeps both in one registry, and each handle is the caller's to release
    /// after the submit. A frame that forgets costs two objects a frame, for
    /// good (`gpu/submit.zig`).
    command_buffers: usize,
};

/// The live-object census of `instance`. See `Census`.
pub fn census(instance: wgpu.WGPUInstance) Census {
    var report: wgpu.WGPUGlobalReport = .{};
    wgpu.wgpuGenerateReport(instance, &report);
    const hub = report.hub;
    const idle = pipeline_share.countsOn(instance).idle;
    return .{
        .devices = hub.devices.numAllocated,
        .textures = hub.textures.numAllocated,
        .texture_views = hub.textureViews.numAllocated,
        .buffers = hub.buffers.numAllocated,
        .bind_groups = hub.bindGroups.numAllocated,
        .render_pipelines = hub.renderPipelines.numAllocated -| idle.get(.render_pipeline),
        .shader_modules = hub.shaderModules.numAllocated -| idle.get(.shader_module),
        .command_buffers = hub.commandBuffers.numAllocated,
    };
}

/// **Did that cycle of GPU work give the device back?** — the bracket every
/// "N cycles leak nothing" test wants.
///
/// `take` a census, run the work, then `expectFlat`: any registry that grew is
/// printed with both numbers and the test fails. It is a type rather than two
/// lines at each call site because the useful failure message is six numbers
/// and the name of the work, and a leak found by the wrong test is exactly the
/// bill this whole arrangement exists to avoid paying
/// (docs/TESTING.md).
///
/// ⚠ **Warm up first.** Anything a process builds ONCE — a shader module, a
/// font atlas, a pipeline — grows on the first cycle and never again, and that
/// growth is not a leak. Run one whole cycle, then `take`.
pub const CensusGuard = struct {
    instance: wgpu.WGPUInstance,
    before: Census,

    /// Snapshot `instance` now.
    pub fn take(instance: wgpu.WGPUInstance) CensusGuard {
        return .{ .instance = instance, .before = census(instance) };
    }

    /// Fail unless every registry is where `take` found it. `what` names the
    /// work that just ran, because whoever reads the failure did not write it.
    ///
    /// A PASS prints its numbers too (`"… 4 textures, 6 views, 12 buffers,
    /// flat"`), the way `chrome_tests`' cycles of the harness do: "flat" with the
    /// counts beside it is evidence, "flat" on its own is a claim.
    pub fn expectFlat(self: CensusGuard, what: []const u8) !void {
        const after = census(self.instance);
        const Lane = struct { name: []const u8, was: usize, now: usize };
        const lanes = [_]Lane{
            .{ .name = "textures", .was = self.before.textures, .now = after.textures },
            .{ .name = "texture views", .was = self.before.texture_views, .now = after.texture_views },
            .{ .name = "buffers", .was = self.before.buffers, .now = after.buffers },
            .{ .name = "bind groups", .was = self.before.bind_groups, .now = after.bind_groups },
            .{ .name = "render pipelines", .was = self.before.render_pipelines, .now = after.render_pipelines },
            .{ .name = "shader modules", .was = self.before.shader_modules, .now = after.shader_modules },
            .{ .name = "command buffers", .was = self.before.command_buffers, .now = after.command_buffers },
        };
        var grew = false;
        for (lanes) |lane| {
            if (lane.now <= lane.was) continue;
            grew = true;
            std.debug.print(
                "{s}: {d} live {s}, was {d} (+{d})\n",
                .{ what, lane.now, lane.name, lane.was, lane.now - lane.was },
            );
        }
        if (grew) return error.GpuObjectsLeaked;
        std.debug.print(
            "{s}: {d} textures, {d} views, {d} buffers, {d} pipelines, {d} command buffers, flat\n",
            .{ what, after.textures, after.texture_views, after.buffers, after.render_pipelines, after.command_buffers },
        );
    }
};

/// The one headless device a whole test binary shares.
///
/// Every `HeadlessDevice.init` is a real driver-level Vulkan/D3D device, and a
/// suite that opens and closes dozens of them in one process crashes **inside
/// the vendor DLL** (`nvoglv64.dll`, from `wgpuAdapterRequestDevice`) long
/// before any of the engine's own code runs. So the render tests take one
/// device, keep it for the life of the process, and never release it — there is
/// nothing to release it for, the process is about to exit, and the allocator's
/// leak check never sees a wgpu handle.
///
/// Returns `error.SkipZigTest` on a machine with no adapter, the same courtesy
/// every render test already extends to a runner without a GPU, unless the run
/// named its adapter (`ZIGAME_ADAPTER`, as CI's software-GPU jobs do): then a
/// missing one fails every test that asks, so a runner whose driver did not
/// install can't pass by skipping them all.
var shared_device: ?HeadlessDevice = null;
var shared_device_error: ?DeviceError = null;

/// The shared device, or `error.SkipZigTest`. Test-only: a host with a real
/// frame loop owns its device explicitly.
pub fn sharedDevice() !*HeadlessDevice {
    if (shared_device) |*device| return device;
    const asked = adapterEnv();
    if (shared_device_error) |err| return if (asked != null or err == error.UnknownCard) err else error.SkipZigTest;
    pinSdlVideo();
    shared_device = HeadlessDevice.init() catch |err| {
        shared_device_error = err;
        if (err == error.UnknownCard) {
            std.debug.print("ZIGAME_CARD={s} is neither own nor shared: no test draws\n", .{cardEnv().?});
            return err;
        }
        if (asked) |name| {
            std.debug.print("no headless adapter for ZIGAME_ADAPTER={s} ({s}): every GPU test fails\n", .{ name, @errorName(err) });
            return err;
        }
        std.debug.print("no headless GPU ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    // Every renderer a test builds on it compiles only what no earlier
    // one did (docs/RENDERING.md -> "Pipelines made once a device").
    try pipeline_share.enable(shared_device.?.device, shared_device.?.instance);
    return &shared_device.?;
}

var sdl_video_pinned = false;

/// **SDL's video subsystem, held for the life of the test binary** — the same
/// rule as the device above, for the other process-lifetime resource a GPU test
/// touches.
///
/// `hud_dvui.HudOverlay.create` takes `sdl3.init(.{ .video = true })` and
/// `destroy` gives it back, and SDL **refcounts** subsystems. In a test binary
/// that count therefore returns to ZERO between tests: SDL tears the whole
/// video subsystem down and builds it again, hundreds of times over one run.
/// On Windows that teardown races SDL's own device-hotplug thread —
/// `zig build test:all` died with *"Illegal instruction"* inside
/// `SDL_GetKeyboardIndex`, called from `WIN_CheckKeyboardAndMouseHotplug` on
/// `DeviceHotplugThread`, between two innocent tests (2026-09-06, measured at
/// HEAD before any of this stream's changes). It is the device-per-test defect
/// wearing SDL's clothes, and it takes a DIFFERENT test down each run.
///
/// So the first shared device takes one video reference and never gives it
/// back: the refcount never reaches zero, nothing is torn down mid-run, and
/// every `HudOverlay`'s own init/quit pair goes on working unchanged. A machine
/// with no display simply fails the init and is left alone — the overlay's own
/// `catch` already covers that case (the screenshot then has no HUD on it).
fn pinSdlVideo() void {
    if (sdl_video_pinned) return;
    sdl_video_pinned = true;
    platform.startSdl(.{ .video = true }) catch |err| {
        log.info("SDL video not available ({s}); nothing to pin", .{@errorName(err)});
    };
}

const max_polls: u32 = 100_000;

fn requestAdapter(instance: wgpu.WGPUInstance, ask: Ask) wgpu.WGPUAdapter {
    var adapter: wgpu.WGPUAdapter = null;
    var settled = false;
    const options = wgpu.WGPURequestAdapterOptions{
        .nextInChain = null,
        .compatibleSurface = null,
        .powerPreference = if (ask.low_power) wgpu.WGPUPowerPreference_LowPower else wgpu.WGPUPowerPreference_HighPerformance,
        .backendType = ask.backend,
        .forceFallbackAdapter = @intFromBool(ask.fallback),
    };
    const Reply = struct { adapter: *wgpu.WGPUAdapter, settled: *bool };
    var reply = Reply{ .adapter = &adapter, .settled = &settled };
    _ = wgpu.wgpuInstanceRequestAdapter(instance, &options, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(status: wgpu.WGPURequestAdapterStatus, received: wgpu.WGPUAdapter, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                if (status == wgpu.WGPURequestAdapterStatus_Success) out.adapter.* = received;
                out.settled.* = true;
            }
        }.cb,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!settled and polls < max_polls) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return adapter;
}

fn requestDevice(instance: wgpu.WGPUInstance, adapter: wgpu.WGPUAdapter) wgpu.WGPUDevice {
    var device: wgpu.WGPUDevice = null;
    var settled = false;
    const features = passes.Features.of(adapter);
    const desc = wgpu.WGPUDeviceDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "zigame_headless", .length = 15 },
        .requiredFeatureCount = features.len,
        .requiredFeatures = features.ptr(),
        .requiredLimits = null,
        .defaultQueue = .{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "default", .length = 7 } },
        // A GPU error no scope catches is logged and its work dropped, never
        // an abort (`gpu_errors.zig`): `zigame mcp` and `screenshot` keep going.
        .deviceLostCallbackInfo = gpu_errors.deviceLostCallbackInfo(),
        .uncapturedErrorCallbackInfo = gpu_errors.uncapturedErrorCallbackInfo(),
    };
    const Reply = struct { device: *wgpu.WGPUDevice, settled: *bool };
    var reply = Reply{ .device = &device, .settled = &settled };
    _ = wgpu.wgpuAdapterRequestDevice(adapter, &desc, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                if (status == wgpu.WGPURequestDeviceStatus_Success) out.device.* = received;
                out.settled.* = true;
            }
        }.cb,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!settled and polls < max_polls) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return device;
}

/// What a readback can fail with. `DeviceLost`: the device is gone, and every
/// later readback says so at once, never waiting on work that cannot run.
/// `CopyDropped`: a GPU error since the last submit dropped the copy (the next
/// frame draws), so the buffer holds nothing of `target`.
pub const ReadbackError = error{ BufferCreate, MapFailed, OutOfMemory, DeviceLost, CopyDropped };

/// Copy a rendered `target` into tightly packed RGBA8 bytes (rows top to bottom).
/// Blocks until the GPU has finished the copy. Caller owns the result.
pub fn readback(allocator: std.mem.Allocator, instance: wgpu.WGPUInstance, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, target: *const ColorTarget) ReadbackError![]u8 {
    return readbackTexture(allocator, instance, device, queue, target.texture, target.width, target.height, 4);
}

/// The same of any texture, `pixel_bytes` a pixel.
pub fn readbackTexture(allocator: std.mem.Allocator, instance: wgpu.WGPUInstance, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, width: u32, height: u32, pixel_bytes: u32) ReadbackError![]u8 {
    if (gpu_errors.deviceLost()) return error.DeviceLost;
    const row_bytes: u32 = width * pixel_bytes;
    const padded_row: u32 = (row_bytes + copy_row_alignment - 1) / copy_row_alignment * copy_row_alignment;
    const buffer_size: u64 = @as(u64, padded_row) * height;

    const buffer_desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "readback", .length = 8 },
        .usage = wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst,
        .size = buffer_size,
        .mappedAtCreation = @intFromBool(false),
    };
    const buffer = wgpu.wgpuDeviceCreateBuffer(device, &buffer_desc) orelse return error.BufferCreate;
    defer wgpu.wgpuBufferRelease(buffer);

    const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "readback", .length = 8 } };
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &encoder_desc);
    const source = wgpu.WGPUTexelCopyTextureInfo{
        .texture = texture,
        .mipLevel = 0,
        .origin = .{ .x = 0, .y = 0, .z = 0 },
        .aspect = wgpu.WGPUTextureAspect_All,
    };
    const destination = wgpu.WGPUTexelCopyBufferInfo{
        .layout = .{ .offset = 0, .bytesPerRow = padded_row, .rowsPerImage = height },
        .buffer = buffer,
    };
    const extent = wgpu.WGPUExtent3D{ .width = width, .height = height, .depthOrArrayLayers = 1 };
    wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &source, &destination, &extent);
    if (!submit.submitEncoderChecked(queue, encoder, "readback")) {
        return if (gpu_errors.deviceLost()) error.DeviceLost else error.CopyDropped;
    }

    // Map and wait: the callback fires from ProcessEvents once the copy is done.
    const MapState = enum(u8) { pending, ok, failed };
    var state: MapState = .pending;
    _ = wgpu.wgpuBufferMapAsync(buffer, wgpu.WGPUMapMode_Read, 0, @intCast(buffer_size), .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(status: wgpu.WGPUMapAsyncStatus, message: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *MapState = @ptrCast(@alignCast(userdata1));
                if (status == wgpu.WGPUMapAsyncStatus_Success) {
                    out.* = .ok;
                } else {
                    log.err("buffer map failed ({d}): {s}", .{ status, message.data[0..message.length] });
                    out.* = .failed;
                }
            }
        }.cb,
        .userdata1 = @ptrCast(&state),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (state == .pending and polls < max_polls) : (polls += 1) {
        _ = wgpu.wgpuDevicePoll(device, @intFromBool(true), null);
        wgpu.wgpuInstanceProcessEvents(instance);
    }
    if (state != .ok) return error.MapFailed;

    const mapped = wgpu.wgpuBufferGetConstMappedRange(buffer, 0, @intCast(buffer_size)) orelse return error.MapFailed;
    defer wgpu.wgpuBufferUnmap(buffer);
    const bytes: [*]const u8 = @ptrCast(mapped);
    const pixels = try allocator.alloc(u8, @as(usize, row_bytes) * height);
    var row: usize = 0;
    while (row < height) : (row += 1) {
        @memcpy(pixels[row * row_bytes ..][0..row_bytes], bytes[row * padded_row ..][0..row_bytes]);
    }
    return pixels;
}

/// `CardRefused`: a GPU error took work out of the picture, and again when it was drawn
/// once more (docs/RENDERING.md → "GPU errors").
pub const RenderError = error{ TextureCreate, RenderFailed, CardRefused } || ReadbackError;

/// Render `world` from `camera` at `width × height`, draw its HUD over the
/// result when an overlay is given, and read the pixels back (RGBA8, tightly
/// packed). Caller owns the result.
pub fn renderToPixels(
    allocator: std.mem.Allocator,
    renderer: *WorldRenderer,
    instance: wgpu.WGPUInstance,
    world: *const World,
    camera: camera_mod.Camera,
    width: u32,
    height: u32,
    time: f32,
    overlay: ?*hud_dvui.HudOverlay,
) RenderError![]u8 {
    return renderToPixelsWithSettings(allocator, renderer, instance, world, camera, width, height, time, overlay, .{});
}

/// Render a world with explicit project defaults; no settings remain in renderer state.
pub fn renderToPixelsWithSettings(
    allocator: std.mem.Allocator,
    renderer: *WorldRenderer,
    instance: wgpu.WGPUInstance,
    world: *const World,
    camera: camera_mod.Camera,
    width: u32,
    height: u32,
    time: f32,
    overlay: ?*hud_dvui.HudOverlay,
    settings: @import("../project/rendering_settings.zig").Settings,
) RenderError![]u8 {
    return renderWithScreens(allocator, renderer, instance, world, camera, width, height, time, overlay, null, settings);
}

/// Render a session including its authored UI scene or shown screen stack.
pub fn renderSessionToPixels(
    allocator: std.mem.Allocator,
    renderer: *WorldRenderer,
    instance: wgpu.WGPUInstance,
    session: *ops_mod.Session,
    camera: camera_mod.Camera,
    width: u32,
    height: u32,
    overlay: ?*hud_dvui.HudOverlay,
) RenderError![]u8 {
    var settings: @import("../project/rendering_settings.zig").Settings = session.project.manifest().rendering orelse .{};
    renderer.assets.showPhotos(&session.photos.album);
    const player = session.picture == .player;
    const screens = !player or session.photos.pending.?.screens;
    if (player) {
        // Rebuild the full-sized image, regardless of dynamic resolution
        // or how much history the window had when the shutter was pressed.
        settings.resolution = .{ .sharpness = if (settings.resolution) |chosen| chosen.sharpness else 0.5 };
    }
    const was_film = renderer.film;
    const last_film = renderer.film_number;
    renderer.film = session.picture == .film or player;
    // The shadows of one photo are no film's, nor another photo's.
    renderer.film_number = if (player) std.math.maxInt(u64) - @as(u64, renderer.bounced.photos) else session.film;
    defer {
        renderer.film = was_film;
        renderer.film_number = last_film;
    }
    return renderWithScreens(allocator, renderer, instance, &session.world, camera, width, height, session.sceneClock(), if (screens) overlay else null, session, if (session.picture == .photo) settings.forPhoto() else settings);
}

fn renderWithScreens(
    allocator: std.mem.Allocator,
    renderer: *WorldRenderer,
    instance: wgpu.WGPUInstance,
    world: *const World,
    camera: camera_mod.Camera,
    width: u32,
    height: u32,
    time: f32,
    overlay: ?*hud_dvui.HudOverlay,
    session: ?*ops_mod.Session,
    settings: @import("../project/rendering_settings.zig").Settings,
) RenderError![]u8 {
    // A readback is a screenshot: every asset is resolved before this frame,
    // even on a renderer that loads in the background (the editor's preview
    // answering the agent's `screenshot`) — a picture never depends on how
    // fast a file loaded (docs/ASSETS.md -> "Loading in the background").
    const loading = renderer.assets.resolveEverything();
    defer renderer.assets.restoreLoading(loading);
    // A view of what the picture costs in its place, when one was asked for.
    var view: ?@import("frame_view_reading.zig").Shot = null;
    if (session) |active| if (active.render_view != .none) {
        view = .begin(renderer, active.render_view);
    };
    defer if (view) |*shot| shot.end();
    // The same promise for the occluder fade (docs/RENDERING.md -> "Fading
    // what is in the way"): every fade where it is going, never halfway, and
    // the live preview's easing left exactly as it was.
    const was_readback = renderer.readback;
    renderer.readback = true;
    defer renderer.readback = was_readback;
    const was_traced = renderer.path_traced;
    var part: path_tracer.Part = .whole;
    if (session) |active| if (active.render_path_traced) |wanted| {
        part = switch (active.render_path_part) {
            inline else => |same| @field(path_tracer.Part, @tagName(same)),
        };
        renderer.path_traced = .{ .samples = wanted.samples, .part = part };
    };
    defer renderer.path_traced = was_traced;
    // The last render of a picture made a little at a time draws what the first one did.
    var shown: struct { world: *const World, camera: camera_mod.Camera, time: f32 } = .{ .world = world, .camera = camera, .time = time };
    var then: ?World = null;
    defer if (then) |*copy| copy.deinit();
    defer if (part == .end) renderer.bounced.dropJob();
    if (part == .end) {
        const job = renderer.bounced.job orelse {
            log.err("render failed: no path-traced picture was started", .{});
            return error.RenderFailed;
        };
        const moment = &job.moment.?;
        shown = .{ .camera = moment.camera(), .time = moment.time, .world = moment.worldThen(allocator, world, &then) catch |err| {
            log.err("render failed: the world as it was can't be made again ({s})", .{@errorName(err)});
            return error.RenderFailed;
        } };
    }
    const still: Still = .{
        .allocator = allocator,
        .renderer = renderer,
        .instance = instance,
        .world = shown.world,
        .camera = shown.camera,
        .time = shown.time,
        .width = width,
        .height = height,
        .overlay = overlay,
        .session = session,
        .settings = settings,
        .view = if (view) |*shot| shot else null,
        .part = part,
        .photo = session != null and session.?.picture == .player,
    };
    // No later frame makes good what a GPU error takes out of a still, as it does in
    // a window: it is drawn once more, or there is none. Not even black is one.
    for (0..2) |_| {
        // In a window the effects the card had no room for wait before they ask again.
        renderer.effect_draw.rest = 0;
        const missing = gpu_errors.unmadeSubmits();
        const answer = still.draw();
        if (gpu_errors.unmadeSubmits() == missing) return answer;
        allocator.free(answer catch &.{});
        if (gpu_errors.deviceLost()) return error.DeviceLost;
        // What the next one would go on from was drawn with a part missing. A photo starts
        // afresh itself, and gave the renderer back to the window, which goes on from its own.
        if (!still.photo) frame_past.startAfresh(renderer);
    }
    return error.CardRefused;
}

/// A still and all it is drawn with: `renderWithScreens` sets the rest.
const Still = struct {
    allocator: std.mem.Allocator,
    renderer: *WorldRenderer,
    instance: wgpu.WGPUInstance,
    world: *const World,
    camera: camera_mod.Camera,
    time: f32,
    width: u32,
    height: u32,
    overlay: ?*hud_dvui.HudOverlay,
    session: ?*ops_mod.Session,
    settings: @import("../project/rendering_settings.zig").Settings,
    view: ?*@import("frame_view_reading.zig").Shot,
    part: path_tracer.Part,
    /// One that a game takes of itself: of up to 32 samples, each drawn onto those before it.
    photo: bool,

    /// Draw it and read it back. Moves nothing on: the same moment as often as it is called.
    fn draw(self: *const Still) RenderError![]u8 {
        const allocator = self.allocator;
        const renderer = self.renderer;
        var target = try ColorTarget.create(renderer.device, self.width, self.height);
        defer target.deinit();
        const missing = gpu_errors.unmadeSubmits();
        if (self.photo) {
            _ = frame_past.choose(renderer, true);
            frame_past.startAfresh(renderer);
            renderer.sampling_photo = true;
            bounced_light.beginPhoto(renderer, self.world, self.camera.position());
        }
        defer if (self.photo) {
            bounced_light.endPhoto(renderer);
            renderer.sampling_photo = false;
            _ = frame_past.choose(renderer, false);
        };
        // Keep the scene clock and camera still. Jitter and fur advance with
        // view_frame. Only the last sample needs an overlay and a GPU readback.
        const samples: usize = if (self.photo) 32 else 1;
        const budget = if (self.photo) @import("../ops/photo_ops.zig").sampleBudgetMs(self.session.?) else null;
        const start = if (budget != null) std.Io.Timestamp.now(self.session.?.io, .awake).toMilliseconds() else 0;
        for (1..samples + 1) |count| {
            renderer.renderWithSettings(self.world, self.camera, &target, self.time, self.settings) catch |err| {
                log.err("render failed: {s}", .{@errorName(err)});
                return error.RenderFailed;
            };
            // All that follow would be drawn onto what this one lacks.
            if (count < samples and gpu_errors.unmadeSubmits() != missing) return error.CardRefused;
            // Every pass has already resolved the whole image, with its own
            // history weight. Measure completed GPU work, not submission time.
            // After eight, start another pair only if it is likely to fit.
            if (budget) |ms| {
                if (count < 8 or count == samples or count % 2 != 0) continue;
                _ = wgpu.wgpuDevicePoll(renderer.device, 1, null);
                const elapsed = std.Io.Timestamp.now(self.session.?.io, .awake).toMilliseconds() - start;
                const done: i64 = @intCast(count);
                if (elapsed * (done + 2) >= @as(i64, ms) * done) break;
            }
        }
        // Nothing to see yet.
        if (self.part == .start) return allocator.alloc(u8, 0);
        if (self.view) |shot| {
            const seen = try shot.read(allocator, self.instance, self.world, self.camera, &target, self.time, self.settings);
            if (self.session.?.render_view_seen) |out| out.* = seen;
        } else if (self.overlay) |live| {
            // Before the readback, so the PNG carries the HUD.
            if (self.session) |active| {
                @import("screen_overlay.zig").drawKept(active, live, renderer, target.view, self.width, self.height);
            } else live.drawWorld(self.world, target.view, self.width, self.height);
        }
        return readback(allocator, self.instance, renderer.device, renderer.queue, &target);
    }
};

/// Go on for about `nanoseconds` with the path-traced picture `renderer` has started.
/// True once its last render can show it. Everything a renderer behind
/// `ops_mod.Renderer.VTable.followPaths` does.
pub fn followPaths(renderer: *WorldRenderer, nanoseconds: u64) !bool {
    const job = renderer.bounced.job orelse return error.NoPictureStarted;
    errdefer renderer.bounced.dropJob();
    return job.follow(nanoseconds);
}

comptime {
    // What an editor is asked for fits what it can make.
    std.debug.assert(api.PathTraced.most_pixels_in_editor <= path_job.most_pixels);
}

/// **What `camera = editor` renders on a host with no editor**: the view the
/// editor's preview OPENS on for this world, since there is no live fly camera
/// to ask.
///
/// - A 3-D scene (a perspective camera, or none at all): the editor's default
///   vantage, `EntityCamera.fallback()`.
/// - A 2D scene — its active `Camera` is orthographic: the game camera's
///   position, direction, up and orthographic size, in orthographic, with the
///   editor's own clip range. That is exactly what `FlyCamera.adoptProjection`
///   gives the preview on its first frame, so `zigame screenshot --camera
///   editor`, the `screenshot` tool and `probe_pixels` picture a top-down game
///   the way the editor shows it, not as a perspective fly view from (4.2, 3.0,
///   5.2) with the horizon across the top (`headless_editor_camera_tests.zig`
///   pins both against the fly camera).
pub fn editorCamera(world: *const World) world_renderer.EntityCamera {
    var opening = world_renderer.EntityCamera.fallback();
    const game = world_renderer.gameCamera(world);
    if (game.mode != .orthographic) return opening;
    opening.mode = .orthographic;
    opening.pos = game.pos;
    opening.forward = game.forward;
    opening.up = game.up;
    opening.ortho_size = game.ortho_size;
    return opening;
}

/// **A saved camera view as the renderer's camera.** The editor's field of
/// view (55°) and depth range, and the pose's own `up` — perpendicular to its
/// direction, so a straight-down view (a top-down project's) is a picture and
/// not sixteen NaNs.
pub fn poseCamera(pose: api.CameraPose) world_renderer.EntityCamera {
    const math = @import("../math/vec.zig");
    return .{
        .pos = math.vec3(pose.position[0], pose.position[1], pose.position[2]),
        .forward = math.vec3(pose.forward[0], pose.forward[1], pose.forward[2]),
        .up = math.vec3(pose.up[0], pose.up[1], pose.up[2]),
        .fov_y = math.toRadians(55.0),
        .near = world_renderer.z_near,
        .far = world_renderer.z_far,
        .mode = if (pose.orthographic) .orthographic else .perspective,
        .ortho_size = pose.ortho_size,
    };
}

/// The `Session` screenshot backend for hosts without a window (`zigame
/// screenshot`, `zigame mcp`): a headless device plus a `WorldRenderer`. The
/// `editor` camera choice is `editorCamera`: the view the editor opens on,
/// since there is no live fly camera.
pub const SessionRenderer = struct {
    device: HeadlessDevice,
    world: WorldRenderer,
    /// The HUD layer, or null on a machine that could not give dvui a window
    /// (no display): the screenshot then simply has no text on it.
    overlay: ?*hud_dvui.HudOverlay,
    /// Whether `deinit` releases `device`. False for a renderer built on a
    /// device somebody else owns (`initOn`).
    owns_device: bool = false,
    /// The debug-draw layers a `screenshot` asks for, built for its camera.
    /// Empty and never installed otherwise.
    debug: @import("debug_overlay.zig").DebugOverlay,
    /// The offscreen target `bench --render` draws every frame into, kept
    /// between frames (and remade when the size changes) so a measured frame
    /// is the render, not a texture allocation.
    frame_target: ?ColorTarget = null,

    /// `asset_root` is the project's absolute root, so `assets/...` references
    /// in the world can load.
    pub fn init(allocator: std.mem.Allocator, asset_root: []const u8) DeviceError!SessionRenderer {
        const device = try HeadlessDevice.init();
        var made = build(allocator, device, asset_root);
        made.owns_device = true;
        return made;
    }

    /// `init` on a device somebody else owns — the test suite's shared one
    /// (`sharedDevice`), which must outlive every renderer built on it and is
    /// never released. `deinit` then leaves the device alone.
    pub fn initOn(allocator: std.mem.Allocator, device: *const HeadlessDevice, asset_root: []const u8) DeviceError!SessionRenderer {
        return build(allocator, device.*, asset_root);
    }

    fn build(allocator: std.mem.Allocator, device: HeadlessDevice, asset_root: []const u8) SessionRenderer {
        var world = WorldRenderer.init(allocator, device.device, device.queue);
        world.setAssetRoot(asset_root);
        // A custom material's compile errors are waited for, not assumed.
        world.setInstance(device.instance);
        // Heap-allocated, so the pointer survives this struct being returned
        // by value (`dvui.Window` holds pointers into the overlay).
        const overlay = hud_dvui.HudOverlay.create(
            allocator,
            device.device,
            device.queue,
            world_renderer.target_format,
            true,
        ) catch null;
        return .{ .device = device, .world = world, .overlay = overlay, .debug = .init(allocator) };
    }

    pub fn deinit(self: *SessionRenderer) void {
        if (self.frame_target) |*target| target.deinit();
        self.frame_target = null;
        if (self.overlay) |live| live.destroy();
        self.overlay = null;
        self.debug.deinit();
        self.world.deinit();
        if (self.owns_device) self.device.deinit();
    }

    /// The backend to hand to `Session.setRenderer`. Valid while `self` stays put.
    pub fn renderer(self: *SessionRenderer) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession, .invalidateAsset = invalidateAsset, .expectAsset = expectAsset, .renderPose = renderPose, .renderFrame = renderFrame, .bakeFlow = bakeFlow, .describeFrame = describeFrame, .describeMemory = describeMemory, .compileNs = compileNs, .followPaths = follow };

    fn follow(ctx: *anyopaque, nanoseconds: u64) anyerror!bool {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        return followPaths(&self.world, nanoseconds);
    }

    /// `zigame effect <project> bake` (docs/EFFECTS.md → "Baking a sheet").
    fn bakeFlow(ctx: *anyopaque, allocator: std.mem.Allocator, flow: *const effects_bake.Flow, how: *const effects_bake.How) anyerror!effects_bake.Sheet {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        return effects_bake.bake(allocator, self.world.device, self.world.queue, self.device.instance, flow, how);
    }

    /// What a play test's clock leaves out (`harness/test_runner.zig`).
    fn compileNs(_: *anyopaque) u64 {
        return pipeline_share.waitedNs();
    }

    /// `bench --render` (docs/TESTING.md → "Targets"): the session from its
    /// game camera, with its screens, into the kept offscreen target — then
    /// wait for the GPU, so the time the caller measures is the frame's whole
    /// cost (encode, submit, execute) and not just its CPU half. No readback:
    /// a player's window presents, it does not copy 8 MB back each frame.
    fn renderFrame(ctx: *anyopaque, session: *ops_mod.Session, width: u32, height: u32) anyerror!perf_mod.RenderStats {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        // A benched frame is one a player would see: detail levels and all.
        self.world.setAssetUse(.measured);
        const camera = world_renderer.gameCamera(&session.world);
        return @import("measured_frame.zig").draw(.{ .world = &self.world, .overlay = self.overlay, .target = &self.frame_target }, session, camera.camera(), width, height);
    }

    /// What that frame was made of, for the frame report.
    fn describeFrame(ctx: *anyopaque, arena: std.mem.Allocator, session: *ops_mod.Session, width: u32, height: u32) anyerror!@import("../harness/frame_report.zig").Picture {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        const camera = world_renderer.gameCamera(&session.world);
        return @import("frame_costs.zig").collect(&self.world, arena, &session.world, .{ .camera = camera.camera(), .width = width, .height = height });
    }

    /// What this renderer keeps on the card, for the memory report.
    fn describeMemory(ctx: *anyopaque, arena: std.mem.Allocator, session: *ops_mod.Session, width: u32, height: u32) anyerror![]const @import("../harness/memory_report.zig").Held {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        const picture = try describeFrame(ctx, arena, session, width, height);
        return (try self.heldMemory(arena, &session.world, picture.textures)).held.items;
    }

    /// `describeMemory`'s list, with how many textures and buffers are in it.
    pub fn heldMemory(self: *SessionRenderer, arena: std.mem.Allocator, world: *const World, drawn: []const @import("../harness/frame_report.zig").Texture) error{OutOfMemory}!@import("held_memory.zig").List {
        const held_memory = @import("held_memory.zig");
        var list: held_memory.List = .init(arena);
        try held_memory.collect(&list, &self.world, world, drawn);
        if (self.overlay) |overlay| try held_memory.screens(&list, overlay);
        try list.use("the picture as it is shown", self.frame_target);
        return list;
    }

    /// A saved camera view (`zigame screenshot --camera Tower`): the session
    /// and its screens from `pose`.
    fn renderPose(ctx: *anyopaque, allocator: std.mem.Allocator, session: *ops_mod.Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        var camera = poseCamera(pose);
        return self.renderWithDebug(allocator, session, camera.camera(), width, height);
    }

    fn renderSession(ctx: *anyopaque, allocator: std.mem.Allocator, session: *ops_mod.Session, choice: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        var camera = switch (choice) {
            .game => world_renderer.gameCamera(&session.world),
            .editor => editorCamera(&session.world),
        };
        return self.renderWithDebug(allocator, session, camera.camera(), width, height);
    }

    /// The session and its screens, with the debug-draw layers this render
    /// was asked for (`Session.render_debug_draw`) over the picture.
    fn renderWithDebug(self: *SessionRenderer, allocator: std.mem.Allocator, session: *ops_mod.Session, camera: camera_mod.Camera, width: u32, height: u32) anyerror![]u8 {
        // This session's procedural worlds, built whole for the picture's
        // camera BEFORE the debug overlay looks at them (docs/PROCGEN.md →
        // "Drawing"): the `chunks` layer drew nothing on a fresh process's
        // first screenshot, because the overlay was built before the render
        // streamed a single chunk. A renderer may screenshot any session.
        self.world.chunk_source = &session.procgen.registry;
        self.world.chunk_stream_on_render = true;
        const eye = camera.position();
        session.flushProcgen(.{ eye[0], eye[1], eye[2] });
        const debug_overlay = @import("debug_overlay.zig");
        const saved = debug_overlay.swapOverlay(&self.world, self.debug.prepare(session, session.render_debug_draw, camera, width, height, 1));
        defer _ = debug_overlay.swapOverlay(&self.world, saved);
        return renderSessionToPixels(allocator, &self.world, self.device.instance, session, camera, width, height, self.overlay);
    }

    fn render(ctx: *anyopaque, allocator: std.mem.Allocator, world: *const World, choice: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        var camera = switch (choice) {
            .game => world_renderer.gameCamera(world),
            .editor => editorCamera(world),
        };
        return renderToPixels(allocator, &self.world, self.device.instance, world, camera.camera(), width, height, time, self.overlay);
    }

    fn invalidateAsset(ctx: *anyopaque, path: []const u8) void {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        self.world.invalidateAsset(path);
    }

    fn expectAsset(ctx: *anyopaque, path: []const u8, box: gltf.Bounds) void {
        const self: *SessionRenderer = @ptrCast(@alignCast(ctx));
        self.world.expectAsset(path, box);
    }
};

test {
    _ = @import("headless_tests.zig");
    _ = @import("player_photo_tests.zig");
    _ = @import("player_photo_light_tests.zig");
    _ = @import("still_refused_tests.zig");
    // What `camera = editor` shows without an editor (a 2D project included).
    _ = @import("headless_editor_camera_tests.zig");
    // `bench --render`'s offscreen frame (docs/TESTING.md -> "Targets").
    _ = @import("bench_render_tests.zig");
    // A grep over `src/` run as a test: no test file may open its own
    // driver-level device (`sharedDevice` above says what that costs). It needs
    // the `ui_paths` build option to find the source tree, so it belongs to the
    // FULL test module — and a plain `@import` never pulls in a file's test
    // block, so it is named here or it never runs.
    _ = @import("shared_device_scan_tests.zig");
    // The recorded pictures every machine compares with.
    _ = @import("reference_picture.zig");
    // …and the scan that keeps every test to them.
    _ = @import("picture_rule_scan_tests.zig");
}
