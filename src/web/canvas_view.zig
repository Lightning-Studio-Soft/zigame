//! **The game drawn into the page's `<canvas id="zigame">`** (docs/WEB.md ->
//! "Drawing"). The engine's own `WorldRenderer` over the `wgpu*` calls the page's
//! WebGPU bridge implements (`web/zigame-webgpu.js`): the same frame `zigame run`
//! draws (`runtime/standalone.zig` -> `drawFrame`), into the canvas's texture —
//! straight in when the canvas takes `RGBA8Unorm`, else through the present pass.
//!
//! Part of the host module (`src/web/host.zig` imports it), so it reaches the
//! engine only through the `zigame` module, never by path.
//!
//! The page acquires the adapter and device BEFORE the module starts, so the two
//! requests below answer before they return and nothing here waits. A page
//! without WebGPU (Node's headless harness) answers no instance: the host then
//! plays without drawing, which is what the digest check needs.
const std = @import("std");
const zigame = @import("zigame");
const ModelCanvas = @import("model_canvas.zig").ModelCanvas;

const wgpu = zigame.gpu.wgpu;
const world_renderer = zigame.gpu.world_renderer;
const surface_format = zigame.gpu.surface_format;
const surface_present = zigame.gpu.surface_present;
const Session = zigame.ops.Session;
const log = std.log.scoped(.web);

/// The CSS selector the page's canvas answers to (COMMON ABI: `#zigame`).
pub const canvas_selector = "#zigame";

pub const InitError = error{
    /// No WebGPU behind the `wgpu` imports (a headless host): play without drawing.
    NoInstance,
    /// WebGPU is there but gave no adapter, device or canvas surface.
    NoDevice,
};

pub const CanvasView = struct {
    instance: wgpu.WGPUInstance,
    adapter: wgpu.WGPUAdapter,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    surface: wgpu.WGPUSurface,
    config: wgpu.WGPUSurfaceConfiguration,
    /// The canvas format and how a frame reaches it (docs/RENDERING.md -> "The swapchain").
    plan: surface_format.Plan,
    renderer: world_renderer.WorldRenderer,
    presenter: surface_present.Presenter,
    /// The 3D models on the screens, which the page paints.
    models: ModelCanvas,
    /// Frames drawn, and frames the canvas had no texture for.
    frames: u64 = 0,
    skipped: u64 = 0,

    /// The device the page acquired, the canvas as a surface, the renderer on
    /// them. `asset_root` is where models and textures are read (`/game`).
    /// Heap-allocated: the renderer keeps pointers into itself.
    pub fn create(allocator: std.mem.Allocator, width: u32, height: u32, asset_root: []const u8) (InitError || error{OutOfMemory})!*CanvasView {
        const instance = wgpu.wgpuCreateInstance(&wgpu.WGPUInstanceDescriptor{}) orelse return error.NoInstance;
        errdefer wgpu.wgpuInstanceRelease(instance);

        var selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
            .selector = text(canvas_selector),
        };
        const surface = wgpu.wgpuInstanceCreateSurface(instance, &wgpu.WGPUSurfaceDescriptor{ .nextInChain = @ptrCast(&selector) }) orelse return error.NoDevice;
        errdefer wgpu.wgpuSurfaceRelease(surface);

        var adapter: wgpu.WGPUAdapter = null;
        _ = wgpu.wgpuInstanceRequestAdapter(instance, &wgpu.WGPURequestAdapterOptions{
            .compatibleSurface = surface,
            .powerPreference = wgpu.WGPUPowerPreference_HighPerformance,
        }, .{
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &answerAdapter,
            .userdata1 = @ptrCast(&adapter),
        });
        if (adapter == null) return error.NoDevice;
        errdefer wgpu.wgpuAdapterRelease(adapter);

        var device: wgpu.WGPUDevice = null;
        _ = wgpu.wgpuAdapterRequestDevice(adapter, &wgpu.WGPUDeviceDescriptor{ .label = text("zigame") }, .{
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &answerDevice,
            .userdata1 = @ptrCast(&device),
        });
        if (device == null) return error.NoDevice;
        errdefer wgpu.wgpuDeviceRelease(device);
        zigame.gpu.adapter_class.noteOf(adapter);
        const queue = wgpu.wgpuDeviceGetQueue(device) orelse return error.NoDevice;

        // A format the canvas OFFERS: RGBA8Unorm straight in, else one the
        // present pass copies the frame into (`surface_format.choose`).
        var plan = surface_format.choose(&.{}, &surface_format.world_direct);
        var capabilities: wgpu.WGPUSurfaceCapabilities = .{};
        if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &capabilities) == wgpu.WGPUStatus_Success) {
            defer wgpu.wgpuSurfaceCapabilitiesFreeMembers(capabilities);
            const offered: []const surface_format.Format = if (capabilities.formatCount == 0) &.{} else capabilities.formats[0..capabilities.formatCount];
            plan = surface_format.choose(offered, &surface_format.world_direct);
        }
        log.info("canvas {s} ({s}; frame drawn in {s})", .{
            surface_format.name(plan.surface_format),
            @tagName(plan.route),
            surface_format.name(plan.renderFormat()),
        });

        const self = try allocator.create(CanvasView);
        self.* = .{
            .instance = instance,
            .adapter = adapter,
            .device = device,
            .queue = queue,
            .surface = surface,
            .config = .{
                .device = device,
                .format = plan.surface_format,
                .usage = wgpu.WGPUTextureUsage_RenderAttachment,
                .alphaMode = wgpu.WGPUCompositeAlphaMode_Auto,
                .width = @max(width, 1),
                .height = @max(height, 1),
                .presentMode = wgpu.WGPUPresentMode_Fifo,
            },
            .plan = plan,
            .renderer = world_renderer.WorldRenderer.init(allocator, device, queue),
            .presenter = surface_present.Presenter.init(device, queue, plan),
            .models = .init(allocator, instance, device, queue, plan, &self.renderer),
        };
        self.renderer.setAssetRoot(asset_root);
        wgpu.wgpuSurfaceConfigure(surface, &self.config);
        return self;
    }

    /// Release everything, device last.
    pub fn destroy(self: *CanvasView, allocator: std.mem.Allocator) void {
        self.models.deinit();
        self.renderer.deinit();
        self.presenter.deinit();
        wgpu.wgpuQueueRelease(self.queue);
        wgpu.wgpuDeviceRelease(self.device);
        wgpu.wgpuAdapterRelease(self.adapter);
        wgpu.wgpuSurfaceRelease(self.surface);
        wgpu.wgpuInstanceRelease(self.instance);
        allocator.destroy(self);
    }

    /// The canvas is now `width` x `height` physical pixels.
    pub fn resize(self: *CanvasView, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        if (width == self.config.width and height == self.config.height) return;
        self.config.width = width;
        self.config.height = height;
        wgpu.wgpuSurfaceConfigure(self.surface, &self.config);
    }

    /// **One frame into the canvas**: the world from its game camera, in the
    /// canvas's texture for this task (the browser presents it when the task
    /// ends). False when the canvas had no texture or the frame was refused.
    pub fn draw(self: *CanvasView, session: *Session) bool {
        var surface_texture: wgpu.WGPUSurfaceTexture = .{};
        wgpu.wgpuSurfaceGetCurrentTexture(self.surface, &surface_texture);
        if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and
            surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal)
        {
            self.skipped += 1;
            return false;
        }
        const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null) orelse return false;
        defer wgpu.wgpuTextureViewRelease(view);
        const surface = world_renderer.ColorTarget{
            .texture = surface_texture.texture,
            .view = view,
            .width = self.config.width,
            .height = self.config.height,
        };
        const frame = self.presenter.target(surface) catch |err| {
            log.err("frame target not created: {s}", .{@errorName(err)});
            return false;
        };
        // The one check between a wiring mistake and a rejected command
        // buffer (`standalone.drawFrame` makes the same one).
        if (wgpu.wgpuTextureGetFormat(frame.texture) != world_renderer.target_format) {
            log.err("the frame is {s}, the world renderer draws {s}; not drawn", .{
                surface_format.name(wgpu.wgpuTextureGetFormat(frame.texture)),
                surface_format.name(world_renderer.target_format),
            });
            return false;
        }
        // Between the last two fixed steps, as every window host draws
        // (docs/RENDERING.md -> "Smooth motion").
        const presentation = session.presentation();
        var camera = world_renderer.gameCameraAt(&session.world, presentation);
        self.renderer.chunk_source = &session.procgen.registry;
        self.renderer.presentation = presentation;
        defer self.renderer.presentation = null;
        self.renderer.renderWithSettings(&session.world, camera.camera(), &frame, session.shownElapsed(presentation), zigame.ops.gameflow.renderingSettings(session)) catch |err| {
            log.err("render failed: {s}", .{@errorName(err)});
            return false;
        };
        self.presenter.submit(view);
        _ = wgpu.wgpuSurfacePresent(self.surface);
        self.frames += 1;
        return true;
    }
};

fn text(comptime value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

fn answerAdapter(status: wgpu.WGPURequestAdapterStatus, received: wgpu.WGPUAdapter, _: wgpu.WGPUStringView, into: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (status != wgpu.WGPURequestAdapterStatus_Success) return;
    const slot: *wgpu.WGPUAdapter = @ptrCast(@alignCast(into));
    slot.* = received;
}

fn answerDevice(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, into: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (status != wgpu.WGPURequestDeviceStatus_Success) return;
    const slot: *wgpu.WGPUDevice = @ptrCast(@alignCast(into));
    slot.* = received;
}
