//! Look-at as numbers (docs/RENDERING.md → "Animation" → "Limb IK" →
//! "Look-at"): the climber's neck, head and eyes turned toward a point.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("limb_ik.zig");
const look_at = @import("look_at.zig");
const climb = @import("climb_fixture.zig");
const Pose = @import("pose.zig").Pose;

const testing = std.testing;
const allocator = testing.allocator;
const Vec = math.Vec;

fn degrees(radians: f32) f32 {
    return std.math.radiansToDegrees(radians);
}

fn lookOf(bones: []const struct { u32, f32 }, target: Vec) look_at.Look {
    var look = look_at.Look{ .target = limb_ik.lanesOf(target), .weight = 1 };
    for (bones, 0..) |bone, index| {
        look.bones[index] = bone[0];
        look.limits[index] = std.math.degreesToRadians(bone[1]);
    }
    look.count = @intCast(bones.len);
    return look;
}

/// The climber at rest with `look` applied, as world matrices. Caller frees.
fn looked(model: *const gltf.Model, look: look_at.Look) ![]math.Mat {
    var pose = try Pose.initRest(allocator, model);
    defer pose.deinit(allocator);
    const solve = limb_ik.Solve{ .look = look };
    try limb_ik.apply(allocator, model, &pose, &solve);
    return limb_ik.worldOf(allocator, model, &pose);
}

test "the head turns to face a point within its limit" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const head = climb.node("Head");
    const target = math.vec3(1, 2.2, 1.5);
    const world = try looked(&model, lookOf(&.{.{ head, 80 }}, target));
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const facing = look_at.facingOf(world, rest, head, math.vec3(0, 0, 1));
    try testing.expect(degrees(limb_ik.angleBetween(facing, target - limb_ik.positionOf(world[head]))) < 0.1);
}

test "a bone stops at its limit: a point behind turns the head 45° and no more" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const head = climb.node("Head");
    const world = try looked(&model, lookOf(&.{.{ head, 45 }}, math.vec3(2, 1.6, -1)));
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const facing = look_at.facingOf(world, rest, head, math.vec3(0, 0, 1));
    try testing.expectApproxEqAbs(@as(f32, 45), degrees(limb_ik.angleBetween(facing, math.vec3(0, 0, 1))), 0.05);
}

test "neck, head and eyes share the turn by their limits, and the eyes end on the point" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const neck = climb.node("Neck");
    const head = climb.node("Head");
    const left_eye = climb.node("LeftEye");
    const right_eye = climb.node("RightEye");
    const look = lookOf(&.{ .{ neck, 30 }, .{ head, 50 }, .{ left_eye, 25 }, .{ right_eye, 25 } }, math.vec3(1.2, 1.9, 1.4));
    const share = look_at.shares(&model, &look);
    try testing.expectApproxEqAbs(@as(f32, 30.0 / 105.0), share[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 50.0 / 75.0), share[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), share[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), share[3], 1e-6);

    const world = try looked(&model, look);
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const front = math.vec3(0, 0, 1);
    const neck_turn = degrees(limb_ik.angleBetween(look_at.facingOf(world, rest, neck, front), front));
    const head_turn = degrees(limb_ik.angleBetween(look_at.facingOf(world, rest, head, front), front));
    try testing.expect(neck_turn > 5 and neck_turn < 30.01);
    try testing.expect(head_turn > neck_turn);
    for ([_]u32{ left_eye, right_eye }) |eye| {
        const facing = look_at.facingOf(world, rest, eye, front);
        try testing.expect(degrees(limb_ik.angleBetween(facing, limb_ik.vec(look.target) - limb_ik.positionOf(world[eye]))) < 0.2);
    }
}

test "no weight, no look: the pose is the clip's, byte for byte" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var look = lookOf(&.{.{ climb.node("Head"), 60 }}, math.vec3(1, 1.6, 1));
    look.weight = 0;
    var pose = try Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    try look_at.apply(allocator, &model, &pose, &.{}, &look);
    var rest = try Pose.initRest(allocator, &model);
    defer rest.deinit(allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(rest.rotations), std.mem.sliceAsBytes(pose.rotations));
}
