//! Two-bone foot IK as numbers (docs/RENDERING.md → "Animation" → "Foot
//! IK"): the solver on bare positions, then on the walker's leg.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const foot_ik = @import("foot_ik.zig");
const motion = @import("motion.zig");
const animator = @import("animator.zig");
const components = @import("../components/mod.zig");

const testing = std.testing;
const Vec = math.Vec;

/// Rotate `point` about `pivot` by `rotation` (row-vector convention).
fn rotateAbout(point: Vec, pivot: Vec, rotation: math.Quat) Vec {
    return pivot + zm.rotate(rotation, point - pivot);
}

/// Where the solution moves the three joints: the knee turns about the knee
/// first (measured before the hip moves), then the whole leg about the hip.
fn solved(hip: Vec, knee: Vec, foot: Vec, solution: foot_ik.Solution) struct { knee: Vec, foot: Vec } {
    const foot_bent = rotateAbout(foot, knee, solution.knee);
    return .{
        .knee = rotateAbout(knee, hip, solution.hip),
        .foot = rotateAbout(foot_bent, hip, solution.hip),
    };
}

fn expectNear(expected: Vec, actual: Vec, tolerance: f32) !void {
    const want: [4]f32 = expected;
    const got: [4]f32 = actual;
    for (0..3) |lane| try testing.expectApproxEqAbs(want[lane], got[lane], tolerance);
}

test "the rotation convention: quatToMat(qmul(a, b)) is mul(quatToMat(a), quatToMat(b))" {
    const a = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), 0.7);
    const b = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), -0.4);
    const composed = math.quatToMat(zm.qmul(a, b));
    const multiplied = math.mul(math.quatToMat(a), math.quatToMat(b));
    for (0..3) |row| try expectNear(multiplied[row], composed[row], 1e-6);
}

test "a straight leg bends to put its foot on a raised target, knee toward the pole" {
    const hip = math.vec3(0, 1, 0);
    const knee = math.vec3(0, 0.5, 0);
    const foot = math.vec3(0, 0, 0);
    const target = math.vec3(0, 0.3, 0.1);
    const solution = foot_ik.solveTwoBone(hip, knee, foot, target, math.vec3(0, 0, 1));
    const moved = solved(hip, knee, foot, solution);
    try expectNear(target, moved.foot, 1e-4);
    // Bones keep their lengths.
    try testing.expectApproxEqAbs(@as(f32, 0.5), math.length3(moved.knee - hip)[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5), math.length3(moved.foot - moved.knee)[0], 1e-4);
    // The knee went forward (+Z), not backward.
    try testing.expect(moved.knee[2] > 0.1);
}

test "a target out of reach stretches the leg straight at it" {
    const hip = math.vec3(0, 1, 0);
    const knee = math.vec3(0.05, 0.5, 0.1);
    const foot = math.vec3(0, 0, 0);
    const target = math.vec3(0.5, -2, 0);
    const solution = foot_ik.solveTwoBone(hip, knee, foot, target, math.vec3(0, 0, 1));
    const moved = solved(hip, knee, foot, solution);
    const reach = math.length3(knee - hip)[0] + math.length3(foot - knee)[0];
    const toward = math.normalize3(target - hip);
    // Within a centimetre: the solver keeps a hair of bend (reach minus
    // 1e-4) so the knee's plane stays defined, and acos is steep near 1.
    try expectNear(hip + toward * math.splat3(reach), moved.foot, 1e-2);
    try testing.expectApproxEqAbs(reach, math.length3(moved.foot - hip)[0], 1e-3);
}

fn walkerModel() !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    return gltf.parse(testing.allocator, bytes, null, null);
}

fn footPosition(allocator: std.mem.Allocator, model: *const gltf.Model, pose: *const @import("pose.zig").Pose, node: usize) ![3]f32 {
    const locals = try pose.locals(allocator, model);
    defer allocator.free(locals);
    const world = try animator.worldMatrices(allocator, model, locals);
    defer allocator.free(world);
    return .{ world[node][3][0], world[node][3][1], world[node][3][2] };
}

test "the walker's left leg is found by its foot's name" {
    var model = try walkerModel();
    defer model.deinit();
    const chain = foot_ik.chainFor(&model, "LeftFoot").?;
    try testing.expectEqual(@as(u32, 1), chain.hip);
    try testing.expectEqual(@as(u32, 2), chain.knee);
    try testing.expectEqual(@as(u32, 3), chain.foot);
    try testing.expect(foot_ik.chainFor(&model, "RightFoot") == null);
    try testing.expect(foot_ik.chainFor(&model, "Hips") == null); // no grandparent
}

test "applied to the walker's pose, the left foot lands on a target 0.3 m up; weight 0 changes nothing" {
    const allocator = testing.allocator;
    var model = try walkerModel();
    defer model.deinit();
    var state = components.Animator{};
    state.setClip("Idle");
    const recipe = motion.recipeFor(&model, &state, null).?;
    var pose = try motion.evaluatePose(allocator, &model, &recipe);
    defer pose.deinit(allocator);

    var targets = foot_ik.Targets{ .weight = 1 };
    targets.chains[0] = foot_ik.chainFor(&model, "LeftFoot").?;
    targets.positions[0] = math.vec3(0.1, 0.3, 0);
    targets.active[0] = true;

    var untouched = try motion.evaluatePose(allocator, &model, &recipe);
    defer untouched.deinit(allocator);
    var none = targets;
    none.weight = 0;
    try foot_ik.apply(allocator, &model, &untouched, &none, math.vec3(0, 0, 1));
    const rest_foot = try footPosition(allocator, &model, &untouched, 3);
    try testing.expectApproxEqAbs(@as(f32, 0), rest_foot[1], 1e-5);

    try foot_ik.apply(allocator, &model, &pose, &targets, math.vec3(0, 0, 1));
    const foot = try footPosition(allocator, &model, &pose, 3);
    try testing.expectApproxEqAbs(@as(f32, 0.1), foot[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.3), foot[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), foot[2], 1e-3);
    // The knee came forward to make room.
    const knee = try footPosition(allocator, &model, &pose, 2);
    try testing.expect(knee[2] > 0.1);
}
