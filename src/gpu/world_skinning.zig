//! Skinned and morphed meshes in the frame: the pose cache's key, the joint
//! matrices uploaded once per pose, and the morph targets' vertex buffers
//! (docs/RENDERING.md -> "Animation"). Methods of `WorldRenderer`, re-declared
//! there.

const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const asset_cache = @import("../assets/cache.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const animation = @import("../animation/animation.zig");
const log = @import("../util/log.zig").scoped(.render);

const morph_pass = @import("morph_pass.zig");
const world_motion = @import("world_motion.zig");
const culling = @import("culling.zig");
const pose_bounds = @import("../assets/pose_bounds.zig");
const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

/// One skinned draw's evaluated pose, waiting for the single
/// `ForwardPipeline.ensureJointCapacity` + `uploadJoints` batch `render` runs
/// once the frame's skinned-draw count is final. `joints` points into the
/// frame arena (`evaluateSkin` allocated it there), which is only reset at the
/// top of the NEXT `render`, so it is still live when the batch runs.
pub const JointUpload = struct {
    /// Byte offset of this draw's `constants.JOINT_DRAW_STRIDE_BYTES` slot.
    offset: u32,
    joints: []const math.Mat,
    /// What pose it is (`PoseCacheKey.digest`): two frames with the same one
    /// are drawn in the same pose (`gpu/world_motion.zig`).
    digest: u64,
};

/// What one evaluated skin pose is: which model, which of its skins, and
/// the recipe (`animation.Recipe`) it was evaluated for. Plain bytes.
const PoseCacheKey = extern struct {
    model: usize,
    skin: u32,
    /// The layers over the recipe, digested; 0 for none. A hit compares the
    /// layers themselves (`PoseCacheEntry.layers`). It also keeps the key with
    /// no padding: it is compared and hashed as bytes.
    layers: u32 = 0,
    recipe: animation.Recipe,
    /// The foot-IK targets the pose was bent toward (all zero without IK):
    /// part of the key, so the primitives of one planted character share a
    /// pose and two characters on different ground never do.
    ik: IkKey = .{},
    /// The bones turned by hand (`animation.bone_turns.Turned`), the limbs the
    /// pose was bent by (`animation.limb_ik.Solve`) and what the physics made
    /// of it (`animation.body_pose.BodyPose`), digested in two halves; zero for
    /// none of them. A hit compares them themselves (`PoseCacheEntry.bones`,
    /// `.limbs`, `.body`).
    limbs: [2]u32 = .{ 0, 0 },

    pub fn eql(self: *const PoseCacheKey, other: *const PoseCacheKey) bool {
        return std.mem.eql(u8, std.mem.asBytes(self), std.mem.asBytes(other));
    }

    fn digest(self: *const PoseCacheKey) u64 {
        return std.hash.Wyhash.hash(0x9057_CAC4E, std.mem.asBytes(self));
    }
};

/// `animation.foot_ik.Targets` as plain bytes.
const IkKey = extern struct {
    positions: [animation.foot_ik.max_feet][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    active: [animation.foot_ik.max_feet]u32 = @splat(0),
    chains: [animation.foot_ik.max_feet][3]u32 = @splat(.{ 0, 0, 0 }),
    weight: f32 = 0,
    reserved: u32 = 0,

    pub fn of(targets: ?*const animation.foot_ik.Targets) IkKey {
        const ik = targets orelse return .{};
        var key = IkKey{ .weight = ik.weight };
        for (0..animation.foot_ik.max_feet) |foot| {
            if (!ik.active[foot]) continue;
            key.active[foot] = 1;
            key.positions[foot] = .{ ik.positions[foot][0], ik.positions[foot][1], ik.positions[foot][2], 0 };
            key.chains[foot] = .{ ik.chains[foot].hip, ik.chains[foot].knee, ik.chains[foot].foot };
        }
        return key;
    }
};

comptime {
    std.debug.assert(@sizeOf(IkKey) == 72);
    std.debug.assert(@sizeOf(PoseCacheKey) == @sizeOf(usize) + 8 + @sizeOf(animation.Recipe) + @sizeOf(IkKey) + 8);
}

fn limbsKey(plan: *const animation.Plan) [2]u32 {
    if (plan.limbs == null and plan.body == null and plan.bones.len == 0) return .{ 0, 0 };
    var digest: u64 = if (plan.limbs) |limbs| limbs.digest() else 0;
    if (plan.bones.len > 0) digest = std.hash.Wyhash.hash(digest, std.mem.sliceAsBytes(plan.bones));
    if (plan.body) |body| digest = std.hash.Wyhash.hash(digest, std.mem.asBytes(&body.digest()));
    return .{ @truncate(digest), @truncate(digest >> 32) };
}

/// Whether two poses were bent by the same limbs, byte for byte.
fn sameLimbs(first: ?*const animation.limb_ik.Solve, second: ?*const animation.limb_ik.Solve) bool {
    if (first == null or second == null) return first == null and second == null;
    return first.?.eql(second.?);
}

/// Whether the physics made the same of two poses, byte for byte.
fn sameBody(first: ?*const animation.body_pose.BodyPose, second: ?*const animation.body_pose.BodyPose) bool {
    if (first == null or second == null) return first == null and second == null;
    return first.?.eql(second.?);
}

pub const PoseCacheEntry = struct {
    key: PoseCacheKey,
    /// The `AnimationLayers` the pose has, in the frame's arena (the cache
    /// is emptied every frame).
    layers: []const animation.layers.Playing = &.{},
    /// The bones turned by hand, in the frame's arena.
    bones: []const animation.bone_turns.Turned = &.{},
    /// The limbs the pose was bent by, in the world the frame draws (which
    /// does not change while it draws), or null.
    limbs: ?*const animation.limb_ik.Solve = null,
    /// What the physics made of it, there or in the frame's arena, or null.
    body: ?*const animation.body_pose.BodyPose = null,
    /// The slot's byte offset in the shared joint buffer.
    offset: u32,
};

/// Which morphed copy: the entity, and the primitive of its model.
pub const MorphKey = struct {
    entity: Entity,
    primitive: u32,
};

pub const MorphBuffer = struct {
    buffer: wgpu.WGPUBuffer,
    /// Where its vertices are at rest, once something asked (`MeshBuffer.rest_positions`).
    rest: wgpu.WGPUBuffer = null,
    /// Vertices the buffer holds.
    capacity: u32,
    /// What its vertices were last moved by, one for each shape of `source`, whose
    /// they are. The renderer's allocator has them.
    weights: []f32,
    source: *const gltf.Primitive,
    /// The buffer holds what `weights` say: false for a new one, and for one whose
    /// writing a GPU error dropped.
    written: bool = false,
    /// The cache's `generation` it was written in, and `rest` with it. A model that
    /// loads again may lie where the last one lay, so `source` alone does not tell
    /// them apart.
    assets: u32 = 0,
    /// What the card is given to write it with, for as long as it moves.
    groups: morph_pass.Groups = .{},
    /// The frame its vertices were last written on.
    moved: u64 = 0,
    view: forward.MeshBuffer,
    /// The frame it was last written; older ones are released.
    frame: u64,
    /// The frame it was made on (`Motion.frame`), when its entity had this mesh on
    /// the one before, at rest then; 0 when it may have had another.
    from_rest: u64 = 0,

    fn release(self: *MorphBuffer, allocator: std.mem.Allocator) void {
        self.groups.release();
        wgpu.wgpuBufferRelease(self.buffer);
        if (self.rest) |rest| wgpu.wgpuBufferRelease(rest);
        allocator.free(self.weights);
    }
};

/// `bounds` (a mesh's own, placed by `model`) with the line an `Outline` of
/// `width` draws around it (pixels of a 1080-pixel-tall picture, wherever it
/// stands), and one pixel of this picture to spare. Null when it may be
/// anywhere.
pub fn withLine(self: *const WorldRenderer, bounds: ?culling.Box, model: math.Mat, width: f32) ?culling.Box {
    const box = bounds orelse return null;
    if (!(width > 0)) return box;
    const placed = culling.transformBox(box, model);
    const away = self.view_depth;
    // The depth of its far side: a pixel is widest there.
    var far = away[3];
    for (0..3) |axis| far += @max(placed.min[axis] * away[axis], placed.max[axis] * away[axis]);
    const height: f32 = @floatFromInt(@max(self.pipeline.height, 1));
    const world = 2 * @max(far, 0) / self.view_up * (width / 1080 + 1 / height);
    return growWorld(box, model, world);
}

/// Pad a local culling box by a distance measured after the model transform.
pub fn growWorld(box: culling.Box, model: math.Mat, world: f32) ?culling.Box {
    // The least that a length along the mesh's three axes together adds to its
    // box along any of the world's.
    var least = std.math.inf(f32);
    for (0..3) |axis| {
        var sum: f32 = 0;
        for (0..3) |row| {
            const along: [4]f32 = model[row];
            sum += @abs(along[axis]);
        }
        least = @min(least, sum);
    }
    return pose_bounds.grown(box, world / least);
}

/// The joint matrices of `plan` for one skinned primitive, staged for
/// the shared joint buffer; returns the byte offset of their slot, or null
/// when there is nothing to animate: the skin has no joints, or more than
/// `constants.MAX_JOINTS_PER_DRAW`, which draws unskinned at its rest pose
/// and is warned about once per model and skin (`warnOverJointCap`).
/// **Cached for the frame** by model, skin, recipe, layers, bones, limbs and body: a
/// second primitive of the same skin, or another entity in the same state, gets
/// the same slot and nothing is evaluated or uploaded twice.
pub fn skinnedJointOffset(
    self: *WorldRenderer,
    arena: std.mem.Allocator,
    model_path: []const u8,
    asset: *const asset_cache.MeshAsset,
    skin_index: u32,
    plan: *const animation.Plan,
    ik: ?*const animation.foot_ik.Targets,
) ?u32 {
    if (skin_index >= asset.model.skins.len) return null;
    const skin = &asset.model.skins[skin_index];
    if (!canPose(&asset.model, skin_index)) {
        if (skin.joints.len > 0) warnOverJointCap(self, model_path, skin, skin_index);
        return null;
    }

    const key = PoseCacheKey{ .model = @intFromPtr(&asset.model), .skin = skin_index, .layers = layersDigest(plan.layers), .recipe = plan.base, .ik = IkKey.of(ik), .limbs = limbsKey(plan) };
    const digest = key.digest();
    if (self.pose_cache.get(digest)) |entry| {
        // A digest collision with another state is not a hit: evaluate.
        if (entry.key.eql(&key) and std.mem.eql(u8, std.mem.sliceAsBytes(entry.layers), std.mem.sliceAsBytes(plan.layers)) and
            std.mem.eql(u8, std.mem.sliceAsBytes(entry.bones), std.mem.sliceAsBytes(plan.bones)) and
            sameLimbs(entry.limbs, plan.limbs) and sameBody(entry.body, plan.body)) return entry.offset;
    }

    const began = self.work.begin(true);
    defer self.work.end(.poses, began);
    // Loop/clamp against the clip's duration happened when the recipe
    // was built (`animation.motion.clipTime`).
    const joints = animation.motion.evaluateSkinLayered(arena, &asset.model, plan, skin, ik) catch |err| {
        log.warn("skin evaluation failed ({s}); drawing at rest pose", .{@errorName(err)});
        return null;
    };
    self.pose_evaluations += 1;
    // Staged, never uploaded here: `ensureJointCapacity` releases the
    // buffer, so growing it mid-loop would throw away every pose written
    // before this draw (see `joint_uploads`). `render` sizes the buffer
    // once and flushes the whole batch.
    const offset: u32 = self.joint_draw_count * @as(u32, @intCast(constants.JOINT_DRAW_STRIDE_BYTES));
    self.joint_uploads.append(self.allocator, .{ .offset = offset, .joints = joints, .digest = digest }) catch {
        log.warn("out of memory staging a skinned pose; drawing at rest pose", .{});
        return null;
    };
    self.joint_draw_count += 1;
    self.pose_cache.put(self.allocator, digest, .{ .key = key, .layers = plan.layers, .bones = plan.bones, .limbs = plan.limbs, .body = plan.body, .offset = offset }) catch {};
    return offset;
}

/// Whether `skinnedJointOffset` can pose this skin at all.
pub fn canPose(model: *const gltf.Model, skin_index: u32) bool {
    if (skin_index >= model.skins.len) return false;
    const joints = model.skins[skin_index].joints.len;
    return joints > 0 and joints <= constants.MAX_JOINTS_PER_DRAW;
}

fn layersDigest(playing: []const animation.layers.Playing) u32 {
    if (playing.len == 0) return 0;
    return @truncate(std.hash.Wyhash.hash(0xA11A_1A7E, std.mem.sliceAsBytes(playing)));
}

/// What `entity` plays on `model` as this frame draws it: `base` (its
/// `Animator`'s recipe, or null) and, for an entity with `AnimationLayers`,
/// the layers over it, their clocks between the step's two ends as the
/// animator's are (docs/RENDERING.md -> "Smooth motion").
pub fn planFor(
    self: *WorldRenderer,
    arena: std.mem.Allocator,
    world: *const World,
    entity: Entity,
    model: *const gltf.Model,
    base: ?animation.Recipe,
    state: ?*const components.Animator,
) ?animation.Plan {
    const live = world.getComponent(entity, components.AnimationLayers) orelse return .{ .base = base orelse return null };
    var shown: components.AnimationLayers = undefined;
    const presented = if (self.presentation) |view| view.layers(entity, live, &shown) else false;
    return animation.layers.planWith(arena, world, entity, model, base, state, if (presented) &shown else live);
}

/// What the physics makes of `entity`'s pose as this frame draws it, or null:
/// between the last step's two, for an entity drawn at `model` (docs/RENDERING.md
/// -> "Smooth motion").
pub fn bodyFor(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, entity: Entity, model: math.Mat) ?*const animation.body_pose.BodyPose {
    const live = animation.body_pose.of(world, entity) orelse return null;
    const view = self.presentation orelse return live;
    const shown = arena.create(animation.body_pose.BodyPose) catch return live;
    return if (view.body(entity, live, model, shown)) shown else live;
}

/// The key `WorldRenderer.skins_over_cap` keeps for skin `skin_index` of the
/// model at `model_path`: the path, not the model's address, so a model the
/// cache let go of and another loaded at the same place are told apart.
pub fn overCapKey(model_path: []const u8, skin_index: u32) u64 {
    return std.hash.Wyhash.hash(skin_index, model_path);
}

/// Says that `skin` has more joints than one draw can pose and draws
/// unskinned, at its rest pose: once per model and skin for the renderer's
/// life, the first time it falls back. `zigame check` names it as an error
/// before that (`project/skin_check.zig`).
fn warnOverJointCap(self: *WorldRenderer, model_path: []const u8, skin: *const gltf.Skin, skin_index: u32) void {
    const entry = self.skins_over_cap.getOrPut(self.allocator, overCapKey(model_path, skin_index)) catch return;
    if (entry.found_existing) return;
    const named = skin.name.len > 0;
    log.warn("{s}: skin {d}{s}{s}{s} has {d} joints, more than the {d} one draw can pose; it draws unskinned, at its rest pose", .{ model_path, skin_index, if (named) " (\"" else "", skin.name, if (named) "\")" else "", skin.joints.len, constants.MAX_JOINTS_PER_DRAW });
}

/// This entity's morphed copy of `primitive`: its rest vertices moved by
/// `weights`, one for each of its shapes, in a vertex buffer of its own, (re)made
/// when it is missing or too small. The card moves them before the frame's passes
/// (`gpu/morph_pass.zig`) or the CPU does here (`animation.morph.apply`); neither
/// has to for one that is worn as it was on the frame before.
/// The view shares all the rest of the shared buffer (its indices, its painted
/// colours, the normals of its outline, its skin influences), so a skinned,
/// morphed primitive is morphed first and skinned on the GPU as usual. The
/// returned pointer is good until the next call.
pub fn morphedBuffer(
    self: *WorldRenderer,
    arena: std.mem.Allocator,
    entity: Entity,
    primitive_index: u32,
    primitive: *const gltf.Primitive,
    shared: *const forward.MeshBuffer,
    weights: []const f32,
) !?*const forward.MeshBuffer {
    const count: u32 = @intCast(primitive.mesh.vertices.len);
    if (count == 0) return null;
    const began = self.work.begin(true);
    defer self.work.end(.poses, began);
    const slot = try self.morph_buffers.getOrPut(self.allocator, .{ .entity = entity, .primitive = primitive_index });
    if (!slot.found_existing or slot.value_ptr.capacity < count) {
        const kept = self.allocator.dupe(f32, weights) catch |err| {
            if (!slot.found_existing) self.morph_buffers.removeByPtr(slot.key_ptr);
            return err;
        };
        if (slot.found_existing) releaseMorph(self, slot.value_ptr);
        const desc = wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "morph_verts", .length = 11 },
            .usage = world_motion.rewritten_usage,
            .size = @as(u64, count) * @sizeOf(mesh_mod.Vertex),
            .mappedAtCreation = @intFromBool(false),
        };
        slot.value_ptr.* = .{
            .buffer = wgpu.wgpuDeviceCreateBuffer(self.device, &desc),
            .capacity = count,
            .weights = kept,
            .source = primitive,
            .view = undefined,
            .frame = 0,
            .from_rest = if (self.motion.same_mesh) self.motion.frame else 0,
        };
    }
    // The motion vectors need the shape the last frame drew.
    const key = world_motion.ShapeKey{ .shape = .morph, .entity = entity, .part = primitive_index };
    const capacity = slot.value_ptr.capacity;
    // Another model's shape is not where this one comes from.
    const same = slot.value_ptr.source == primitive and slot.value_ptr.weights.len == weights.len;
    const as_before = same and std.mem.eql(f32, slot.value_ptr.weights, weights);
    // Or the same one, loaded again.
    const is_other = slot.value_ptr.source != primitive or slot.value_ptr.assets != self.assets.generation;
    if (same and !as_before) self.motion.rewrite(self, key, &slot.value_ptr.buffer, capacity);
    if (slot.value_ptr.weights.len != weights.len) {
        const kept = try self.allocator.alloc(f32, weights.len);
        self.allocator.free(slot.value_ptr.weights);
        slot.value_ptr.weights = kept;
    }
    @memcpy(slot.value_ptr.weights, weights);
    slot.value_ptr.source = primitive;
    if (is_other) {
        slot.value_ptr.written = false;
        dropRest(self, slot.value_ptr);
    }
    slot.value_ptr.assets = self.assets.generation;
    if (!as_before or !slot.value_ptr.written) {
        slot.value_ptr.written = false;
        try writeMorphed(self, arena, slot.key_ptr.*, slot.value_ptr.buffer, primitive, shared, weights);
        slot.value_ptr.written = true;
        slot.value_ptr.moved = self.frame_index;
    }
    slot.value_ptr.frame = self.frame_index;
    if (self.surface_wear) |wear| {
        if (wear.moves and slot.value_ptr.rest == null) slot.value_ptr.rest = try uploadRest(self, arena, primitive.mesh.vertices);
    }
    const before: ?wgpu.WGPUBuffer = if (slot.value_ptr.from_rest == self.motion.frame)
        // Its first morphed frame comes from its rest shape, if that was seen.
        (if (self.motion.sawShape(self, key)) shared.vertex_buffer else null)
    else if (same) self.motion.shapeBefore(self, key, capacity) else null;
    slot.value_ptr.view = .{
        .vertex_buffer = slot.value_ptr.buffer,
        .vertex_count = count,
        .index_buffer = shared.index_buffer,
        .index_count = shared.index_count,
        .skin_vertex_buffer = shared.skin_vertex_buffer,
        .levels = shared.levels,
        .level_count = shared.level_count,
        .color_buffer = shared.color_buffer,
        .outline_normal_buffer = shared.outline_normal_buffer,
        .uv_pair_buffer = shared.uv_pair_buffer,
        .uv_density = shared.uv_density,
        .uv_bounds = shared.uv_bounds,
        .rest_box = shared.rest_box,

        .rest_positions = slot.value_ptr.rest,
        .previous_vertex_buffer = before,
    };
    return &slot.value_ptr.view;
}

/// Fill `into` with `primitive`'s vertices as `weights` move them, or have the
/// card do it.
fn writeMorphed(self: *WorldRenderer, arena: std.mem.Allocator, key: MorphKey, into: wgpu.WGPUBuffer, primitive: *const gltf.Primitive, shared: *const forward.MeshBuffer, weights: []const f32) !void {
    const morph = &primitive.morph.?;
    const base = primitive.mesh.vertices;
    if (shared.shapes) |*moves| if (self.morphs.way != .processor and self.morphs.ready(self.allocator, self.device, &self.pipeline.builder)) {
        return self.morphs.add(self.allocator, key, shared.vertex_buffer, moves, morph, weights, @intCast(base.len));
    };
    const vertices = try arena.alloc(mesh_mod.Vertex, base.len);
    animation.morph.apply(base, morph, weights, vertices);
    const bytes = std.mem.sliceAsBytes(vertices);
    wgpu.wgpuQueueWriteBuffer(self.queue, into, 0, bytes.ptr, bytes.len);
}

fn uploadRest(self: *WorldRenderer, arena: std.mem.Allocator, vertices: []const mesh_mod.Vertex) !wgpu.WGPUBuffer {
    const positions = try arena.alloc([3]f32, vertices.len);
    for (positions, vertices) |*position, vertex| position.* = .{ vertex.px, vertex.py, vertex.pz };
    const bytes = std.mem.sliceAsBytes(positions);
    const buffer = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "morph_rest", .length = 10 },
        .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
        .size = bytes.len,
        .mappedAtCreation = @intFromBool(false),
    });
    wgpu.wgpuQueueWriteBuffer(self.queue, buffer, 0, bytes.ptr, bytes.len);
    return buffer;
}

/// Release a morphed copy of the frames this renderer draws.
fn releaseMorph(self: *WorldRenderer, one: *MorphBuffer) void {
    dropRest(self, one);
    one.release(self.allocator);
}

/// Forget where `one` is at rest: it goes, or it is another model's now.
fn dropRest(self: *WorldRenderer, one: *MorphBuffer) void {
    const rest = one.rest orelse return;
    self.pipeline.surfaced.forgetGroups();
    wgpu.wgpuBufferRelease(rest);
    one.rest = null;
}

/// Whether `entity` had the mesh it has now on the last frame that kept its
/// motion, from the same file: one just given another never had its shapes. No,
/// too, for one whose `Lod` picks its mesh by distance: nobody knows which it was.
pub fn hadSameMesh(self: *const WorldRenderer, world: *const World, entity: Entity) bool {
    if (self.previous_assets != self.assets.generation) return false;
    if (world.getComponent(entity, components.Lod) != null) return false;
    return !world.changesSince(components.MeshRenderer, self.previous_revision).has(entity) and
        !world.changesSince(components.Lod, self.previous_revision).has(entity);
}

/// A copy that stands still for this many frames lets go of its groups; one that
/// moves again has another made.
const frames_bound = 8;

/// Release every morphed copy not written this frame (its entity is gone,
/// or its weights went back to zero).
pub fn pruneMorphBuffers(self: *WorldRenderer) void {
    var stale: [16]MorphKey = undefined;
    while (true) {
        var found: usize = 0;
        var entries = self.morph_buffers.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.frame == self.frame_index) {
                // Its groups hold buffers that nothing else may: those of the model it
                // had before that loaded again, and the one its motion came from.
                if (self.frame_index -% entry.value_ptr.moved > frames_bound) entry.value_ptr.groups.release();
                continue;
            }
            stale[found] = entry.key_ptr.*;
            found += 1;
            if (found == stale.len) break;
        }
        if (found == 0) return;
        for (stale[0..found]) |key| {
            var removed = self.morph_buffers.fetchRemove(key) orelse continue;
            releaseMorph(self, &removed.value);
        }
    }
}

/// Release every morphed copy of a line of frames: the renderer's own, or a
/// `frame_past.FramePast`. A surface's groups are found by the rest shapes they
/// were made with (`SurfacePipelines.forgetGroups`): whoever draws on forgets those.
pub fn dropMorphBuffers(line: anytype, allocator: std.mem.Allocator) void {
    var entries = line.morph_buffers.valueIterator();
    while (entries.next()) |entry| entry.release(allocator);
    line.morph_buffers.clearRetainingCapacity();
}
