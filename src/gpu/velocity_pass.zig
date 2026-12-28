//! Motion vectors (docs/RENDERING.md → "Screen-space effects" → "Motion
//! vectors"): what moved BY ITSELF since the last frame — a body, a skinned
//! limb, a morph, a wave, cloth, a mesh particle, a crowd's unit, a sprite, the
//! outline around any of them — drawn once more into a target of screen-space motion.
//! Motion blur reads it, and so does whatever keeps a history (TAA, the
//! upscaler). The effects work out camera motion from the depth buffer.
//! While smoothing over time, even stationary fur writes a vector so a
//! missed strand can be told apart from a newly visible surface.
//!
//! It has no depth buffer of its own. A pixel is kept only where the main
//! pass's depth is this surface's (`velocity.wgsl`), which also leaves out a
//! cutout's holes and a fade's screen door without asking the material. Sprites
//! leave none, and are drawn by their pictures (`sprite_motion.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const gpu_types = @import("gpu_types.zig");
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const crowd_draw_mod = @import("crowd_draw.zig");
const crowd_motion_mod = @import("crowd_motion.zig");
const sprite_motion = @import("sprite_motion.zig");
const gltf = @import("../assets/gltf.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Mat = math.Mat;

/// Signed uv motion, this frame minus the last. Decode tagged fur with
/// read_motion in fur_velocity_tag.wgsl before using the second channel.
pub const format = wgpu.WGPUTextureFormat_RG16Float;

/// What the target holds where nothing moved by itself (`NO_OWN_MOTION` in
/// `post_effects.wgsl`): further than any motion goes.
pub const no_own_motion: f64 = 16;

/// One instance's previous model matrix (the same memory order as
/// `InstanceData`'s model).
pub const PreviousModel = extern struct {
    columns: [16]f32,

    pub fn of(model: Mat) PreviousModel {
        return .{ .columns = math.matToColMajor(model) };
    }

    comptime {
        std.debug.assert(@sizeOf(PreviousModel) == 64);
    }
};

const Uniforms = extern struct {
    raster: [16]f32,
    now: [16]f32,
    before: [16]f32,
    clocks: [4]f32,
    eye: [4]f32,
    eye_before: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 240);
    }
};

/// One mesh that moved, as the pass reads it: where it is, where it was, and
/// an outline hull's numbers (`outline.wgsl`'s `flags`).
const Moved = extern struct {
    model: [16]f32,
    before: [16]f32,
    outline: [4]f32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Moved) == 144);
    }
};

/// The vertex stages, each with a pipeline of its own, made on first use.
const Stage = enum {
    mesh,
    /// What the wind leans, from the buffers the GPU laid it out in.
    leant,
    skin,
    hull,
    skin_hull,
    fur,
    skin_fur,
    crowd,
    crowd_vat,
    crowd_vat_lod,
    card,

    fn entry(self: Stage) []const u8 {
        return switch (self) {
            .mesh, .leant => "vs_velocity",
            .skin => "vs_velocity_skin",
            .hull => "vs_velocity_hull",
            .skin_hull => "vs_velocity_skin_hull",
            .fur => "vs_fur_motion",
            .skin_fur => "vs_skin_fur_motion",
            .crowd => "vs_velocity_crowd",
            .crowd_vat => "vs_velocity_crowd_vat",
            .crowd_vat_lod => "vs_velocity_crowd_vat_lod",
            .card => "vs_velocity_card",
        };
    }

    fn isSkinned(self: Stage) bool {
        return self == .skin or self == .skin_hull or self == .skin_fur;
    }

    fn isFur(self: Stage) bool {
        return self == .fur or self == .skin_fur;
    }

    fn isHull(self: Stage) bool {
        return self == .hull or self == .skin_hull;
    }

    fn isCrowd(self: Stage) bool {
        return switch (self) {
            .crowd, .crowd_vat, .crowd_vat_lod, .card => true,
            else => false,
        };
    }
};

const stage_count = @typeInfo(Stage).@"enum".field_names.len;

/// One draw of the pass: a command of the main pass, and its instances in the
/// list of what moved.
const Item = struct {
    draw: *const forward.DrawCommand,
    stage: Stage,
    first: u32 = 0,
    count: u32 = 0,
};

/// One instance that moved of a draw whose instances the GPU lays out
/// (`kept_gather.zig`), so that no list on the CPU has them.
pub const Mover = struct {
    /// Its draw's place in `Frame.draws`.
    draw: u32,
    /// Its model now, and on the last frame.
    now: PreviousModel,
    before: PreviousModel,
};

/// Where the joints are: the layout both bind groups have, this frame's
/// joints and the last frame's (this frame's again when there was none).
pub const Joints = struct {
    layout: wgpu.WGPUBindGroupLayout,
    now: wgpu.WGPUBindGroup,
    before: wgpu.WGPUBindGroup,
};

/// What one frame's motion is worked out from.
pub const Frame = struct {
    draws: []const forward.DrawCommand,
    /// The outline hulls (docs/RENDERING.md → "Outlines").
    outlines: []const forward.DrawCommand = &.{},
    fur_layout: wgpu.WGPUBindGroupLayout = null,
    /// A scene may have ordered the coat's motion before the mesh arrived.
    builder: ?*pipeline_builder.Builder = null,
    /// A jittered view needs to recognise fur even when its pose holds.
    tag_still_fur: bool = false,
    instances: []const gpu_types.InstanceData,
    /// One an instance, in step with `instances`.
    previous: []const PreviousModel,
    /// The buffer `instances` are in. Of a draw from another one, which the GPU
    /// laid out, `movers` has all that moved, in the order of the draws.
    instance_buffer: wgpu.WGPUBuffer,
    movers: []const Mover = &.{},
    /// The main pass's depth.
    depth: wgpu.WGPUTextureView,
    /// The camera the main pass drew with (the frame's jitter in it).
    raster: Mat,
    /// This frame's camera and the last one's, without jitter.
    view_proj: Mat,
    previous_view_proj: Mat,
    /// The two frames' clocks (`renderWithSettings`' `time`).
    time: f32 = 0,
    previous_time: f32 = 0,
    joints: Joints,
    /// The crowds, whose places on the last frame the GPU keeps, or null.
    crowds: ?*crowd_draw_mod.CrowdDraw = null,
    /// Whether the last frame can be measured from (the crowds' places).
    continues: bool = true,
    /// The sprites whose motion the picture behind them does not have, or null.
    sprites: ?sprite_motion.Draws = null,
    /// Where the camera is and where it was: a sprite may face it.
    eye: math.Vec = math.vec3_zero,
    previous_eye: math.Vec = math.vec3_zero,
    width: u32,
    height: u32,
};

/// Motion has its own vertex layout and samples the depth the shells wrote.
pub const FurRecipe = struct {
    device: wgpu.WGPUDevice,
    layout: wgpu.WGPUBindGroupLayout,
    maps: wgpu.WGPUBindGroupLayout,
    joints: wgpu.WGPUBindGroupLayout,
    stage: Stage,

    /// Keep the same bindings on the worker and on first use.
    pub fn make(self: *const FurRecipe) wgpu.WGPURenderPipeline {
        const groups = [_]wgpu.WGPUBindGroupLayout{ self.layout, self.maps, self.joints, self.joints };
        return createPipeline(self.device, self.stage, groups[0..if (self.stage.isSkinned()) @as(usize, 4) else 2]);
    }
};

pub const VelocityPass = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    uniform_buffer: wgpu.WGPUBuffer,
    pipelines: [stage_count]pipeline_builder.Slot = @splat(.{}),
    crowd_motion: crowd_motion_mod.CrowdMotion,
    sprites: sprite_motion.Stage = .{},
    /// Whether the last frame drew any vector at all: `view` has them until the next.
    drew: bool = false,
    /// What moved this frame, and the draws over it.
    moved: std.ArrayList(Moved) = .empty,
    items: std.ArrayList(Item) = .empty,
    moved_buffer: ?wgpu.WGPUBuffer = null,
    moved_capacity: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    texture: ?wgpu.WGPUTexture = null,
    view: ?wgpu.WGPUTextureView = null,

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) VelocityPass {
        var entries: [2]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        entries[0].binding = 0;
        entries[0].visibility = wgpu.WGPUShaderStage_Vertex;
        entries[0].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(Uniforms) };
        entries[1].binding = 1;
        entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[1].texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("velocity_bgl"), .entryCount = entries.len, .entries = &entries }),
            .uniform_buffer = createBuffer(device, "velocity_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Uniforms)),
            .crowd_motion = .init(device, queue),
        };
    }

    pub fn deinit(self: *VelocityPass) void {
        self.releaseTarget();
        for (&self.pipelines) |*slot| slot.release();
        self.crowd_motion.deinit();
        self.sprites.deinit();
        if (self.moved_buffer) |buffer| wgpu.wgpuBufferRelease(buffer);
        self.moved.deinit(self.allocator);
        self.items.deinit(self.allocator);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        pipeline_share.releaseBindGroupLayout(self.layout);
    }

    /// Give the last frame's vectors back: the next frame has none to look back at.
    pub fn dropSurfaces(self: *VelocityPass) void {
        self.releaseTarget();
        self.drew = false;
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn releaseTarget(self: *VelocityPass) void {
        if (self.view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.texture) |texture| {
            wgpu.wgpuTextureDestroy(texture);
            wgpu.wgpuTextureRelease(texture);
        }
        self.view = null;
        self.texture = null;
    }

    fn ensureSize(self: *VelocityPass, width: u32, height: u32) void {
        if (self.texture != null and width == self.width and height == self.height) return;
        self.releaseTarget();
        self.width = width;
        self.height = height;
        self.texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .nextInChain = null,
            .label = label("velocity"),
            // Copied from by the tests that read the vectors back.
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        self.view = wgpu.wgpuTextureCreateView(self.texture.?, null);
    }

    /// Draw what moved by itself and return the motion's view, or null when
    /// nothing did: then every pixel moves with the camera.
    pub fn render(self: *VelocityPass, frame: Frame) !?wgpu.WGPUTextureView {
        const has_crowds = if (frame.crowds) |crowds| self.crowd_motion.prepare(crowds, frame.continues) else false;
        try self.collect(&frame);
        self.drew = self.items.items.len > 0 or frame.sprites != null;
        if (!self.drew) return null;
        self.ensureSize(frame.width, frame.height);
        self.uploadMoved();
        if (frame.sprites) |*sprites| {
            self.sprites.ensurePipeline(self.device, common_source, self.layout, sprites.materials, format);
            self.sprites.upload(self.device, self.queue, sprites);
        }
        const uniforms = Uniforms{
            .raster = math.matToColMajor(frame.raster),
            .now = math.matToColMajor(frame.view_proj),
            .before = math.matToColMajor(frame.previous_view_proj),
            .clocks = .{ frame.time, frame.previous_time, @floatFromInt(frame.width), @floatFromInt(frame.height) },
            .eye = frame.eye,
            .eye_before = frame.previous_eye,
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, std.mem.asBytes(&uniforms), @sizeOf(Uniforms));
        // Made per frame: the depth buffer is another object's, and wgpu can
        // hand a new view back at a released one's address.
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.uniform_buffer, .offset = 0, .size = @sizeOf(Uniforms), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = frame.depth },
        };
        const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("velocity_bg"), .layout = self.layout, .entryCount = entries.len, .entries = &entries });
        defer wgpu.wgpuBindGroupRelease(group);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("velocity") });
        if (has_crowds) self.crowd_motion.record(encoder, frame.crowds.?);
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = self.view.?,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = no_own_motion, .g = no_own_motion, .b = 0, .a = 0 },
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("velocity"),
            .colorAttachmentCount = 1,
            .colorAttachments = &color,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        var bound: ?Stage = null;
        for (self.items.items) |item| {
            if (bound != item.stage) {
                if (frame.builder) |builder| builder.require(&self.pipelines[@backingInt(item.stage)]);
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelineFor(item.stage, frame.joints.layout, if (item.stage.isFur()) frame.fur_layout else if (frame.crowds) |crowds| crowds.render_layout else null));
                bound = item.stage;
            }
            switch (item.stage) {
                .leant => drawLeant(pass, item.draw),
                .crowd, .crowd_vat, .crowd_vat_lod, .card => drawCrowd(pass, item.draw),
                else => self.drawMoved(pass, item, &frame.joints),
            }
        }
        if (frame.sprites) |*sprites| self.sprites.record(pass, sprites);
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "velocity");
        return self.view.?;
    }

    /// What moved by itself: every instance whose matrix changed, every
    /// instance of a mesh that changed shape or has a skeleton, every crowd.
    fn collect(self: *VelocityPass, frame: *const Frame) !void {
        self.moved.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        var laid_out: usize = 0;
        for (frame.draws, 0..) |*draw, index| {
            while (laid_out < frame.movers.len and frame.movers[laid_out].draw == index) : (laid_out += 1) {
                const mover = &frame.movers[laid_out];
                try self.add(draw, .mesh, .{ .model = mover.now.columns, .before = mover.before.columns });
            }
            // Not seen by the camera (kept for its shadow), or with no
            // surface of its own to follow (blended over what is behind).
            if (draw.translucent or draw.shadow_only) continue;
            if (draw.fur) {
                const end = draw.instance_offset + draw.instance_count;
                for (frame.instances[draw.instance_offset..end], frame.previous[draw.instance_offset..end]) |*instance, *previous| {
                    const model: *const [16]f32 = @ptrCast(&instance.model_c0);
                    if (!frame.tag_still_fur and draw.previous_joint_offset == null and draw.previous_vertex_buffer == null and std.mem.eql(u8, std.mem.asBytes(model), std.mem.asBytes(&previous.columns)) and std.mem.allEqual(f32, instance.normal_c2[0..3], 0)) continue;
                    // Two affine transforms take six rows. The spare two
                    // and the outline lane hold the bend and layer height.
                    var moved = Moved{ .model = undefined, .before = undefined, .outline = instance.normal_c2 };
                    inline for (0..3) |row| inline for (0..4) |col| {
                        moved.model[row * 4 + col] = model[col * 4 + row];
                        moved.before[row * 4 + col] = previous.columns[col * 4 + row];
                    };
                    moved.model[12..16].* = .{ instance.normal_c0[0], instance.flags[3], instance.flags[2], 0 };
                    moved.before[12..16].* = instance.normal_c1;
                    try self.add(draw, if (draw.skin_vertex_buffer != null) .skin_fur else .fur, moved);
                }
                continue;
            }
            const indirect = draw.indirect orelse {
                if (draw.instance_buffer == frame.instance_buffer) {
                    try self.collectMeshes(frame, draw, false);
                } else if (draw.previous_buffer != null) try self.items.append(self.allocator, .{ .draw = draw, .stage = .leant });
                continue;
            };
            const motion = indirect.motion orelse continue;
            try self.items.append(self.allocator, .{ .draw = draw, .stage = switch (motion.shape) {
                .mesh => .crowd,
                .animated => .crowd_vat,
                .animated_lod => .crowd_vat_lod,
                .card => .card,
            } });
        }
        std.debug.assert(laid_out == frame.movers.len);
        for (frame.outlines) |*draw| try self.collectMeshes(frame, draw, true);
    }

    fn collectMeshes(self: *VelocityPass, frame: *const Frame, draw: *const forward.DrawCommand, hull: bool) !void {
        const skinned = draw.skin_vertex_buffer != null;
        const deforms = draw.previous_vertex_buffer != null or (skinned and draw.previous_joint_offset != null);
        const stage: Stage = if (hull) (if (skinned) .skin_hull else .hull) else if (skinned) .skin else .mesh;
        const end = draw.instance_offset + draw.instance_count;
        for (frame.instances[draw.instance_offset..end], frame.previous[draw.instance_offset..end]) |*instance, *previous| {
            const model: *const [16]f32 = @ptrCast(&instance.model_c0);
            if (!deforms and std.mem.eql(u8, std.mem.asBytes(model), std.mem.asBytes(&previous.columns))) continue;
            try self.add(draw, stage, .{ .model = model.*, .before = previous.columns, .outline = if (hull) instance.flags else @splat(0) });
        }
    }

    /// One mesh that moved: where it is and where it was. Those of one draw that
    /// come one after another are drawn together.
    fn add(self: *VelocityPass, draw: *const forward.DrawCommand, stage: Stage, moved: Moved) !void {
        const first: u32 = @intCast(self.moved.items.len);
        try self.moved.append(self.allocator, moved);
        if (self.items.getLastOrNull()) |last| if (last.draw == draw and last.stage == stage) {
            self.items.items[self.items.items.len - 1].count += 1;
            return;
        };
        try self.items.append(self.allocator, .{ .draw = draw, .stage = stage, .first = first, .count = 1 });
    }

    fn uploadMoved(self: *VelocityPass) void {
        const count = self.moved.items.len;
        if (count == 0) return;
        if (self.moved_buffer == null or count > self.moved_capacity) {
            var capacity = @max(self.moved_capacity, 64);
            while (capacity < count) capacity *= 2;
            if (self.moved_buffer) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.moved_buffer = createBuffer(self.device, "velocity_moved", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, capacity * @sizeOf(Moved));
            self.moved_capacity = capacity;
        }
        const bytes = std.mem.sliceAsBytes(self.moved.items);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.moved_buffer.?, 0, bytes.ptr, bytes.len);
    }

    fn drawMoved(self: *const VelocityPass, pass: wgpu.WGPURenderPassEncoder, item: Item, joints: *const Joints) void {
        const draw = item.draw;
        const vertex_bytes = @as(u64, draw.vertex_count) * @sizeOf(Vertex);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, vertex_bytes);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.previous_vertex_buffer orelse draw.vertex_buffer, 0, vertex_bytes);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, self.moved_buffer.?, @as(u64, item.first) * @sizeOf(Moved), @as(u64, item.count) * @sizeOf(Moved));
        var slot: u32 = 3;
        const fur = item.stage.isFur();
        if (fur) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
        if (item.stage.isSkinned()) {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot, draw.skin_vertex_buffer.?, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
            slot += 1;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, if (fur) 2 else 1, joints.now, 1, &draw.joint_offset);
            // No last pose: this one, so only its matrix moved it.
            const before = draw.previous_joint_offset orelse draw.joint_offset;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, if (fur) 3 else 2, if (draw.previous_joint_offset != null) joints.before else joints.now, 1, &before);
        }
        if (fur) {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot, draw.outline_normal_buffer.?, 0, @as(u64, draw.vertex_count) * 12);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot + 1, draw.color_buffer.?, 0, @as(u64, draw.vertex_count) * 16);
        }
        if (item.stage.isHull()) {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot, draw.outline_normal_buffer.?, 0, @as(u64, draw.vertex_count) * @sizeOf([3]f32));
            // Without painted colours any buffer will do: nothing reads it.
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot + 1, draw.color_buffer orelse draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * 4);
        }
        if (draw.index_buffer) |index_buffer| {
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
            wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, item.count, 0, 0, 0);
        } else {
            wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, item.count, 0, 0);
        }
    }

    fn drawLeant(pass: wgpu.WGPURenderPassEncoder, draw: *const forward.DrawCommand) void {
        const vertex_bytes = @as(u64, draw.vertex_count) * @sizeOf(Vertex);
        for (0..2) |slot| wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, @intCast(slot), draw.vertex_buffer, 0, vertex_bytes);
        inline for (.{ draw.instance_buffer, draw.previous_buffer.? }, .{ gpu_types.InstanceData, PreviousModel }, 2..) |buffer, Row, slot| {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, slot, buffer, @as(u64, draw.instance_offset) * @sizeOf(Row), @as(u64, draw.instance_count) * @sizeOf(Row));
        }
        forward.encodeSeen(pass, draw);
    }

    fn drawCrowd(pass: wgpu.WGPURenderPassEncoder, draw: *const forward.DrawCommand) void {
        const indirect = draw.indirect.?;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, indirect.main_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, indirect.motion.?.places, 0, null);
        if (!indirect.indexed) {
            wgpu.wgpuRenderPassEncoderDrawIndirect(pass, indirect.args, indirect.main_offset);
            return;
        }
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, draw.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
        wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirect.args, indirect.main_offset);
    }

    /// The ordinary motion pipelines. Only a scene with a coat needs its maps.
    pub fn warmUp(self: *VelocityPass, joints: wgpu.WGPUBindGroupLayout, crowds: wgpu.WGPUBindGroupLayout, materials: wgpu.WGPUBindGroupLayout) void {
        self.crowd_motion.ensurePipeline();
        for (std.enums.values(Stage)) |stage| {
            if (!stage.isFur()) _ = self.pipelineFor(stage, joints, crowds);
        }
        self.sprites.ensurePipeline(self.device, common_source, self.layout, materials, format);
    }

    /// Ask for one coat variant while the scene loads.
    pub fn askFur(self: *VelocityPass, owner: *forward.ForwardPipeline, skin: bool) void {
        const stage: Stage = if (skin) .skin_fur else .fur;
        const slot = &self.pipelines[@backingInt(stage)];
        if (slot.pipeline != null or slot.order != null) return;
        _ = owner.builder.get(slot, .{ .fur_velocity = self.furRecipe(stage, owner.joint_bind_group_layout, owner.fur.layout(owner.device)) });
    }

    fn furRecipe(self: *const VelocityPass, stage: Stage, joints: wgpu.WGPUBindGroupLayout, maps: wgpu.WGPUBindGroupLayout) FurRecipe {
        return .{ .device = self.device, .layout = self.layout, .stage = stage, .joints = joints, .maps = maps };
    }

    fn pipelineFor(self: *VelocityPass, stage: Stage, joints: wgpu.WGPUBindGroupLayout, extra: ?wgpu.WGPUBindGroupLayout) wgpu.WGPURenderPipeline {
        const slot = &self.pipelines[@backingInt(stage)];
        if (slot.pipeline == null) {
            slot.pipeline = if (stage.isFur()) self.furRecipe(stage, joints, extra.?).make() else createPipeline(self.device, stage, switch (stage) {
                .mesh, .leant, .hull => &.{self.layout},
                .skin, .skin_hull => &.{ self.layout, joints, joints },
                else => &.{ self.layout, extra.?, self.crowd_motion.draw_layout.? },
            });
        }
        return slot.pipeline;
    }
};

/// **This frame's clip space to the last frame's, for a point that stood
/// still**: the camera's own motion. Worked out in doubles, since the two
/// matrices nearly cancel; a camera that did not move moves nothing at all.
pub fn reprojection(view_proj: Mat, previous_view_proj: Mat) Mat {
    if (std.mem.eql(u8, std.mem.asBytes(&view_proj), std.mem.asBytes(&previous_view_proj))) return math.identity();
    const back = inverse(doubled(view_proj)) orelse return math.identity();
    const before = doubled(previous_view_proj);
    var result: Mat = undefined;
    for (0..4) |row| {
        var lanes: [4]f32 = undefined;
        for (0..4) |column| {
            var sum: f64 = 0;
            for (0..4) |along| sum += back[row][along] * before[along][column];
            lanes[column] = @floatCast(sum);
        }
        result[row] = lanes;
    }
    return result;
}

fn doubled(matrix: Mat) [4][4]f64 {
    var out: [4][4]f64 = undefined;
    for (matrix, 0..) |row, index| out[index] = @as(@Vector(4, f64), row);
    return out;
}

/// The inverse of a 4 × 4 matrix in doubles (Gauss-Jordan with row swaps), or
/// null when it has none.
fn inverse(matrix: [4][4]f64) ?[4][4]f64 {
    var left = matrix;
    var right: [4][4]f64 = @splat(@splat(0));
    for (0..4) |row| right[row][row] = 1;
    for (0..4) |column| {
        var pivot = column;
        for (column + 1..4) |row| {
            if (@abs(left[row][column]) > @abs(left[pivot][column])) pivot = row;
        }
        if (!(@abs(left[pivot][column]) > 0)) return null;
        if (pivot != column) {
            std.mem.swap([4]f64, &left[column], &left[pivot]);
            std.mem.swap([4]f64, &right[column], &right[pivot]);
        }
        const share = 1.0 / left[column][column];
        for (0..4) |index| {
            left[column][index] *= share;
            right[column][index] *= share;
        }
        for (0..4) |row| {
            if (row == column) continue;
            const times = left[row][column];
            for (0..4) |index| {
                left[row][index] -= times * left[column][index];
                right[row][index] -= times * right[column][index];
            }
        }
    }
    return right;
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label(name), .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}

const common_source = @embedFile("../shaders/velocity.wgsl");
const fur_pipeline = @import("fur_pipeline.zig");
const fur_motion = @embedFile("../shaders/fur_velocity_tag.wgsl") ++ @embedFile("../shaders/velocity_fur.wgsl");
const fur_source = common_source ++ fur_pipeline.common ++ fur_motion;
/// The mesh stages' module.
const mesh_source = common_source ++ @embedFile("../shaders/velocity_mesh.wgsl");
/// The crowd stages' module.
const crowd_source = common_source ++ @embedFile("../shaders/crowd_common.wgsl") ++ @embedFile("../shaders/crowd_placed.wgsl") ++ @embedFile("../shaders/velocity_crowd.wgsl");

fn attribute(vertex_format: wgpu.WGPUVertexFormat, offset: u64, location: u32) wgpu.WGPUVertexAttribute {
    return .{ .nextInChain = null, .format = vertex_format, .offset = offset, .shaderLocation = location };
}

fn vertexLayout(stride: u64, step: wgpu.WGPUVertexStepMode, attributes: []const wgpu.WGPUVertexAttribute) wgpu.WGPUVertexBufferLayout {
    return .{ .nextInChain = null, .arrayStride = stride, .stepMode = step, .attributeCount = attributes.len, .attributes = attributes.ptr };
}

const float3 = wgpu.WGPUVertexFormat_Float32x3;
const float4 = wgpu.WGPUVertexFormat_Float32x4;
const position_attributes = [_]wgpu.WGPUVertexAttribute{attribute(float3, 0, 0)};
const fur_attributes = [_]wgpu.WGPUVertexAttribute{ attribute(float3, 0, 0), attribute(wgpu.WGPUVertexFormat_Float32x2, 24, 15) };
const edge_attributes = [_]wgpu.WGPUVertexAttribute{attribute(wgpu.WGPUVertexFormat_Uint32x4, 0, 14)};
const before_attributes = [_]wgpu.WGPUVertexAttribute{attribute(float3, 0, 1)};
const moved_attributes = [_]wgpu.WGPUVertexAttribute{
    attribute(float4, 0, 2),    attribute(float4, 16, 3), attribute(float4, 32, 4), attribute(float4, 48, 5),
    attribute(float4, 64, 6),   attribute(float4, 80, 7), attribute(float4, 96, 8), attribute(float4, 112, 9),
    attribute(float4, 128, 10),
};
/// The two halves of `moved_attributes`, each from a buffer of its own.
const leant_attributes = [_]wgpu.WGPUVertexAttribute{ attribute(float4, 0, 2), attribute(float4, 16, 3), attribute(float4, 32, 4), attribute(float4, 48, 5) };
const leant_before_attributes = [_]wgpu.WGPUVertexAttribute{ attribute(float4, 0, 6), attribute(float4, 16, 7), attribute(float4, 32, 8), attribute(float4, 48, 9) };
comptime {
    std.debug.assert(@offsetOf(gpu_types.InstanceData, "model_c0") == 0);
}
const skin_attributes = [_]wgpu.WGPUVertexAttribute{
    attribute(wgpu.WGPUVertexFormat_Uint16x4, @offsetOf(gltf.SkinVertex, "joints"), 11),
    attribute(float4, @offsetOf(gltf.SkinVertex, "weights"), 12),
};
const normal_attributes = [_]wgpu.WGPUVertexAttribute{attribute(float3, 0, 13)};
const color_attributes = [_]wgpu.WGPUVertexAttribute{attribute(wgpu.WGPUVertexFormat_Unorm8x4, 0, 14)};

fn createPipeline(device: wgpu.WGPUDevice, stage: Stage, layouts: []const wgpu.WGPUBindGroupLayout) wgpu.WGPURenderPipeline {
    const source: []const u8 = if (stage.isCrowd()) crowd_source else if (stage.isFur()) fur_source else mesh_source;
    var wgsl = wgpu.WGPUShaderSourceWGSL{ .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL }, .code = label(source) };
    const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(if (stage.isCrowd()) "velocity_crowd" else "velocity") });
    defer pipeline_share.releaseShaderModule(shader);
    const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("velocity_pl"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = layouts.ptr });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const per_vertex = wgpu.WGPUVertexStepMode_Vertex;
    var buffers: [6]wgpu.WGPUVertexBufferLayout = undefined;
    var count: usize = 0;
    if (stage != .card) {
        buffers[0] = vertexLayout(@sizeOf(Vertex), per_vertex, &position_attributes);
        count = 1;
    }
    if (stage == .leant) {
        buffers[1] = vertexLayout(@sizeOf(Vertex), per_vertex, &before_attributes);
        buffers[2] = vertexLayout(@sizeOf(gpu_types.InstanceData), wgpu.WGPUVertexStepMode_Instance, &leant_attributes);
        buffers[3] = vertexLayout(@sizeOf(PreviousModel), wgpu.WGPUVertexStepMode_Instance, &leant_before_attributes);
        count = 4;
    } else if (!stage.isCrowd()) {
        buffers[1] = vertexLayout(@sizeOf(Vertex), per_vertex, &before_attributes);
        buffers[2] = vertexLayout(@sizeOf(Moved), wgpu.WGPUVertexStepMode_Instance, &moved_attributes);
        count = 3;
        if (stage.isSkinned()) {
            buffers[count] = vertexLayout(@sizeOf(gltf.SkinVertex), per_vertex, &skin_attributes);
            count += 1;
        }
        if (stage.isFur()) {
            buffers[0] = vertexLayout(@sizeOf(Vertex), per_vertex, &fur_attributes);
            buffers[count] = vertexLayout(12, per_vertex, &normal_attributes);
            buffers[count + 1] = vertexLayout(16, per_vertex, &edge_attributes);
            count += 2;
        }
        if (stage.isHull()) {
            buffers[count] = vertexLayout(@sizeOf([3]f32), per_vertex, &normal_attributes);
            buffers[count + 1] = vertexLayout(4, per_vertex, &color_attributes);
            count += 2;
        }
    }
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("velocity"),
        .layout = pipeline_layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label(stage.entry()), .constantCount = 0, .constants = null, .bufferCount = count, .buffers = &buffers },
        // Fur always culls back faces. A double-sided material's back faces are drawn in the
        // main pass, and the depth leaves out every face it did not draw.
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = if (stage.isFur()) wgpu.WGPUCullMode_Back else wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label(if (stage.isFur()) "fs_fur_velocity" else "fs_velocity"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
    });
}

test {
    _ = @import("velocity_pass_tests.zig");
    _ = @import("velocity_render_tests.zig");
    _ = @import("motion_ray_render_tests.zig");
}
