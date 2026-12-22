//! Some of the meshes drawn a second time against the depth the main pass left,
//! for a pass that has to know more of a surface than its color (`Spec`), and
//! what the screen-space reflections need to know of the glossy ones
//! (docs/RENDERING.md → "Screen-space reflections"): every mesh smooth enough
//! to mirror the screen, into three targets — its shading normal, roughness and
//! depth, the reflection the sky or a probe gave it, and what a reflected
//! radiance is multiplied by on its way into the picture
//! (`shaders/reflection_surface.wgsl`).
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
const surface_pipeline = @import("surface_pipeline.zig");
const passes = @import("passes.zig");
const gltf = @import("../assets/gltf.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const InstanceData = gpu_types.InstanceData;
const DrawCommand = forward.DrawCommand;
const PartSet = surface_pipeline.PartSet;

/// Pipelines kept for surfaces with depth; one past them is taken as its mesh is.
const max_deep = 32;

/// The three targets' formats: 20 bytes a pixel, 24 against WebGPU's limit of
/// 32 for what one pass writes.
pub const formats = [_]wgpu.WGPUTextureFormat{
    wgpu.WGPUTextureFormat_RGBA16Float,
    wgpu.WGPUTextureFormat_RGBA16Float,
    wgpu.WGPUTextureFormat_RGB10A2Unorm,
};

/// What such a drawing is of, and what it writes.
pub const Spec = struct {
    label: []const u8,
    /// Its module, unskinned and skinned (`sources`), and the one for surfaces
    /// with depth.
    plain: [2][]const u8,
    deep: [2][]const u8,
    /// As many as `formats` at most.
    targets: []const wgpu.WGPUTextureFormat,
    /// Whether it draws `draw`; `limit` is what `record` was given.
    takes: *const fn (draw: DrawCommand, instances: []const InstanceData, limit: f32) bool,
    /// The vertex stage of a surface with these parts.
    vertex: *const fn (parts: PartSet) []const u8,
    /// `[deep][translucent]`.
    fragment: [2][2][]const u8,
};

/// `after` behind the main pass's own shader, unskinned and skinned.
pub fn sources(comptime after: []const u8) [2][]const u8 {
    return .{ forward.main_shader_src ++ after, forward.skin_main_shader_src ++ after };
}

const reflection_source = @embedFile("../shaders/reflection_surface.wgsl");

/// The glossy surfaces, for the reflections.
pub const glossy = Spec{
    .label = "reflection_surface",
    .plain = sources(reflection_source),
    .deep = sources(surface_pipeline.surface_src ++ reflection_source ++ @embedFile("../shaders/reflection_deep.wgsl")),
    .targets = &formats,
    .takes = isGlossy,
    .vertex = surface_pipeline.vertexEntry,
    .fragment = .{
        .{ "fs_reflection_surface", "fs_reflection_surface_translucent" },
        .{ "fs_reflection_deep", "fs_reflection_deep_translucent" },
    },
};

/// Which pipeline a draw takes: the main pass's own choices.
const Variant = packed struct(u5) {
    skinned: bool,
    translucent: bool,
    double_sided: bool,
    uv1: bool,
    occlusion_map: bool,

    fn of(draw: DrawCommand) Variant {
        return .{ .skinned = draw.skin_vertex_buffer != null, .translucent = draw.translucent, .double_sided = draw.double_sided, .uv1 = draw.uv_pair_buffer != null, .occlusion_map = draw.occlusion_map };
    }
};

/// Whether `draw` can mirror the screen at all: one of its instances is lit
/// and smoother than `max_roughness`, or has a map that may make it so.
pub fn isGlossy(draw: DrawCommand, instances: []const InstanceData, max_roughness: f32) bool {
    if (draw.shadow_only or draw.custom != null or draw.indirect != null or draw.instance_count == 0) return false;
    // Glass is drawn after the reflections, so it is not in their picture.
    if (draw.seesThrough()) return false;
    const first: usize = draw.instance_offset;
    const end = @min(first + draw.instance_count, instances.len);
    if (first >= end) return false;
    for (instances[first..end]) |instance| {
        const unlit = instance.flags[1] > 0.5;
        const roughness = instance.normal_c1[3];
        // A roughness map only ever makes a surface smoother than its number,
        // and so does water.
        if (!unlit and (roughness < max_roughness or draw.roughness_map or draw.wear.wet)) return true;
    }
    return false;
}

pub const SurfacePass = struct {
    device: wgpu.WGPUDevice,
    spec: *const Spec,
    /// Built as a draw first needs each.
    pipelines: [1 << @bitSizeOf(Variant)]?wgpu.WGPURenderPipeline = @splat(null),
    /// The same for surfaces with depth (docs/RENDERING.md → "Depth in a
    /// surface"), which are where the eye's ray lands.
    deep: [max_deep]Deep = undefined,
    deep_count: u32 = 0,

    const Deep = struct {
        variant: Variant,
        parts: PartSet,
        pipeline: wgpu.WGPURenderPipeline,
    };

    pub fn init(device: wgpu.WGPUDevice, spec: *const Spec) SurfacePass {
        return .{ .device = device, .spec = spec };
    }

    pub fn deinit(self: *SurfacePass) void {
        for (self.pipelines) |pipeline| if (pipeline) |built| pipeline_share.releaseRenderPipeline(built);
        for (self.deep[0..self.deep_count]) |deep| pipeline_share.releaseRenderPipeline(deep.pipeline);
        self.* = undefined;
    }

    /// Make the pipelines the ones of `draws` it takes go through.
    pub fn prepare(self: *SurfacePass, pipeline: *const forward.ForwardPipeline, draws: []const DrawCommand, instances: []const InstanceData, limit: f32, hdr: bool) void {
        for (draws) |draw| {
            if (self.spec.takes(draw, instances, limit)) _ = self.pipelineFor(pipeline, draw, hdr);
        }
    }

    /// Record the ones of `draws` it takes into `targets`, cleared first to
    /// zero: nothing is here. `hdr` is what the main pass drew into.
    pub fn record(
        self: *SurfacePass,
        encoder: wgpu.WGPUCommandEncoder,
        pipeline: *const forward.ForwardPipeline,
        draws: []const DrawCommand,
        instances: []const InstanceData,
        limit: f32,
        hdr: bool,
        targets: []const wgpu.WGPUTextureView,
    ) void {
        self.prepare(pipeline, draws, instances, limit, hdr);
        var attachments: [formats.len]wgpu.WGPURenderPassColorAttachment = undefined;
        for (attachments[0..targets.len], targets) |*attachment, view| attachment.* = .{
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
            .label = label(self.spec.label),
            .colorAttachmentCount = targets.len,
            .colorAttachments = &attachments,
            .depthStencilAttachment = &depth,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        var bound_pipeline: ?wgpu.WGPURenderPipeline = null;
        var bound_scene: wgpu.WGPUBindGroup = null;
        for (draws) |draw| {
            if (!self.spec.takes(draw, instances, limit)) continue;
            const wanted = self.pipelineFor(pipeline, draw, hdr);
            if (bound_pipeline != wanted) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, wanted);
                bound_pipeline = wanted;
            }
            if (isDeep(pipeline, draw, hdr)) {
                // Four groups: an unskinned one binds the joints too and never
                // reads them.
                const unused: u32 = 0;
                if (draw.skin_vertex_buffer == null) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, pipeline.joint_bind_group, 1, &unused);
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 3, pipeline.surfaced.groupFor(draw), 0, null);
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
            if (draw.index_buffer) |index_buffer| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
                wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
            } else {
                wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
            }
        }
        passes.endRender(pass);
    }

    fn pipelineFor(self: *SurfacePass, pipeline: *const forward.ForwardPipeline, draw: DrawCommand, hdr: bool) wgpu.WGPURenderPipeline {
        const variant = Variant.of(draw);
        if (isDeep(pipeline, draw, hdr)) {
            for (self.deep[0..self.deep_count]) |deep| if (deep.variant == variant and deep.parts.eql(draw.surface)) return deep.pipeline;
            if (self.deep_count < max_deep) {
                const made = createPipeline(self.device, self.spec, pipeline, variant, draw.surface);
                self.deep[self.deep_count] = .{ .variant = variant, .parts = draw.surface, .pipeline = made };
                self.deep_count += 1;
                return made;
            }
        }
        const slot = &self.pipelines[@as(u5, @bitCast(variant))];
        if (slot.* == null) slot.* = createPipeline(self.device, self.spec, pipeline, variant, .empty);
        return slot.*.?;
    }

    /// Whether the main pass gave `draw` depth.
    fn isDeep(pipeline: *const forward.ForwardPipeline, draw: DrawCommand, hdr: bool) bool {
        return draw.ground == null and pipeline.surfaced.pipelineFor(pipeline, draw, hdr) != null;
    }
};

fn createPipeline(device: wgpu.WGPUDevice, spec: *const Spec, pipeline: *const forward.ForwardPipeline, variant: Variant, parts: PartSet) wgpu.WGPURenderPipeline {
    const deep = !parts.eql(.empty);
    const modules = if (deep) &spec.deep else &spec.plain;
    const shader = createShaderModule(device, spec.label, modules[@intFromBool(variant.skinned)]);
    defer pipeline_share.releaseShaderModule(shader);
    const group_layouts = [_]wgpu.WGPUBindGroupLayout{ pipeline.scene_bind_group_layout, pipeline.material_bind_group_layout, pipeline.joint_bind_group_layout, if (deep) pipeline.surfaced.groupLayout() else null };
    const layout = pipeline_share.pipelineLayout(device, &.{
        .nextInChain = null,
        .label = label(spec.label),
        .bindGroupLayoutCount = if (deep) 4 else if (variant.skinned) 3 else 2,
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
    const constants = forward.mapConstants(variant.uv1, variant.occlusion_map) ++ surface_pipeline.partConstants(parts);

    var targets: [formats.len]wgpu.WGPUColorTargetState = undefined;
    for (targets[0..spec.targets.len], spec.targets) |*target, format| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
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
        .label = label(spec.label),
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = label(spec.vertex(parts)),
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
            .entryPoint = label(spec.fragment[@intFromBool(deep)][@intFromBool(variant.translucent)]),
            // The parts' switches are the last ones.
            .constantCount = if (deep) constants.len else constants.len - surface_pipeline.part_count,
            .constants = &constants,
            .targetCount = spec.targets.len,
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
