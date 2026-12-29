//! Some of the meshes drawn a second time against the depth the main pass left,
//! for a pass that has to know more of a surface than its color (`Spec`), and
//! what the screen-space reflections need to know of the glossy ones
//! (docs/RENDERING.md → "Screen-space reflections"): every mesh smooth enough
//! to mirror the screen, into three targets — its shading normal, roughness and
//! depth, the reflection the sky or a probe gave it, and what a reflected
//! radiance is multiplied by on its way into the picture
//! (`shaders/reflection_surface.wgsl`).
//!
//! A draw left out is always safe: it
//! hides what is behind it through the depth buffer, it is mirrored like
//! anything else in the picture, and only does not mirror. That is the case
//! for a custom material without a mirror function and for a GPU-driven crowd.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const passes = @import("passes.zig");
const gltf = @import("../assets/gltf.zig");
const log = @import("../util/log.zig").scoped(.render);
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
    /// It writes light, which is another in a frame with light probes.
    lit: bool,
    /// The vertex stage of a surface with these parts.
    vertex: *const fn (parts: PartSet) []const u8,
    /// `[deep][translucent]`.
    fragment: [2][2][]const u8,
    /// Whether it wants a surface as the weather leaves it, and not as it is dry.
    weathered: bool,
    /// A custom shader can write these targets with its own fragment stage.
    custom_mirrors: bool = false,
};

/// `after` behind the main pass's own shader, unskinned and skinned.
pub fn sources(comptime after: []const u8) [2][]const u8 {
    return .{ forward.main_shader_src ++ after, forward.skin_main_shader_src ++ after };
}

/// `after` behind the shader of the surfaces that are more than that.
pub fn deepSources(comptime after: []const u8) [2][]const u8 {
    return .{ surface_pipeline.module_src[0] ++ after, surface_pipeline.module_src[1] ++ after };
}

const reflection_source = @embedFile("../shaders/reflection_output.wgsl") ++ @embedFile("../shaders/reflection_surface.wgsl");

/// The glossy surfaces, for the reflections.
pub const glossy = Spec{
    .label = "reflection_surface",
    .plain = sources(reflection_source),
    .deep = deepSources(reflection_source ++ @embedFile("../shaders/reflection_deep.wgsl")),
    .targets = &formats,
    .takes = isGlossy,
    .lit = true,
    .vertex = surface_pipeline.vertexEntry,
    .fragment = .{
        .{ "fs_reflection_surface", "fs_reflection_surface_translucent" },
        .{ "fs_reflection_deep", "fs_reflection_deep_translucent" },
    },
    .weathered = true,
    .custom_mirrors = true,
};

/// Which pipeline a draw takes: the main pass's own choices.
pub const Variant = packed struct(u8) {
    skinned: bool,
    translucent: bool,
    double_sided: bool,
    uv1: bool,
    occlusion_map: bool,
    probes: bool,
    weather: forward.Weathering,

    fn of(pipeline: *const forward.ForwardPipeline, draw: DrawCommand) Variant {
        return .{ .skinned = draw.skin_vertex_buffer != null, .translucent = draw.translucent, .double_sided = draw.double_sided, .uv1 = draw.uv_pair_buffer != null, .occlusion_map = draw.occlusion_map, .probes = pipeline.probes, .weather = if (draw.translucent) .none else pipeline.weathered };
    }

    /// Of a draw the main pass has go through `v`.
    pub fn ofLit(v: forward.LitVariant) Variant {
        return .{ .skinned = v.skinned, .translucent = v.translucent, .double_sided = v.double_sided, .uv1 = v.uv1, .occlusion_map = v.occlusion_map, .probes = v.probes, .weather = v.weather };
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
    if (draw.shadow_only or draw.indirect != null or draw.instance_count == 0) return false;
    // Glass is drawn after the reflections, so it is not in their picture.
    if (draw.seesThrough()) return false;
    // Such water mirrors the picture by itself (`shaders/water.wgsl`).
    if (draw.water != null) return false;
    // Only the shader knows the roughness of a custom pixel. It may be
    // glossy even on a matte or unlit instance, or a kept run of models.
    if (draw.custom) |custom| return !draw.fur and custom.mayMirror();
    // A roughness map only ever makes a surface smoother than its number, and
    // so does water.
    const smoother = draw.roughness_map or draw.wear.wet;
    if (draw.smoothest) |roughness| return roughness < max_roughness or (smoother and roughness < std.math.inf(f32));
    const first: usize = draw.instance_offset;
    const end = @min(first + draw.instance_count, instances.len);
    if (first >= end) return false;
    for (instances[first..end]) |instance| {
        const unlit = instance.flags[1] > 0.5;
        const roughness = instance.normal_c1[3];
        if (!unlit and (roughness < max_roughness or smoother)) return true;
    }
    return false;
}

/// All that one of its pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    base: forward.PipelineBase,
    spec: *const Spec,
    variant: Variant,
    parts: PartSet,
    /// Group 3's, for a surface with parts.
    surfaces: wgpu.WGPUBindGroupLayout,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        return createPipeline(self);
    }
};

pub const SurfacePass = struct {
    device: wgpu.WGPUDevice,
    spec: *const Spec,
    /// Built as a draw first needs each.
    pipelines: [1 << @bitSizeOf(Variant)]pipeline_builder.Slot = @splat(.{}),
    /// The same for surfaces with depth (docs/RENDERING.md → "Depth in a
    /// surface"), which are where the eye's ray lands.
    deep: [max_deep]Deep = undefined,
    deep_count: u32 = 0,
    /// Whether one past them was said.
    warned: bool = false,

    const Deep = struct {
        variant: Variant,
        parts: PartSet,
        slot: pipeline_builder.Slot = .{},
    };

    /// What one draw goes through.
    const Choice = struct {
        pipeline: wgpu.WGPURenderPipeline,
        /// With what the surface has beyond its maps, in group 3.
        deep: bool,
        custom: bool = false,
    };

    pub fn init(device: wgpu.WGPUDevice, spec: *const Spec) SurfacePass {
        return .{ .device = device, .spec = spec };
    }

    pub fn deinit(self: *SurfacePass) void {
        for (&self.pipelines) |*slot| slot.release();
        for (self.deep[0..self.deep_count]) |*deep| deep.slot.release();
        self.* = undefined;
    }

    /// Make the pipelines the ones of `draws` it takes go through, and say
    /// whether each of them has one.
    pub fn prepare(self: *SurfacePass, pipeline: *forward.ForwardPipeline, draws: []const DrawCommand, instances: []const InstanceData, limit: f32, hdr: bool) bool {
        var whole = true;
        for (draws) |draw| {
            if (self.spec.takes(draw, instances, smoothUnder(pipeline, draw, limit)) and self.choose(pipeline, draw, hdr) == null) whole = false;
        }
        return whole;
    }

    /// Record the ones of `draws` it takes into `targets`, cleared first to
    /// zero: nothing is here. One that has no pipeline yet stays out. `hdr` is
    /// what the main pass drew into.
    pub fn record(
        self: *SurfacePass,
        encoder: wgpu.WGPUCommandEncoder,
        pipeline: *forward.ForwardPipeline,
        draws: []const DrawCommand,
        instances: []const InstanceData,
        limit: f32,
        hdr: bool,
        targets: []const wgpu.WGPUTextureView,
    ) void {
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
            if (!self.spec.takes(draw, instances, smoothUnder(pipeline, draw, limit))) continue;
            const chosen = self.choose(pipeline, draw, hdr) orelse continue;
            if (bound_pipeline != chosen.pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, chosen.pipeline);
                bound_pipeline = chosen.pipeline;
            }
            if (chosen.deep) {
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
            if (chosen.custom) {
                if (draw.skin_vertex_buffer == null) forward.bindCustomColors(pass, &draw);
            } else if (draw.uv_pair_buffer) |uvs| wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, forward.uvPairSlot(draw.skin_vertex_buffer != null), uvs, 0, @as(u64, draw.vertex_count) * forward.uv_pair_stride);
            forward.encodeSeen(pass, &draw);
        }
        passes.endRender(pass);
    }

    /// What `draw` goes through, or null: nothing yet.
    fn choose(self: *SurfacePass, pipeline: *forward.ForwardPipeline, draw: DrawCommand, hdr: bool) ?Choice {
        if (self.spec.custom_mirrors) if (draw.custom) |custom| {
            // A deferred main kind can have failed to compile.
            if (custom.kinds[@intFromBool(hdr)] == null) return null;
            return .{ .pipeline = custom.mirror orelse return null, .deep = false, .custom = true };
        };
        const variant = self.asDrawn(.of(pipeline, draw));
        if (draw.ground == null and pipeline.surfaced.knows(pipeline, draw, hdr)) {
            const own = self.ask(pipeline, variant, draw.surface);
            if (pipeline.surfaced.pipelineFor(pipeline, draw, hdr) != null) if (own) |there| return .{ .pipeline = there, .deep = self.deepSlot(variant, draw.surface) != null };
            // Until both are there it is what the main pass draws meanwhile, a
            // plain mesh. Nothing is made for so short a time.
            const plain = self.pipelines[@as(u8, @bitCast(variant))].pipeline orelse return null;
            return .{ .pipeline = plain, .deep = false };
        }
        return .{ .pipeline = self.ask(pipeline, variant, .empty) orelse return null, .deep = false };
    }

    /// `SurfacePipelines.forgetWeather`, for those with depth. The plain ones
    /// have a place each.
    pub fn forgetWeather(self: *SurfacePass, now: forward.Weathering) void {
        if (self.deep_count <= max_deep / 2) return;
        var kept: u32 = 0;
        for (self.deep[0..self.deep_count]) |*deep| {
            if (!deep.variant.translucent and deep.variant.weather != now and deep.slot.order == null) {
                deep.slot.release();
                continue;
            }
            self.deep[kept] = deep.*;
            kept += 1;
        }
        self.deep_count = kept;
    }

    /// `variant` as this pass has it (`Spec.weathered`).
    fn asDrawn(self: *const SurfacePass, variant: Variant) Variant {
        var one = variant;
        one.probes = variant.probes and self.spec.lit;
        if (!self.spec.weathered) one.weather = .none;
        return one;
    }

    /// The pipeline of such a mesh whose surface has `parts`, or null: it is
    /// still being made.
    pub fn ask(self: *SurfacePass, pipeline: *forward.ForwardPipeline, wanted: Variant, parts: PartSet) ?wgpu.WGPURenderPipeline {
        const variant = self.asDrawn(wanted);
        const deep = self.deepSlot(variant, parts);
        const slot = deep orelse &self.pipelines[@as(u8, @bitCast(variant))];
        if (slot.pipeline) |there| return there;
        return pipeline.builder.get(slot, .{ .pass = .{
            .base = pipeline.base(),
            .spec = self.spec,
            .variant = variant,
            .parts = if (deep != null) parts else .empty,
            .surfaces = if (deep != null) pipeline.surfaced.groupLayout() else null,
        } });
    }

    /// The place for a surface with `parts`, or null: it is taken as its mesh is.
    fn deepSlot(self: *SurfacePass, variant: Variant, parts: PartSet) ?*pipeline_builder.Slot {
        if (parts.eql(.empty)) return null;
        for (self.deep[0..self.deep_count]) |*deep| if (deep.variant == variant and deep.parts.eql(parts)) return &deep.slot;
        if (self.deep_count == max_deep) {
            if (!self.warned) log.warn("more than {d} kinds of surface with depth, detail or wear: to a reflection or a decal the rest are as flat and clean as their meshes", .{max_deep});
            self.warned = true;
            return null;
        }
        const deep = &self.deep[self.deep_count];
        deep.* = .{ .variant = variant, .parts = parts };
        self.deep_count += 1;
        return &deep.slot;
    }
};

/// Colour attachments for the built-in passes and the custom mirror stage.
pub fn colorTargets(wanted: []const wgpu.WGPUTextureFormat) [formats.len]wgpu.WGPUColorTargetState {
    var targets: [formats.len]wgpu.WGPUColorTargetState = undefined;
    for (targets[0..wanted.len], wanted) |*target, format| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return targets;
}

/// Test the same depth, with the same nudge, for all surface pipelines.
pub fn depthState(translucent: bool) wgpu.WGPUDepthStencilState {
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    return wgpu.WGPUDepthStencilState{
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
        .depthBias = if (translucent) 0 else -4,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
}

fn createPipeline(recipe: *const Recipe) wgpu.WGPURenderPipeline {
    const device = recipe.base.device;
    const spec = recipe.spec;
    const variant = recipe.variant;
    const parts = recipe.parts;
    const deep = !parts.eql(.empty);
    const modules = if (deep) &spec.deep else &spec.plain;
    const shader = createShaderModule(device, spec.label, modules[@intFromBool(variant.skinned)]);
    defer pipeline_share.releaseShaderModule(shader);
    const group_layouts = [_]wgpu.WGPUBindGroupLayout{ recipe.base.scene, recipe.base.material, recipe.base.joints, recipe.surfaces };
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
    const constants = forward.mapConstants(variant.uv1, variant.occlusion_map) ++ forward.probeConstants(variant.probes, variant.translucent) ++ forward.weatherConstants(variant.weather, !variant.skinned) ++ surface_pipeline.partConstants(parts);

    const targets = colorTargets(spec.targets);
    const depth = depthState(variant.translucent);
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
