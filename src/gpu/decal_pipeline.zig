//! The decal pass (docs/RENDERING.md → "Decals"): after the opaque pass and
//! before any translucent draw, every `Decal`'s box is drawn back faces only
//! and each pixel it covers is projected into the box from the opaque pass's
//! depth (`shaders/decals.wgsl`). There is no depth attachment — the scene
//! depth is READ, as a texture — so a decal never changes what the depth test
//! does for the draws after it.
//!
//! Group 0 is `ForwardPipeline.scene_bind_group` (the camera, the
//! Environment's fog), group 1 its material layout (the picture goes through
//! `AssetCache.materialGroup` like a sprite's), group 2 this pass's own: the
//! scene depth view and a uniform with the inverse view-projection. Two blend
//! modes — `alpha` paints, `multiply` darkens — each with an HDR twin for the
//! post-processing intermediate, built once at init.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");

/// One decal, per instance: its box (the entity's world matrix times
/// `Decal.size`) and that box's inverse, both column-major as WGSL reads
/// them, the tint, and the normal fade. 160 bytes.
pub const DecalInstance = extern struct {
    model_c0: [4]f32,
    model_c1: [4]f32,
    model_c2: [4]f32,
    model_c3: [4]f32,
    inverse_c0: [4]f32,
    inverse_c1: [4]f32,
    inverse_c2: [4]f32,
    inverse_c3: [4]f32,
    /// Straight RGBA 0..1, linear.
    color: [4]f32,
    /// `.x` normal fade 0..1; `.yzw` unused.
    params: [4]f32,

    /// The instance for a box placed by the row-vector `box` matrix (zmath's
    /// memory order is what WGSL reads as column-major — `math.matToColMajor`).
    pub fn init(box: math.Mat, inverse: math.Mat, color: math.Vec, normal_fade: f32) DecalInstance {
        return .{
            .model_c0 = box[0],
            .model_c1 = box[1],
            .model_c2 = box[2],
            .model_c3 = box[3],
            .inverse_c0 = inverse[0],
            .inverse_c1 = inverse[1],
            .inverse_c2 = inverse[2],
            .inverse_c3 = inverse[3],
            .color = .{ color[0], color[1], color[2], color[3] },
            .params = .{ normal_fade, 0, 0, 0 },
        };
    }
};

/// The pass's own uniform (`DecalFrame` in the shader). 80 bytes.
pub const FrameUniform = extern struct {
    inv_view_proj: [16]f32,
    /// `.xy` the target's size in pixels.
    screen: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(DecalInstance) == 160);
    std.debug.assert(@sizeOf(FrameUniform) == 80);
}

/// How a run of decals meets the surface (`components.DecalBlend`, kept as
/// its own type so this file needs nothing from the ECS layer).
pub const Blend = enum(u8) { alpha, multiply };

/// One instanced draw: `instance_count` decals from `instance_offset`, in the
/// order they land, all wearing `material_bind_group` with `blend`.
pub const DrawCommand = struct {
    instance_offset: u32,
    instance_count: u32,
    material_bind_group: wgpu.WGPUBindGroup,
    blend: Blend,
};

/// Vertices of the procedural box: six faces of two triangles.
const box_vertices: u32 = 36;

pub const DecalPipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// `[blend][hdr]`.
    pipelines: [2][2]wgpu.WGPURenderPipeline,
    frame_layout: wgpu.WGPUBindGroupLayout,
    frame_buffer: wgpu.WGPUBuffer,
    /// The scene depth view + the frame uniform; rebuilt when the depth
    /// texture is replaced (`depth_generation`, never the view's address —
    /// docs/RENDERING.md → "Traps").
    frame_group: wgpu.WGPUBindGroup = null,
    depth_view: wgpu.WGPUTextureView = null,
    depth_generation: u64 = 0,
    instance_buffer: wgpu.WGPUBuffer,
    instance_capacity: u32,

    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        color_format: wgpu.WGPUTextureFormat,
        hdr_format: wgpu.WGPUTextureFormat,
        scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
        material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    ) DecalPipeline {
        const shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/decals.wgsl");
        const shader = createShaderModule(device, "decal_shader", shader_src);
        defer pipeline_share.releaseShaderModule(shader);

        var entries: [2]wgpu.WGPUBindGroupLayoutEntry = .{ std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry), std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry) };
        entries[0].binding = 0;
        entries[0].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        entries[1].binding = 1;
        entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[1].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(FrameUniform) };
        const frame_layout = pipeline_share.bindGroupLayout(device, &.{ .entryCount = entries.len, .entries = &entries });

        const layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bind_group_layout, material_bind_group_layout, frame_layout };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{
            .label = .{ .data = "decal_pl", .length = 8 },
            .bindGroupLayoutCount = layouts.len,
            .bindGroupLayouts = &layouts,
        });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);

        var pipelines: [2][2]wgpu.WGPURenderPipeline = undefined;
        pipelines[@backingInt(Blend.alpha)][0] = createPipeline(device, shader, pipeline_layout, color_format, .alpha, "fs_alpha");
        pipelines[@backingInt(Blend.alpha)][1] = createPipeline(device, shader, pipeline_layout, hdr_format, .alpha, "fs_alpha_hdr");
        pipelines[@backingInt(Blend.multiply)][0] = createPipeline(device, shader, pipeline_layout, color_format, .multiply, "fs_multiply");
        pipelines[@backingInt(Blend.multiply)][1] = createPipeline(device, shader, pipeline_layout, hdr_format, .multiply, "fs_multiply_hdr");

        const frame_buffer = createBuffer(device, "decal_frame", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(FrameUniform));
        const initial_capacity: u32 = 16;
        return .{
            .device = device,
            .queue = queue,
            .pipelines = pipelines,
            .frame_layout = frame_layout,
            .frame_buffer = frame_buffer,
            .instance_buffer = createBuffer(device, "decal_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, initial_capacity) * @sizeOf(DecalInstance)),
            .instance_capacity = initial_capacity,
        };
    }

    pub fn deinit(self: *DecalPipeline) void {
        for (self.pipelines) |pair| {
            for (pair) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        if (self.frame_group) |group| wgpu.wgpuBindGroupRelease(group);
        pipeline_share.releaseBindGroupLayout(self.frame_layout);
        wgpu.wgpuBufferRelease(self.frame_buffer);
        wgpu.wgpuBufferRelease(self.instance_buffer);
    }

    /// Draw `draws` over `instances` into `target_view`, projecting onto the
    /// depth in `depth_view` (the forward pipeline's, generation
    /// `depth_generation`). A no-op with no draws: no encoder, no pass.
    pub fn render(
        self: *DecalPipeline,
        scene_bind_group: wgpu.WGPUBindGroup,
        target_view: wgpu.WGPUTextureView,
        depth_view: wgpu.WGPUTextureView,
        depth_generation: u64,
        inv_view_proj: math.Mat,
        width: u32,
        height: u32,
        instances: []const DecalInstance,
        draws: []const DrawCommand,
        hdr: bool,
    ) void {
        if (draws.len == 0 or instances.len == 0) return;
        self.ensureCapacity(@intCast(instances.len));
        wgpu.wgpuQueueWriteBuffer(self.queue, self.instance_buffer, 0, instances.ptr, instances.len * @sizeOf(DecalInstance));
        const frame = FrameUniform{
            .inv_view_proj = math.matToColMajor(inv_view_proj),
            .screen = .{ @floatFromInt(width), @floatFromInt(height), 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.frame_buffer, 0, &frame, @sizeOf(FrameUniform));
        self.bindDepth(depth_view, depth_generation);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = .{ .data = "decals", .length = 6 } });
        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = passes.beginRender(encoder, &.{
            .label = .{ .data = "decals", .length = 6 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.frame_group, 0, null);
        var current: ?wgpu.WGPURenderPipeline = null;
        for (draws) |draw| {
            const pipeline = self.pipelines[@backingInt(draw.blend)][@intFromBool(hdr)];
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(DecalInstance), @as(u64, draw.instance_count) * @sizeOf(DecalInstance));
            wgpu.wgpuRenderPassEncoderDraw(pass, box_vertices, draw.instance_count, 0, 0);
        }
        passes.endRender(pass);
        const commands = wgpu.wgpuCommandEncoderFinish(encoder, &.{ .label = .{ .data = "decals", .length = 6 } });
        wgpu.wgpuQueueSubmit(self.queue, 1, &commands);
        wgpu.wgpuCommandBufferRelease(commands);
        wgpu.wgpuCommandEncoderRelease(encoder);
    }

    /// Grow the instance buffer (2x) to hold `count` decals. Called once per
    /// frame, before the one upload — never between two writes.
    fn ensureCapacity(self: *DecalPipeline, count: u32) void {
        if (count <= self.instance_capacity) return;
        var capacity = self.instance_capacity;
        while (capacity < count) capacity *= 2;
        wgpu.wgpuBufferRelease(self.instance_buffer);
        self.instance_buffer = createBuffer(self.device, "decal_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, capacity) * @sizeOf(DecalInstance));
        self.instance_capacity = capacity;
    }

    /// Point group 2 at the current scene depth, rebuilding it only when the
    /// depth texture was replaced.
    fn bindDepth(self: *DecalPipeline, depth_view: wgpu.WGPUTextureView, depth_generation: u64) void {
        if (self.frame_group != null and self.depth_view == depth_view and self.depth_generation == depth_generation) return;
        if (self.frame_group) |group| wgpu.wgpuBindGroupRelease(group);
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .binding = 0, .textureView = depth_view },
            .{ .binding = 1, .buffer = self.frame_buffer, .offset = 0, .size = @sizeOf(FrameUniform) },
        };
        self.frame_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .layout = self.frame_layout, .entryCount = entries.len, .entries = &entries });
        self.depth_view = depth_view;
        self.depth_generation = depth_generation;
    }
};

fn createPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    color_format: wgpu.WGPUTextureFormat,
    blend: Blend,
    fragment_entry: []const u8,
) wgpu.WGPURenderPipeline {
    var attributes: [10]wgpu.WGPUVertexAttribute = undefined;
    for (&attributes, 0..) |*attribute, index| {
        attribute.* = .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = index * 16, .shaderLocation = @intCast(index) };
    }
    const vertex_layout = wgpu.WGPUVertexBufferLayout{
        .arrayStride = @sizeOf(DecalInstance),
        .stepMode = wgpu.WGPUVertexStepMode_Instance,
        .attributeCount = attributes.len,
        .attributes = &attributes,
    };
    const blend_state: wgpu.WGPUBlendState = switch (blend) {
        // Painted: standard translucency, the target's own alpha kept.
        .alpha => .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        },
        // Darkening: `src * dst`; the shader writes the factor.
        .multiply => .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Dst, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        },
    };
    const target = wgpu.WGPUColorTargetState{ .format = color_format, .blend = &blend_state, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .label = .{ .data = "decals", .length = 6 },
        .layout = layout,
        .vertex = .{
            .module = shader,
            .entryPoint = .{ .data = "vs_main", .length = 7 },
            .bufferCount = 1,
            .buffers = &vertex_layout,
        },
        // Back faces only: every pixel of the box's footprint exactly once,
        // from outside or inside it.
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_Front },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &.{
            .module = shader,
            .entryPoint = .{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .targetCount = 1,
            .targets = &target,
        },
    });
}

fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = .{ .data = label.ptr, .length = label.len } });
}

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = .{ .data = label.ptr, .length = label.len }, .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}
