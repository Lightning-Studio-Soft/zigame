//! Two-bone foot IK (docs/RENDERING.md → "Animation" → "Foot IK").
//!
//! **The solver** (`solveTwoBone`) is the analytic one: the law of cosines
//! gives the hip and knee angles that put the foot at the target's distance,
//! then one swing aims the leg at it. It works on positions in the model's
//! space and answers two world-space rotations — one about the hip, one about
//! the knee — that `apply` turns back into the pose's local rotations. The
//! knee bends toward a **pole** (the model's front), which is what decides
//! the bend of a leg that starts out straight.
//!
//! **The split with the tick.** The tick casts the rays (it has the physics
//! hook) and keeps where each foot should go in a hidden side table beside
//! the entity (`Targets`, model space, so it follows the entity). The
//! renderer evaluates the clip's pose and applies the IK toward those
//! targets. A world that never ticked has no targets and draws the clip as
//! it is.
//!
//! Matrices are row-vector (`v' = v * M`) and `zm.qmul(a, b)` is "a, then
//! b", the same order as `math.mul` — so a world-space delta `d` about a
//! joint whose parent's world rotation is `p` turns its local rotation `l`
//! into `l · p · d · p⁻¹`.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");
const sampling = @import("animator.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Quat = math.Quat;

/// The three joints of one leg, as node indices.
pub const Chain = struct {
    hip: u32,
    knee: u32,
    foot: u32,
};

/// The leg ending at the node called `foot_name`: its parent is the knee and
/// the knee's parent the hip. Null when there is no such node or it has no
/// grandparent.
pub fn chainFor(model: *const gltf.Model, foot_name: []const u8) ?Chain {
    if (foot_name.len == 0) return null;
    for (model.nodes, 0..) |node, index| {
        if (!std.mem.eql(u8, node.name, foot_name)) continue;
        const knee = node.parent orelse return null;
        const hip = model.nodes[knee].parent orelse return null;
        return .{ .hip = hip, .knee = knee, .foot = @intCast(index) };
    }
    return null;
}

/// Most feet one entity plants.
pub const max_feet = 2;

/// What the tick found for one entity: where each foot should go, in the
/// model's space, and whether it goes there at all (a foot whose ray hit
/// nothing is left alone). A hidden side-table component (never registered):
/// the renderer reads it, Stop and a scene load drop it with the world.
pub const Targets = struct {
    positions: [max_feet]Vec = @splat(math.vec3_zero),
    active: [max_feet]bool = @splat(false),
    /// The chain each foot moves (resolved by the tick against the model).
    chains: [max_feet]Chain = @splat(.{ .hip = 0, .knee = 0, .foot = 0 }),
    weight: f32 = 0,
    /// Whether a leg whose bones the file mirrors or gives as matrices bends
    /// like any other (`plant_every_leg` in `project/behaviour.zig`).
    every_leg: bool = true,

    /// Whether any foot is planted.
    pub fn any(self: *const Targets) bool {
        for (self.active) |on| {
            if (on) return true;
        }
        return false;
    }
};

/// Two world-space rotations: one about the hip (applied to everything below
/// it), one about the knee.
pub const Solution = struct {
    hip: Quat = math.qidentity,
    knee: Quat = math.qidentity,
};

fn clampUnit(value: f32) f32 {
    return std.math.clamp(value, -1, 1);
}

fn normalized(value: Vec) Vec {
    const length = math.length3(value)[0];
    if (!(length > 1e-9)) return math.vec3_zero;
    return value * math.splat3(1 / length);
}

fn angleBetween(first: Vec, second: Vec) f32 {
    return std.math.acos(clampUnit(math.dot3(normalized(first), normalized(second))[0]));
}

/// The rotations that move the foot at `foot` (hip at `hip`, knee at
/// `knee`) to `target` — or as near as the leg reaches, fully stretched
/// toward it — keeping the plane the knee already bends in, or bending it
/// toward `pole` when the leg is straight. Bone lengths are kept.
pub fn solveTwoBone(hip: Vec, knee: Vec, foot: Vec, target: Vec, pole: Vec) Solution {
    const upper = math.length3(knee - hip)[0];
    const lower = math.length3(foot - knee)[0];
    if (!(upper > 1e-6) or !(lower > 1e-6)) return .{};
    const epsilon: f32 = 1e-4;
    const reach = std.math.clamp(math.length3(target - hip)[0], epsilon, upper + lower - epsilon);

    const hip_angle_now = angleBetween(foot - hip, knee - hip);
    const knee_angle_now = angleBetween(hip - knee, foot - knee);
    const aim_angle = angleBetween(foot - hip, target - hip);
    const hip_angle = std.math.acos(clampUnit((lower * lower - upper * upper - reach * reach) / (-2 * upper * reach)));
    const knee_angle = std.math.acos(clampUnit((reach * reach - upper * upper - lower * lower) / (-2 * upper * lower)));

    // The bend plane: the plane the leg already bends in — the clip's own
    // knee direction — and, for a leg the clip holds straight (no plane to
    // speak of), the leg's line and the pole. Rotating about any other axis
    // would not change the angles the law of cosines asked for.
    const bend = math.cross3(foot - hip, knee - hip);
    const bend_axis = if (math.length3(bend)[0] > 1e-4 * upper * (upper + lower)) normalized(bend) else normalized(math.cross3(foot - hip, pole));
    if (math.length3(bend_axis)[0] < 0.5) return .{};

    const open_hip = math.quatFromNormAxisAngle(bend_axis, hip_angle - hip_angle_now);
    const bend_knee = math.quatFromNormAxisAngle(bend_axis, knee_angle - knee_angle_now);
    var swing = math.qidentity;
    const aim_axis = normalized(math.cross3(foot - hip, target - hip));
    if (math.length3(aim_axis)[0] > 0.5) swing = math.quatFromNormAxisAngle(aim_axis, aim_angle);
    // Open the hip, then swing the leg at the target: "a, then b".
    return .{ .hip = zm.qmul(open_hip, swing), .knee = bend_knee };
}

/// How 1.0.0 read the turn of a world matrix, a mirrored one too: its rows made
/// a unit long, and their quaternion.
fn turnAsBefore(matrix: math.Mat) Quat {
    var rows = matrix;
    for (0..3) |row| {
        const length = math.length3(rows[row])[0];
        if (length > 1e-9) rows[row] = rows[row] * math.splat3(1 / length);
    }
    rows[3] = math.vec4(0, 0, 0, 1);
    return zm.normalize4(zm.quatFromMat(rows));
}

/// Bend each active leg of `targets` in `pose` (model space) toward its
/// target, by `targets.weight`; the knee toward `pole`. Scratch comes from
/// `allocator`.
pub fn apply(allocator: Allocator, model: *const gltf.Model, pose: *pose_mod.Pose, targets: *const Targets, pole: Vec) !void {
    if (!(targets.weight > 0)) return;
    for (targets.active, targets.positions, targets.chains) |active, target, chain| {
        if (!active) continue;
        if (chain.hip >= model.nodes.len or chain.knee >= model.nodes.len or chain.foot >= model.nodes.len) continue;
        const locals = try pose.locals(allocator, model);
        defer allocator.free(locals);
        const world = try sampling.worldMatrices(allocator, model, locals);
        defer allocator.free(world);

        const hip = math.vec3(world[chain.hip][3][0], world[chain.hip][3][1], world[chain.hip][3][2]);
        const knee = math.vec3(world[chain.knee][3][0], world[chain.knee][3][1], world[chain.knee][3][2]);
        const foot = math.vec3(world[chain.foot][3][0], world[chain.foot][3][1], world[chain.foot][3][2]);
        const solution = solveTwoBone(hip, knee, foot, target, pole);

        const hip_before = pose.rotations[chain.hip];
        const knee_before = pose.rotations[chain.knee];
        // The knee's delta was measured before the hip moves, so it goes in
        // first; the hip's then carries the knee (and the foot) with it.
        if (targets.every_leg) {
            limb_ik.turnBy(model, pose, world, chain.knee, solution.knee);
            limb_ik.turnBy(model, pose, world, chain.hip, solution.hip);
        } else {
            const above = if (model.nodes[chain.hip].parent) |parent| turnAsBefore(world[parent]) else math.qidentity;
            pose.rotations[chain.knee] = limb_ik.applyWorldDelta(knee_before, turnAsBefore(world[chain.hip]), solution.knee);
            pose.rotations[chain.hip] = limb_ik.applyWorldDelta(hip_before, above, solution.hip);
        }
        pose.rotations[chain.knee] = zm.slerp(knee_before, pose.rotations[chain.knee], targets.weight);
        pose.rotations[chain.hip] = zm.slerp(hip_before, pose.rotations[chain.hip], targets.weight);
    }
}

test {
    _ = @import("foot_ik_tests.zig");
}
