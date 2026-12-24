//! **The 3D models on a game's screens, for the page that paints the screens** (docs/WEB.md
//! -> "3D models on the screens"). Each is drawn into a picture as it is for a window
//! (`gpu/model_views.zig`). The page takes a picture over when that was drawn again: it is
//! put into a canvas nobody sees, and the page copies it from there before its task ends, so
//! that one canvas does for all of them.
//!
//! Part of the host module, as `canvas_view.zig` is, which owns it.
const std = @import("std");
const zigame = @import("zigame");

const wgpu = zigame.gpu.wgpu;
const model_views = zigame.gpu.model_views;
const surface_format = zigame.gpu.surface_format;
const surface_present = zigame.gpu.surface_present;
const ui_frame = zigame.web.ui_frame;
const Session = zigame.ops.Session;
const WorldRenderer = zigame.gpu.WorldRenderer;
const log = std.log.scoped(.web);

/// What the page knows that canvas by (`modelCanvasName` in `web/zigame-webgpu.js`): it is
/// in no document.
pub const canvas_name = "#zigame-models";

pub const ModelCanvas = struct {
    instance: wgpu.WGPUInstance,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// What a canvas of the browser's takes. A picture always goes through the present pass.
    plan: surface_format.Plan,
    /// What draws the world: it lends the models it has loaded.
    renderer: *WorldRenderer,
    models: model_views.ModelViews,
    /// Both made for the first picture.
    surface: wgpu.WGPUSurface = null,
    presenter: ?surface_present.Presenter = null,
    width: u32 = 0,
    height: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, instance: wgpu.WGPUInstance, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, plan: surface_format.Plan, renderer: *WorldRenderer) ModelCanvas {
        return .{
            .instance = instance,
            .device = device,
            .queue = queue,
            .plan = .{ .surface_format = plan.surface_format, .route = .present_pass, .decode_srgb = plan.decode_srgb },
            .renderer = renderer,
            .models = .init(allocator, device, queue),
        };
    }

    /// Before the renderer and the device.
    pub fn deinit(self: *ModelCanvas) void {
        self.models.deinit();
        if (self.presenter) |*presenter| presenter.deinit();
        if (self.surface) |surface| wgpu.wgpuSurfaceRelease(surface);
        self.* = undefined;
    }

    /// What tells the page's document about them.
    pub fn pictures(self: *ModelCanvas) ui_frame.Pictures {
        return .{ .ctx = self, .prepareFn = prepare, .drawnFn = drawnAt };
    }

    fn prepare(ctx: *anyopaque, session: *Session, nodes: []ui_frame.Node, width: u32, height: u32) void {
        const self: *ModelCanvas = @ptrCast(@alignCast(ctx));
        self.models.prepare(.{
            .world = &session.world,
            .renderer = self.renderer,
            .clips = &session.animation_library,
        }, nodes, width, height);
    }

    fn drawnAt(ctx: *anyopaque, picture: u32) u64 {
        const self: *ModelCanvas = @ptrCast(@alignCast(ctx));
        return self.models.drawnAt(picture);
    }

    /// Put `picture` into the canvas, which is as big as it is from then on. False when there
    /// is none, or the canvas gave no texture.
    pub fn show(self: *ModelCanvas, picture: u32) bool {
        const target = self.models.at(picture) orelse return false;
        const surface = self.canvas() orelse return false;
        if (self.width != target.width or self.height != target.height) {
            self.width = target.width;
            self.height = target.height;
            wgpu.wgpuSurfaceConfigure(surface, &wgpu.WGPUSurfaceConfiguration{
                .device = self.device,
                .format = self.plan.surface_format,
                .usage = wgpu.WGPUTextureUsage_RenderAttachment,
                // The panel a model stands in is seen round it.
                .alphaMode = wgpu.WGPUCompositeAlphaMode_Premultiplied,
                .width = target.width,
                .height = target.height,
                .presentMode = wgpu.WGPUPresentMode_Fifo,
            });
        }
        var shown: wgpu.WGPUSurfaceTexture = .{};
        wgpu.wgpuSurfaceGetCurrentTexture(surface, &shown);
        if (shown.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and
            shown.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) return false;
        const view = wgpu.wgpuTextureCreateView(shown.texture, null) orelse return false;
        defer wgpu.wgpuTextureViewRelease(view);
        if (self.presenter == null) self.presenter = surface_present.Presenter.init(self.device, self.queue, self.plan);
        self.presenter.?.show(target, .{
            .texture = shown.texture,
            .view = view,
            .width = target.width,
            .height = target.height,
        }) catch |err| {
            log.err("a 3D model's picture was not shown: {s}", .{@errorName(err)});
            return false;
        };
        _ = wgpu.wgpuSurfacePresent(surface);
        return true;
    }

    fn canvas(self: *ModelCanvas) wgpu.WGPUSurface {
        if (self.surface == null) {
            var selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
                .chain = .{ .next = null, .sType = wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
                .selector = .{ .data = canvas_name, .length = canvas_name.len },
            };
            self.surface = wgpu.wgpuInstanceCreateSurface(self.instance, &wgpu.WGPUSurfaceDescriptor{ .nextInChain = @ptrCast(&selector) });
        }
        return self.surface;
    }
};
