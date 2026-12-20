//! Root motion (docs/RENDERING.md → "Animation" → "Root motion"): the clip's
//! own travel moves the ENTITY, and the mesh stays where the entity is.
//!
//! The root is the skin's topmost joint (`rootJoint` — the hips of a
//! character). Its **horizontal** travel, measured in the model's space (the
//! glTF file's Y-up, after the root's parent nodes), is what moves the entity:
//!
//! - **the simulation** (`travel`) sums, over the tick, how far every layer of
//!   the recipe carried the root — wraps of a looping clip counted, each layer
//!   by its weight — and `animation.tickWith` moves the `Transform` (or walks
//!   the `CharacterBody`) by it, turned by the entity's own rotation and scale;
//! - **the pose** (`strip`) takes the same travel back out of the root's
//!   translation — its horizontal position stays where the clip starts — so
//!   the mesh does not walk away from its entity and then snap back at the
//!   end of the cycle.
//!
//! Vertical travel (the bob of a walk, a jump's arc) stays in the pose: the
//! entity's height is the character controller's, not the clip's.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const sampling = @import("animator.zig");
const motion = @import("motion.zig");
const blend = @import("blend.zig");
const components = @import("../components/mod.zig");

const Vec = math.Vec;
const Mat = math.Mat;

/// The skin's topmost joint: the first joint of the model's first skin whose
/// parent is not another joint of that skin. Null for a model with no skin.
pub fn rootJoint(model: *const gltf.Model) ?u32 {
    if (model.skins.len == 0) return null;
    const joints = model.skins[0].joints;
    for (joints) |joint| {
        const parent = model.nodes[joint].parent orelse return joint;
        if (std.mem.indexOfScalar(u32, joints, parent) == null) return joint;
    }
    return if (joints.len > 0) joints[0] else null;
}

/// The root's parent nodes composed at rest: the frame the root's own
/// translation is written in. Identity for a root with no parent.
pub fn parentFrame(model: *const gltf.Model, node: u32) Mat {
    var frame = math.identity();
    var at = model.nodes[node].parent;
    var depth: u32 = 0;
    while (at) |index| : (depth += 1) {
        if (depth > gltf.max_node_depth) break;
        frame = math.mul(frame, model.nodes[index].matrix);
        at = model.nodes[index].parent;
    }
    return frame;
}

/// The root's translation in `clip` at `time`, or null when the clip does not
/// move the root (no translation channel for it: nothing to take out).
pub fn rootTranslation(clip: *const gltf.Animation, root: u32, time: f32) ?Vec {
    for (clip.channels) |channel| {
        if (channel.node != root or channel.path != .translation) continue;
        return sampling.sampleVec3(clip.samplers[channel.sampler], time);
    }
    return null;
}

/// A change of the root's translation (in its parent's frame), as horizontal
/// travel in the model's space: through `frame`, with the height dropped.
pub fn horizontal(frame: Mat, delta: Vec) Vec {
    const in_model = math.mul(math.vec4(delta[0], delta[1], delta[2], 0), frame);
    return math.vec3(in_model[0], 0, in_model[2]);
}

/// Take the clip's horizontal travel back out of the root in `pose`
/// (sampled from `clip` at `time`): the root keeps the height the clip gives
/// it, and the horizontal position it has at the clip's start.
pub fn strip(translations: []Vec, model: *const gltf.Model, clip: *const gltf.Animation, root: u32, time: f32) void {
    const start = rootTranslation(clip, root, 0) orelse return;
    const now = rootTranslation(clip, root, time) orelse return;
    const frame = parentFrame(model, root);
    const travel = horizontal(frame, now - start);
    // Back into the parent's frame (a direction: no translation).
    const local = math.mul(math.vec4(travel[0], travel[1], travel[2], 0), zm.inverse(frame));
    translations[root] = translations[root] - math.vec3(local[0], local[1], local[2]);
}

/// How far `clip` carries the root, horizontally in model space, as its own
/// time goes from `from` to `to` (seconds, NOT wrapped). A looping clip
/// counts every wrap as one whole cycle's travel; a one-shot is clamped to
/// its length.
pub fn clipTravel(model: *const gltf.Model, clip: *const gltf.Animation, root: u32, from: f32, to: f32, loop: bool) Vec {
    const duration = clip.duration;
    if (!(duration > 0)) return math.vec3_zero;
    const start = rootTranslation(clip, root, 0) orelse return math.vec3_zero;
    const frame = parentFrame(model, root);
    if (!loop) {
        const a = std.math.clamp(from, 0, duration);
        const b = std.math.clamp(to, 0, duration);
        const at_a = rootTranslation(clip, root, a).?;
        const at_b = rootTranslation(clip, root, b).?;
        return horizontal(frame, at_b - at_a);
    }
    const cycle = horizontal(frame, rootTranslation(clip, root, duration).? - start);
    const wraps = @floor(to / duration) - @floor(from / duration);
    const at_from = rootTranslation(clip, root, @mod(from, duration)).?;
    const at_to = rootTranslation(clip, root, @mod(to, duration)).?;
    return horizontal(frame, at_to - at_from) + cycle * math.splat3(wraps);
}

/// What the tick changes, read before it changes it: the times the travel
/// is measured from.
pub const Before = struct {
    time: f32,
    from_time: f32,
    phase: f32,
};

/// The root's horizontal travel in model space over one tick, for the
/// recipe `state` (and `tree`) now describe: every motion's own travel from
/// its `before` time to its time now, by its weight now — the target by
/// `fadeWeight()`, a clip fading out by the rest, a tree's motions by their
/// blend weights.
pub fn tickTravel(model: *const gltf.Model, root: u32, state: *const components.Animator, tree: ?*const components.BlendTree, before: Before) Vec {
    const fade_in = state.fadeWeight();
    var total = motionTravel(model, root, state.getClip(), before.time, state.time, state.loop, tree, before.phase) * math.splat3(fade_in);
    if (fade_in < 1) {
        total += motionTravel(model, root, state.getFromClip(), before.from_time, state.from_time, state.loop, tree, before.phase) * math.splat3(1 - fade_in);
    }
    return total;
}

/// How far the motion called `name` (a clip, or `tree` by its name) carried
/// the root as its time went from `from` to `to`.
pub fn motionTravel(model: *const gltf.Model, root: u32, name: []const u8, from: f32, to: f32, loop: bool, tree: ?*const components.BlendTree, phase_before: f32) Vec {
    if (motion.isTree(tree, name)) return treeTravel(model, root, tree.?, from, to, phase_before);
    const clip = model.findAnimation(name) orelse return math.vec3_zero;
    return clipTravel(model, clip, root, from, to, loop);
}

fn treeTravel(model: *const gltf.Model, root: u32, tree: *const components.BlendTree, from: f32, to: f32, phase_before: f32) Vec {
    var weights: [components.blend_tree_mod.max_motions]f32 = undefined;
    blend.weights(tree, &weights);
    // The cycle moved on by less than a whole turn in one tick: an end phase
    // below the start one wrapped once.
    const phase_to = if (tree.phase < phase_before) tree.phase + 1 else tree.phase;
    var total = math.vec3_zero;
    var present: f32 = 0;
    for (tree.list(), 0..) |entry, index| {
        if (!(weights[index] > 0)) continue;
        const clip = model.findAnimation(entry.getClip()) orelse continue;
        present += weights[index];
        const travel = if (tree.sync)
            clipTravel(model, clip, root, phase_before * clip.duration, phase_to * clip.duration, true)
        else
            clipTravel(model, clip, root, from * entry.speed, to * entry.speed, true);
        total += travel * math.splat3(weights[index]);
    }
    if (!(present > 0)) return math.vec3_zero;
    return total * math.splat3(1 / present);
}

test {
    _ = @import("root_motion_tests.zig");
}
