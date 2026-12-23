//! Motion vectors of sprites and tile maps (docs/RENDERING.md → "Screen-space
//! effects" → "Motion vectors"): the hero of a flat game, a layer that scrolls
//! slower than the rest, a tree of pixels in a 3D scene. They leave no depth, so
//! the picture behind them says nothing about where they were; their quads do,
//! the last frame's beside this one's. `VelocityPass` draws them after the
//! meshes (`shaders/velocity_sprite.wgsl`), in the sprite pass's own order.
//!
//! Only when it matters. Seen without perspective by a camera that does not
//! tilt, the whole picture slides as one, whatever its depth, and only what
//! moves by itself is drawn, with what lies over it.
//!
//! A sprite that turns to another cell of its sheet, a step of a walk or a coin that
//! spins, says so where the two cells differ: what it showed there is no past of what
//! it shows now, and would be seen through it for frames.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const pipeline_share = @import("pipeline_share.zig");
const math = @import("../math/vec.zig");
const sprite_basis = @import("sprite_basis.zig");
const sprite_order = @import("sprite_order.zig");
const sprite_pipeline = @import("sprite_pipeline.zig");
const SpriteInstance = @import("gpu_types.zig").SpriteInstance;
const Entity = @import("../ecs/world.zig").Entity;

const Mat = math.Mat;

/// What moved by itself since the last frame, or shows something else: a sprite, or
/// all the tiles of a map.
const Mover = struct {
    /// Its quads, as they were collected.
    first: usize,
    count: usize,
    before: union(enum) {
        quad: struct { basis: sprite_basis.Basis, uv_rect: [4]f32 },
        /// From where a point of it is to where it was.
        carried: Mat,
    },
};

/// What a sprite shows: a part of a picture.
pub const Shown = struct {
    uv_rect: [4]f32,
    picture: wgpu.WGPUBindGroup,

    /// The part of its picture that a sprite showed when it was not there, or showed
    /// another picture: none (`shaders/velocity_sprite.wgsl`).
    const nothing = [4]f32{ 0, 0, 0, 0 };
};

/// The frame's sprites, for the motion vectors. On `WorldRenderer.sprite_motion`.
pub const SpriteMotion = struct {
    movers: std.ArrayList(Mover) = .empty,
    /// Every quad as the last frame drew it, in the order they are drawn; empty on
    /// a frame without a mover.
    before: std.ArrayList(SpriteInstance) = .empty,
    /// The first of them that moved.
    first: usize = 0,
    /// What each sprite shows on this frame, and what on the last, by entity.
    shows: std.ArrayList(?Shown) = .empty,
    showed: std.ArrayList(?Shown) = .empty,
    /// Whether the last frame is one to go on from.
    continues: bool = false,

    pub fn deinit(self: *SpriteMotion, allocator: std.mem.Allocator) void {
        self.movers.deinit(allocator);
        self.before.deinit(allocator);
        self.shows.deinit(allocator);
        self.showed.deinit(allocator);
    }

    /// Start a frame's list.
    pub fn begin(self: *SpriteMotion, continues: bool) void {
        self.movers.clearRetainingCapacity();
        self.before.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(?Shown), &self.shows, &self.showed);
        self.shows.clearRetainingCapacity();
        self.continues = continues;
    }

    /// Note a sprite, the `index`th quad collected: `now` and `before` are its
    /// matrices, `shown` what is on it, the rest is `sprite_basis.fromMatrix`'s.
    pub fn sprite(self: *SpriteMotion, allocator: std.mem.Allocator, entity: Entity, index: usize, now: *const Mat, before: *const Mat, local_center: [2]f32, half_extent: [2]f32, shown: Shown) !void {
        if (entity >= self.shows.items.len) try self.shows.appendNTimes(allocator, null, entity + 1 - self.shows.items.len);
        self.shows.items[entity] = shown;
        const uv_rect = self.showedBefore(entity, shown);
        if (same(now, before) and std.mem.eql(f32, &uv_rect, &shown.uv_rect)) return;
        try self.movers.append(allocator, .{ .first = index, .count = 1, .before = .{ .quad = .{ .basis = sprite_basis.fromMatrix(before.*, local_center, half_extent), .uv_rect = uv_rect } } });
    }

    /// Which part of the picture that is on `entity` now it showed on the last frame.
    fn showedBefore(self: *const SpriteMotion, entity: Entity, shown: Shown) [4]f32 {
        if (!self.continues) return shown.uv_rect;
        const was = (if (entity < self.showed.items.len) self.showed.items[entity] else null) orelse return Shown.nothing;
        return if (was.picture == shown.picture) was.uv_rect else Shown.nothing;
    }

    /// Note a tile map, whose tiles are the `count` quads from `first` on.
    pub fn tiles(self: *SpriteMotion, allocator: std.mem.Allocator, first: usize, count: usize, now: *const Mat, before: *const Mat) !void {
        if (count == 0 or same(now, before)) return;
        try self.movers.append(allocator, .{ .first = first, .count = count, .before = .{ .carried = carriedBack(now.*, before.*) orelse return } });
    }

    /// The quads are in their final order: `instances`, the entries of `order` one
    /// after another, or as they were collected when it is empty.
    pub fn place(self: *SpriteMotion, allocator: std.mem.Allocator, arena: std.mem.Allocator, instances: []const SpriteInstance, order: []const sprite_order.Keyed) !void {
        if (self.movers.items.len == 0) return;
        const places = try arena.alloc(u32, instances.len);
        if (order.len == 0) {
            for (places, 0..) |*at, index| at.* = @intCast(index);
        } else for (order, 0..) |keyed, position| places[keyed.index] = @intCast(position);
        try self.before.appendSlice(allocator, instances);
        self.first = instances.len;
        for (self.movers.items) |mover| {
            for (places[mover.first..][0..mover.count]) |position| {
                const quad = &self.before.items[position];
                switch (mover.before) {
                    .quad => |was| {
                        quad.center[0..3].* = zm.vecToArr3(was.basis.center);
                        quad.right[0..3].* = zm.vecToArr3(was.basis.right);
                        quad.up[0..3].* = zm.vecToArr3(was.basis.up);
                        quad.uv_rect = was.uv_rect;
                    },
                    .carried => |back| {
                        carry(quad.center[0..3], back, 1);
                        carry(quad.right[0..3], back, 0);
                        carry(quad.up[0..3], back, 0);
                    },
                }
                self.first = @min(self.first, position);
            }
        }
    }

    /// The first quad that needs a vector, or null when none does. `reproject` is
    /// this frame's clip space to the last one's.
    pub fn from(self: *const SpriteMotion, reproject: Mat) ?usize {
        if (!slides(reproject)) return 0;
        return if (self.before.items.len > 0) self.first else null;
    }
};

fn same(now: *const Mat, before: *const Mat) bool {
    return std.mem.eql(u8, std.mem.asBytes(now), std.mem.asBytes(before));
}

/// Whether where a pixel was does not depend on how far away it is.
fn slides(reproject: Mat) bool {
    const nothing = 1.0e-5;
    return @abs(reproject[2][0]) < nothing and @abs(reproject[2][1]) < nothing and @abs(reproject[2][3]) < nothing;
}

/// From where a point of something at `now` is to where it was at `before`; null
/// for one that is squashed to nothing. A plain slide is worked out as one: it
/// loses no digits, however far from the middle of the world.
fn carriedBack(now: Mat, before: Mat) ?Mat {
    if (std.mem.eql(u8, std.mem.asBytes(now[0..3]), std.mem.asBytes(before[0..3]))) {
        var slide = math.identity();
        slide[3] = .{ before[3][0] - now[3][0], before[3][1] - now[3][1], before[3][2] - now[3][2], 1 };
        return slide;
    }
    const undone = zm.inverse(now);
    // All zeroes when there is no way back.
    if (undone[3][3] == 0) return null;
    const back = math.mul(undone, before);
    for (back) |row| inline for (0..4) |lane| if (!std.math.isFinite(row[lane])) return null;
    return back;
}

fn carry(value: *[3]f32, by: Mat, whole: f32) void {
    value.* = zm.vecToArr3(math.mul(math.vec4(value[0], value[1], value[2], whole), by));
}

/// What `VelocityPass` draws them from.
pub const Draws = struct {
    draws: []const sprite_pipeline.DrawCommand,
    /// The sprite pass's own instances.
    instances: wgpu.WGPUBuffer,
    /// The same as the last frame drew them; empty when each is where it was.
    before: []const SpriteInstance,
    /// The first of them that is drawn.
    first: usize,
    /// The layout of every draw's `material_bind_group`.
    materials: wgpu.WGPUBindGroupLayout,
};

/// The pass's part of it: a pipeline and the last frame's quads.
pub const Stage = struct {
    pipeline: ?wgpu.WGPURenderPipeline = null,
    before: ?wgpu.WGPUBuffer = null,
    capacity: usize = 0,

    pub fn deinit(self: *Stage) void {
        if (self.pipeline) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        if (self.before) |buffer| wgpu.wgpuBufferRelease(buffer);
        self.* = .{};
    }

    /// Send what `record` reads. Before the pass begins.
    pub fn upload(self: *Stage, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, sprites: *const Draws) void {
        if (sprites.before.len == 0) return;
        if (self.before == null or sprites.before.len > self.capacity) {
            var capacity = @max(self.capacity, 64);
            while (capacity < sprites.before.len) capacity *= 2;
            if (self.before) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.before = wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label("sprites_before"), .usage = wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, .size = capacity * @sizeOf(SpriteInstance), .mappedAtCreation = @intFromBool(false) });
            self.capacity = capacity;
        }
        const bytes = std.mem.sliceAsBytes(sprites.before);
        wgpu.wgpuQueueWriteBuffer(queue, self.before.?, 0, bytes.ptr, bytes.len);
    }

    /// Draw them, after the meshes; group 0 is the pass's.
    pub fn record(self: *const Stage, pass: wgpu.WGPURenderPassEncoder, sprites: *const Draws) void {
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline.?);
        const before = if (sprites.before.len == 0) sprites.instances else self.before.?;
        for (sprites.draws) |draw| {
            const end = draw.instance_offset + draw.instance_count;
            if (end <= sprites.first) continue;
            const start = @max(draw.instance_offset, sprites.first);
            const bytes = (end - start) * @sizeOf(SpriteInstance);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, sprites.instances, start * @sizeOf(SpriteInstance), bytes);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, before, start * @sizeOf(SpriteInstance), bytes);
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, @intCast(end - start), 0, 0);
        }
    }

    /// The pipeline, made on the first frame that needs it. `common` is
    /// `velocity.wgsl`, `group` its layout and `format` the target's.
    pub fn ensurePipeline(self: *Stage, device: wgpu.WGPUDevice, comptime common: []const u8, group: wgpu.WGPUBindGroupLayout, materials: wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat) void {
        if (self.pipeline != null) return;
        var wgsl = wgpu.WGPUShaderSourceWGSL{ .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL }, .code = label(common ++ @embedFile("../shaders/velocity_sprite.wgsl")) };
        const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label("velocity_sprite") });
        defer pipeline_share.releaseShaderModule(shader);
        const layouts = [_]wgpu.WGPUBindGroupLayout{ group, materials };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("velocity_sprite"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const float4 = wgpu.WGPUVertexFormat_Float32x4;
        const now = [_]wgpu.WGPUVertexAttribute{
            .{ .format = float4, .offset = 0, .shaderLocation = 0 },
            .{ .format = float4, .offset = 16, .shaderLocation = 1 },
            .{ .format = float4, .offset = 32, .shaderLocation = 2 },
            .{ .format = float4, .offset = 48, .shaderLocation = 3 },
            .{ .format = float4, .offset = 64, .shaderLocation = 4 },
        };
        const before = [_]wgpu.WGPUVertexAttribute{
            .{ .format = float4, .offset = 0, .shaderLocation = 5 },
            .{ .format = float4, .offset = 16, .shaderLocation = 6 },
            .{ .format = float4, .offset = 32, .shaderLocation = 7 },
            .{ .format = float4, .offset = 48, .shaderLocation = 8 },
        };
        const each = wgpu.WGPUVertexStepMode_Instance;
        const buffers = [_]wgpu.WGPUVertexBufferLayout{
            .{ .arrayStride = @sizeOf(SpriteInstance), .stepMode = each, .attributeCount = now.len, .attributes = &now },
            .{ .arrayStride = @sizeOf(SpriteInstance), .stepMode = each, .attributeCount = before.len, .attributes = &before },
        };
        const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
        self.pipeline = pipeline_share.renderPipeline(device, &.{
            .nextInChain = null,
            .label = label("velocity"),
            .layout = pipeline_layout,
            .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label("vs_velocity_sprite"), .constantCount = 0, .constants = null, .bufferCount = buffers.len, .buffers = &buffers },
            .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleStrip, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
            .depthStencil = null,
            .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
            .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label("fs_velocity_sprite"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
        });
    }
};

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

test {
    _ = @import("sprite_motion_tests.zig");
}
