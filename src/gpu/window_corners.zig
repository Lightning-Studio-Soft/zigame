//! **A round-cornered window's corners, cut after the frame is drawn**
//! (docs/RENDERING.md → "The window's corners").
//!
//! On a transparent surface the editor's frame (`ds.windowFrame`) is round,
//! but what is drawn inside it is not: the title bar and the panes fill the
//! frame's square content rect, whose corners reach past its arcs and over its
//! rings. dvui clips to rectangles only, so one pass at the end of the frame
//! cuts the four corner squares to the window's rounded outline, whatever drew
//! there, and draws the frame's two rings back along it
//! (`title_bar.cornerShape`). Nothing outside the corner squares is touched.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");

pub const Corners = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    cut: wgpu.WGPURenderPipeline,
    rings: wgpu.WGPURenderPipeline,
    uniforms: wgpu.WGPUBuffer,
    bind_group: wgpu.WGPUBindGroup,

    /// The window's outline, in physical pixels of the frame.
    pub const Shape = struct {
        width: u32,
        height: u32,
        /// The frame's corner radius.
        radius: f32,
        /// The width of each of the frame's two rings.
        band: f32,
        /// The outer ring's colour, premultiplied.
        outer: [4]f32,
        /// The inner ring's colour over the frame's fill, premultiplied.
        inner: [4]f32,
    };

    const Uniforms = extern struct {
        size: [2]f32,
        radius: f32,
        band: f32,
        outer: [4]f32,
        inner: [4]f32,
    };

    /// The pass for frames of `format` (the frame the editor draws into:
    /// `Presenter.renderFormat`).
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, format: wgpu.WGPUTextureFormat) Corners {
        var layout_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        layout_entry.binding = 0;
        layout_entry.visibility = wgpu.WGPUShaderStage_Fragment;
        layout_entry.buffer = .{
            .nextInChain = null,
            .type = wgpu.WGPUBufferBindingType_Uniform,
            .hasDynamicOffset = @intFromBool(false),
            .minBindingSize = @sizeOf(Uniforms),
        };
        const bind_group_layout = pipeline_share.bindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = label,
            .entryCount = 1,
            .entries = &layout_entry,
        });
        defer pipeline_share.releaseBindGroupLayout(bind_group_layout);

        const uniforms = wgpu.wgpuDeviceCreateBuffer(device, &wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = label,
            .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            .size = @sizeOf(Uniforms),
            .mappedAtCreation = @intFromBool(false),
        });
        const group_entry = wgpu.WGPUBindGroupEntry{
            .nextInChain = null,
            .binding = 0,
            .buffer = uniforms,
            .offset = 0,
            .size = @sizeOf(Uniforms),
            .sampler = null,
            .textureView = null,
        };
        const bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = label,
            .layout = bind_group_layout,
            .entryCount = 1,
            .entries = &group_entry,
        });

        const source = @embedFile("../shaders/window_corners.wgsl");
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = .{ .data = source.ptr, .length = source.len },
        };
        const shader = pipeline_share.shaderModule(device, &wgpu.WGPUShaderModuleDescriptor{
            .nextInChain = @ptrCast(&wgsl),
            .label = label,
        });
        defer pipeline_share.releaseShaderModule(shader);
        const layouts = [_]wgpu.WGPUBindGroupLayout{bind_group_layout};
        const pipeline_layout = pipeline_share.pipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = label,
            .bindGroupLayoutCount = layouts.len,
            .bindGroupLayouts = &layouts,
        });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);

        // The frame times the coverage of the outline inset by both rings.
        const multiply = wgpu.WGPUBlendComponent{
            .operation = wgpu.WGPUBlendOperation_Add,
            .srcFactor = wgpu.WGPUBlendFactor_Zero,
            .dstFactor = wgpu.WGPUBlendFactor_SrcAlpha,
        };
        // The rings added where the cut left nothing.
        const add = wgpu.WGPUBlendComponent{
            .operation = wgpu.WGPUBlendOperation_Add,
            .srcFactor = wgpu.WGPUBlendFactor_One,
            .dstFactor = wgpu.WGPUBlendFactor_One,
        };
        return .{
            .device = device,
            .queue = queue,
            .cut = createPipeline(device, shader, pipeline_layout, format, "fs_cut", .{ .color = multiply, .alpha = multiply }),
            .rings = createPipeline(device, shader, pipeline_layout, format, "fs_rings", .{ .color = add, .alpha = add }),
            .uniforms = uniforms,
            .bind_group = bind_group,
        };
    }

    pub fn deinit(self: *Corners) void {
        pipeline_share.releaseRenderPipeline(self.cut);
        pipeline_share.releaseRenderPipeline(self.rings);
        wgpu.wgpuBindGroupRelease(self.bind_group);
        wgpu.wgpuBufferRelease(self.uniforms);
        self.* = undefined;
    }

    /// Record the pass into `encoder`, over the frame in `view`.
    pub fn encode(self: *Corners, encoder: wgpu.WGPUCommandEncoder, view: wgpu.WGPUTextureView, shape: Shape) void {
        const uniforms = Uniforms{
            .size = .{ @floatFromInt(shape.width), @floatFromInt(shape.height) },
            .radius = shape.radius,
            .band = shape.band,
            .outer = shape.outer,
            .inner = shape.inner,
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &uniforms, @sizeOf(Uniforms));
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = label,
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.cut);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.rings);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
    }
};

const label: wgpu.WGPUStringView = .{ .data = "window corners", .length = 14 };

fn createPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    format: wgpu.WGPUTextureFormat,
    comptime entry: []const u8,
    blend: wgpu.WGPUBlendState,
) wgpu.WGPURenderPipeline {
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = format,
        .blend = &blend,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    return pipeline_share.renderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = label,
        .layout = layout,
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
            .entryPoint = .{ .data = entry.ptr, .length = entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    });
}
