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
};

/// Called when a non-looping `Animator` clip reaches its duration.
pub const FinishedHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, entity: Entity, clip: []const u8) void,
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

/// `tick`, with the engine's hooks (the session passes its model library).
pub fn tickWith(world: *World, hooks: Hooks, dt: f32) void {
    defer if (hooks.library) |library| library.endFrame();
    for (world.entitiesWith(Animator)) |entity| {
        const animator = world.getComponentMut(entity, Animator) orelse continue;
        if (!animator.playing or dt == 0) continue;
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (!asset_path.isAssetRef(renderer.getMesh())) continue;
        noticeClipChange(animator);
        const tree_before: ?f32 = if (world.getComponent(entity, components.BlendTree)) |tree| tree.phase else null;
        const before = root_motion.Before{ .time = animator.time, .from_time = animator.from_time, .phase = tree_before orelse 0 };
        animator.time += animator.speed * dt;
        advanceFade(animator, dt);
        const library = hooks.library;
        const entry = if (library) |lib| lib.get(renderer.getMesh()) else null;
        if (entry) |loaded| {
            // Non-looping clip clamping and one-shot `animation_finished` notification.
            if (!animator.loop) {
                if (loaded.model.findAnimation(animator.getClip())) |clip| {
                    if (clip.duration > 0) {
                        if (animator.speed >= 0 and animator.time >= clip.duration) {
                            animator.time = clip.duration;
                            if (!animator.finished) {
                                animator.finished = true;
                                if (hooks.on_finished) |hook| hook.call(hook.ctx, entity, animator.getClip());
                            }
                        } else if (animator.speed < 0 and animator.time <= 0) {
                            animator.time = 0;
                            if (!animator.finished) {
                                animator.finished = true;
                                if (hooks.on_finished) |hook| hook.call(hook.ctx, entity, animator.getClip());
                            }
                        } else {
                            animator.finished = false;
                        }
                    }
                }
            } else {
                animator.finished = false;
            }
        }
        remember(animator);
        const loaded = entry orelse continue;
        const tree = world.getComponentMut(entity, components.BlendTree);
        if (tree) |blend_tree| advanceTree(blend_tree, animator, &loaded.model, dt);
        if (animator.root_motion) applyRootMotion(world, entity, loaded, animator.*, tree, before, hooks, dt);
        if (world.getComponent(entity, components.FootIk)) |ik| {
            updateFootTargets(world, entity, loaded, animator.*, tree, ik.*, hooks, library.?.frameAllocator());
        }
    }
    if (hooks.library) |lib| updateBoneAttachments(world, lib);
}

/// Evaluate a named bone's world-space position and rotation on `target_entity`.
pub const BonePose = struct {
    position: math.Vec,
    rotation: math.Quat,
};

/// Compute the world-space transform of `bone_name` on `target_entity` using
/// its live `Animator` / `BlendTree` pose (or rest pose if no clip matches).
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
        if (world.getComponent(target_entity, Animator)) |anim| {
            const tree = world.getComponent(target_entity, components.BlendTree);
            if (motion.recipeFor(model, anim, tree)) |recipe| {
                var evaluated = motion.evaluatePose(scratch, model, &recipe) catch return null;
                break :blk evaluated.locals(scratch, model) catch return null;
            }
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

/// Where each foot of a `FootIk` should go this frame: the clip's pose
/// evaluated (in the library's scratch), a ray cast down through each foot
/// from `ray_up` above it to `ray_down` below, and — where it hits — the foot
/// lifted or lowered to keep the height the clip gives it above the entity's
/// floor, above the ground found instead. Kept in model space beside the
/// entity (`foot_ik.Targets`, a hidden side table) for the renderer. No hook,
/// no model, no clip or no hit: the foot is left to the clip.
fn updateFootTargets(
    world: *World,
    entity: Entity,
    entry: *const library_mod.Entry,
    animator: Animator,
    tree: ?*components.BlendTree,
    ik: components.FootIk,
    hooks: Hooks,
    scratch: std.mem.Allocator,
) void {
    var targets = foot_ik.Targets{ .weight = std.math.clamp(ik.weight, 0, 1) };
    defer world.setComponent(entity, foot_ik.Targets, targets) catch {};
    const raycast = hooks.raycast orelse return;
    if (!ik.enabled or !(targets.weight > 0)) return;
    const model = &entry.model;
    const recipe = motion.recipeFor(model, &animator, tree) orelse return;
    var pose = motion.evaluatePose(scratch, model, &recipe) catch return;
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

/// Move `entity` by its clip's horizontal root travel this tick
/// (`root_motion.tickTravel`): turned and scaled from the model's space by
/// the import sidecar's matrix and the entity's world matrix. An entity with
/// a `CharacterBody` is walked through the controller at that velocity (so
/// walls still stop it; it moves on the next physics step); anything else —
/// or a character with no body yet — has its `Transform` moved directly,
/// through its parent's frame when it has one.
fn applyRootMotion(
    world: *World,
    entity: Entity,
    entry: *const library_mod.Entry,
    animator: Animator,
    tree: ?*components.BlendTree,
    before: root_motion.Before,
    hooks: Hooks,
    dt: f32,
) void {
    const model = &entry.model;
    const root = root_motion.rootJoint(model) orelse return;
    const travel = root_motion.tickTravel(model, root, &animator, tree, before);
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
fn advanceTree(tree: *components.BlendTree, animator: *const Animator, model: *const gltf.Model, dt: f32) void {
    if (!tree.sync) return;
    if (!motion.isTree(tree, animator.getClip()) and !motion.isTree(tree, animator.getFromClip())) return;
    var weights: [components.blend_tree_mod.max_motions]f32 = undefined;
    blend.weights(tree, &weights);
    tree.phase = blend.advancePhase(tree.phase, dt, animator.speed, blend.cycleSeconds(model, tree, &weights));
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
    if (!(animator.fade > 0)) {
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
    if (animator.fade_elapsed >= animator.fade) animator.from_clip_len = 0;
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
}
