//! **The depth of what stands in front** (docs/RENDERING.md → "What hides
//! what"): a pyramid of this frame's own depth, which the kept meshes
//! (`gpu/kept_gather.zig`) and every crowd's units (`gpu/crowd_draw.zig`) are
//! tested against before they are drawn (`shaders/depth_hidden.wgsl`).
//!
//! Once a frame, before either is tested (`DepthPyramid.record`):
//!
//! 1. **The occluders' depth**: the meshes `gpu/occluder_choice.zig` chose,
//!    drawn depth only from the camera with the main pass's own matrix, faces
//!    culled as the main pass culls them (`shaders/depth_occluder.wgsl`), into
//!    the forward pipeline's depth texture.
//! 2. **The pyramid** (`shaders/depth_pyramid.wgsl`): the farthest depth of
//!    every 2×2 block, level after level down to one texel, in one storage
//!    buffer.
//!
//! Conservative and with no history, so nothing pops in: a box is behind only
//! when its nearest point is farther than the farthest occluder over every
//! pixel it could cover. An occluder left out only hides less.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const forward = @import("forward_pipeline.zig");

const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Mat = math.Mat;

/// Levels the pyramid can have: a screen up to 2^16 pixels across.
pub const max_levels: u32 = 16;

/// What a test reads of the pyramid (`HizParams` in
/// `shaders/depth_hidden.wgsl`, field for field).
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

/// One level's build parameters (`HizLevel` in `shaders/depth_pyramid.wgsl`).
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
/// And between the matrices of the occluders' looks.
const look_stride: u32 = 256;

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

    /// A test's parameters for this shape and `view_proj`.
    pub fn params(self: *const Shape, view_proj: Mat) Params {
        var out = Params{ .screen = .{ self.width, self.height, self.count, 1 } };
        out.view_proj = @bitCast(view_proj);
        for (self.levels[0..self.count], 0..) |level, index| out.levels[index] = .{ level[0], level[1], level[2], 0 };
        return out;
    }
};

/// Whether `draw` may go into the occluders' depth: drawn by the main pass,
/// opaque, with the standard vertex stage (no crowd, no skin, no custom
/// material) and no fragment that may discard (no cutout).
pub fn isOccluder(draw: *const forward.DrawCommand) bool {
    if (draw.indirect != null or draw.shadow_only or draw.translucent) return false;
    if (draw.skin_vertex_buffer != null or draw.custom != null or draw.seesThrough()) return false;
    if (draw.alpha_cutoff > 0) return false;
    // It ends where its maps do, not where its triangles do.
    if (draw.surface.contains(.cut)) return false;
    return draw.instance_count > 0;
}

/// One mesh of the occluders' depth, drawn at `count` of `Input.places`.
pub const Occluder = struct {
    vertex_buffer: wgpu.WGPUBuffer,
    vertex_count: u32,
    index_buffer: ?wgpu.WGPUBuffer,
    index_count: u32,
    /// Its back faces are drawn too (`DrawCommand.double_sided`).
    double_sided: bool,
    first: u32,
    count: u32,
};

/// Where one occluder stands: its world matrix, column by column.
pub const Place = [16]f32;

/// What one frame's pyramid is built from.
pub const Input = struct {
    /// The scene's view-projection: the main pass's, so an occluder lands
    /// where the main pass puts it.
    view_proj: Mat,
    occluders: []const Occluder,
    places: []const Place,
    /// The forward pipeline's depth texture and its generation (a new texture
    /// after a resize).
    depth_view: wgpu.WGPUTextureView,
    depth_generation: u64,
    width: u32,
    height: u32,
    beside: ?Beside = null,
};

/// A second look at the same picture, from less than a pixel beside: what is
/// tested is then hidden in both. 1.0's motion vectors are drawn without the
/// shift TAA gives the main pass, and through a crack thinner than a pixel one
/// of the two can see what the other does not.
pub const Beside = struct {
    view_proj: Mat,
    /// A depth texture of the same size, drawn over.
    depth_view: wgpu.WGPUTextureView,
    depth_generation: u64,
};

/// The layout of a testing pass's group 1. The caller gives it back
/// (`pipeline_share.releaseBindGroupLayout`).
pub fn testLayoutOf(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
        bufferLayout(0, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_ReadOnlyStorage, false),
        bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Uniform, false),
    };
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("depth_test"), .entryCount = entries.len, .entries = &entries });
}

/// The test itself, for the shaders that make it: group 1 and `hidden`.
pub const hidden_source = @embedFile("../shaders/depth_hidden.wgsl");

/// The pyramid, its pipelines and the group a test binds.
pub const DepthPyramid = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Group 1 of a pass that tests: the pyramid and its parameters.
    test_layout: ?wgpu.WGPUBindGroupLayout = null,
    occluder_layout: ?wgpu.WGPUBindGroupLayout = null,
    /// Back faces culled, and none (double-sided draws).
    occluder_pipelines: [2]?wgpu.WGPURenderPipeline = .{ null, null },
    occluder_uniform: ?wgpu.WGPUBuffer = null,
    occluder_group: ?wgpu.WGPUBindGroup = null,
    /// The occluders' matrices, this frame's.
    places: ?wgpu.WGPUBuffer = null,
    places_capacity: usize = 0,
    build_layout: ?wgpu.WGPUBindGroupLayout = null,
    both_layout: ?wgpu.WGPUBindGroupLayout = null,
    first_pipeline: ?wgpu.WGPUComputePipeline = null,
    both_pipeline: ?wgpu.WGPUComputePipeline = null,
    down_pipeline: ?wgpu.WGPUComputePipeline = null,
    level_uniform: ?wgpu.WGPUBuffer = null,
    params_buffer: ?wgpu.WGPUBuffer = null,
    pyramid: ?wgpu.WGPUBuffer = null,
    pyramid_floats: u64 = 0,
    shape: Shape = .{},
    build_group: ?wgpu.WGPUBindGroup = null,
    build_depth: ?wgpu.WGPUTextureView = null,
    build_generation: u64 = 0,
    both_group: ?wgpu.WGPUBindGroup = null,
    both_depth: ?wgpu.WGPUTextureView = null,
    both_generation: u64 = 0,
    test_group: ?wgpu.WGPUBindGroup = null,
    /// Bound when this frame has no pyramid: its parameters say "none".
    dummy_pyramid: ?wgpu.WGPUBuffer = null,
    dummy_params: ?wgpu.WGPUBuffer = null,
    dummy_group: ?wgpu.WGPUBindGroup = null,
    /// Meshes in the last pyramid (a test reads it).
    occluders: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) DepthPyramid {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *DepthPyramid) void {
        inline for (.{ &self.build_group, &self.both_group, &self.test_group, &self.dummy_group, &self.occluder_group }) |slot| {
            if (slot.*) |group| wgpu.wgpuBindGroupRelease(group);
        }
        for (&self.occluder_pipelines) |*slot| {
            if (slot.*) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        inline for (.{ &self.first_pipeline, &self.both_pipeline, &self.down_pipeline }) |slot| {
            if (slot.*) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        }
        inline for (.{ &self.occluder_uniform, &self.places, &self.level_uniform, &self.params_buffer, &self.pyramid, &self.dummy_pyramid, &self.dummy_params }) |slot| {
            if (slot.*) |buffer| wgpu.wgpuBufferRelease(buffer);
        }
        inline for (.{ &self.test_layout, &self.occluder_layout, &self.build_layout, &self.both_layout }) |slot| {
            if (slot.*) |layout| pipeline_share.releaseBindGroupLayout(layout);
        }
    }

    fn testLayout(self: *DepthPyramid) wgpu.WGPUBindGroupLayout {
        if (self.test_layout == null) self.test_layout = testLayoutOf(self.device);
        return self.test_layout.?;
    }

    /// The group a test binds when this frame has no pyramid: nothing is hidden.
    pub fn noneGroup(self: *DepthPyramid) wgpu.WGPUBindGroup {
        if (self.dummy_group == null) {
            self.dummy_pyramid = createBuffer(self.device, "depth_none", wgpu.WGPUBufferUsage_Storage, 16);
            self.dummy_params = createBuffer(self.device, "depth_none_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
            const none = Params{};
            wgpu.wgpuQueueWriteBuffer(self.queue, self.dummy_params.?, 0, &none, @sizeOf(Params));
            const entries = [_]wgpu.WGPUBindGroupEntry{
                bufferEntry(0, self.dummy_pyramid.?, 0, 16),
                bufferEntry(1, self.dummy_params.?, 0, @sizeOf(Params)),
            };
            self.dummy_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("depth_none"), .layout = self.testLayout(), .entryCount = entries.len, .entries = &entries });
        }
        return self.dummy_group.?;
    }

    /// **Record this frame's pyramid** into `encoder`: the occluders' depth,
    /// then every level. Answers the group a test binds: the pyramid's, or
    /// `noneGroup` with nothing to hide behind.
    pub fn record(self: *DepthPyramid, encoder: wgpu.WGPUCommandEncoder, input: Input) wgpu.WGPUBindGroup {
        if (input.places.len == 0 or input.width == 0 or input.height == 0) {
            self.occluders = 0;
            return self.noneGroup();
        }
        // 1. The occluders' depth, into the forward pipeline's depth texture.
        self.recordDepth(encoder, input);
        self.ensurePipelines();
        self.ensureSize(input);
        if (input.beside) |*beside| self.drawOccluders(encoder, &input, beside.view_proj, beside.depth_view, 1);

        // 2. The levels: one dispatch each, the farthest of every 2×2.
        const compute_pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("depth_pyramid"), .timestampWrites = null });
        for (self.shape.levels[0..self.shape.count], 0..) |level, index| {
            const both = index == 0 and input.beside != null;
            wgpu.wgpuComputePassEncoderSetPipeline(compute_pass, if (both) self.both_pipeline.? else if (index == 0) self.first_pipeline.? else self.down_pipeline.?);
            var offset: u32 = @intCast(index * level_stride);
            wgpu.wgpuComputePassEncoderSetBindGroup(compute_pass, 0, if (both) self.both_group.? else self.build_group.?, 1, &offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(compute_pass, (level[1] + 7) / 8, (level[2] + 7) / 8, 1);
        }
        wgpu.wgpuComputePassEncoderEnd(compute_pass);
        wgpu.wgpuComputePassEncoderRelease(compute_pass);

        const params = self.shape.params(input.view_proj);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.params_buffer.?, 0, &params, @sizeOf(Params));
        return self.test_group.?;
    }

    /// That depth alone, for a frame that tests nothing against it: its fog asks (`air_seen.zig`).
    pub fn recordDepth(self: *DepthPyramid, encoder: wgpu.WGPUCommandEncoder, input: Input) void {
        self.occluders = @intCast(input.places.len);
        self.ensureOccluders();
        self.ensurePlaces(input.places);
        self.drawOccluders(encoder, &input, input.view_proj, input.depth_view, 0);
    }

    /// The occluders' depth through `view_proj`, the frame's `look`th.
    fn drawOccluders(self: *DepthPyramid, encoder: wgpu.WGPUCommandEncoder, input: *const Input, view_proj: Mat, depth_view: wgpu.WGPUTextureView, look: u32) void {
        const matrix: [16]f32 = @bitCast(view_proj);
        var dynamic_offset: u32 = look * look_stride;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.occluder_uniform.?, dynamic_offset, &matrix, 64);
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = depth_view,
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
            .label = label("depth_occluders"),
            .colorAttachmentCount = 0,
            .colorAttachments = null,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.occluder_group.?, 1, &dynamic_offset);
        var current: ?wgpu.WGPURenderPipeline = null;
        for (input.occluders) |*draw| {
            const pipeline = self.occluder_pipelines[@intFromBool(draw.double_sided)].?;
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, self.places.?, @as(u64, draw.first) * @sizeOf(Place), @as(u64, draw.count) * @sizeOf(Place));
            if (draw.index_buffer) |index_buffer| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * 4);
                wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.count, 0, 0, 0);
            } else {
                wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.count, 0, 0);
            }
        }
        passes.endRender(pass);
    }

    /// The occluders' matrices, uploaded.
    fn ensurePlaces(self: *DepthPyramid, places: []const Place) void {
        if (self.places == null or self.places_capacity < places.len) {
            if (self.places) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.places_capacity = std.math.ceilPowerOfTwoAssert(usize, @max(places.len, 64));
            self.places = createBuffer(self.device, "depth_occluder_places", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, self.places_capacity * @sizeOf(Place));
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, self.places.?, 0, places.ptr, places.len * @sizeOf(Place));
    }

    /// The pyramid's buffer and the groups that name it, for this screen and
    /// this depth texture.
    fn ensureSize(self: *DepthPyramid, input: Input) void {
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
            self.pyramid = createBuffer(self.device, "depth_pyramid", wgpu.WGPUBufferUsage_Storage, self.shape.floats * 4);
            self.pyramid_floats = self.shape.floats;
            if (self.test_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.test_group = null;
            if (self.build_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.build_group = null;
        }
        // Of these the first look's group is one half.
        if (self.build_group == null or self.build_depth != input.depth_view or self.build_generation != input.depth_generation) {
            if (self.both_group) |group| wgpu.wgpuBindGroupRelease(group);
            self.both_group = null;
        }
        if (self.test_group == null) {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                bufferEntry(0, self.pyramid.?, 0, self.pyramid_floats * 4),
                bufferEntry(1, self.params_buffer.?, 0, @sizeOf(Params)),
            };
            self.test_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("depth_test"), .layout = self.testLayout(), .entryCount = entries.len, .entries = &entries });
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
            self.build_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid_build"), .layout = self.build_layout.?, .entryCount = entries.len, .entries = &entries });
            self.build_depth = input.depth_view;
            self.build_generation = input.depth_generation;
        }
        const beside = input.beside orelse return;
        if (self.both_group != null and (self.both_depth != beside.depth_view or self.both_generation != beside.depth_generation)) {
            wgpu.wgpuBindGroupRelease(self.both_group.?);
            self.both_group = null;
        }
        if (self.both_group == null) {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                .{ .nextInChain = null, .binding = 0, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = input.depth_view },
                bufferEntry(1, self.pyramid.?, 0, self.pyramid_floats * 4),
                bufferEntry(2, self.level_uniform.?, 0, @sizeOf(LevelParams)),
                .{ .nextInChain = null, .binding = 3, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = beside.depth_view },
            };
            self.both_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid_both"), .layout = self.both_layout.?, .entryCount = entries.len, .entries = &entries });
            self.both_depth = beside.depth_view;
            self.both_generation = beside.depth_generation;
        }
    }

    /// What the occluders' depth is drawn through, if no frame has made it yet.
    fn ensureOccluders(self: *DepthPyramid) void {
        if (self.occluder_layout == null) {
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{bufferLayout(0, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_Uniform, true)};
            self.occluder_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("depth_occluders"), .entryCount = entries.len, .entries = &entries });
            self.occluder_uniform = createBuffer(self.device, "depth_occluders", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, 2 * look_stride);
            const group_entries = [_]wgpu.WGPUBindGroupEntry{bufferEntry(0, self.occluder_uniform.?, 0, 64)};
            self.occluder_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("depth_occluders"), .layout = self.occluder_layout.?, .entryCount = group_entries.len, .entries = &group_entries });
            const module = createShaderModule(self.device, "depth_occluders", occluder_source);
            defer pipeline_share.releaseShaderModule(module);
            self.occluder_pipelines[0] = createOccluderPipeline(self.device, module, self.occluder_layout.?, .back);
            self.occluder_pipelines[1] = createOccluderPipeline(self.device, module, self.occluder_layout.?, .none);
        }
    }

    /// Make its pipelines, if no frame that hides something has yet.
    pub fn ensurePipelines(self: *DepthPyramid) void {
        self.ensureOccluders();
        if (self.build_layout == null) {
            var depth_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            depth_entry.binding = 0;
            depth_entry.visibility = wgpu.WGPUShaderStage_Compute;
            depth_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
            var beside_entry = depth_entry;
            beside_entry.binding = 3;
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                depth_entry,
                bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage, false),
                bufferLayout(2, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Uniform, true),
                beside_entry,
            };
            self.build_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid_build"), .entryCount = entries.len - 1, .entries = &entries });
            self.both_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid_both"), .entryCount = entries.len, .entries = &entries });
            self.level_uniform = createBuffer(self.device, "depth_pyramid_levels", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, max_levels * level_stride);
            self.params_buffer = createBuffer(self.device, "depth_pyramid_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
            const module = createShaderModule(self.device, "depth_pyramid", pyramid_source);
            defer pipeline_share.releaseShaderModule(module);
            const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &self.build_layout.? });
            defer pipeline_share.releasePipelineLayout(layout);
            self.first_pipeline = createComputePipeline(self.device, module, layout, "cs_hiz_first");
            self.down_pipeline = createComputePipeline(self.device, module, layout, "cs_hiz_down");
            const layout_of_both = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("depth_pyramid_both"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &self.both_layout.? });
            defer pipeline_share.releasePipelineLayout(layout_of_both);
            self.both_pipeline = createComputePipeline(self.device, module, layout_of_both, "cs_hiz_first_of_both");
        }
    }
};

const pyramid_source = @embedFile("../shaders/depth_pyramid.wgsl");
const occluder_source = @embedFile("../shaders/depth_occluder.wgsl");

/// How many of the depth's own smallest steps an occluder is drawn further back
/// than the main pass draws it, where it must be nearer to be seen (`Less`)
/// when that pass starts from this depth.
const further_back = 8;
/// And how many pixels' worth of its own slope. A face seen nearly edge on is
/// steep: a driver that works out its depth from a corner of the picture rounds
/// a few steps away (Mesa's software one lost a pixel of the wall there).
const pixels_back = 1;

/// Which faces an occluder pipeline culls: the main pass's rule.
const FaceCull = enum { back, none };

fn createOccluderPipeline(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, group_layout: wgpu.WGPUBindGroupLayout, cull_mode: FaceCull) wgpu.WGPURenderPipeline {
    const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("depth_occluders"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer pipeline_share.releasePipelineLayout(layout);
    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
    };
    const instance_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
    };
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(Place), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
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
        .depthBias = further_back,
        .depthBiasSlopeScale = pixels_back,
        .depthBiasClamp = 0,
    };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("depth_occluders"),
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
    _ = @import("depth_pyramid_tests.zig");
}
