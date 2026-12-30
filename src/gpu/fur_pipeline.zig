//! Instanced shells. The skin and its hull share the vertex and joint buffers.
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const share = @import("pipeline_share.zig");
const Slot = @import("pipeline_builder.zig").Slot;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const Skin = @import("../assets/gltf.zig").SkinVertex;
const Instance = @import("gpu_types.zig").InstanceData;
const Pipeline = forward.ForwardPipeline;
const Pass = enum(u8) { ldr, hdr, shadow, detailed_shadow, undercoat };

fn shadowPass(layers: u8) Pass {
    return if (layers > 2) .detailed_shadow else .shadow;
}

fn isShadow(kind: Pass) bool {
    return kind == .shadow or kind == .detailed_shadow or kind == .undercoat;
}

fn label(s: []const u8) wgpu.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}

/// Lazy variants for rigid and animated meshes in each pass.
pub const Pipelines = struct {
    map_layout: wgpu.WGPUBindGroupLayout = null,
    undercoat_layout: wgpu.WGPUBindGroupLayout = null,
    /// By whether light bounces (`ForwardPipeline.probes`), the mesh and the pass. A shadow is the same in both.
    variants: [2][2][5]Slot = @splat(@splat(@splat(.{}))),

    /// Shared only by coat passes. The shape and state maps are read in both stages.
    pub fn layout(self: *Pipelines, device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
        if (self.map_layout == null) {
            const both = wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment;
            const tex = wgpu.WGPUTextureBindingLayout{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = 0 };
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                forward.bindGroupLayoutEntry(8, both, .{ .texture = tex }),
                forward.bindGroupLayoutEntry(9, wgpu.WGPUShaderStage_Fragment, .{ .texture = tex }),
                forward.bindGroupLayoutEntry(10, both, .{ .texture = tex }),
                forward.bindGroupLayoutEntry(12, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2DArray, .multisampled = 0 } }),
                forward.bindGroupLayoutEntry(13, wgpu.WGPUShaderStage_Vertex, .{ .storage = undercoat_buffer }),
                forward.bindGroupLayoutEntry(14, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2DArray, .multisampled = 0 } }),
                forward.bindGroupLayoutEntry(11, both, .{ .sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering } }),
            };
            self.map_layout = share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("fur"), .entryCount = entries.len, .entries = &entries });
        }
        return self.map_layout;
    }

    /// The undercoat alone: the map it is drawn into is in the other group.
    pub fn undercoatLayout(self: *Pipelines, device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
        if (self.undercoat_layout == null) {
            const entry = forward.bindGroupLayoutEntry(13, wgpu.WGPUShaderStage_Vertex, .{ .storage = undercoat_buffer });
            self.undercoat_layout = share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("fur_undercoat"), .entryCount = 1, .entries = &entry });
        }
        return self.undercoat_layout;
    }

    /// Release only the variants actually used.
    pub fn deinit(self: *Pipelines) void {
        if (self.map_layout != null) share.releaseBindGroupLayout(self.map_layout);
        if (self.undercoat_layout != null) share.releaseBindGroupLayout(self.undercoat_layout);
        for (&self.variants) |*lit| for (lit) |*row| for (row) |*slot| slot.release();
    }

    /// Have the scene's workers make the same variants a draw will need.
    pub fn ask(self: *Pipelines, pipeline: *Pipeline, skin: bool, hdr: bool, shadows: u8) void {
        self.ensure(pipeline, skin, if (hdr) .hdr else .ldr, true);
        if (shadows != 0) self.ensure(pipeline, skin, shadowPass(shadows), true);
        if (shadows != 0) self.ensure(pipeline, skin, .undercoat, true);
    }

    /// A draw needs its exact colour and depth, even if it was never seen ahead.
    pub fn prepare(self: *Pipelines, pipeline: *Pipeline, draw: *const forward.DrawCommand, hdr: bool) void {
        const skin = draw.skin_vertex_buffer != null;
        self.ensure(pipeline, skin, if (hdr) .hdr else .ldr, false);
        if (draw.cast_shadows) self.ensure(pipeline, skin, shadowPass(draw.fur_shadow_layers), false);
        if (draw.cast_shadows) self.ensure(pipeline, skin, .undercoat, false);
    }

    fn ensure(self: *Pipelines, pipeline: *Pipeline, skin: bool, kind: Pass, ahead: bool) void {
        const probes = pipeline.probes and !isShadow(kind);
        const slot = &self.variants[@intFromBool(probes)][@intFromBool(skin)][@backingInt(kind)];
        if (slot.pipeline != null) return;
        if (slot.order != null) {
            if (!ahead) pipeline.builder.require(slot);
            return;
        }
        const recipe = Recipe{
            .base = pipeline.base(),
            .maps = if (kind == .undercoat) self.undercoatLayout(pipeline.device) else self.layout(pipeline.device),
            .light = pipeline.shadow_bind_group_layout,
            .skin = skin,
            .kind = kind,
            .probes = probes,
        };
        if (ahead) {
            _ = pipeline.builder.get(slot, .{ .fur = recipe });
        } else slot.pipeline = recipe.make();
    }

    /// One closed surface, and no hair. Group zero holds the light.
    pub fn encodeUndercoat(self: *const Pipelines, pipeline: *const Pipeline, pass: wgpu.WGPURenderPassEncoder, draw: *const forward.DrawCommand) void {
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.variants[0][@intFromBool(draw.skin_vertex_buffer != null)][@backingInt(Pass.undercoat)].pipeline);
        self.encodeMesh(pipeline, pass, draw, draw.undercoat_group, 1);
    }

    /// Group zero already holds either the scene or the light.
    pub fn encode(self: *const Pipelines, pipeline: *const Pipeline, pass: wgpu.WGPURenderPassEncoder, draw: *const forward.DrawCommand, kind: Pass) wgpu.WGPURenderPipeline {
        const variant = if (kind == .shadow) shadowPass(draw.fur_shadow_layers) else kind;
        const pipe = self.variants[@intFromBool(kind != .shadow and pipeline.probes)][@intFromBool(draw.skin_vertex_buffer != null)][@backingInt(variant)].pipeline;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipe);
        self.encodeMesh(pipeline, pass, draw, draw.material_bind_group, if (kind == .shadow) @min(draw.instance_count, draw.fur_shadow_layers) else draw.instance_count);
        return pipe;
    }

    fn encodeMesh(_: *const Pipelines, pipeline: *const Pipeline, pass: wgpu.WGPURenderPassEncoder, draw: *const forward.DrawCommand, group: wgpu.WGPUBindGroup, layers: u32) void {
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.outline_normal_buffer.?, 0, @as(u64, draw.vertex_count) * 12);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(Instance), @as(u64, draw.instance_count) * @sizeOf(Instance));
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, group, 0, null);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 3, draw.color_buffer.?, 0, @as(u64, draw.vertex_count) * 16);
        if (draw.skin_vertex_buffer) |skin| {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 4, skin, 0, @as(u64, draw.vertex_count) * @sizeOf(Skin));
            var offset = draw.joint_offset;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, pipeline.joint_bind_group, 1, &offset);
        }
        if (draw.index_buffer) |indices| {
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, indices, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * 4);
            wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, layers, 0, 0, 0);
        } else wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, layers, 0, 0);
    }
};

/// A worker holds GPU handles by value. The renderer can move while it runs.
pub const Recipe = struct {
    base: forward.PipelineBase,
    maps: wgpu.WGPUBindGroupLayout,
    light: wgpu.WGPUBindGroupLayout,
    skin: bool,
    kind: Pass,
    /// Its light from around bounces. Never for a shadow.
    probes: bool,

    /// Build the shell or shadow pipeline.
    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        return create(self);
    }
};

fn create(recipe: *const Recipe) wgpu.WGPURenderPipeline {
    const skin = recipe.skin;
    const kind = recipe.kind;
    const pipeline = &recipe.base;
    const shadow = isShadow(kind);
    const source: []const u8 = if (shadow) @embedFile("../shaders/fur_shadow.wgsl") ++ common else hair_scene_src ++ common ++ @embedFile("../shaders/fur_light.wgsl");
    const shader = forward.createShaderModule(pipeline.device, "fur", source);
    defer share.releaseShaderModule(shader);
    const groups = [_]wgpu.WGPUBindGroupLayout{ if (shadow) recipe.light else pipeline.scene, recipe.maps, pipeline.joints };
    const layout = share.pipelineLayout(pipeline.device, &.{ .nextInChain = null, .label = label("fur"), .bindGroupLayoutCount = if (skin) 3 else 2, .bindGroupLayouts = &groups });
    defer share.releasePipelineLayout(layout);
    const vertex = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const hull = [_]wgpu.WGPUVertexAttribute{.{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 1 }};
    var instance: [10]wgpu.WGPUVertexAttribute = undefined;
    for (&instance, 0..) |*attribute, i| attribute.* = .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = i * 16, .shaderLocation = @intCast(3 + i) };
    const weights = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const taps = [_]wgpu.WGPUVertexAttribute{.{ .format = wgpu.WGPUVertexFormat_Uint32x4, .offset = 0, .shaderLocation = 13 }};
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex.len, .attributes = &vertex },
        .{ .arrayStride = 12, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = hull.len, .attributes = &hull },
        .{ .arrayStride = @sizeOf(Instance), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance.len, .attributes = &instance },
        .{ .arrayStride = 16, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = taps.len, .attributes = &taps },
        .{ .arrayStride = @sizeOf(Skin), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = weights.len, .attributes = &weights },
    };
    const face = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = if (kind == .undercoat) forward.MapDepth.short.format() else wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = face,
        .stencilBack = face,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const constants = forward.probeConstants(recipe.probes, false);
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = pipeline.formats[@intFromBool(kind == .hdr)], .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return share.renderPipeline(pipeline.device, &.{
        .nextInChain = null,
        .label = label("fur"),
        .layout = layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label(if (kind == .undercoat) (if (skin) "vs_fur_undercoat_skin" else "vs_fur_undercoat") else if (skin) "vs_fur_skin" else "vs_fur"), .constantCount = 0, .constants = null, .bufferCount = if (skin) 5 else 4, .buffers = &buffers },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_Back, .unclippedDepth = @intFromBool(false) },
        .depthStencil = &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = if (kind == .undercoat) null else &.{ .nextInChain = null, .module = shader, .entryPoint = label(switch (kind) {
            .shadow => "fs_fur_shadow",
            .detailed_shadow => "fs_fur_detailed_shadow",
            .undercoat => unreachable,
            .ldr => "fs_fur",
            .hdr => "fs_fur_hdr",
        }), .constantCount = if (shadow) 0 else constants.len, .constants = if (shadow) null else &constants, .targetCount = if (shadow) 0 else 1, .targets = if (shadow) null else &target },
    });
}

const undercoat_buffer: wgpu.WGPUBufferBindingLayout = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = 0, .minBindingSize = 0 };

/// The scene as a hair reads it: the sun's map it asks has only the things in it, while the blocks (`sun_blocks.zig`) are of the whole map.
const hair_scene_src = blk: {
    @setEvalBranchQuota(8_000_000);
    const things = swapped(
        forward.main_shader_src,
        "@group(0) @binding(5) var sun_shadow_map: texture_depth_2d_array;",
        "@group(1) @binding(12) var sun_shadow_map: texture_depth_2d_array;\n@group(1) @binding(14) var sun_coats_map: texture_depth_2d_array;",
    );
    // The page of what stands close to a soft sun's ground (`sun_under`) has the coat's own shells in it: they would darken long hair at the edge
    // of another thing's shadow.
    const apart = swapped(things, "    if (shadow_data.under_view_proj[0][3].w > 0.0) {\n", "    if (false) {\n");
    // No blocks are made of that map.
    const blockless = swapped(apart, "    return shadow_data.cascade_params[index];\n",
        \\    var params = shadow_data.cascade_params[index];
        \\    params.w = 0.0;
        \\    return params;
        \\
    );
    // Its depth has 16 bits (`MapDepth.short`): a surface is at least two steps before itself.
    break :blk swapped(blockless, "    return SunMeetsAt(inside, uv, clip.z - bias / params.y,", "    return SunMeetsAt(inside, uv, clip.z - max(bias / params.y, FUR_DEPTH),");
};

fn swapped(comptime text: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, from).?;
    return text[0..at] ++ to ++ text[at + from.len ..];
}

const geometry = @embedFile("../shaders/fur.wgsl");
/// Motion, light and shadows all evaluate the same hair curve.
pub const common = geometry ++ @embedFile("../shaders/fur_strand.wgsl");
