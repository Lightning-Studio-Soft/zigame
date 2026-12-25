//! What the last frame drew that a model matrix does not carry, kept for the
//! motion vectors (docs/RENDERING.md → "Screen-space effects" → "Motion
//! vectors", `velocity_pass.zig`): the pose of every skeleton, the shape of
//! everything rewritten on the CPU (morphs, water, cloth), and where each mesh
//! particle was.
//!
//! Nothing is copied on the GPU. A buffer the last frame drew is set aside and
//! this frame writes into the one before it, so the two change places. Only
//! frames that ask for motion vectors keep anything (`PostParams.
//! wantsVelocity`), and what they kept is let go when they stop.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Mat = math.Mat;

/// What rewrites a mesh from one frame to the next.
pub const Shape = enum(u32) { morph, water, cloth };

/// One mesh that is rewritten: whose, and which part of its model.
pub const ShapeKey = struct {
    shape: Shape,
    entity: Entity,
    part: u32 = 0,
};

/// A rewritten mesh's other vertex buffer: what the last frame drew, on a
/// frame that rewrote it (`frame`), and room to write into on the next.
const KeptShape = struct {
    buffer: wgpu.WGPUBuffer,
    vertices: u32,
    frame: u64,
};

/// One skeleton: whose, and which of which model. A thing that wears another
/// model has no pose to come from.
const PoseKey = struct {
    entity: Entity,
    model: usize,
    skin: u32,
};

/// A skeleton's slots in the joint buffer on two frames, by the frame's
/// parity: which frame, which slot, and what pose it was.
const KeptPose = struct {
    frames: [2]u64 = @splat(0),
    offsets: [2]u32 = @splat(0),
    digests: [2]u64 = @splat(0),
};

/// Where one mesh particle was drawn, and how old it was: a slot that got
/// younger holds another particle.
pub const Place = struct {
    matrix: Mat,
    age: f32,
    /// The frame it was drawn on.
    frame: u64 = 0,
};

/// One emitter's particles on two frames, by the frame's parity.
const KeptEmitter = struct {
    places: [2]std.ArrayList(Place) = @splat(.empty),
    frame: u64 = 0,

    fn deinit(self: *KeptEmitter, allocator: std.mem.Allocator) void {
        for (&self.places) |*list| list.deinit(allocator);
    }
};

/// One emitter's particles, this frame and the last (`Motion.particles`).
pub const Particles = struct {
    now: []Place,
    before: []const Place,
    frame: u64,

    /// Note that slot `slot` is drawn at `matrix` this frame, and answer where
    /// it was drawn on the last: `matrix` again for a particle just born.
    pub fn step(self: Particles, slot: usize, age: f32, matrix: Mat) Mat {
        self.now[slot] = .{ .matrix = matrix, .age = age, .frame = self.frame };
        if (slot >= self.before.len) return matrix;
        const before = &self.before[slot];
        return if (before.frame + 1 == self.frame and before.age <= age) before.matrix else matrix;
    }
};

/// What a rewritten mesh's buffers are used for: drawn from, and written by the
/// CPU or by the pass that wears shapes (`gpu/morph_pass.zig`).
pub const rewritten_usage = wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst | wgpu.WGPUBufferUsage_Storage;

/// How many frames something unused is kept: cloth stepped less often than
/// the frames are drawn does not make its buffer again each time.
const frames_kept: u64 = 60;

/// Everything kept, on `WorldRenderer.motion`.
pub const Motion = struct {
    /// Whether this frame keeps what it draws for the next one.
    keeps: bool = false,
    /// Whether the last frame shown can be measured from: it kept what it
    /// drew, and this one shows the same world right after it.
    kept: bool = false,
    /// This frame, counted over the frames that keep something. Not moved by a
    /// reflection probe's captures: they draw this frame's shapes.
    frame: u64 = 1,
    /// The last frame's clock (`renderWithSettings`' `time`).
    time_before: f32 = 0,
    /// Where the joints of the mesh being collected were on the last frame,
    /// or null: no such pose, or the same one (`notePose`).
    pose_before: ?u32 = null,
    /// Whether the thing being collected had the mesh it has now on the last frame
    /// (`world_skinning.hadSameMesh`).
    same_mesh: bool = false,
    /// The joints the last frame drew with.
    joints_before: ?forward.JointStore = null,
    shapes: std.AutoHashMapUnmanaged(ShapeKey, KeptShape) = .empty,
    /// What was not rewritten on this frame and on the last since nobody saw it
    /// (docs/RENDERING.md → "Unseen characters"), by the frame's parity.
    unseen: [2]std.AutoHashMapUnmanaged(ShapeKey, void) = @splat(.empty),
    poses: std.AutoHashMapUnmanaged(PoseKey, KeptPose) = .empty,
    emitters: std.AutoHashMapUnmanaged(Entity, KeptEmitter) = .empty,

    pub fn deinit(self: *Motion, allocator: std.mem.Allocator) void {
        self.forget(allocator);
        self.shapes.deinit(allocator);
        for (&self.unseen) |*keys| keys.deinit(allocator);
        self.poses.deinit(allocator);
        self.emitters.deinit(allocator);
    }

    /// Start a frame that is shown (never a capture). `keeps`: it will draw
    /// motion vectors; `continues`: from the frame right before it.
    pub fn beginFrame(self: *Motion, allocator: std.mem.Allocator, keeps: bool, continues: bool) void {
        self.pose_before = null;
        self.keeps = keeps;
        if (!keeps) return self.forget(allocator);
        self.kept = self.kept and continues;
        self.unseen[@intCast(self.frame & 1)].clearRetainingCapacity();
    }

    /// End a frame that kept what it drew.
    pub fn endFrame(self: *Motion, renderer: *WorldRenderer, time: f32) void {
        if (renderer.joint_draw_count > 0) self.joints_before = renderer.pipeline.swapJoints(self.joints_before);
        self.kept = true;
        self.time_before = time;
        self.prune(renderer.allocator);
        self.frame += 1;
    }

    /// Let go of everything: no frame after this one can be measured from.
    fn forget(self: *Motion, allocator: std.mem.Allocator) void {
        if (!self.kept and self.joints_before == null and self.shapes.count() == 0 and self.emitters.count() == 0) return;
        self.kept = false;
        if (self.joints_before) |*joints| joints.release();
        self.joints_before = null;
        var shapes = self.shapes.valueIterator();
        while (shapes.next()) |shape| wgpu.wgpuBufferRelease(shape.buffer);
        self.shapes.clearRetainingCapacity();
        self.poses.clearRetainingCapacity();
        var emitters = self.emitters.valueIterator();
        while (emitters.next()) |emitter| emitter.deinit(allocator);
        self.emitters.clearRetainingCapacity();
    }

    /// Let go of what nothing has used for a while.
    fn prune(self: *Motion, allocator: std.mem.Allocator) void {
        while (oldest(ShapeKey, &self.shapes, self.frame)) |key| wgpu.wgpuBufferRelease(self.shapes.fetchRemove(key).?.value.buffer);
        while (oldest(Entity, &self.emitters, self.frame)) |key| {
            var removed = self.emitters.fetchRemove(key).?.value;
            removed.deinit(allocator);
        }
        // A pose owns nothing; its entry goes with its entity's id.
        if (self.poses.count() > 256) {
            var poses = self.poses.iterator();
            while (poses.next()) |entry| {
                if (@max(entry.value_ptr.frames[0], entry.value_ptr.frames[1]) + frames_kept < self.frame) {
                    self.poses.removeByPtr(entry.key_ptr);
                    break;
                }
            }
        }
    }

    /// Call right before a mesh is rewritten on the CPU: `buffer` still holds
    /// what the last frame drew, so it is set aside and another takes its
    /// place. Also from a probe's capture, which draws before the frame does.
    pub fn rewrite(self: *Motion, renderer: *const WorldRenderer, key: ShapeKey, buffer: *wgpu.WGPUBuffer, vertices: u32) void {
        if (!self.kept) return;
        const slot = self.shapes.getOrPut(renderer.allocator, key) catch return;
        if (slot.found_existing and slot.value_ptr.frame == self.frame) return;
        var spare: ?wgpu.WGPUBuffer = null;
        if (slot.found_existing) {
            if (slot.value_ptr.vertices == vertices) spare = slot.value_ptr.buffer else wgpu.wgpuBufferRelease(slot.value_ptr.buffer);
        }
        slot.value_ptr.* = .{ .buffer = buffer.*, .vertices = vertices, .frame = self.frame };
        buffer.* = spare orelse wgpu.wgpuDeviceCreateBuffer(renderer.device, &.{
            .nextInChain = null,
            .label = .{ .data = "kept_verts", .length = 10 },
            .usage = rewritten_usage,
            .size = @as(u64, vertices) * @sizeOf(Vertex),
            .mappedAtCreation = @intFromBool(false),
        });
    }

    /// Note that this frame leaves `key`'s mesh as it was: nobody sees it.
    pub fn noteUnseen(self: *Motion, renderer: *const WorldRenderer, key: ShapeKey) void {
        if (!renderer.velocity_frame or !self.keeps) return;
        self.unseen[@intCast(self.frame & 1)].put(renderer.allocator, key, {}) catch {};
    }

    /// Whether the last frame drew `key`'s mesh, in whatever shape.
    pub fn sawShape(self: *const Motion, renderer: *const WorldRenderer, key: ShapeKey) bool {
        return self.kept and renderer.wasShown(key.entity) and !self.unseen[@intCast(self.frame & 1 ^ 1)].contains(key);
    }

    /// The vertices the last frame drew `key`'s mesh with, or null when this
    /// frame draws the same ones or the last one did not draw it.
    pub fn shapeBefore(self: *const Motion, renderer: *const WorldRenderer, key: ShapeKey, vertices: u32) ?wgpu.WGPUBuffer {
        const shape = self.shapes.getPtr(key) orelse return null;
        if (shape.frame != self.frame or shape.vertices != vertices) return null;
        return if (self.sawShape(renderer, key)) shape.buffer else null;
    }

    /// Note the pose `entity` is drawn in, its model `model`'s skin `skin`,
    /// `offset` its slot in the joint buffer (null: at rest), and leave the last
    /// frame's in `pose_before` when it was another.
    pub fn notePose(self: *Motion, renderer: *const WorldRenderer, entity: Entity, model: *const anyopaque, skin: ?u32, offset: ?u32) void {
        self.pose_before = null;
        if (!renderer.velocity_frame or !self.keeps) return;
        const drawn = offset orelse return;
        const entry = self.poses.getOrPut(renderer.allocator, .{ .entity = entity, .model = @intFromPtr(model), .skin = skin orelse return }) catch return;
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const pose = entry.value_ptr;
        const digest = renderer.joint_uploads.items[drawn / @as(u32, @intCast(constants.JOINT_DRAW_STRIDE_BYTES))].digest;
        const side: usize = @intCast(self.frame & 1);
        pose.frames[side] = self.frame;
        pose.offsets[side] = drawn;
        pose.digests[side] = digest;
        const other = side ^ 1;
        if (!self.kept or self.joints_before == null or pose.frames[other] + 1 != self.frame or !renderer.wasShown(entity)) return;
        if (pose.digests[other] != digest) self.pose_before = pose.offsets[other];
    }

    /// `entity`'s mesh particles, `count` slots of them, or null on a frame
    /// that keeps nothing.
    pub fn particles(self: *Motion, renderer: *WorldRenderer, entity: Entity, count: usize) ?Particles {
        if (!renderer.velocity_frame or !self.keeps) return null;
        renderer.noteShown(entity);
        const entry = self.emitters.getOrPut(renderer.allocator, entity) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const emitter = entry.value_ptr;
        emitter.frame = self.frame;
        const side: usize = @intCast(self.frame & 1);
        const now = &emitter.places[side];
        const had = now.items.len;
        now.resize(renderer.allocator, count) catch return null;
        if (count > had) @memset(now.items[had..], .{ .matrix = math.identity(), .age = 0 });
        return .{ .now = now.items, .before = if (self.kept and renderer.wasShown(entity)) emitter.places[side ^ 1].items else &.{}, .frame = self.frame };
    }
};

/// The key of an entry not used for `frames_kept` frames, or null.
fn oldest(comptime Key: type, map: anytype, frame: u64) ?Key {
    var entries = map.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.frame + frames_kept < frame) return entry.key_ptr.*;
    }
    return null;
}

test {
    _ = @import("world_motion_tests.zig");
}
