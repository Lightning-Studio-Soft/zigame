//! **The crowd's occlusion culling** (docs/SCALE.md → "Occlusion"; Phase 25
//! part 2): a Hi-Z pyramid of this frame's opaque NON-crowd geometry, which
//! the crowd's cull pass tests every instance the camera's frustum keeps
//! against (`shaders/crowd_occlusion.wgsl`).
//!
//! Once a frame, before the crowds' cull passes run (`CrowdDraw.dispatch`):
//!
//! 1. **The occluders' depth**: every opaque draw that is not a crowd, not
//!    skinned, not cut out, not a custom material and in the picture, drawn
//!    depth only from the camera with the main pass's own matrix, faces culled
//!    as the main pass culls them (`shaders/crowd_occluder.wgsl`), into the
//!    forward pipeline's depth texture — the main pass clears it after.
//! 2. **The pyramid** (`shaders/crowd_hiz.wgsl`): the farthest depth of every
//!    2×2 block, level after level down to one texel, in one storage buffer.
//!
//! Conservative and with no history, so nothing pops in: a unit is left out
//! of the camera's lists only when its box's nearest point is farther than
//! the farthest occluder over every pixel it could cover. A draw the depth
//! pass leaves out only occludes less. Units never occlude each other here.
//! Shadow lists are untouched: a hidden unit still casts.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Mat = math.Mat;

/// Levels the pyramid can have: a screen up to 2^16 pixels across.
pub const max_levels: u32 = 16;

/// The cull pass's view of the pyramid (`HizParams` in
/// `shaders/crowd_occlusion.wgsl`, field for field).
pub const Params = extern struct {
    /// The scene's view-projection (the main pass's), GPU column order.
    view_proj: [16]f32 = @splat(0),
    /// Width and height in pixels, levels, and 1 when there is a pyramid.
    screen: [4]u32 = @splat(0),
    /// Per level: where it starts in the buffer, its width and height.
    levels: [max_levels][4]u32 = @splat(@splat(0)),
};

comptime {
    std.debug.assert(@sizeOf(Params) == 64 + 16 + max_levels * 16);
}

/// One level's build parameters (`HizLevel` in `shaders/crowd_hiz.wgsl`).
const LevelParams = extern struct {
    source_offset: u32,
    source_width: u32,
    source_height: u32,
    target_offset: u32,
    target_width: u32,
    target_height: u32,
    padding: [2]u32 = .{ 0, 0 },
};

/// Every level's parameters sit 256 bytes apart (the uniform offset
/// alignment), bound with a dynamic offset.
const level_stride: usize = 256;

/// The levels of a pyramid over a `width` × `height` screen: level 0 is the
/// screen halved, rounded up, each next one the last halved, down to 1 × 1.
pub const Shape = struct {
    width: u32 = 0,
    height: u32 = 0,
    count: u32 = 0,
    /// Per level: offset, width, height (floats).
    levels: [max_levels][3]u32 = @splat(@splat(0)),
    /// Floats in all levels together.
    floats: u64 = 0,

    pub fn of(width: u32, height: u32) Shape {
        var shape = Shape{ .width = width, .height = height };
        var level_width = @max((width + 1) / 2, 1);
        var level_height = @max((height + 1) / 2, 1);
        var offset: u64 = 0;
        while (shape.count < max_levels) {
            shape.levels[shape.count] = .{ @intCast(offset), level_width, level_height };
            offset += @as(u64, level_width) * level_height;
            shape.count += 1;
            if (level_width == 1 and level_height == 1) break;
            level_width = @max((level_width + 1) / 2, 1);
            level_height = @max((level_height + 1) / 2, 1);
        }
        shape.floats = offset;
        return shape;
    }

    /// The cull pass's parameters for this shape and `view_proj`.
    pub fn params(self: *const Shape, view_proj: Mat) Params {
        var out = Params{ .screen = .{ self.width, self.height, self.count, 1 } };
        out.view_proj = @bitCast(view_proj);
        for (self.levels[0..self.count], 0..) |level, index| out.levels[index] = .{ level[0], level[1], level[2], 0 };
        return out;
    }
};

/// Whether `draw` goes into the occluders' depth: drawn by the main pass,
/// opaque, with the standard vertex stage (no crowd, no skin, no custom
/// material) and no fragment that may discard (no cutout).
pub fn isOccluder(draw: *const forward.DrawCommand) bool {
    if (draw.indirect != null or draw.shadow_only or draw.translucent) return false;
    if (draw.skin_vertex_buffer != null or draw.custom != null or draw.seesThrough()) return false;
    if (draw.alpha_cutoff > 0) return false;
    return draw.instance_count > 0;
}

/// What one frame's pyramid is built from.
pub const Input = struct {
    /// The scene's view-projection: the main pass's, so an occluder lands
    /// where the main pass puts it.
    view_proj: Mat,
    /// The frame's opaque draws (the crowds' among them are skipped).
    draws: []const forward.DrawCommand,
    /// The forward pipeline's depth texture (the main pass clears it after)
    /// and its generation (a new texture after a resize).
    depth_view: wgpu.WGPUTextureView,
    depth_generation: u64,
    width: u32,
    height: u32,
};

/// The pyramid, its pipelines and the group the cull pass binds.
pub const HiZ = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The cull pass's group 1 (the pyramid and its parameters).
    cull_layout: ?wgpu.WGPUBindGroupLayout = null,
    occluder_layout: ?wgpu.WGPUBindGroupLayout = null,
    /// Back faces culled, and none (double-sided draws).
    occluder_pipelines: [2]?wgpu.WGPURenderPipeline = .{ null, null },
    occluder_uniform: ?wgpu.WGPUBuffer = null,
    occluder_group: ?wgpu.WGPUBindGroup = null,
    build_layout: ?wgpu.WGPUBindGroupLayout = null,
    first_pipeline: ?wgpu.WGPUComputePipeline = null,
    down_pipeline: ?wgpu.WGPUComputePipeline = null,
    level_uniform: ?wgpu.WGPUBuffer = null,
    params_buffer: ?wgpu.WGPUBuffer = null,
    pyramid: ?wgpu.WGPUBuffer = null,
    pyramid_floats: u64 = 0,
    shape: Shape = .{},
    build_group: ?wgpu.WGPUBindGroup = null,
    build_depth: ?wgpu.WGPUTextureView = null,
    build_generation: u64 = 0,
    cull_group: ?wgpu.WGPUBindGroup = null,
    /// Bound when this frame has no pyramid: its parameters say "none".
    dummy_pyramid: ?wgpu.WGPUBuffer = null,
    dummy_params: ?wgpu.WGPUBuffer = null,
    dummy_group: ?wgpu.WGPUBindGroup = null,
    /// Occluder draws in the last pyramid (a test reads it).
    occluders: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) HiZ {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *HiZ) void {
        inline for (.{ &self.build_group, &self.cull_group, &self.dummy_group, &self.occluder_group }) |slot| {
            if (slot.*) |group| wgpu.wgpuBindGroupRelease(group);
        }
        for (&self.occluder_pipelines) |*slot| {
            if (slot.*) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        inline for (.{ &self.first_pipeline, &self.down_pipeline }) |slot| {
            if (slot.*) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        }
        inline for (.{ &self.occluder_uniform, &self.level_uniform, &self.params_buffer, &self.pyramid, &self.dummy_pyramid, &self.dummy_params }) |slot| {
            if (slot.*) |buffer| wgpu.wgpuBufferRelease(buffer);
        }
        inline for (.{ &self.cull_layout, &self.occluder_layout, &self.build_layout }) |slot| {
            if (slot.*) |layout| pipeline_share.releaseBindGroupLayout(layout);
        }
    }

    /// The cull pass's group 1 layout (its pipeline layout needs it before
    /// any pyramid exists).
    pub fn cullLayout(self: *HiZ) wgpu.WGPUBindGroupLayout {
        if (self.cull_layout == null) {
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                bufferLayout(0, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_ReadOnlyStorage, false),
                bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Uniform, false),
            };
            self.cull_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz_cull"), .entryCount = entries.len, .entries = &entries });
        }
        return self.cull_layout.?;
    }

    /// The group the cull pass binds when this frame has no pyramid.
    pub fn noneGroup(self: *HiZ) wgpu.WGPUBindGroup {
        if (self.dummy_group == null) {
            self.dummy_pyramid = createBuffer(self.device, "crowd_hiz_none", wgpu.WGPUBufferUsage_Storage, 16);
            self.dummy_params = createBuffer(self.device, "crowd_hiz_none_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
            const none = Params{};
            wgpu.wgpuQueueWriteBuffer(self.queue, self.dummy_params.?, 0, &none, @sizeOf(Params));
            const entries = [_]wgpu.WGPUBindGroupEntry{
                bufferEntry(0, self.dummy_pyramid.?, 0, 16),
                bufferEntry(1, self.dummy_params.?, 0, @sizeOf(Params)),
            };
            self.dummy_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz_none"), .layout = self.cullLayout(), .entryCount = entries.len, .entries = &entries });
        }
        return self.dummy_group.?;
    }

    /// **Record this frame's pyramid** into `encoder`: the occluders' depth,
    /// then every level. Answers the group the cull pass binds — the
    /// pyramid's, or `noneGroup` when nothing occludes (no occluder draw).
    pub fn record(self: *HiZ, encoder: wgpu.WGPUCommandEncoder, input: Input) wgpu.WGPUBindGroup {
        self.occluders = 0;
        for (input.draws) |*draw| {
            if (isOccluder(draw)) self.occluders += 1;
        }
        if (self.occluders == 0 or input.width == 0 or input.height == 0) return self.noneGroup();
        self.ensurePipelines();
        self.ensureSize(input);

        // 1. The occluders' depth, into the forward pipeline's depth texture.
        const matrix: [16]f32 = @bitCast(input.view_proj);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.occluder_uniform.?, 0, &matrix, 64);
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = input.depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("crowd_occluders"),
            .colorAttachmentCount = 0,
            .colorAttachments = null,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        var dynamic_offset: u32 = 0;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.occluder_group.?, 1, &dynamic_offset);
        var current: ?wgpu.WGPURenderPipeline = null;
        for (input.draws) |*draw| {
            if (!isOccluder(draw)) continue;
            const pipeline = self.occluder_pipelines[@intFromBool(draw.double_sided)].?;
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(gpu_types.InstanceData), @as(u64, draw.instance_count) * @sizeOf(gpu_types.InstanceData));
            if (draw.index_buffer) |index_buffer| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * 4);
                wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
            } else {
                wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
            }
        }
        passes.endRender(pass);

        // 2. The levels: one dispatch each, the farthest of every 2×2.
        const compute_pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("crowd_hiz"), .timestampWrites = null });
        for (self.shape.levels[0..self.shape.count], 0..) |level, index| {
            wgpu.wgpuComputePassEncoderSetPipeline(compute_pass, if (index == 0) self.first_pipeline.? else self.down_pipeline.?);
            var offset: u32 = @intCast(index * level_stride);
            wgpu.wgpuComputePassEncoderSetBindGroup(compute_pass, 0, self.build_group.?, 1, &offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(compute_pass, (level[1] + 7) / 8, (level[2] + 7) / 8, 1);
        }
        wgpu.wgpuComputePassEncoderEnd(compute_pass);
        wgpu.wgpuComputePassEncoderRelease(compute_pass);

        const params = self.shape.params(input.view_proj);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.params_buffer.?, 0, &params, @sizeOf(Params));
        return self.cull_group.?;
    }

    /// The pyramid's buffer and the groups that name it, for this screen and
    /// this depth texture.
    fn ensureSize(self: *HiZ, input: Input) void {
        const resized = self.shape.width != input.width or self.shape.height != input.height;
        if (resized) {
            self.shape = Shape.of(input.width, input.height);
            var levels: [max_levels]LevelParams = undefined;
            var bytes: [max_levels * level_stride]u8 = @splat(0);
            for (self.shape.levels[0..self.shape.count], 0..) |level, index| {
                const source: [3]u32 = if (index == 0) .{ 0, input.width, input.height } else self.shape.levels[index - 1];
                levels[index] = .{ .source_offset = source[0], .source_width = source[1], .source_height = source[2], .target_offset = level[0], .target_width = level[1], .target_height = level[2] };
                @memcpy(bytes[index * level_stride ..][0..@sizeOf(LevelParams)], std.mem.asBytes(&levels[index]));
            }
            wgpu.wgpuQueueWriteBuffer(self.queue, self.level_uniform.?, 0, &bytes, @as(usize, self.shape.count) * level_stride);
        }
        if (self.pyramid == null or self.pyramid_floats < self.shape.floats) {
            if (self.pyramid) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.pyramid = createBuffer(self.device, "crowd_hiz_pyramid", wgpu.WGPUBufferUsage_Storage, self.shape.floats * 4);
            self.pyramid_floats = self.shape.floats;
            if (self.cull_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.cull_group = null;
            if (self.build_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.build_group = null;
        }
        if (self.cull_group == null) {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                bufferEntry(0, self.pyramid.?, 0, self.pyramid_floats * 4),
                bufferEntry(1, self.params_buffer.?, 0, @sizeOf(Params)),
            };
            self.cull_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz_cull"), .layout = self.cullLayout(), .entryCount = entries.len, .entries = &entries });
        }
        // ⚠ wgpu-native can hand a new depth view the address of a released
        // one: the generation, not the handle, says the texture is new.
        if (self.build_group != null and (self.build_depth != input.depth_view or self.build_generation != input.depth_generation)) {
            wgpu.wgpuBindGroupRelease(self.build_group.?);
            self.build_group = null;
        }
        if (self.build_group == null) {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                .{ .nextInChain = null, .binding = 0, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = input.depth_view },
                bufferEntry(1, self.pyramid.?, 0, self.pyramid_floats * 4),
                bufferEntry(2, self.level_uniform.?, 0, @sizeOf(LevelParams)),
            };
            self.build_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz_build"), .layout = self.build_layout.?, .entryCount = entries.len, .entries = &entries });
            self.build_depth = input.depth_view;
            self.build_generation = input.depth_generation;
        }
    }

    fn ensurePipelines(self: *HiZ) void {
        if (self.occluder_layout == null) {
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{bufferLayout(0, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_Uniform, true)};
            self.occluder_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_occluders"), .entryCount = entries.len, .entries = &entries });
            self.occluder_uniform = createBuffer(self.device, "crowd_occluders", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, 256);
            const group_entries = [_]wgpu.WGPUBindGroupEntry{bufferEntry(0, self.occluder_uniform.?, 0, 64)};
            self.occluder_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_occluders"), .layout = self.occluder_layout.?, .entryCount = group_entries.len, .entries = &group_entries });
            const module = createShaderModule(self.device, "crowd_occluders", occluder_source);
            defer pipeline_share.releaseShaderModule(module);
            self.occluder_pipelines[0] = createOccluderPipeline(self.device, module, self.occluder_layout.?, .back);
            self.occluder_pipelines[1] = createOccluderPipeline(self.device, module, self.occluder_layout.?, .none);
        }
        if (self.build_layout == null) {
            var depth_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            depth_entry.binding = 0;
            depth_entry.visibility = wgpu.WGPUShaderStage_Compute;
            depth_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                depth_entry,
                bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage, false),
                bufferLayout(2, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Uniform, true),
            };
            self.build_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz_build"), .entryCount = entries.len, .entries = &entries });
            self.level_uniform = createBuffer(self.device, "crowd_hiz_levels", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, max_levels * level_stride);
            self.params_buffer = createBuffer(self.device, "crowd_hiz_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
            const module = createShaderModule(self.device, "crowd_hiz", hiz_source);
            defer pipeline_share.releaseShaderModule(module);
            const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_hiz"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &self.build_layout.? });
            defer pipeline_share.releasePipelineLayout(layout);
            self.first_pipeline = createComputePipeline(self.device, module, layout, "cs_hiz_first");
            self.down_pipeline = createComputePipeline(self.device, module, layout, "cs_hiz_down");
        }
    }
};

const hiz_source = @embedFile("../shaders/crowd_hiz.wgsl");
const occluder_source = @embedFile("../shaders/crowd_occluder.wgsl");

/// Which faces an occluder pipeline culls: the main pass's rule.
const FaceCull = enum { back, none };

fn createOccluderPipeline(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, group_layout: wgpu.WGPUBindGroupLayout, cull_mode: FaceCull) wgpu.WGPURenderPipeline {
    const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("crowd_occluders"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer pipeline_share.releasePipelineLayout(layout);
    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
    };
    const instance_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        // flags: a mesh the occluder fade draws through occludes nothing.
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
    };
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(gpu_types.InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
    };
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = keep,
        .stencilBack = keep,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("crowd_occluders"),
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = module,
            .entryPoint = label("vs_occluder"),
            .constantCount = 0,
            .constants = null,
            .bufferCount = buffers.len,
            .buffers = &buffers,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            // The main pass's winding and culling (`forward_pipeline`'s
            // opaque variants): a face it never draws must not occlude.
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (cull_mode == .back) wgpu.WGPUCullMode_Back else wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = null,
    });
}

fn createComputePipeline(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, entry: []const u8) wgpu.WGPUComputePipeline {
    return pipeline_share.computePipeline(device, &.{
        .nextInChain = null,
        .label = label(entry),
        .layout = layout,
        .compute = .{ .nextInChain = null, .module = module, .entryPoint = label(entry), .constantCount = 0, .constants = null },
    });
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: u64, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = usage,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    });
}

fn bufferEntry(binding: u32, buffer: wgpu.WGPUBuffer, offset: u64, size: u64) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = buffer, .offset = offset, .size = size, .sampler = null, .textureView = null };
}

fn bufferLayout(binding: u32, visibility: u64, kind: wgpu.WGPUBufferBindingType, dynamic: bool) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = visibility;
    entry.buffer = .{ .nextInChain = null, .type = kind, .hasDynamicOffset = @intFromBool(dynamic), .minBindingSize = 0 };
    return entry;
}

fn createShaderModule(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}

test {
    _ = @import("crowd_draw_hiz_tests.zig");
}
