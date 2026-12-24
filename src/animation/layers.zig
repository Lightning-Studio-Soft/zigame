//! Animation layers (docs/RENDERING.md → "Animation" → "Layers"): what an
//! entity's `AnimationLayers` adds to the pose its `Animator` plays.
//!
//! Three parts, each pure over the model and the components, so the tick and
//! the renderer build and evaluate the same thing:
//!
//! - **the clock** (`advance`): a layer's time, its cross-fade and the end of
//!   a clip that does not loop, from the row's own fields;
//! - **the plan** (`planOf`, `playingOf`): the base recipe (`motion.zig`) and,
//!   for each layer that shows, its own recipe, weight, bones and mode, as
//!   plain bytes the renderer's pose cache compares;
//! - **the pose** (`apply`): the layers laid over the base pose in order.
//!
//! A bone, or one part of it (its turn, its place), that a layer's clip does
//! not drive keeps what is under the layer: the clip is sampled over that
//! pose, not over the rest pose.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const animation_layers = @import("../components/animation_layers.zig");
const motion = @import("motion.zig");
const pose_mod = @import("pose.zig");
const root_motion = @import("root_motion.zig");
const bone_turns = @import("bone_turns.zig");
const limb_ik = @import("limb_ik.zig");
const limb_chain = @import("limb_chain.zig");
const body_pose = @import("body_pose.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Pose = pose_mod.Pose;
const Layer = components.AnimationLayer;
const AnimationLayers = components.AnimationLayers;
const BlendTree = components.BlendTree;

pub const max_layers = animation_layers.max_layers;

/// `Playing.reference` when the difference is taken from each clip's own
/// first frame.
pub const own_reference: u32 = std.math.maxInt(u32);

/// One layer as it plays this frame. Plain bytes with no padding: two
/// characters in one state make equal ones (`gpu/world_skinning.zig`).
pub const Playing = extern struct {
    /// Its clip samples, weighted among themselves (a fade, a tree).
    recipe: motion.Recipe = .{},
    /// How much of it shows: the layer's weight by how far it has faded in
    /// from nothing (or out to it). Above 0: a layer of none is no layer.
    weight: f32 = 0,
    /// 1 adds to the pose under it, 0 takes its place.
    additive: u32 = 0,
    /// `model.animations` index of the additive reference, or `own_reference`.
    reference: u32 = own_reference,
    /// The layer's bone list as written, NUL-padded.
    bones: [animation_layers.bones_capacity]u8 = @splat(0),

    pub fn getBones(self: *const Playing) []const u8 {
        return std.mem.sliceTo(&self.bones, 0);
    }
};

comptime {
    std.debug.assert(@sizeOf(Playing) == @sizeOf(motion.Recipe) + 12 + animation_layers.bones_capacity);
}

/// Everything an entity's skeleton plays: the `Animator`'s recipe (empty, the
/// rest pose, when it plays nothing), the layers over it, the bones turned by
/// hand over those (`bone_turns.zig`), the limbs its `LimbIk` bends after them
/// (the tick's `limb_ik.Solve`, or none), and what its physics body makes of
/// all of it (`body_pose.zig`, or none).
pub const Plan = struct {
    base: motion.Recipe,
    layers: []const Playing = &.{},
    bones: []const bone_turns.Turned = &.{},
    limbs: ?*const limb_ik.Solve = null,
    /// The joints those limbs keep within, or null.
    ranges: ?*const limb_chain.Ranges = null,
    body: ?*const body_pose.BodyPose = null,
};

/// The limbs the last tick left beside `entity` (`limb_ik.Solve`), or null
/// when they change nothing.
pub fn limbsOf(world: *const World, entity: Entity) ?*const limb_ik.Solve {
    const solve = world.getComponent(entity, limb_ik.Solve) orelse return null;
    return if (solve.any()) solve else null;
}

/// The joints the limbs of `solve` keep within (the tick's
/// `limb_chain.Ranges`), or null when they keep to none.
pub fn rangesOf(world: *const World, entity: Entity, solve: ?*const limb_ik.Solve) ?*const limb_chain.Ranges {
    if ((solve orelse return null).ranges == 0) return null;
    return world.getComponent(entity, limb_chain.Ranges);
}

/// The store of `limb_ik.Solve`, or null when no tick bent a limb: a frame
/// asks it once, so a world without limb IK pays one lookup in all.
pub fn limbStoreOf(world: *const World) ?*@import("../ecs/erased_store.zig").ErasedStore {
    const store = world.getStore(component_meta.typeId(limb_ik.Solve)) orelse return null;
    return if (store.entities().len > 0) store else null;
}

/// The store of `AnimationLayers`, or null when nobody has one — asked once a
/// tick or a frame, so a world without layers pays one lookup in all.
pub fn storeOf(world: *const World) ?*@import("../ecs/erased_store.zig").ErasedStore {
    const store = world.getStore(component_meta.typeId(AnimationLayers)) orelse return null;
    return if (store.entities().len > 0) store else null;
}

// ─── The clock ──────────────────────────────────────────────────────────────

/// What the clock read before `advance`, for root motion's travel.
pub const Before = struct { time: f32, from_time: f32 };

pub const Advanced = struct { before: Before, ended: bool };

/// One tick of a layer's own clock: a change of `clip` starts a cross-fade,
/// the time moves by `speed`, the fade runs down, and a clip that does not
/// loop stops at its end (`duration` seconds; null when the model has no clip
/// of that name, or it is a tree). True when it reached that end on this tick.
pub fn advance(layer: *Layer, duration: ?f32, dt: f32) Advanced {
    // Paused, or driven from outside: drawn as it stands, a new clip at once.
    if (!layer.playing) return .{ .before = .{ .time = layer.time, .from_time = layer.from_time }, .ended = false };
    const asked = layer.asked or (layer.once and !layer.seen_once and layer.started);
    layer.asked = false;
    if (!layer.started) {
        // As written: a scene or a save says where the clock and a fade are.
        layer.started = true;
        layer.finished = if (duration) |length| atEnd(layer, length) else false;
    } else if (!std.mem.eql(u8, layer.getSeenClip(), layer.getClip())) {
        // Someone else's clip: the one played once is over.
        if (!asked and layer.once) layer.endOnce();
        startFade(layer);
    }
    if (asked) {
        layer.finished = false;
        // Backwards, a clip starts at its end.
        if (layer.speed < 0 and layer.time == 0) layer.time = duration orelse 0;
    }
    const before = Before{ .time = layer.time, .from_time = layer.from_time };
    var ended = false;
    // Wound back since it ended: it can end again, on this very tick.
    if (layer.finished) layer.finished = if (duration) |length| atEnd(layer, length) else false;
    layer.time += layer.speed * dt;
    if (duration) |length| {
        const at_end = atEnd(layer, length);
        if (at_end) layer.time = if (layer.speed < 0) 0 else length;
        ended = at_end and !layer.finished;
        layer.finished = at_end;
    }
    // Played once and over (or no clip of this model, which has no end).
    if (layer.once and (ended or duration == null)) {
        goBack(layer);
        // How far this tick carried it is the end of the clip now fading out.
        return .{ .before = .{ .time = layer.time, .from_time = before.time }, .ended = ended };
    }
    if (layer.fade_left > 0) {
        layer.from_time += layer.from_speed * dt;
        layer.fade_left -= dt;
        if (!(layer.fade_left > 0) or !(layer.fade > 0)) endFade(layer);
    }
    remember(layer);
    return .{ .before = before, .ended = ended };
}

fn atEnd(layer: *const Layer, duration: f32) bool {
    if (layer.loops() or !(duration > 0)) return false;
    return if (layer.speed < 0) layer.time <= 0 else layer.time >= duration;
}

/// Out of the last pose of the clip played once, into what the layer played
/// before it, where that was.
fn goBack(layer: *Layer) void {
    remember(layer);
    const time = layer.back_time;
    layer.clip = layer.back_to;
    layer.clip_len = layer.back_to_len;
    layer.endOnce();
    startFade(layer);
    layer.time = time;
    // A clip that had reached its end is still there: the next tick looks, and
    // does not tell it again.
    layer.finished = true;
    remember(layer);
}

/// The clip of the last tick fades out from where it was; a fade still running
/// drops its older clip, as `Animator`'s does.
fn startFade(layer: *Layer) void {
    layer.finished = false;
    // The old clip's clock means nothing to the new one.
    if (layer.time == layer.seen_time) layer.time = 0;
    if (!(layer.fade > 0)) return endFade(layer);
    layer.from_clip = layer.seen_clip;
    layer.from_clip_len = layer.seen_clip_len;
    layer.from_time = layer.seen_time;
    layer.from_speed = layer.seen_speed;
    layer.from_loop = layer.seen_loop;
    layer.fade_left = layer.fade;
}

/// No fade: every field of it back at its default, so a file and a digest of
/// a layer at rest do not depend on what it played before.
fn endFade(layer: *Layer) void {
    layer.from_clip = @splat(0);
    layer.from_clip_len = 0;
    layer.from_time = 0;
    layer.from_speed = 1;
    layer.from_loop = true;
    layer.fade_left = 0;
}

fn remember(layer: *Layer) void {
    layer.seen_clip = layer.clip;
    layer.seen_clip_len = layer.clip_len;
    layer.seen_time = layer.time;
    layer.seen_speed = layer.speed;
    layer.seen_loop = layer.loops();
    layer.seen_once = layer.once;
}

// ─── The plan ───────────────────────────────────────────────────────────────

/// The entity whose `BlendTree` a layer of `entity` plays by `name`: its own,
/// else the first child's of that name that has no `Animator` (a rider's tree
/// is the rider's). Null when `name` is no tree.
pub fn treeEntity(world: *const World, entity: Entity, name: []const u8) ?Entity {
    if (name.len == 0) return null;
    const store = world.getStore(component_meta.typeId(BlendTree)) orelse return null;
    if (store.entities().len == 0) return null;
    if (motion.isTree(world.getComponent(entity, BlendTree), name)) return entity;
    for (world.getChildren(entity) orelse &.{}) |child| {
        if (!motion.isTree(world.getComponent(child, BlendTree), name)) continue;
        if (world.getComponent(child, components.Animator) == null) return child;
    }
    return null;
}

fn treeOf(world: *const World, entity: Entity, name: []const u8) ?*const BlendTree {
    return world.getComponent(treeEntity(world, entity, name) orelse return null, BlendTree);
}

/// What `entity` plays on `model` this frame: its `Animator`, its `BlendTree`,
/// its `AnimationLayers` and its limbs, as they stand. Null when that is
/// nothing and the model is at rest. The layers live in `scratch`.
pub fn planOf(scratch: Allocator, world: *const World, entity: Entity, model: *const gltf.Model) ?Plan {
    const limbs = limbsOf(world, entity);
    const body = body_pose.of(world, entity);
    var plan = clipPlanOf(scratch, world, entity, model) orelse (if (limbs != null or body != null) Plan{ .base = .{} } else return null);
    plan.limbs = limbs;
    plan.ranges = rangesOf(world, entity, limbs);
    plan.body = body;
    return plan;
}

/// `planOf` without the limbs: what the clips and layers play, with the bones
/// turned by hand (what limb IK bends from).
pub fn clipPlanOf(scratch: Allocator, world: *const World, entity: Entity, model: *const gltf.Model) ?Plan {
    const state = world.getComponent(entity, components.Animator);
    const base: ?motion.Recipe = if (state) |animator| motion.recipeFor(model, animator, world.getComponent(entity, BlendTree)) else null;
    const bones = bone_turns.of(scratch, world, entity, model, 0);
    const played: ?Plan = if (world.getComponent(entity, AnimationLayers)) |stack|
        planWith(scratch, world, entity, model, base, state, stack)
    else if (base) |recipe| .{ .base = recipe } else null;
    if (bones.len == 0) return played;
    var plan = played orelse Plan{ .base = .{} };
    plan.bones = bones;
    return plan;
}

/// `planOf` for a base recipe and layers already in hand (the renderer's,
/// sampled between two steps).
pub fn planWith(
    scratch: Allocator,
    world: *const World,
    entity: Entity,
    model: *const gltf.Model,
    base: ?motion.Recipe,
    state: ?*const components.Animator,
    stack: *const AnimationLayers,
) ?Plan {
    const playing = playingOf(scratch, world, entity, model, state, stack);
    if (playing.len == 0) return .{ .base = base orelse return null };
    return .{ .base = base orelse .{}, .layers = playing };
}

/// The layers of `stack` that show on `model`, in order. A layer with no
/// weight, or that plays nothing the model has, is not there at all.
fn playingOf(
    scratch: Allocator,
    world: *const World,
    entity: Entity,
    model: *const gltf.Model,
    state: ?*const components.Animator,
    stack: *const AnimationLayers,
) []const Playing {
    const rows = stack.list();
    var showing: usize = 0;
    for (rows) |*layer| {
        if (layer.weight > 0) showing += 1;
    }
    if (showing == 0) return &.{};
    const out = scratch.alloc(Playing, showing) catch return &.{};
    const step_fps: f32 = if (state) |animator| animator.step_fps else 0;
    const base_travels = if (state) |animator| animator.root_motion else false;
    var count: usize = 0;
    for (rows) |*layer| {
        if (!(layer.weight > 0)) continue;
        var playing = Playing{ .additive = @intFromBool(layer.mode == .additive) };
        const share = shareOf(world, entity, model, layer, step_fps, &playing.recipe);
        if (!(share > 0)) continue;
        playing.weight = @min(layer.weight, 1) * share;
        // The travel that moves the entity (the base's or this layer's) must
        // not be in the pose as well.
        if (base_travels or layer.root_motion) {
            if (root_motion.rootJoint(model)) |root| playing.recipe.root = root;
        }
        if (layer.mode == .additive and layer.reference_len > 0) {
            if (model.findAnimation(layer.getReference())) |clip| playing.reference = motion.indexOf(model, clip);
        }
        @memcpy(playing.bones[0..layer.bones_len], layer.getBones());
        out[count] = playing;
        count += 1;
    }
    return out[0..count];
}

/// The layer's clip samples into `recipe`, and how much of the layer shows
/// because of its fade: all of it, unless it is fading in from nothing or out
/// to it. 0 when it plays nothing.
fn shareOf(world: *const World, entity: Entity, model: *const gltf.Model, layer: *const Layer, step_fps: f32, recipe: *motion.Recipe) f32 {
    const fade_in = layer.fadeWeight();
    if (fade_in < 1) {
        const name = layer.getFromClip();
        motion.addMotion(recipe, model, name, motion.steppedTime(layer.from_time, step_fps), layer.from_loop, treeOf(world, entity, name), 1 - fade_in);
    }
    const leaving = recipe.count > 0;
    const before = recipe.count;
    const name = layer.getClip();
    // Even at the first moment of a fade (a share of 0) the clip is asked
    // for: whether it plays at all decides what the old one fades to.
    motion.addMotion(recipe, model, name, motion.steppedTime(layer.time, step_fps), layer.loops(), treeOf(world, entity, name), if (leaving) fade_in else 1);
    const arriving = recipe.count > before;
    if (leaving and arriving) return 1;
    if (leaving) return 1 - fade_in;
    return if (arriving) fade_in else 0;
}

// ─── The pose ───────────────────────────────────────────────────────────────

/// The pose of a whole plan. Caller `deinit`s.
pub fn evaluate(allocator: Allocator, model: *const gltf.Model, plan: *const Plan) !Pose {
    var pose = try motion.evaluatePose(allocator, model, &plan.base);
    errdefer pose.deinit(allocator);
    try apply(allocator, model, &pose, plan.layers);
    bone_turns.apply(model, &pose, plan.bones);
    // The limbs bend what the clips and layers made (docs/RENDERING.md →
    // "Limb IK").
    if (plan.limbs) |solve| try limb_ik.applyWithin(allocator, model, &pose, solve, plan.ranges);
    if (plan.body) |body| try body_pose.apply(allocator, model, &pose, body);
    return pose;
}

/// Lay `layers` over `pose`, the first one first.
pub fn apply(allocator: Allocator, model: *const gltf.Model, pose: *Pose, layers: []const Playing) !void {
    if (layers.len == 0) return;
    const moves = try allocator.alloc(bool, model.nodes.len);
    defer allocator.free(moves);
    var over = try pose.clone(allocator);
    defer over.deinit(allocator);
    var sample = try pose.clone(allocator);
    defer sample.deinit(allocator);
    for (layers) |*layer| {
        if (!try bonesOf(allocator, model, layer.getBones(), moves)) continue;
        if (layer.additive != 0) {
            add(pose, &over, &sample, model, layer, moves);
        } else {
            replace(pose, &over, &sample, model, layer, moves);
        }
    }
}

/// An override layer: its samples blended with one another, then the pose
/// taken that far toward them.
fn replace(pose: *Pose, over: *Pose, sample: *Pose, model: *const gltf.Model, layer: *const Playing, moves: []const bool) void {
    var total: f32 = 0;
    for (layer.recipe.slice()) |one| {
        if (total == 0) {
            total = one.weight;
            over.copyFrom(pose);
            sampleOver(over, model, &layer.recipe, one.clip, one.time, moves);
            continue;
        }
        if (!(one.weight > 0)) continue;
        total += one.weight;
        sample.copyFrom(pose);
        sampleOver(sample, model, &layer.recipe, one.clip, one.time, moves);
        over.blendOn(sample, one.weight / total, moves);
    }
    pose.blendOn(over, layer.weight, moves);
}

/// An additive layer: each sample's movement since the reference, by its own
/// part of the layer's weight.
fn add(pose: *Pose, moved: *Pose, still: *Pose, model: *const gltf.Model, layer: *const Playing, moves: []const bool) void {
    for (layer.recipe.slice()) |one| {
        const weight = layer.weight * one.weight;
        if (!(weight > 0)) continue;
        moved.copyFrom(pose);
        sampleOver(moved, model, &layer.recipe, one.clip, one.time, moves);
        still.copyFrom(pose);
        const reference = if (layer.reference == own_reference) one.clip else layer.reference;
        sampleOver(still, model, &layer.recipe, reference, 0, moves);
        pose.addMovement(still, moved, weight, moves);
    }
}

fn sampleOver(pose: *Pose, model: *const gltf.Model, recipe: *const motion.Recipe, clip_index: u32, time: f32, moves: []const bool) void {
    const clip = &model.animations[clip_index];
    pose.sampleOn(clip, time, moves);
    if (recipe.root != motion.no_root and moves[recipe.root] and pose.follows(clip, recipe.root)) root_motion.strip(pose.translations, model, clip, recipe.root, time);
}

/// Which nodes a layer moves, into `moves` (one for each of `model.nodes`):
/// the list's nearest name at or above a node decides it, and a node under no
/// name is in only when the list leaves bones out and names none to take. An
/// empty list is every node. False when that is none.
pub fn bonesOf(allocator: Allocator, model: *const gltf.Model, text: []const u8, moves: []bool) !bool {
    var names = animation_layers.BoneNames.init(text);
    var takes_any = false;
    var says_any = false;
    const Said = enum { nothing, in, out };
    const said = try allocator.alloc(Said, model.nodes.len);
    defer allocator.free(said);
    @memset(said, .nothing);
    while (names.next()) |named| {
        says_any = true;
        if (!named.leave_out) takes_any = true;
        for (model.nodes, said) |node, *mark| {
            if (std.mem.eql(u8, node.name, named.name)) mark.* = if (named.leave_out) .out else .in;
        }
    }
    if (!says_any) {
        @memset(moves, true);
        return moves.len > 0;
    }
    var any = false;
    for (moves, 0..) |*out, index| {
        out.* = !takes_any;
        var at: ?u32 = @intCast(index);
        var depth: u32 = 0;
        while (at) |node| : (depth += 1) {
            if (depth > gltf.max_node_depth) break;
            if (said[node] != .nothing) {
                out.* = said[node] == .in;
                break;
            }
            at = model.nodes[node].parent;
        }
        any = any or out.*;
    }
    return any;
}

/// `bonesOf` for one node (a morphed mesh's), with no memory asked for.
pub fn movesNode(model: *const gltf.Model, text: []const u8, node: u32) bool {
    var at: ?u32 = node;
    var depth: u32 = 0;
    var takes_any = false;
    while (at) |index| : (depth += 1) {
        if (depth > gltf.max_node_depth) break;
        var names = animation_layers.BoneNames.init(text);
        var says: ?bool = null;
        while (names.next()) |named| {
            if (!named.leave_out) takes_any = true;
            if (std.mem.eql(u8, model.nodes[index].name, named.name)) says = !named.leave_out;
        }
        if (says) |answer| return answer;
        at = model.nodes[index].parent;
    }
    return !takes_any;
}

test {
    _ = @import("layers_tests.zig");
    _ = @import("layers_tick_tests.zig");
}
