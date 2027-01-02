/// GPU device initialization and surface management.
/// Handles instance → adapter → device → surface lifecycle.
const std = @import("std");
const wgpu = @import("wgpu");
const platform = @import("../platform/window_sdl3.zig");
const surface_format = @import("surface_format.zig");
const submit_mod = @import("submit.zig");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");
const frame_gate_mod = @import("frame_gate.zig");
const frames_ahead_mod = @import("frames_ahead.zig");
const wayland_frames = @import("../platform/wayland_frames.zig");
const driver_waits = @import("driver_waits.zig");
const log = @import("../util/log.zig").scoped(.gpu);

/// What a failed `wgpuSurfaceGetCurrentTexture` status means, in words.
pub fn acquireStatusName(status: u32) []const u8 {
    return switch (status) {
        wgpu.WGPUSurfaceGetCurrentTextureStatus_Timeout => "timeout: no image came back in time, as from a graphics card that is busy or for a window the compositor is not showing",
        wgpu.WGPUSurfaceGetCurrentTextureStatus_Outdated => "outdated: the surface no longer matches its configuration",
        wgpu.WGPUSurfaceGetCurrentTextureStatus_Lost => "lost: the surface is gone",
        wgpu.WGPUSurfaceGetCurrentTextureStatus_Error => "error",
        // wgpu-native's own (Metal only): the NSWindow is not visible — minimized,
        // covered, or a locked screen — and waiting for a drawable would block.
        wgpu.WGPUSurfaceGetCurrentTextureStatus_Occluded => "occluded: the window is not visible (minimized, covered, or the screen is locked)",
        unseen_status => "unseen: the compositor has not drawn the last frame (a window on a hidden workspace, or covered whole by another)",
        else => "an unknown status",
    };
}

/// Not a wgpu status: no image was asked for because the compositor has not
/// drawn the last frame (`GpuDevice.frame_gate`).
pub const unseen_status: u32 = 0x7fff_0001;

/// The frame gate of a window backed by a Wayland surface: its frame
/// callbacks say when the compositor drew a frame. Open (no source) anywhere
/// else, or when libwayland-client cannot be reached.
fn waylandGate(handles: ?platform.WaylandHandles) frame_gate_mod.FrameGate {
    if (comptime @import("builtin").os.tag != .linux) return .{};
    const wayland = handles orelse return .{};
    const callbacks = wayland_frames.FrameCallbacks.init(wayland.display, wayland.surface) orelse return .{};
    const Adapter = struct {
        fn of(ctx: *anyopaque) *wayland_frames.FrameCallbacks {
            return @ptrCast(@alignCast(ctx));
        }
        fn request(ctx: *anyopaque) bool {
            return of(ctx).request();
        }
        fn wait(ctx: *anyopaque, timeout_ms: u32) bool {
            return of(ctx).wait(timeout_ms);
        }
        fn deinit(ctx: *anyopaque) void {
            of(ctx).deinit();
        }
    };
    return .{ .source = .{ .ctx = callbacks, .request = Adapter.request, .wait = Adapter.wait, .deinit = Adapter.deinit } };
}

/// **The adapters to ask for, in order** (docs/TESTING.md → "Targets":
/// startup under a second). `ZIGAME_BACKEND` (`vulkan`, `d3d12`) decides when
/// it names one; otherwise Windows and Linux ask for **Vulkan by name** first —
/// asking for "any" made wgpu enumerate Vulkan, D3D12 and GL just to choose
/// Vulkan, which put the gpu phase of `zigame run`'s startup at 812–867 ms on
/// an RTX 4080 against 495–516 ms asking by name — and then for any backend, so
/// a machine with no Vulkan adapter still gets its D3D12 or GL one. macOS asks
/// for any (Metal is all there is).
pub fn adapterPreference(os: std.Target.Os.Tag, backend_env: ?[]const u8) AdapterPreference {
    if (backend_env) |name| {
        if (std.mem.eql(u8, name, "vulkan")) return .init(&.{wgpu.WGPUBackendType_Vulkan});
        if (std.mem.eql(u8, name, "d3d12")) return .init(&.{wgpu.WGPUBackendType_D3D12});
    }
    return switch (os) {
        .windows, .linux => .init(&.{ wgpu.WGPUBackendType_Vulkan, wgpu.WGPUBackendType_Undefined }),
        else => .init(&.{wgpu.WGPUBackendType_Undefined}),
    };
}

/// `ZIGAME_BACKEND`, or null when it is unset.
pub fn backendEnv() ?[]const u8 {
    return std.mem.sliceTo(std.c.getenv("ZIGAME_BACKEND") orelse return null, 0);
}

/// What to say when zigame draws with `backend`, or null when it can draw everything. OpenGL is
/// what is left on a PC with no Vulkan driver at all, not even Mesa's software one: it draws the
/// interface and 2D, and has no form of what the 3D shaders read.
pub fn backendWarning(backend: wgpu.WGPUBackendType) ?[]const u8 {
    return switch (backend) {
        wgpu.WGPUBackendType_OpenGL, wgpu.WGPUBackendType_OpenGLES => "there is no Vulkan driver here, so zigame draws with OpenGL, which cannot draw a 3D scene: install your graphics card's Vulkan driver",
        else => null,
    };
}

/// Up to two backends to request an adapter for, in order.
pub const AdapterPreference = struct {
    backends: [2]wgpu.WGPUBackendType = @splat(wgpu.WGPUBackendType_Undefined),
    count: usize = 0,

    fn init(list: []const wgpu.WGPUBackendType) AdapterPreference {
        var result: AdapterPreference = .{ .count = list.len };
        @memcpy(result.backends[0..list.len], list);
        return result;
    }

    pub fn slice(self: *const AdapterPreference) []const wgpu.WGPUBackendType {
        return self.backends[0..self.count];
    }
};

/// Ask `instance` for an adapter on `backend` that can present to `surface`;
/// null when there is none (the callback ran and gave nothing).
fn requestAdapter(instance: wgpu.WGPUInstance, surface: wgpu.WGPUSurface, backend: wgpu.WGPUBackendType) wgpu.WGPUAdapter {
    const Reply = struct { adapter: wgpu.WGPUAdapter = null, settled: bool = false };
    var reply: Reply = .{};
    const adapter_opts = wgpu.WGPURequestAdapterOptions{
        .nextInChain = null,
        .compatibleSurface = surface,
        .powerPreference = wgpu.WGPUPowerPreference_HighPerformance,
        .backendType = backend,
        .forceFallbackAdapter = @intFromBool(false),
    };
    _ = wgpu.wgpuInstanceRequestAdapter(instance, &adapter_opts, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(
                status: wgpu.WGPURequestAdapterStatus,
                received_adapter: wgpu.WGPUAdapter,
                _: wgpu.WGPUStringView,
                userdata1: ?*anyopaque,
                _: ?*anyopaque,
            ) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                out.adapter = if (status == wgpu.WGPURequestAdapterStatus_Success) received_adapter else null;
                out.settled = true;
            }
        }.cb,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    // Poll until the callback has run — with an adapter or without one (an
    // unavailable backend answers too, so this never spins forever).
    while (!reply.settled) wgpu.wgpuInstanceProcessEvents(instance);
    return reply.adapter;
}

/// How a host wants its window's device.
pub const Options = struct {
    /// False asks for an unlocked present mode the surface advertises.
    vsync: bool = true,
    /// The swapchain formats this host's pipelines can draw straight into, in
    /// preference order: `surface_format.ui_direct` for the editor (its dvui
    /// renderer is built for whatever it gets), `world_direct` for a game
    /// window (the world renderer writes `RGBA8Unorm` only). Anything else the
    /// surface offers is reached through the present pass
    /// (`gpu/surface_present.zig`); `plan` says which.
    direct_formats: []const surface_format.Format = &surface_format.ui_direct,
};

pub const GpuDevice = struct {
    instance: wgpu.WGPUInstance,
    surface: wgpu.WGPUSurface,
    adapter: wgpu.WGPUAdapter,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    surface_config: wgpu.WGPUSurfaceConfiguration,
    /// What the surface draws into besides the window: on macOS the view SDL
    /// attached for its `CAMetalLayer`, destroyed right after the surface is
    /// released (so before every host destroys its window); nothing elsewhere.
    surface_view: platform.SurfaceView = .{},
    /// The format the surface was configured with and how a frame reaches it
    /// (docs/RENDERING.md -> "The swapchain"). Hand it to a
    /// `surface_present.Presenter`, and build every pipeline that draws the
    /// frame for `plan.renderFormat()` — never for `surface_config.format`.
    plan: surface_format.Plan,
    width: u32,
    height: u32,
    /// The swapchain image `currentTexture` handed out and `present` has not
    /// given back yet (a reference wgpu-native wants released after the
    /// present).
    acquired: ?wgpu.WGPUTexture = null,
    /// The status of the last acquire that gave no texture (0: the last one
    /// gave one). A window that keeps drawing nothing says why once, and again
    /// only when the reason changes: the first macOS run drew 0 frames in 180
    /// steps and said nothing at all (2026-11-11).
    last_acquire_failure: u32 = 0,
    /// The window the surface belongs to, for `mayAcquire` (macOS and Wayland).
    window_handle: ?@FieldType(platform.Window, "handle") = null,
    /// True when the surface is backed by a Wayland `wl_surface` (whose
    /// compositor withholds frame callbacks for hidden/minimized windows).
    wayland_surface: bool = false,
    /// After an `Occluded` answer SDL did not foresee: no acquire before this
    /// instant (`std.Io.Clock.awake` nanoseconds; 0: none pending).
    occluded_retry_ns: i96 = 0,
    /// **Wayland: present only to a window the compositor is drawing**
    /// (`frame_gate.zig`): a window on a hidden workspace is never asked for
    /// an image, where the driver waited forever for it and the editor
    /// stopped answering its agent.
    frame_gate: frame_gate_mod.FrameGate = .{},
    /// The last frame took no image because the compositor has not drawn the
    /// one before (`frame_gate`): `resize` at the same size is then nothing
    /// to do, though every host calls it after a frame with no image.
    unseen: bool = false,
    /// How many frames in a row took no image because none came back in time: the
    /// graphics card is busy (`waitsForCard`). Always 0 on macOS, where it has
    /// other reasons.
    timeouts: u32 = 0,
    /// Direct3D 12: how many frames the card has not drawn yet (`frames_ahead.zig`).
    frames_ahead: frames_ahead_mod.FramesAhead = .{},
    /// An image that came although the card is behind. No other is asked for: this one is given out
    /// once the card has caught up, and `acquired` holds its reference meanwhile.
    kept: ?wgpu.WGPUSurfaceTexture = null,

    /// Initialize the full wgpu device stack from an SDL3 window, for the
    /// editor (vsync, dvui's formats).
    pub fn init(window: *platform.Window) !GpuDevice {
        return initWithOptions(window, .{});
    }

    pub fn initWithOptions(window: *platform.Window, options: Options) !GpuDevice {
        const vsync = options.vsync;
        driver_waits.ask();
        // Create wgpu instance
        const instance_desc = wgpu.WGPUInstanceDescriptor{
            .nextInChain = null,
            .requiredFeatureCount = 0,
            .requiredFeatures = null,
            .requiredLimits = null,
        };
        const instance = wgpu.wgpuCreateInstance(&instance_desc) orelse
            return error.FailedToCreateInstance;

        // Create surface from SDL3 window (and, on macOS, the Metal view it draws into)
        const window_surface = platform.createWgpuSurface(instance, window) orelse
            return error.FailedToCreateSurface;
        const surface = window_surface.surface;

        // Request an adapter: Vulkan by name first where that is the answer
        // anyway, then any (`adapterPreference`; `ZIGAME_BACKEND=vulkan|d3d12`
        // overrides for a diagnosis).
        const preference = adapterPreference(@import("builtin").os.tag, backendEnv());
        var adapter: wgpu.WGPUAdapter = null;
        for (preference.slice()) |backend| {
            adapter = requestAdapter(instance, surface, backend);
            if (adapter != null) break;
        }
        if (adapter == null) return error.FailedToGetAdapter;

        // Request device (future-based, synchronous wait)
        var device_handle: wgpu.WGPUDevice = null;
        const features = passes.Features.of(adapter);
        const device_desc = wgpu.WGPUDeviceDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "zigame", .length = 6 },
            .requiredFeatureCount = features.len,
            .requiredFeatures = features.ptr(),
            .requiredLimits = null,
            .defaultQueue = .{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "default", .length = 7 },
            },
            // A GPU error is logged and its frame dropped, never an abort
            // (`gpu_errors.zig`).
            .deviceLostCallbackInfo = gpu_errors.deviceLostCallbackInfo(),
            .uncapturedErrorCallbackInfo = gpu_errors.uncapturedErrorCallbackInfo(),
        };

        _ = wgpu.wgpuAdapterRequestDevice(adapter, &device_desc, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &struct {
                fn cb(
                    _: wgpu.WGPURequestDeviceStatus,
                    received_device: wgpu.WGPUDevice,
                    _: wgpu.WGPUStringView,
                    userdata1: ?*anyopaque,
                    _: ?*anyopaque,
                ) callconv(.c) void {
                    const ptr: *wgpu.WGPUDevice = @ptrCast(@alignCast(userdata1));
                    ptr.* = received_device;
                }
            }.cb,
            .userdata1 = @ptrCast(&device_handle),
            .userdata2 = null,
        });

        // Poll until callback fires
        while (device_handle == null) {
            wgpu.wgpuInstanceProcessEvents(instance);
        }
        if (device_handle == null) return error.FailedToGetDevice;

        const queue = wgpu.wgpuDeviceGetQueue(device_handle);

        var info: wgpu.WGPUAdapterInfo = .{};
        if (wgpu.wgpuAdapterGetInfo(adapter, &info) == wgpu.WGPUStatus_Success) {
            @import("adapter_class.zig").madeOn(.{ .type = info.adapterType, .backend = info.backendType });
            defer wgpu.wgpuAdapterInfoFreeMembers(info);
            std.log.info("wgpu adapter: {s} ({s}), backend {d}", .{
                info.device.data[0..info.device.length],
                info.description.data[0..info.description.length],
                info.backendType,
            });
            if (backendWarning(info.backendType)) |words| std.log.warn("{s}", .{words});
        }

        // Configure the surface in a format it OFFERS (`surface_format.choose`):
        // one this host draws straight into when there is one, else a non-sRGB
        // 8-bit format the present pass copies the frame into, else an sRGB
        // one the pass decodes for. Non-sRGB on purpose wherever possible:
        // dvui writes its sRGB-valued theme colours and RGBA8Unorm textures
        // straight through, and the scene's PBR shader gamma-encodes
        // explicitly, so an sRGB swapchain would encode them twice and wash
        // the picture out. Assuming a format instead is how `zigame run`
        // aborted on Mesa's BGRA-only Vulkan (Phase 15).
        const size = window.framebufferSize();
        var capabilities: wgpu.WGPUSurfaceCapabilities = .{};
        var present_mode: wgpu.WGPUPresentMode = wgpu.WGPUPresentMode_Fifo;
        var plan = surface_format.choose(&.{}, options.direct_formats);
        var alpha_mode = chooseAlphaMode(false, &.{});
        if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &capabilities) == wgpu.WGPUStatus_Success) {
            defer wgpu.wgpuSurfaceCapabilitiesFreeMembers(capabilities);
            present_mode = choosePresentMode(vsync, capabilities.presentModes[0..capabilities.presentModeCount]);
            const offered: []const surface_format.Format = if (capabilities.formatCount == 0) &.{} else capabilities.formats[0..capabilities.formatCount];
            plan = surface_format.choose(offered, options.direct_formats);
            alpha_mode = chooseAlphaMode(window.transparent, if (capabilities.alphaModeCount == 0) &.{} else capabilities.alphaModes[0..capabilities.alphaModeCount]);
        }
        // A window that asked to be transparent stays so only if the swapchain
        // can carry its alpha to the compositor (docs/RENDERING.md -> "The
        // window's corners"); otherwise the editor draws it with square corners.
        window.transparent = alpha_mode == wgpu.WGPUCompositeAlphaMode_Premultiplied;
        std.log.info("swapchain {s} ({s}{s}{s}; frame drawn in {s})", .{
            surface_format.name(plan.surface_format),
            @tagName(plan.route),
            if (plan.decode_srgb) ", sRGB decoded" else "",
            if (window.transparent) ", premultiplied alpha" else "",
            surface_format.name(plan.renderFormat()),
        });
        const surface_config = wgpu.WGPUSurfaceConfiguration{
            .nextInChain = null,
            .device = device_handle,
            .format = plan.surface_format,
            // RenderAttachment only, like the design system's runner: the swapchain is
            // never sampled or copied (screenshots read the preview target instead).
            .usage = wgpu.WGPUTextureUsage_RenderAttachment,
            .viewFormatCount = 0,
            .viewFormats = null,
            .alphaMode = alpha_mode,
            .width = size.width,
            .height = size.height,
            .presentMode = present_mode,
        };
        wgpu.wgpuSurfaceConfigure(surface, &surface_config);

        return GpuDevice{
            .instance = instance,
            .surface = surface,
            .adapter = adapter,
            .device = device_handle,
            .queue = queue,
            .surface_config = surface_config,
            .surface_view = window_surface.view,
            .plan = plan,
            .width = size.width,
            .height = size.height,
            .window_handle = window.handle,
            .wayland_surface = window_surface.is_wayland,
            .frame_gate = waylandGate(window_surface.wayland),
            .frames_ahead = .init(info.backendType),
        };
    }

    /// Resize the surface (call on window resize).
    pub fn resize(self: *GpuDevice, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        if (width == self.width and height == self.height and (self.unseen or self.waitsForCard())) return;
        // wgpu sets up no surface whose image is still out.
        if (self.kept != null) self.present();
        self.timeouts = 0;
        self.width = width;
        self.height = height;
        self.surface_config.width = width;
        self.surface_config.height = height;
        wgpu.wgpuSurfaceConfigure(self.surface, &self.surface_config);
    }

    /// How many frames a busy card is asked for an image before the surface is
    /// taken for the cause: half a minute to a minute, as each waits a second,
    /// or twice that: for our own earlier work, then for the image.
    pub const patience: u32 = 30;

    /// Whether the last frame took no image because the graphics card is busy.
    /// `resize` at the same size is then nothing to do: ⚠ setting the surface up
    /// anew waits for the card with no limit, and the window stood still for as
    /// long as the card was busy. Asked again, each frame waits for a second or
    /// two at most, and the window answers in between. A surface that gives nothing
    /// for that many frames although the card has done all we gave it is set up
    /// anew.
    pub fn waitsForCard(self: *const GpuDevice) bool {
        if (self.timeouts == 0) return false;
        return self.timeouts <= patience or wgpu.wgpuDevicePoll(self.device, @intFromBool(false), null) == 0;
    }

    /// Get the current surface texture for rendering. **The texture is a
    /// reference this device holds until `present`**: wgpu-native hands the
    /// caller one per acquire, to be released after the present, and every
    /// window loop released only its view — one texture leaked a frame, and an
    /// editor left open overnight crawled at 0.6 fps (`swapchain_release_tests`).
    /// A frame that took one and never presented (it could not draw) is
    /// presented here first: wgpu refuses a second acquire before the first is
    /// presented, so the next frame would otherwise abort.
    pub fn currentTexture(self: *GpuDevice) ?wgpu.WGPUSurfaceTexture {
        const until_ns = nowNs() + frames_ahead_mod.FramesAhead.wait_ns;
        if (self.kept) |image| return self.whenDrawn(image, until_ns);
        if (self.acquired != null) self.present();
        if (comptime @import("builtin").os.tag.isDarwin()) {
            if (!self.mayAcquire()) return null;
        } else if (self.wayland_surface) {
            if (!self.mayAcquire()) return null;
        }
        var surface_texture: wgpu.WGPUSurfaceTexture = undefined;
        wgpu.wgpuSurfaceGetCurrentTexture(self.surface, &surface_texture);
        if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and
            surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal)
        {
            if (surface_texture.texture) |texture| wgpu.wgpuTextureRelease(texture);
            const status: u32 = @intCast(surface_texture.status);
            self.gaveNone(status);
            return null;
        }
        self.acquired = surface_texture.texture;
        return self.whenDrawn(surface_texture, until_ns);
    }

    /// `image`, once the card has drawn the frame before last; null when it has not by `until_ns`,
    /// and then the image waits here for the next turn.
    fn whenDrawn(self: *GpuDevice, image: wgpu.WGPUSurfaceTexture, until_ns: i96) ?wgpu.WGPUSurfaceTexture {
        if (!self.frames_ahead.mayDraw(self.device, until_ns)) {
            self.kept = image;
            self.gaveNone(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Timeout));
            return null;
        }
        self.kept = null;
        if (self.last_acquire_failure != 0) log.info("the window's surface gives textures again", .{});
        self.last_acquire_failure = 0;
        self.occluded_retry_ns = 0;
        self.timeouts = 0;
        return image;
    }

    /// The surface answered `status` in place of an image.
    pub fn gaveNone(self: *GpuDevice, status: u32) void {
        if (status == wgpu.WGPUSurfaceGetCurrentTextureStatus_Occluded) self.occluded_retry_ns = nowNs() + std.time.ns_per_s;
        const late = status == wgpu.WGPUSurfaceGetCurrentTextureStatus_Timeout and !@import("builtin").os.tag.isDarwin();
        self.timeouts = if (late) self.timeouts +| 1 else 0;
        self.noteNoTexture(status);
    }

    /// **macOS: never ask a window nobody can see for a texture.** wgpu-native's
    /// Metal backend answers `Occluded` for a window that is minimized, on
    /// another Space, behind the lock screen or created hidden, and leaves one
    /// texture object alive for EVERY such answer, none of them handed out
    /// (measured on an Apple M5, wgpu-native v29: five acquires, five more live
    /// textures). A minimized editor would pile them up all night — the
    /// failure that once slowed the editor to 0.6 fps. So: no acquire while SDL
    /// says the window is hidden, minimized or occluded, and none for a second
    /// after an `Occluded` SDL did not see coming.
    fn mayAcquire(self: *GpuDevice) bool {
        if (self.window_handle) |handle| {
            const flags = handle.getFlags();
            if (flags.hidden or flags.minimized or flags.occluded) {
                self.noteNoTexture(wgpu.WGPUSurfaceGetCurrentTextureStatus_Occluded);
                return false;
            }
        }
        if (self.occluded_retry_ns != 0 and nowNs() < self.occluded_retry_ns) return false;
        // **Wayland: has the compositor drawn the last frame?** A window on a
        // hidden sway workspace is none of the above, and the driver's FIFO
        // wait for it never returned (`frame_gate.zig`).
        if (!self.frame_gate.mayDraw()) {
            self.unseen = true;
            self.noteNoTexture(unseen_status);
            return false;
        }
        self.unseen = false;
        return true;
    }

    /// Say once, and again only when the reason changes, why this window draws
    /// nothing.
    fn noteNoTexture(self: *GpuDevice, status: u32) void {
        if (status == self.last_acquire_failure) return;
        self.last_acquire_failure = status;
        log.warn("the window's surface gave no texture ({s}): frames are skipped until it does", .{acquireStatusName(status)});
    }

    fn nowNs() i96 {
        return std.Io.Timestamp.now(@import("../util/blocking_io.zig").io(), .awake).nanoseconds;
    }

    /// Present the rendered frame, and give back the swapchain image
    /// `currentTexture` handed out for it.
    pub fn present(self: *GpuDevice) void {
        self.frame_gate.presenting();
        self.frames_ahead.sending(self.queue);
        _ = wgpu.wgpuSurfacePresent(self.surface);
        self.releaseAcquired();
    }

    fn releaseAcquired(self: *GpuDevice) void {
        const texture = self.acquired orelse return;
        wgpu.wgpuTextureRelease(texture);
        self.acquired = null;
        self.kept = null;
    }

    /// Create a command encoder.
    pub fn createEncoder(self: *GpuDevice) wgpu.WGPUCommandEncoder {
        const desc = wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "frame", .length = 5 },
        };
        return wgpu.wgpuDeviceCreateCommandEncoder(self.device, &desc);
    }

    /// Submit commands to the queue, and release the encoder and its command
    /// buffer: the editor's and the game window's display frame end here once a
    /// frame, and leaked both until 2026-09-26 (`gpu/submit.zig`).
    pub fn submit(self: *GpuDevice, encoder: wgpu.WGPUCommandEncoder) void {
        submit_mod.submitEncoder(self.queue, encoder, "cmd");
    }

    pub fn deinit(self: *GpuDevice) void {
        self.releaseAcquired();
        self.frames_ahead.deinit();
        wgpu.wgpuQueueRelease(self.queue);
        wgpu.wgpuDeviceRelease(self.device);
        wgpu.wgpuAdapterRelease(self.adapter);
        wgpu.wgpuSurfaceRelease(self.surface);
        self.frame_gate.deinit();
        self.surface_view.destroy();
        wgpu.wgpuInstanceRelease(self.instance);
    }
};

/// Fifo is guaranteed. Only request an unlocked mode the surface advertises.
pub fn choosePresentMode(vsync: bool, available: []const wgpu.WGPUPresentMode) wgpu.WGPUPresentMode {
    if (!vsync) {
        for ([_]wgpu.WGPUPresentMode{ wgpu.WGPUPresentMode_Immediate, wgpu.WGPUPresentMode_Mailbox }) |preferred| {
            for (available) |mode| if (mode == preferred) return mode;
        }
    }
    return wgpu.WGPUPresentMode_Fifo;
}

/// **The swapchain's alpha**: premultiplied for a window that asked to be
/// transparent (`platform.Window.transparent`), when the surface offers it,
/// so what the editor leaves at alpha 0 — outside its frame's round corners —
/// shows the desktop. Otherwise the surface's default, opaque wherever it can.
/// dvui blends premultiplied (`One`, `OneMinusSrcAlpha`, colour and alpha
/// alike), so a frame cleared to transparent is a valid premultiplied image.
pub fn chooseAlphaMode(transparent: bool, offered: []const wgpu.WGPUCompositeAlphaMode) wgpu.WGPUCompositeAlphaMode {
    if (transparent) {
        for (offered) |mode| if (mode == wgpu.WGPUCompositeAlphaMode_Premultiplied) return mode;
    }
    return wgpu.WGPUCompositeAlphaMode_Auto;
}

test {
    _ = @import("device_tests.zig");
    _ = @import("swapchain_release_tests.zig");
    _ = @import("frame_gate.zig");
    _ = @import("frame_gate_cover_tests.zig");
    _ = @import("frames_ahead_tests.zig");
}
