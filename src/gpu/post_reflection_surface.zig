//! What the screen-space reflections need to know about the glossy surfaces
//! (docs/RENDERING.md → "Screen-space reflections"): every mesh smooth enough
//! to mirror the screen, drawn a second time against the depth the main pass
//! left, into three targets — its shading normal, roughness and depth, the
//! reflection the sky or a probe gave it, and what a reflected radiance is
//! multiplied by on its way into the picture (`shaders/reflection_surface.wgsl`).
//!
//! The main pass and its shaders know nothing of it, so a frame without
//! reflections is the frame it always was. A draw left out is always safe: it
//! hides what is behind it through the depth buffer, it is mirrored like
//! anything else in the picture, and only does not mirror. That is the case
//! for a custom material (its shader decides its own light, and nothing here
//! can know how) and for a GPU-driven crowd.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const gltf = @import("../assets/gltf.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const InstanceData = gpu_types.InstanceData;
const DrawCommand = forward.DrawCommand;

/// The three targets' formats: 20 bytes a pixel, 24 against WebGPU's limit of
/// 32 for what one pass writes.
pub const formats = [_]wgpu.WGPUTextureFormat{
    wgpu.WGPUTextureFormat_RGBA16Float,
    wgpu.WGPUTextureFormat_RGBA16Float,
    wgpu.WGPUTextureFormat_RGB10A2Unorm,
};

const fragment_source = @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ @embedFile("../shaders/reflection_surface.wgsl");
const shader_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++ @embedFile("../shaders/standard_vs.wgsl") ++ fragment_source;
const skin_shader_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/vertex_io_skin.wgsl") ++ @embedFile("../shaders/standard_skin_vs.wgsl") ++ fragment_source;

/// Which pipeline a draw takes: the main pass's own choices.
const Variant = packed struct(u7) {
    skinned: bool,
    translucent: bool,
    double_sided: bool,
    uv1: bool,
    occlusion_map: bool,
    weather: forward.Weathering,

    fn of(pipeline: *const forward.ForwardPipeline, draw: DrawCommand) Variant {
        return .{ .skinned = draw.skin_vertex_buffer != null, .translucent = draw.translucent, .double_sided = draw.double_sided, .uv1 = draw.uv_pair_buffer != null, .occlusion_map = draw.occlusion_map, .weather = if (draw.translucent) .none else pipeline.weathered };
    }
};

/// How rough a surface may be, dry, and still mirror: any that is out in the
/// rain may have water standing on it, and each pixel says for itself. The
/// ground's own materials are not among a reflection's (`height_ground.zig`).
pub fn smoothUnder(pipeline: *const forward.ForwardPipeline, draw: DrawCommand, max_roughness: f32) f32 {
    const wet = pipeline.wet and !draw.translucent and draw.ground == null;
    return if (wet) std.math.inf(f32) else max_roughness;
}

/// Whether `draw` can mirror the screen at all: one of its instances is lit
/// and smoother than `max_roughness`, or has a map that may make it so.
pub fn isGlossy(draw: DrawCommand, instances: []const InstanceData, max_roughness: f32) bool {
    if (draw.shadow_only or draw.custom != null or draw.indirect != null or draw.instance_count == 0) return false;
    // Glass is drawn after the reflections, so it is not in their picture.
    if (draw.seesThrough()) return false;
    if (draw.smoothest) |roughness| return roughness < max_roughness or (draw.roughness_map and roughness < std.math.inf(f32));
    const first: usize = draw.instance_offset;
    const end = @min(first + draw.instance_count, instances.len);
    if (first >= end) return false;
    for (instances[first..end]) |instance| {
        const unlit = instance.flags[1] > 0.5;
        const roughness = instance.normal_c1[3];
        // A roughness map only ever makes a surface smoother than its number.
        if (!unlit and (roughness < max_roughness or draw.roughness_map)) return true;
    }
    return false;
}

pub const SurfacePass = struct {
    device: wgpu.WGPUDevice,
    /// Built as a draw first needs each.
    pipelines: [1 << @bitSizeOf(Variant)]?wgpu.WGPURenderPipeline = @splat(null),

    pub fn init(device: wgpu.WGPUDevice) SurfacePass {
        return .{ .device = device };
    }

    pub fn deinit(self: *SurfacePass) void {
        for (self.pipelines) |pipeline| if (pipeline) |built| pipeline_share.releaseRenderPipeline(built);
        self.* = undefined;
    }

    /// Record the glossy ones of `draws` into `targets`, cleared first to
    /// "nothing here mirrors".
    pub fn record(
        self: *SurfacePass,
        encoder: wgpu.WGPUCommandEncoder,
        pipeline: *const forward.ForwardPipeline,
        draws: []const DrawCommand,
        instances: []const InstanceData,
        max_roughness: f32,
        targets: [formats.len]wgpu.WGPUTextureView,
    ) void {
        for (draws) |draw| {
            if (isGlossy(draw, instances, smoothUnder(pipeline, draw, max_roughness))) _ = self.pipelineFor(pipeline, .of(pipeline, draw));
        }
        var attachments: [formats.len]wgpu.WGPURenderPassColorAttachment = undefined;
        for (&attachments, targets) |*attachment, view| attachment.* = .{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        // Tested, never written: a read-only attachment declares no load or
        // store (`gpu/particle_pipeline.zig`).
        const depth = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = pipeline.depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Undefined,
            .depthStoreOp = wgpu.WGPUStoreOp_Undefined,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(true),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("reflection_surface"),
            .colorAttachmentCount = attachments.len,
            .colorAttachments = &attachments,
            .depthStencilAttachment = &depth,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        var bound_pipeline: ?wgpu.WGPURenderPipeline = null;
        var bound_scene: wgpu.WGPUBindGroup = null;
        for (draws) |draw| {
            if (!isGlossy(draw, instances, smoothUnder(pipeline, draw, max_roughness))) continue;
            const wanted = self.pipelineFor(pipeline, .of(pipeline, draw));
            if (bound_pipeline != wanted) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, wanted);
                bound_pipeline = wanted;
            }
            // A draw inside a reflection probe was lit through its own group.
            const scene_group = draw.scene_bind_group orelse pipeline.scene_bind_group;
            if (bound_scene != scene_group) {
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene_group, 0, null);
                bound_scene = scene_group;
            }
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group orelse pipeline.default_material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
            if (draw.skin_vertex_buffer) |skin| {
                wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, skin, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
                var dynamic_offset: u32 = draw.joint_offset;
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, pipeline.joint_bind_group, 1, &dynamic_offset);
            }
            if (draw.uv_pair_buffer) |uvs| wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, forward.uvPairSlot(draw.skin_vertex_buffer != null), uvs, 0, @as(u64, draw.vertex_count) * forward.uv_pair_stride);
            forward.encodeSeen(pass, &draw);
        }
        passes.endRender(pass);
    }

    fn pipelineFor(self: *SurfacePass, pipeline: *const forward.ForwardPipeline, variant: Variant) wgpu.WGPURenderPipeline {
        const slot = &self.pipelines[@as(u7, @bitCast(variant))];
        if (slot.* == null) slot.* = createPipeline(self.device, pipeline, variant);
        return slot.*.?;
    }
};

fn createPipeline(device: wgpu.WGPUDevice, pipeline: *const forward.ForwardPipeline, variant: Variant) wgpu.WGPURenderPipeline {
    const shader = createShaderModule(device, "reflection_surface", if (variant.skinned) skin_shader_source else shader_source);
    defer pipeline_share.releaseShaderModule(shader);
    const group_layouts = [_]wgpu.WGPUBindGroupLayout{ pipeline.scene_bind_group_layout, pipeline.material_bind_group_layout, pipeline.joint_bind_group_layout };
    const layout = pipeline_share.pipelineLayout(device, &.{
        .nextInChain = null,
        .label = label("reflection_surface_pl"),
        .bindGroupLayoutCount = if (variant.skinned) 3 else 2,
        .bindGroupLayouts = &group_layouts,
    });
    defer pipeline_share.releasePipelineLayout(layout);

    // The main pass's own vertex buffers (`forward_pipeline.createMainPipeline`,
    // `createSkinMainPipeline`): the mesh, the instance, the joints.
    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    var instance_attributes: [@sizeOf(InstanceData) / 16]wgpu.WGPUVertexAttribute = undefined;
    for (&instance_attributes, 0..) |*attribute, index| attribute.* = .{
        .format = wgpu.WGPUVertexFormat_Float32x4,
        .offset = index * 16,
        .shaderLocation = @intCast(3 + index),
    };
    const skin_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    var buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attributes.len, .attributes = &skin_attributes },
        undefined,
    };
    const buffer_count = forward.placeUvPairs(&buffers, variant.skinned, variant.uv1);
    const constants = forward.mapConstants(variant.uv1, variant.occlusion_map) ++ forward.weatherConstants(variant.weather, !variant.skinned);

    var targets: [formats.len]wgpu.WGPUColorTargetState = undefined;
    for (&targets, formats) |*target, format| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(false),
        // The same vertices through the same matrices land on the depth the
        // main pass wrote, or on its last bit: a nudge toward the camera
        // keeps that bit from losing the surface.
        .depthCompare = wgpu.WGPUCompareFunction_LessEqual,
        .stencilFront = keep,
        .stencilBack = keep,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = if (variant.translucent) 0 else -4,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("reflection_surface"),
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = label("vs_main"),
            .constantCount = 0,
            .constants = null,
            .bufferCount = buffer_count,
            .buffers = &buffers,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (variant.double_sided) wgpu.WGPUCullMode_None else wgpu.WGPUCullMode_Back,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = label(if (variant.translucent) "fs_reflection_surface_translucent" else "fs_reflection_surface"),
            .constantCount = constants.len,
            .constants = &constants,
            .targetCount = targets.len,
            .targets = &targets,
        },
    });
}

pub fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

pub fn createShaderModule(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}
