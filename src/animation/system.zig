//! The animation "system": advances `Animator.time` each tick, the same shape
//! as `components/spinner.zig`'s `tick(world, dt)`.
//!
//! Deliberately kept ignorant of glTF: the core layer has no wgpu dependency,
//! and the parsed model (skins, animations, clip durations) already lives on
//! the GPU side once loaded — `assets/cache.zig`'s `AssetCache`, owned by
//! `gpu/world_renderer.zig`. So this system only ever touches the component's
//! own fields; the duration-aware loop/clamp and the joint-matrix evaluation
//! happen at render time, where the model is already there (see
//! `gpu/world_renderer.zig` and docs/RENDERING.md → "Animation").
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const library_mod = @import("library.zig");
const root_motion = @import("root_motion.zig");
const foot_ik = @import("foot_ik.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const world_matrices = @import("../scene/world_matrices.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const motion = @import("motion.zig");
const blend = @import("blend.zig");
const bone_turns = @import("bone_turns.zig");
const layers_mod = @import("layers.zig");
const states_mod = @import("states.zig");
const limb_ik_tick = @import("limb_ik_tick.zig");
const body_pose = @import("body_pose.zig");
const body_sample = @import("body_sample.zig");
const gltf = @import("../assets/gltf.zig");

pub const World = world_mod.World;
pub const Entity = world_mod.Entity;
pub const Animator = components.Animator;

/// Advance `time` on every `Animator` that is `playing` and sits next to a
/// `MeshRenderer` pointing at an asset file — a primitive mesh (`cube`,
/// `sphere`, ...) is never skinned, so those entities are left untouched
/// entirely. Writes nothing but the `Animator` itself: `time`, and the
/// runtime fields a cross-fade keeps (`advanceFade`).
pub fn tick(world: *World, dt: f32) void {
    tickWith(world, .{}, dt);
}

/// What the animation tick may ask of the rest of the engine. Every field is
/// optional; a missing one leaves the feature that needs it inert.
pub const Hooks = struct {
    /// The simulation's models (`library.zig`): a blend tree's cycle length,
    /// root motion's travel, non-looping clip duration, bone attachments.
    library: ?*library_mod.Library = null,
    /// Walks a `CharacterBody` at a horizontal velocity (root motion).
    move_character: ?MoveCharacter = null,
    /// Casts a ray against the world, never a character (foot IK's ground).
    raycast: ?Raycast = null,
    /// Notified once when a non-looping clip reaches its end (`animation_finished`).
    on_finished: ?FinishedHook = null,
    /// Told each event of an animation state machine as its time comes.
    on_event: ?states_mod.EventHook = null,
    /// Whose place something else says: no clip moves those.
    placed_elsewhere: ?PlacedElsewhere = null,
};

/// Called when a clip that does not loop reaches its end: the `Animator`'s
/// (`layer` null) or a layer's, with the layer's name.
pub const FinishedHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, entity: Entity, clip: []const u8, layer: ?[]const u8) void,
};

/// "What does this ray hit first?" — `PhysicsWorld.raycastWorld` (which
/// skips characters: foot IK's ray starts inside the character's capsule).
pub const Raycast = struct {
    ctx: *anyopaque,
    /// `direction` unit length; null when nothing is hit within `max_distance`.
    cast: *const fn (ctx: *anyopaque, origin: math.Vec, direction: math.Vec, max_distance: f32) ?RayHit,
};

/// Where a ray hit (world space).
pub const RayHit = struct {
    point: math.Vec,
    normal: math.Vec,
};

/// "Walk this character at this velocity" — the physics layer's
/// `PhysicsWorld.move`, behind a pointer (the same hook behaviours use).
pub const MoveCharacter = struct {
    ctx: *anyopaque,
    /// False when nothing answers to `entity` (no body yet).
    move: *const fn (ctx: *anyopaque, entity: Entity, velocity: [4]f32) bool,
};

/// "Does something else say where this entity stands?": on a client the snapshots
/// of a match do (`net/state_sync_client.zig`).
pub const PlacedElsewhere = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, entity: Entity) bool,
};

/// `tick`, with the engine's hooks (the session passes its model library).
///
/// Characters with `AnimationLayers` tick after the others, each with its
/// layers (`tickLayered`); a world without any is the first loop alone.
pub fn tickWith(world: *World, hooks: Hooks, dt: f32) void {
    defer if (hooks.library) |library| library.endFrame();
    // How a character about to fall stands, before anything moves it on
    // (docs/PHYSICS.md → "A character that falls").
    if (hooks.library) |library| if (dt != 0) body_sample.begin(world, library);
    const bodies = body_pose.storeOf(world);
    // The state machines first: the clips they choose play from this tick
    // (docs/RENDERING.md → "Animation" → "State machines").
    states_mod.step(world, hooks.library, hooks.on_event, dt);
    if (dt != 0) bone_turns.tick(world, dt);
    const layered = layers_mod.storeOf(world);
    for (world.entitiesWith(Animator)) |entity| {
        if (layered) |store| if (store.getPtr(entity) != null) continue;
        if (bodies != null and body_pose.holdOf(world, entity) == .limp) continue;
        const animator = world.getComponentMut(entity, Animator) orelse continue;
        if (!animator.playing or dt == 0) continue;
        const mesh = animatedMesh(world, entity) orelse continue;
        const entry = if (hooks.library) |lib| lib.get(mesh) else null;
        const before = advanceAnimator(world, entity, animator, entry, hooks, dt);
        const loaded = entry orelse continue;
        const tree = world.getComponentMut(entity, components.BlendTree);
        if (tree) |blend_tree| _ = advanceTree(blend_tree, animator, &loaded.model, dt);
        if (animator.root_motion) {
            if (root_motion.rootJoint(&loaded.model)) |root| {
                moveByTravel(world, entity, loaded, root_motion.tickTravel(&loaded.model, root, animator, tree, before), hooks, dt);
            }
        }
        updateFootTargets(world, entity, loaded, hooks);
    }
    if (layered != null and dt != 0) {
        for (world.entitiesWith(components.AnimationLayers)) |entity| {
            if (bodies != null and body_pose.holdOf(world, entity) == .limp) continue;
            tickLayered(world, entity, hooks, dt);
        }
    }
    // Limbs after every clock, layer and foot (docs/RENDERING.md → "Limb IK"),
    // and before what hangs on a bone reads the pose.
    if (hooks.library) |lib| {
        if (dt != 0) {
            for (world.entitiesWith(components.LimbIk)) |entity| {
                if (bodies != null and body_pose.holdOf(world, entity) == .limp) continue;
                const mesh = animatedMesh(world, entity) orelse continue;
                const entry = lib.get(mesh) orelse continue;
                limb_ik_tick.update(world, entity, entry, hooks, dt);
            }
        }
    }
    if (hooks.library) |lib| updateBoneAttachments(world, lib);
}

/// The model file `entity` draws, or null for a primitive mesh or none.
fn animatedMesh(world: *const World, entity: Entity) ?[]const u8 {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    return if (asset_path.isAssetRef(renderer.getMesh())) renderer.getMesh() else null;
}

/// One tick of an `Animator`'s own clock: its time, its cross-fade, and the
/// end of a clip that does not loop (clamped, and told to the hook once).
/// Answers the clocks as they were, for root motion.
fn advanceAnimator(world: *World, entity: Entity, animator: *Animator, entry: ?*const library_mod.Entry, hooks: Hooks, dt: f32) root_motion.Before {
    noticeClipChange(animator);
    const tree_before: ?f32 = if (world.getComponent(entity, components.BlendTree)) |tree| tree.phase else null;
    const before = root_motion.Before{ .time = animator.time, .from_time = animator.from_time, .phase = tree_before orelse 0 };
    animator.time += animator.speed * dt;
    advanceFade(animator, dt);
    if (entry) |loaded| {
        if (!animator.loop) {
            if (loaded.model.findAnimation(animator.getClip())) |clip| {
                if (clip.duration > 0) {
                    if (animator.speed >= 0 and animator.time >= clip.duration) {
                        animator.time = clip.duration;
                        if (!animator.finished) {
                            animator.finished = true;
                            if (hooks.on_finished) |hook| hook.call(hook.ctx, entity, animator.getClip(), null);
                        }
                    } else if (animator.speed < 0 and animator.time <= 0) {
                        animator.time = 0;
                        if (!animator.finished) {
                            animator.finished = true;
                            if (hooks.on_finished) |hook| hook.call(hook.ctx, entity, animator.getClip(), null);
                        }
                    } else {
                        animator.finished = false;
                    }
                }
            }
        } else {
            animator.finished = false;
            // Looked up only where `Animator.keptTime` asks for it.
            if (animator.time < 0 or animator.time > components.animator_mod.max_time) {
                animator.cycle = if (loaded.model.findAnimation(animator.getClip())) |clip| clip.duration else 0;
            }
        }
    }
    remember(animator);
    return before;
}

/// The trees one character has moved on this tick, each with the phase it
/// moved on from: a tree two layers share has one cycle, moved on once, by the
/// first that plays it.
const Trees = struct {
    /// Each layer may play one tree and fade out of another, and so may the
    /// `Animator` (its own, twice).
    entities: [(layers_mod.max_layers + 1) * 2]Entity = undefined,
    phases: [(layers_mod.max_layers + 1) * 2]f32 = undefined,
    count: usize = 0,

    /// The phase `entity`'s tree had when the tick began (its phase now, if
    /// nothing has moved it on).
    fn phaseBefore(self: *const Trees, entity: Entity, tree: *const components.BlendTree) f32 {
        for (self.entities[0..self.count], self.phases[0..self.count]) |seen, phase| {
            if (seen == entity) return phase;
        }
        return tree.phase;
    }

    /// Whether this is the first time the tick meets `entity`'s tree.
    fn note(self: *Trees, entity: Entity, phase: f32) bool {
        for (self.entities[0..self.count]) |seen| {
            if (seen == entity) return false;
        }
        self.entities[self.count] = entity;
        self.phases[self.count] = phase;
        self.count += 1;
        return true;
    }
};

/// One tick of a character with `AnimationLayers`: the `Animator` as ever (a
/// character may have none, its layers over the rest pose), then each layer's
/// clock and tree, then root motion and foot IK over the pose of them all.
fn tickLayered(world: *World, entity: Entity, hooks: Hooks, dt: f32) void {
    const mesh = animatedMesh(world, entity) orelse return;
    const stack = world.getComponentMut(entity, components.AnimationLayers) orelse return;
    const entry = if (hooks.library) |lib| lib.get(mesh) else null;
    var trees = Trees{};
    var travel = math.vec3_zero;
    var moves = false;

    const animator = world.getComponentMut(entity, Animator);
    if (animator) |base| {
        if (base.playing) {
            const before = advanceAnimator(world, entity, base, entry, hooks, dt);
            if (entry) |loaded| {
                const tree = world.getComponentMut(entity, components.BlendTree);
                if (tree) |blend_tree| {
                    if (advanceTree(blend_tree, base, &loaded.model, dt)) _ = trees.note(entity, before.phase);
                }
                if (base.root_motion) {
                    if (root_motion.rootJoint(&loaded.model)) |root| {
                        travel = root_motion.tickTravel(&loaded.model, root, base, tree, before);
                        moves = true;
                    }
                }
            }
        }
    }

    for (stack.listMut()) |*layer| {
        const clip = if (entry) |loaded| (if (layers_mod.treeEntity(world, entity, layer.getClip()) == null) loaded.model.findAnimation(layer.getClip()) else null) else null;
        // A clip played once has given the layer back by the time it is told.
        const name = layer.clip;
        const name_len = layer.clip_len;
        const advanced = layers_mod.advance(layer, if (clip) |found| found.duration else null, dt);
        if (advanced.ended) {
            if (hooks.on_finished) |hook| hook.call(hook.ctx, entity, name[0..name_len], layer.getName());
        }
        const loaded = entry orelse continue;
        if (layer.playing) {
            advanceLayerTree(world, entity, &trees, layer.getClip(), layer.speed, &loaded.model, dt);
            advanceLayerTree(world, entity, &trees, layer.getFromClip(), layer.from_speed, &loaded.model, dt);
        }
        if (!layer.root_motion and !layer.moved) continue;
        const root = root_motion.rootJoint(&loaded.model) orelse continue;
        const drive = if (layer.root_motion and layer.playing) layerTravel(world, entity, &loaded.model, root, layer, advanced.before, &trees) else LayerTravel{};
        // Once more after it stops, with nothing: a character controller
        // keeps the velocity it was last told.
        if (drive.weight > 0 or layer.moved) moves = true;
        layer.moved = drive.weight > 0;
        if (layer.mode == .override) travel = travel * math.splat3(1 - drive.weight);
        travel += drive.travel * math.splat3(drive.weight);
    }

    const loaded = entry orelse return;
    if (moves) moveByTravel(world, entity, loaded, travel, hooks, dt);
    updateFootTargets(world, entity, loaded, hooks);
}

/// The tree a layer plays (or fades out of) by `name` moves on, unless
/// something has moved it on already this tick.
fn advanceLayerTree(world: *World, entity: Entity, trees: *Trees, name: []const u8, speed: f32, model: *const gltf.Model, dt: f32) void {
    const holder = layers_mod.treeEntity(world, entity, name) orelse return;
    const tree = world.getComponentMut(holder, components.BlendTree) orelse return;
    if (!tree.sync or !trees.note(holder, tree.phase)) return;
    stepPhase(tree, model, speed, dt);
}

/// How far a layer's own clip carried the root this tick (model space), and by
/// how much of it the entity goes.
const LayerTravel = struct { travel: math.Vec = math.vec3_zero, weight: f32 = 0 };

fn layerTravel(world: *const World, entity: Entity, model: *const gltf.Model, root: u32, layer: *const components.AnimationLayer, before: layers_mod.Before, trees: *const Trees) LayerTravel {
    if (!(layer.weight > 0)) return .{};
    const fade_in = layer.fadeWeight();
    const Motion = struct { name: []const u8, from: f32, to: f32, loop: bool, share: f32 };
    const motions = [_]Motion{
        .{ .name = layer.getClip(), .from = before.time, .to = layer.time, .loop = layer.loops(), .share = fade_in },
        .{ .name = layer.getFromClip(), .from = before.from_time, .to = layer.from_time, .loop = layer.from_loop, .share = 1 - fade_in },
    };
    var out = LayerTravel{};
    for (motions) |one| {
        if (!(one.share > 0) or one.name.len == 0) continue;
        const holder = layers_mod.treeEntity(world, entity, one.name);
        const tree = if (holder) |id| world.getComponent(id, components.BlendTree) else null;
        if (tree == null and model.findAnimation(one.name) == null) continue;
        const phase = if (tree) |found| trees.phaseBefore(holder.?, found) else 0;
        out.travel += root_motion.motionTravel(model, root, one.name, one.from, one.to, one.loop, tree, phase) * math.splat3(one.share);
        out.weight += one.share;
    }
    if (!(out.weight > 0)) return .{};
    out.travel = out.travel * math.splat3(1 / out.weight);
    out.weight = @min(out.weight, 1) * @min(layer.weight, 1);
    return out;
}

/// Evaluate a named bone's world-space position and rotation on `target_entity`.
pub const BonePose = struct {
    position: math.Vec,
    rotation: math.Quat,
};

/// Compute the world-space transform of `bone_name` on `target_entity` using
/// its live pose: `Animator`, `BlendTree` and `AnimationLayers` (or the rest
/// pose, if nothing it plays is in the model).
pub fn boneWorldTransform(
    world: *const World,
    library: *library_mod.Library,
    target_entity: Entity,
    bone_name: []const u8,
) ?BonePose {
    if (bone_name.len == 0 or !world.isAlive(target_entity)) return null;
    const renderer = world.getComponent(target_entity, components.MeshRenderer) orelse return null;
    if (!asset_path.isAssetRef(renderer.getMesh())) return null;
    const entry = library.get(renderer.getMesh()) orelse return null;
    const model = &entry.model;
    const node_index: usize = blk: {
        for (model.nodes, 0..) |node, idx| {
            if (std.mem.eql(u8, node.name, bone_name)) break :blk idx;
        }
        return null;
    };
    const scratch = library.frameAllocator();
    const locals = blk: {
        if (layers_mod.planOf(scratch, world, target_entity, model)) |plan| {
            var evaluated = layers_mod.evaluate(scratch, model, &plan) catch return null;
            break :blk evaluated.locals(scratch, model) catch return null;
        }
        const rest = scratch.alloc(math.Mat, model.nodes.len) catch return null;
        for (model.nodes, rest) |node, *out| {
            out.* = math.mul(math.mul(zm.scalingV(node.scale), zm.matFromQuat(node.rotation)), zm.translationV(node.translation));
        }
        break :blk rest;
    };
    const world_mats = @import("animator.zig").worldMatrices(scratch, model, locals) catch return null;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, target_entity));
    const bone_world = math.mul(world_mats[node_index], to_world);
    const placed = hierarchy.decompose(bone_world);
    return .{ .position = placed.position, .rotation = placed.rotation };
}

fn updateBoneAttachments(world: *World, library: *library_mod.Library) void {
    const BoneAttachment = components.BoneAttachment;
    for (world.entitiesWith(BoneAttachment)) |entity| {
        const attach = (world.getComponent(entity, BoneAttachment) orelse continue).*;
        if (!attach.enabled) continue;
        const target = if (attach.target != @import("../ecs/sparse_set.zig").null_entity)
            attach.target
        else
            (world.getParent(entity) orelse continue);
        // A target that is this entity or sits under it moves when this one
        // does: following it chased its own bone and drifted every tick.
        if (hierarchy.isDescendant(world, entity, target)) continue;
        const pose = boneWorldTransform(world, library, target, attach.getBone()) orelse continue;
        const world_pos = pose.position + math.rotate(pose.rotation, attach.offset);
        const world_rot = pose.rotation;
        const local = world_matrices.localOf(world, entity, .{
            .position = world_pos,
            .rotation = world_rot,
        });
        const transform = world.getComponentMut(entity, components.Transform) orelse continue;
        transform.position = local.position;
        if (attach.follow_rotation) transform.rotation = local.rotation;
    }
}

/// Where each foot of a `FootIk` should go this frame (nothing for an entity
/// without one): the clip's pose
/// (with the layers over it) evaluated in the library's scratch, a ray cast down through each foot
/// from `ray_up` above it to `ray_down` below, and — where it hits — the foot
/// lifted or lowered to keep the height the clip gives it above the entity's
/// floor, above the ground found instead. Kept in model space beside the
/// entity (`foot_ik.Targets`, a hidden side table) for the renderer. No hook,
/// no model, no clip or no hit: the foot is left to the clip.
fn updateFootTargets(
    world: *World,
    entity: Entity,
    entry: *const library_mod.Entry,
    hooks: Hooks,
) void {
    const ik = (world.getComponent(entity, components.FootIk) orelse return).*;
    const scratch = (hooks.library orelse return).frameAllocator();
    // A foot is planted as far as its body lets go of it.
    var targets = foot_ik.Targets{ .weight = std.math.clamp(ik.weight, 0, 1) * body_pose.freedom(world, entity), .every_leg = world.plants_every_leg };
    defer world.setComponent(entity, foot_ik.Targets, targets) catch {};
    const raycast = hooks.raycast orelse return;
    if (!ik.enabled or !(targets.weight > 0)) return;
    const model = &entry.model;
    const plan = layers_mod.planOf(scratch, world, entity, model) orelse return;
    var pose = layers_mod.evaluate(scratch, model, &plan) catch return;
    const locals = pose.locals(scratch, model) catch return;
    const joints = @import("animator.zig").worldMatrices(scratch, model, locals) catch return;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
    const to_model = zm.inverse(to_world);
    const floor = to_world[3][1];
    const names = [foot_ik.max_feet][]const u8{ ik.getLeftFoot(), ik.getRightFoot() };
    for (names, 0..) |name, index| {
        const chain = foot_ik.chainFor(model, name) orelse continue;
        const foot_model = joints[chain.foot][3];
        const foot = math.mul(math.vec4(foot_model[0], foot_model[1], foot_model[2], 1), to_world);
        const origin = math.vec3(foot[0], foot[1] + ik.ray_up, foot[2]);
        const hit = raycast.cast(raycast.ctx, origin, math.vec3(0, -1, 0), ik.ray_up + ik.ray_down) orelse continue;
        const target = math.vec4(foot[0], hit.point[1] + (foot[1] - floor), foot[2], 1);
        const in_model = math.mul(target, to_model);
        targets.positions[index] = math.vec3(in_model[0], in_model[1], in_model[2]);
        targets.chains[index] = chain;
        targets.active[index] = true;
    }
}

/// Move `entity` by its horizontal root travel this tick (model space,
/// `root_motion.tickTravel`): turned and scaled from the model's space by
/// the import sidecar's matrix and the entity's world matrix. An entity with
/// a `CharacterBody` is walked through the controller at that velocity (so
/// walls still stop it; it moves on the next physics step); anything else —
/// or a character with no body yet — has its `Transform` moved directly,
/// through its parent's frame when it has one.
fn moveByTravel(
    world: *World,
    entity: Entity,
    entry: *const library_mod.Entry,
    travel: math.Vec,
    hooks: Hooks,
    dt: f32,
) void {
    // What a clip travels under a body that gets up goes nowhere.
    if (body_pose.holdOf(world, entity) != .none) return;
    // The pose is without the travel all the same (`root_motion.strip`).
    if (hooks.placed_elsewhere) |placed| if (placed.call(placed.ctx, entity)) return;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
    const moved = math.mul(math.vec4(travel[0], travel[1], travel[2], 0), to_world);
    const world_delta = math.vec3(moved[0], moved[1], moved[2]);

    if (world.getComponent(entity, components.CharacterBody) != null) {
        if (hooks.move_character) |hook| {
            // Every tick, zero included: the controller's velocity is sticky,
            // so an Idle that asked for nothing would leave it walking.
            const velocity = world_delta * math.splat3(1 / dt);
            if (hook.move(hook.ctx, entity, .{ velocity[0], 0, velocity[2], 0 })) return;
        }
    }
    if (math.length3(world_delta)[0] == 0) return;
    const transform = world.getComponentMut(entity, components.Transform) orelse return;
    const local_delta = if (world.getParent(entity) != null) blk: {
        const parent_inverse = zm.inverse(hierarchy.parentMatrix(world, world.getParent(entity)));
        const local = math.mul(math.vec4(world_delta[0], world_delta[1], world_delta[2], 0), parent_inverse);
        break :blk math.vec3(local[0], local[1], local[2]);
    } else world_delta;
    transform.position += local_delta;
}

/// A synced tree's shared cycle moves on by `dt` of a cycle as long as the
/// blend of its motions' lengths — while the tree is playing or fading out.
/// True when it did.
fn advanceTree(tree: *components.BlendTree, animator: *const Animator, model: *const gltf.Model, dt: f32) bool {
    if (!tree.sync) return false;
    if (!motion.isTree(tree, animator.getClip()) and !motion.isTree(tree, animator.getFromClip())) return false;
    stepPhase(tree, model, animator.speed, dt);
    return true;
}

fn stepPhase(tree: *components.BlendTree, model: *const gltf.Model, speed: f32, dt: f32) void {
    var weights: [components.blend_tree_mod.max_motions]f32 = undefined;
    blend.weights(tree, &weights);
    tree.phase = blend.advancePhase(tree.phase, dt, speed, blend.cycleSeconds(model, tree, &weights));
}

/// A `clip` different from the one the last tick saw starts a cross-fade
/// when `fade > 0`: the clip that was playing keeps its own time and fades
/// out (docs/RENDERING.md → "Animation" → "Cross-fades"). A change while a
/// fade is still running fades out of the clip that was fading IN — the one
/// on screen most — and drops the older one.
fn noticeClipChange(animator: *Animator) void {
    const seen = animator.seen_clip[0..animator.seen_clip_len];
    if (seen.len == 0 or std.mem.eql(u8, seen, animator.getClip())) return;
    animator.finished = false;
    if (!(animator.fadeSeconds() > 0)) {
        animator.from_clip_len = 0;
        return;
    }
    @memcpy(animator.from_clip[0..seen.len], seen);
    animator.from_clip_len = animator.seen_clip_len;
    animator.from_time = animator.seen_time;
    animator.from_loop = animator.seen_loop;
    animator.from_speed = animator.seen_speed;
    animator.fade_elapsed = 0;
}

fn advanceFade(animator: *Animator, dt: f32) void {
    if (animator.from_clip_len == 0) return;
    animator.from_time += animator.from_speed * dt;
    animator.fade_elapsed += dt;
    if (animator.fade_elapsed < animator.fadeSeconds()) return;
    animator.from_clip_len = 0;
    animator.fade_over = 0;
}

fn remember(animator: *Animator) void {
    @memcpy(animator.seen_clip[0..animator.clip_len], animator.getClip());
    animator.seen_clip_len = animator.clip_len;
    animator.seen_time = animator.time;
    animator.seen_loop = animator.loop;
    animator.seen_speed = animator.speed;
}

test {
    _ = @import("system_tests.zig");
    _ = @import("crossfade_tests.zig");
    _ = @import("blend_tree_tests.zig");
    _ = @import("root_motion.zig");
    _ = @import("foot_ik.zig");
    _ = @import("foot_ik_tick_tests.zig");
    _ = @import("morph.zig");
    _ = @import("layers.zig");
}
