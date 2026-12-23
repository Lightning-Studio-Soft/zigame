//! **Where a mesh is in the pose it is drawn in, without making the pose**
//! (docs/RENDERING.md → "Unseen characters"): the box its file gives for all
//! that its clips do (`assets/pose_bounds.zig`), and more around it for what is
//! done to this pose besides: a clip added on top, a body moved, a limb that
//! reaches, a head that looks, a foot planted, a shape worn.
//!
//! ⚠ It answers for `motion.evaluateSkinLayered`: what that learns to do to a
//! pose is a line here, and one in the random poses of `pose_reach_tests.zig`.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const pose_bounds = @import("../assets/pose_bounds.zig");
const Box = @import("../assets/tilemap_chunks.zig").Box;
const foot_ik = @import("foot_ik.zig");
const layers = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");
const morph = @import("morph.zig");

const PoseBounds = pose_bounds.PoseBounds;

/// The box of `primitive` in its own frame; null for anywhere. `rest` is its
/// box as the file has it. With a `plan` it is drawn in the pose that and `ik`
/// make, else with none; `weights` are the morph targets it wears.
pub fn boxOf(
    model: *const gltf.Model,
    primitive: *const gltf.Primitive,
    rest: ?Box,
    plan: ?*const layers.Plan,
    ik: ?*const foot_ik.Targets,
    weights: morph.Weights,
) ?Box {
    var morphs: f32 = 0;
    for (weights) |weight| morphs += @abs(weight);
    const playing = plan orelse {
        if (morphs == 0) return rest;
        const bends = primitive.pose_bounds orelse return null;
        return bends.boxAtRest(rest orelse return null, morphs);
    };
    const bends = if (primitive.pose_bounds) |*known| known else return null;
    var doing = PoseBounds.Doing{ .by_hand = turnsByHand(model, bends, ik, playing.limbs), .morphs = morphs };
    if (playing.limbs) |solve| {
        const by = solve.offset;
        doing.moved = @sqrt(by[0] * by[0] + by[1] * by[1] + by[2] * by[2]);
    }
    for (playing.layers) |*layer| {
        if (layer.additive == 0) continue;
        for (layer.recipe.slice()) |one| doing.andAdded(layer.weight * one.weight);
    }
    return bends.boxOf(doing);
}

/// Whether feet, limbs or a look turn a joint that the model's clips leave where
/// it is: only then can one be where no clip takes it.
fn turnsByHand(model: *const gltf.Model, bends: *const PoseBounds, ik: ?*const foot_ik.Targets, limbs: ?*const limb_ik.Solve) bool {
    if (ik) |feet| for (feet.active, feet.chains) |planted, leg| {
        if (planted) for ([_]u32{ leg.hip, leg.knee, leg.foot }) |joint| {
            if (!bends.isFree(joint)) return true;
        };
    };
    const solve = limbs orelse return false;
    for (solve.list()) |*limb| {
        if (!(limb.weight > 0) or limb.end >= model.nodes.len) continue;
        // The highest joint it bends: the others hang from that one.
        var joint = limb.end;
        for (0..@min(limb.bends, limb_ik.max_bends)) |_| joint = model.nodes[joint].parent orelse break;
        if (!bends.isFree(joint)) return true;
        for (limb.fingers) |finger| if (finger != limb_ik.no_node and !bends.isFree(finger)) return true;
    }
    for (solve.look.list()) |bone| if (bone != limb_ik.no_node and !bends.isFree(bone)) return true;
    return false;
}

test {
    _ = @import("pose_reach_tests.zig");
}
