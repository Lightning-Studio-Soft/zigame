//! **Where a mesh is in the pose it is drawn in, without making the pose**
//! (docs/RENDERING.md → "Unseen characters"): the box its file gives for all
//! that its clips do (`assets/pose_bounds.zig`), and more around it for what is
//! done to this pose besides: a clip added on top, a body moved, a bone turned
//! or moved by hand, a limb that reaches, a head that looks, a foot planted, a
//! shape worn; and round the pelvis of one that its body has laid somewhere.
//!
//! ⚠ It answers for `motion.evaluateSkinLayered`: what that learns to do to a
//! pose is a line here, and one in the random poses of `pose_reach_tests.zig`.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const pose_bounds = @import("../assets/pose_bounds.zig");
const Box = @import("../assets/tilemap_chunks.zig").Box;
const math = @import("../math/vec.zig");
const body_pose = @import("body_pose.zig");
const bone_turns = @import("bone_turns.zig");
const foot_ik = @import("foot_ik.zig");
const layers = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");
const morph = @import("morph.zig");

const PoseBounds = pose_bounds.PoseBounds;

/// The box of `primitive` in its own frame; null for anywhere. `rest` is its
/// box as the file has it. With a `plan` it is drawn in the pose that and `ik`
/// make, else with none; `weights` are the morph targets it wears, one for each
/// (`morph.weightsUnder`; empty for none).
pub fn boxOf(
    model: *const gltf.Model,
    primitive: *const gltf.Primitive,
    rest: ?Box,
    plan: ?*const layers.Plan,
    ik: ?*const foot_ik.Targets,
    weights: []const f32,
) ?Box {
    const playing = plan orelse {
        if (!morph.anyWeight(weights)) return rest;
        const bends = primitive.pose_bounds orelse return null;
        return bends.boxAtRest(rest orelse return null, bends.carried(weights));
    };
    const bends = if (primitive.pose_bounds) |*known| known else return null;
    var doing = PoseBounds.Doing{ .by_hand = turnsByHand(model, bends, ik, playing), .morphs = bends.carried(weights) };
    if (playing.limbs) |solve| {
        const by = solve.offset;
        doing.moved = @sqrt(by[0] * by[0] + by[1] * by[1] + by[2] * by[2]);
    }
    for (playing.bones) |*turned| {
        const by = turned.weight * movedBy(model, turned);
        if (!(by > 0)) continue;
        // Its move is in the frame of the bone above it, which a clip grows.
        if (bends.by_clips.added == null) return null;
        doing.moved += by;
    }
    for (playing.layers) |*layer| {
        if (layer.additive == 0) continue;
        for (layer.recipe.slice()) |one| doing.andAdded(layer.weight * one.weight);
    }
    const box = bends.boxOf(doing) orelse return null;
    const body = playing.body orelse return box;
    if (!isLaid(body)) return box;
    // Feet are planted last, and a leg the pelvis hangs from swings it away.
    if (ik) |feet| for (feet.active, feet.chains) |planted, leg| {
        if (planted and leadsTo(model, leg.hip, body.bones[0])) return null;
    };
    return aroundPelvis(box, body.pelvis);
}

/// Whether `node` is `above` or hangs from it.
fn leadsTo(model: *const gltf.Model, above: u32, node: u32) bool {
    var walk: ?u32 = node;
    var steps: u32 = 0;
    while (walk) |at| : (steps += 1) {
        if (at == above) return true;
        if (at >= model.nodes.len or steps > gltf.max_node_depth) return false;
        walk = model.nodes[at].parent;
    }
    return false;
}

/// Whether its body has put the pelvis somewhere.
fn isLaid(body: *const body_pose.BodyPose) bool {
    return body.count > 0 and body.placed > 0;
}

/// `box`, the one with any joint turned, and as much around `pelvis`: half of it
/// is, along each axis, at least as long as all the bones from the first one to
/// a vertex, and so at least as long as those from the pelvis on. One that is
/// partly laid is between the two.
fn aroundPelvis(box: Box, pelvis: [3]f32) ?Box {
    var out = box;
    for (&out.min, &out.max, pelvis) |*low, *high, at| {
        const half = (high.* - low.*) * 0.5;
        if (!std.math.isFinite(at)) return null;
        low.* = @min(low.*, at - half);
        high.* = @max(high.*, at + half);
    }
    return out;
}

/// How far `turned` moves its bone in the model's space.
fn movedBy(model: *const gltf.Model, turned: *const bone_turns.Turned) f32 {
    var move: math.Vec = .{ turned.move[0], turned.move[1], turned.move[2], 0 };
    if (@reduce(.And, move == @as(math.Vec, @splat(0)))) return 0;
    var next = model.nodes[turned.node].parent;
    var steps: u32 = 0;
    while (next) |parent| : (steps += 1) {
        if (steps > gltf.max_node_depth) break;
        move = math.mul(move, model.nodes[parent].matrix);
        next = model.nodes[parent].parent;
    }
    return math.length3(move)[0];
}

/// Whether feet, limbs, a look, a row of `PosedBones` or the character's body
/// turn a joint that the model's clips leave where it is: only then can one be
/// where no clip takes it. One that is laid somewhere counts as turned.
fn turnsByHand(model: *const gltf.Model, bends: *const PoseBounds, ik: ?*const foot_ik.Targets, plan: *const layers.Plan) bool {
    if (ik) |feet| for (feet.active, feet.chains) |planted, leg| {
        if (planted) for ([_]u32{ leg.hip, leg.knee, leg.foot }) |joint| {
            if (!bends.isFree(joint)) return true;
        };
    };
    for (plan.bones) |*turned| if (!bends.isFree(turned.node)) return true;
    if (plan.body) |body| {
        if (isLaid(body)) return true;
        const count = @min(body.count, body_pose.max_parts);
        for (body.bones[0..count], body.shares[0..count]) |bone, share| {
            if ((share > 0 or body.rocked != 0) and !bends.isFree(bone)) return true;
        }
    }
    const solve = plan.limbs orelse return false;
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
