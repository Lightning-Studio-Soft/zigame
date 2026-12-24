//! **The present pass**: how a frame reaches a swapchain whose format the
//! frame's pipelines were not built for (docs/RENDERING.md → "The swapchain").
//!
//! `gpu/surface_format.zig` decides the route; this file carries it out. On the
//! `direct` route it does nothing at all — `target` hands back the swapchain
//! texture and `encode`/`submit` record nothing, so a surface that offered the
//! host's own format costs exactly what it always did. On the `present_pass`
//! route it owns an offscreen `RGBA8Unorm` frame the size of the surface
//! (`world_renderer.ColorTarget`, re-created on resize), the host draws
//! EVERYTHING into that — the world, the HUD, the screens and their fades in
//! `zigame run`; the whole dvui tree in the editor — and one full-screen
//! triangle (`shaders/present.wgsl`) copies it into the swapchain, decoding
//! first when the surface is sRGB-only.
//!
//! Never draw a pipeline into a pass of another format: wgpu rejects the
//! frame's whole command buffer and wgpu-native's default handler aborts
//! (`panic in a function that cannot unwind` — the Phase 15 Linux run). The
//! frame's pipelines are built for `renderFormat()`; only this pass is built
//! for the surface's.
const std = @import("std");
const wgpu = @import("wgpu");
const submit_mod = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_format = @import("surface_format.zig");
const world_renderer = @import("world_renderer.zig");

const ColorTarget = world_renderer.ColorTarget;
const Plan = surface_format.Plan;

comptime {
    // The pure rule speaks webgpu.h's numbers; hold them to the binding.
    std.debug.assert(surface_format.rgba8_unorm == wgpu.WGPUTextureFormat_RGBA8Unorm);
    std.debug.assert(surface_format.rgba8_unorm_srgb == wgpu.WGPUTextureFormat_RGBA8UnormSrgb);
    std.debug.assert(surface_format.bgra8_unorm == wgpu.WGPUTextureFormat_BGRA8Unorm);
    std.debug.assert(surface_format.bgra8_unorm_srgb == wgpu.WGPUTextureFormat_BGRA8UnormSrgb);
    std.debug.assert(surface_format.offscreen_format == world_renderer.target_format);
}

pub const Error = error{
    /// The offscreen frame could not be created (out of GPU memory).
    TextureCreate,
};

/// Takes a finished frame to a swapchain of whatever format the surface
/// offered. One per window; `deinit` before the device.
pub const Presenter = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    plan: Plan,
    /// Whether something reads the frame again before it is shown (`readBack`).
    reads: bool = false,
    /// Built when the pass is first needed (null on `direct`: nothing is).
    pipeline: wgpu.WGPURenderPipeline = null,
    bind_group_layout: wgpu.WGPUBindGroupLayout = null,
    /// The offscreen frame, sized to the surface on the last `target` call.
    frame: ?ColorTarget = null,
    /// Reads `frame`; rebuilt with it, never kept across a re-creation (a
    /// released view's address can come back for the next one).
    bind_group: wgpu.WGPUBindGroup = null,

    /// A presenter for `plan` on `device`. Builds the pass's pipeline for the
    /// surface's format when the route needs it.
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, plan: Plan) Presenter {
        var self = Presenter{ .device = device, .queue = queue, .plan = plan };
        if (plan.route == .present_pass) self.ensurePass();
        return self;
    }

    fn ensurePass(self: *Presenter) void {
        if (self.pipeline != null) return;
        self.bind_group_layout = createBindGroupLayout(self.device);
        self.pipeline = createPipeline(self.device, self.bind_group_layout, self.plan);
    }

    /// **Whether something reads the frame again before it is shown**, asked
    /// before each `target`: a player's own change of the colours
    /// (`color_pass.zig`). A swapchain's texture can only be drawn into, so a
    /// `direct` frame is then drawn beside it and shown by the pass, as on the
    /// other route, and goes back to the swapchain when nobody reads it.
    pub fn readBack(self: *Presenter, wanted: bool) void {
        if (self.plan.route != .direct) return;
        self.reads = wanted and self.plan.surface_format == surface_format.offscreen_format;
        if (self.reads) self.ensurePass() else self.releaseFrame();
    }

    fn isDirect(self: *const Presenter) bool {
        return self.plan.route == .direct and !self.reads;
    }

    /// Release the pass and the offscreen frame; before the device.
    pub fn deinit(self: *Presenter) void {
        self.releaseFrame();
        if (self.pipeline) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        if (self.bind_group_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// The format every pipeline that draws the frame must be built for: the
    /// world renderer's, the HUD overlay's, the editor's dvui renderer's.
    pub fn renderFormat(self: *const Presenter) wgpu.WGPUTextureFormat {
        return self.plan.renderFormat();
    }

    /// Where this frame is drawn. On `direct`, `surface` itself; on the
    /// present-pass route the offscreen frame at the surface's size. Borrowed:
    /// never `deinit` what this returns.
    pub fn target(self: *Presenter, surface: ColorTarget) Error!ColorTarget {
        if (self.isDirect()) return surface;
        try self.ensureFrame(surface.width, surface.height);
        return self.frame.?;
    }

    /// Record the present pass into `encoder`: the frame drawn since `target`
    /// → `surface_view`. Nothing on `direct`.
    pub fn encode(self: *Presenter, encoder: wgpu.WGPUCommandEncoder, surface_view: wgpu.WGPUTextureView) void {
        if (self.isDirect()) return;
        const bind_group = self.bind_group orelse return;
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = surface_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            // Every pixel is written; Clear spares a tiler the load.
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = .{ .data = "present", .length = 7 },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
    }

    /// `encode` on an encoder of its own, submitted — for a host whose frame
    /// was already submitted by the passes that drew it (`zigame run`: the
    /// world renderer and the HUD each submit their own). Nothing on `direct`.
    pub fn submit(self: *Presenter, surface_view: wgpu.WGPUTextureView) void {
        if (self.isDirect()) return;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = "present", .length = 7 },
        }) orelse return;
        self.encode(encoder, surface_view);
        submit_mod.submitEncoder(self.queue, encoder, "present");
    }

    /// Put `picture` into `surface`, which is as big, as it is: what can be seen through
    /// stays so. For a page that takes pictures over from a canvas of their own
    /// (docs/WEB.md → "3D models on the screens"). On `direct` the surface has to be one that
    /// is copied to.
    pub fn show(self: *Presenter, picture: *const ColorTarget, surface: ColorTarget) Error!void {
        const frame = try self.target(surface);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = "picture", .length = 7 },
        }) orelse return;
        const from = wholeOf(picture);
        const into = wholeOf(&frame);
        wgpu.wgpuCommandEncoderCopyTextureToTexture(encoder, &from, &into, &wgpu.WGPUExtent3D{
            .width = picture.width,
            .height = picture.height,
            .depthOrArrayLayers = 1,
        });
        self.encode(encoder, surface.view);
        submit_mod.submitEncoder(self.queue, encoder, "picture");
    }

    fn ensureFrame(self: *Presenter, width: u32, height: u32) Error!void {
        if (self.frame) |frame| {
            if (frame.width == width and frame.height == height) return;
        }
        self.releaseFrame();
        var frame = try createFrame(self.device, width, height);
        errdefer frame.deinit();
        const entry = wgpu.WGPUBindGroupEntry{
            .nextInChain = null,
            .binding = 0,
            .buffer = null,
            .offset = 0,
            .size = 0,
            .sampler = null,
            .textureView = frame.view,
        };
        const bind_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = .{ .data = "present", .length = 7 },
            .layout = self.bind_group_layout,
            .entryCount = 1,
            .entries = &entry,
        }) orelse return error.TextureCreate;
        self.frame = frame;
        self.bind_group = bind_group;
    }

    fn releaseFrame(self: *Presenter) void {
        // The bind group names the view: drop it first.
        if (self.bind_group) |bind_group| wgpu.wgpuBindGroupRelease(bind_group);
        self.bind_group = null;
        if (self.frame) |*frame| frame.deinit();
        self.frame = null;
    }
};

fn wholeOf(target: *const ColorTarget) wgpu.WGPUTexelCopyTextureInfo {
    return .{
        .texture = target.texture,
        .mipLevel = 0,
        .origin = .{ .x = 0, .y = 0, .z = 0 },
        .aspect = wgpu.WGPUTextureAspect_All,
    };
}

/// The offscreen frame: `world_renderer.target_format`, drawn into, read by
/// the pass, and writable from the CPU (`CopyDst`) so a test can put every
/// byte value in it (`surface_present_tests.zig`). A `ColorTarget`, so the
/// world renderer and the HUD take it as they take any other.
fn createFrame(device: wgpu.WGPUDevice, width: u32, height: u32) Error!ColorTarget {
    const texture = wgpu.wgpuDeviceCreateTexture(device, &wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = .{ .data = "present_frame", .length = 13 },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding |
            wgpu.WGPUTextureUsage_CopySrc | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = surface_format.offscreen_format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    }) orelse return error.TextureCreate;
    const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
        wgpu.wgpuTextureRelease(texture);
        return error.TextureCreate;
    };
    return .{ .texture = texture, .view = view, .width = width, .height = height };
}

fn createBindGroupLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    // Zeroed first: the `*_Undefined` values are 1, so a partial entry would
    // read as a buffer, a texture and a sampler at once (docs/RENDERING.md).
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = 0;
    entry.visibility = wgpu.WGPUShaderStage_Fragment;
    entry.texture = .{
        .nextInChain = null,
        .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat,
        .viewDimension = wgpu.WGPUTextureViewDimension_2D,
        .multisampled = @intFromBool(false),
    };
    return pipeline_share.bindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{
        .nextInChain = null,
        .label = .{ .data = "present", .length = 7 },
        .entryCount = 1,
        .entries = &entry,
    });
}

fn createPipeline(device: wgpu.WGPUDevice, bind_group_layout: wgpu.WGPUBindGroupLayout, plan: Plan) wgpu.WGPURenderPipeline {
    const source = @embedFile("../shaders/present.wgsl");
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    const shader = pipeline_share.shaderModule(device, &wgpu.WGPUShaderModuleDescriptor{
        .nextInChain = @ptrCast(&wgsl),
        .label = .{ .data = "present", .length = 7 },
    });
    defer pipeline_share.releaseShaderModule(shader);

    const layouts = [_]wgpu.WGPUBindGroupLayout{bind_group_layout};
    const pipeline_layout = pipeline_share.pipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = .{ .data = "present", .length = 7 },
        .bindGroupLayoutCount = layouts.len,
        .bindGroupLayouts = &layouts,
    });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    // Built for the SURFACE's format — the one pipeline in the frame that is.
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = plan.surface_format,
        .blend = null,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    const fragment_entry: []const u8 = if (plan.decode_srgb) "fs_decode" else "fs_copy";
    return pipeline_share.renderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = .{ .data = "present", .length = 7 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = .{ .data = "vs_main", .length = 7 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = 0,
            .buffers = null,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = .{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    });
}

test {
    _ = @import("surface_format.zig");
    _ = @import("surface_present_tests.zig");
}
