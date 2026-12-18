//! An independently anti-aliased editor overlay, composited after the game.
//! The scene depth is sampled without copying it or changing the game pipeline.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");

/// Core WebGPU supports four samples for the editor's RGBA/BGRA8 colour target.
pub const sample_count: u32 = 4;

const Surface = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,

    fn init(device: wgpu.WGPUDevice, width: u32, height: u32, format: wgpu.WGPUTextureFormat, samples: u32) Surface {
        const label: []const u8 = if (samples == 1) "overlay_resolved" else "overlay_multisampled";
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = .{ .data = label.ptr, .length = label.len },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | if (samples == 1) wgpu.WGPUTextureUsage_TextureBinding else @as(u32, 0),
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = samples,
        });
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    fn deinit(self: Surface) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
    }
};

/// Cached textures and bind groups. Empty overlays never allocate a surface.
pub const OverlaySurface = struct {
    device: wgpu.WGPUDevice,
    format: wgpu.WGPUTextureFormat,
    depth_layout: wgpu.WGPUBindGroupLayout,
    depth_group: wgpu.WGPUBindGroup = null,
    depth_view: wgpu.WGPUTextureView = null,
    /// The scene depth's generation `depth_group` was built for
    /// (`ForwardPipeline.depth_generation`).
    depth_generation: u64 = 0,
    /// How many times the depth bind group has been built — what a test reads.
    depth_binds: u32 = 0,
    composite_layout: wgpu.WGPUBindGroupLayout,
    composite_pipeline: wgpu.WGPURenderPipeline,
    composite_group: wgpu.WGPUBindGroup = null,
    multisampled: ?Surface = null,
    resolved: ?Surface = null,
    width: u32 = 0,
    height: u32 = 0,

    /// Prepare layouts and pipelines. Texture allocation waits for `ensure`.
    pub fn init(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) OverlaySurface {
        const depth_layout = textureLayout(device, wgpu.WGPUTextureSampleType_Depth);
        const composite_layout = textureLayout(device, wgpu.WGPUTextureSampleType_Float);
        const source = @embedFile("../shaders/overlay_resolve.wgsl");
        var wgsl: wgpu.WGPUShaderSourceWGSL = .{
            .chain = .{ .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = .{ .data = source.ptr, .length = source.len },
        };
        const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl) });
        defer pipeline_share.releaseShaderModule(shader);
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .bindGroupLayoutCount = 1, .bindGroupLayouts = &composite_layout });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const blend: wgpu.WGPUBlendState = .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        };
        const target: wgpu.WGPUColorTargetState = .{ .format = format, .blend = &blend, .writeMask = wgpu.WGPUColorWriteMask_All };
        const pipeline = pipeline_share.renderPipeline(device, &.{
            .layout = pipeline_layout,
            .vertex = .{ .module = shader, .entryPoint = .{ .data = "vs_main", .length = 7 } },
            .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
            .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
            .fragment = &.{ .module = shader, .entryPoint = .{ .data = "fs_main", .length = 7 }, .targetCount = 1, .targets = &target },
        });
        return .{ .device = device, .format = format, .depth_layout = depth_layout, .composite_layout = composite_layout, .composite_pipeline = pipeline };
    }

    /// Release the cached target, its views, bind groups and pipelines.
    pub fn deinit(self: *OverlaySurface) void {
        self.releaseTargets();
        if (self.depth_group) |group| wgpu.wgpuBindGroupRelease(group);
        pipeline_share.releaseBindGroupLayout(self.depth_layout);
        pipeline_share.releaseBindGroupLayout(self.composite_layout);
        pipeline_share.releaseRenderPipeline(self.composite_pipeline);
    }

    fn releaseTargets(self: *OverlaySurface) void {
        if (self.composite_group) |group| wgpu.wgpuBindGroupRelease(group);
        if (self.multisampled) |surface| surface.deinit();
        if (self.resolved) |surface| surface.deinit();
        self.composite_group = null;
        self.multisampled = null;
        self.resolved = null;
    }

    /// Resize only when needed and bind the current scene's depth view.
    ///
    /// ⚠ **A view's address is not its identity.** A resize releases the depth
    /// texture and makes a new one, and the new view can land at the address
    /// the old one had: a bind group cached on the pointer alone then samples
    /// a destroyed texture, and wgpu aborts the whole submit ("Texture with
    /// 'depth' label has been destroyed" — an editor screenshot at another
    /// size in between two preview frames, 2026-09-24). `depth_generation` is
    /// the pipeline's resize counter, and a new one always rebinds.
    pub fn ensure(self: *OverlaySurface, width: u32, height: u32, depth: wgpu.WGPUTextureView, depth_generation: u64) void {
        if (self.width != width or self.height != height or self.resolved == null) {
            self.releaseTargets();
            self.multisampled = Surface.init(self.device, width, height, self.format, sample_count);
            self.resolved = Surface.init(self.device, width, height, self.format, 1);
            self.composite_group = textureGroup(self.device, self.composite_layout, self.resolved.?.view);
            self.width = width;
            self.height = height;
        }
        if (self.depth_view != depth or self.depth_generation != depth_generation or self.depth_group == null) {
            if (self.depth_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.depth_group = textureGroup(self.device, self.depth_layout, depth);
            self.depth_view = depth;
            self.depth_generation = depth_generation;
            self.depth_binds +%= 1;
        }
    }

    /// Blend the resolved premultiplied image without altering untouched pixels.
    pub fn composite(self: *const OverlaySurface, encoder: wgpu.WGPUCommandEncoder, target: wgpu.WGPUTextureView) void {
        const attachment: wgpu.WGPURenderPassColorAttachment = .{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
        };
        const pass = passes.beginRender(encoder, &.{ .label = .{ .data = "overlay_resolve", .length = 15 }, .colorAttachmentCount = 1, .colorAttachments = &attachment });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.composite_pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.composite_group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
    }
};

fn textureLayout(device: wgpu.WGPUDevice, sample_type: wgpu.WGPUTextureSampleType) wgpu.WGPUBindGroupLayout {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.visibility = wgpu.WGPUShaderStage_Fragment;
    entry.texture = .{ .sampleType = sample_type, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
    return pipeline_share.bindGroupLayout(device, &.{ .entryCount = 1, .entries = &entry });
}

fn textureGroup(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroup {
    const entry: wgpu.WGPUBindGroupEntry = .{ .binding = 0, .textureView = view };
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .layout = layout, .entryCount = 1, .entries = &entry });
}

test {
    _ = @import("overlay_surface_tests.zig");
}
