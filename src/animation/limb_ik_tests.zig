//! Limb IK as numbers (docs/RENDERING.md → "Animation" → "Limb IK"): the
//! climber's arms, legs, spine and fingers bent by a `Solve` alone.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("limb_ik.zig");
const climb = @import("climb_fixture.zig");
const Pose = @import("pose.zig").Pose;

const testing = std.testing;
const allocator = testing.allocator;
const Vec = math.Vec;

fn expectNear(expected: Vec, actual: Vec, tolerance: f32) !void {
    const want: [4]f32 = expected;
    const got: [4]f32 = actual;
    for (0..3) |lane| {
        testing.expectApproxEqAbs(want[lane], got[lane], tolerance) catch |err| {
            std.debug.print("expected {any}, found {any}\n", .{ want[0..3], got[0..3] });
            return err;
        };
    }
}

/// The climber at rest with `solve` applied, as world matrices. Caller frees.
fn solved(model: *const gltf.Model, solve: *const limb_ik.Solve) ![]math.Mat {
    var pose = try Pose.initRest(allocator, model);
    defer pose.deinit(allocator);
    try limb_ik.apply(allocator, model, &pose, solve);
    return limb_ik.worldOf(allocator, model, &pose);
}

fn at(world: []const math.Mat, node: u32) Vec {
    return limb_ik.positionOf(world[node]);
}

fn leftArm(goal: Vec, normal: Vec) limb_ik.Limb {
    return .{
        .end = climb.node("LeftHand"),
        .goal = limb_ik.lanesOf(goal),
        .normal = limb_ik.lanesOf(normal),
        .pad = climb.left_palm ++ [1]f32{0},
        .weight = 1,
    };
}

fn one(limb: limb_ik.Limb) limb_ik.Solve {
    var solve = limb_ik.Solve{ .count = 1 };
    solve.limbs[0] = limb;
    return solve;
}

test "an arm reaches a point on a wall: the palm's centre on it, the palm flat to it, both bones their length" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const goal = math.vec3(0.45, 1.8, 0.35);
    const normal = math.vec3(0, 0, -1);
    const solve = one(leftArm(goal, normal));
    const world = try solved(&model, &solve);
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);

    const contact = limb_ik.contactOf(&model, world, rest, &solve.limbs[0]).?;
    try expectNear(goal, contact.point, 1e-3);
    // The palm faces into the wall.
    try testing.expect(limb_ik.angleBetween(contact.sole, -normal) < std.math.degreesToRadians(0.5));
    const shoulder = at(world, climb.node("LeftUpperArm"));
    const elbow = at(world, climb.node("LeftForearm"));
    const wrist = at(world, climb.node("LeftHand"));
    try testing.expectApproxEqAbs(@as(f32, 0.28), math.length3(elbow - shoulder)[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.26), math.length3(wrist - elbow)[0], 1e-4);
    // The shoulder stays where the chest has it.
    try expectNear(math.vec3(0.18, 1.45, 0), shoulder, 1e-5);
}

test "a goal out of reach leaves the arm straight toward it and no bone stretched" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const goal = math.vec3(1.5, 2.6, 0.8);
    const solve = one(leftArm(goal, math.vec3_zero));
    const world = try solved(&model, &solve);
    defer allocator.free(world);
    const shoulder = at(world, climb.node("LeftUpperArm"));
    const elbow = at(world, climb.node("LeftForearm"));
    const wrist = at(world, climb.node("LeftHand"));
    try testing.expectApproxEqAbs(@as(f32, 0.28), math.length3(elbow - shoulder)[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.26), math.length3(wrist - elbow)[0], 1e-4);
    // Straight (within the solver's hair of bend) and pointing at the goal:
    // within a few degrees, since what aims is the palm's pad, 5 cm off the
    // wrist, not the wrist itself.
    try testing.expect(math.length3(wrist - shoulder)[0] > 0.539);
    const aim = std.math.radiansToDegrees(limb_ik.angleBetween(wrist - shoulder, goal - shoulder));
    if (!(aim < 3)) std.debug.print("the straight arm aims {d:.2} deg off the goal\n", .{aim});
    try testing.expect(aim < 3);
}

test "the elbow points the way its pole says, and the hand still lands" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const goal = math.vec3(0.4, 1.7, 0.3);
    for ([_]Vec{ math.vec3(0, -1, -0.5), math.vec3(0, 1, -0.5) }) |pole| {
        var limb = leftArm(goal, math.vec3_zero);
        limb.pole = limb_ik.lanesOf(pole);
        const solve = one(limb);
        const world = try solved(&model, &solve);
        defer allocator.free(world);
        const shoulder = at(world, climb.node("LeftUpperArm"));
        const elbow = at(world, climb.node("LeftForearm"));
        const rest = try limb_ik.restWorld(allocator, &model);
        defer allocator.free(rest);
        try expectNear(goal, limb_ik.contactOf(&model, world, rest, &limb).?.point, 1e-3);
        // The elbow is on the pole's side of the shoulder-to-hand line.
        const axis = limb_ik.normalized(at(world, climb.node("LeftHand")) - shoulder);
        const side = (elbow - shoulder) - axis * math.splat3(math.dot3(elbow - shoulder, axis)[0]);
        try testing.expect(math.dot3(side, pole)[0] > 0.05);
    }
}

test "a sole turns flat to a tilted foothold and the turn stops at its limit" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const tilt = std.math.degreesToRadians(35);
    const normal = math.vec3(0, @cos(tilt), -@sin(tilt));
    var limb = limb_ik.Limb{
        .end = climb.node("LeftFoot"),
        .goal = limb_ik.lanesOf(math.vec3(0.12, 0.35, 0.3)),
        .normal = limb_ik.lanesOf(normal),
        .pad = climb.sole ++ [1]f32{0},
        .pole = .{ 1, 0, 0.3, 0 },
        .weight = 1,
    };
    {
        const solve = one(limb);
        const world = try solved(&model, &solve);
        defer allocator.free(world);
        const rest = try limb_ik.restWorld(allocator, &model);
        defer allocator.free(rest);
        const contact = limb_ik.contactOf(&model, world, rest, &limb).?;
        try expectNear(limb.goalOf(), contact.point, 1e-3);
        try testing.expect(limb_ik.angleBetween(contact.sole, -normal) < std.math.degreesToRadians(0.5));
    }
    // A surface facing away (120° from where the sole is): the sole turns
    // its 90° and no more.
    const away = std.math.degreesToRadians(120);
    limb.normal = limb_ik.lanesOf(math.vec3(0, @cos(away), -@sin(away)));
    limb.turn = std.math.degreesToRadians(90);
    const solve = one(limb);
    const world = try solved(&model, &solve);
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const contact = limb_ik.contactOf(&model, world, rest, &limb).?;
    try testing.expectApproxEqAbs(@as(f32, 30), std.math.radiansToDegrees(limb_ik.angleBetween(contact.sole, -limb_ik.vec(limb.normal))), 0.5);
}

test "half the weight turns each joint half way from the clip to the solve" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var full = one(leftArm(math.vec3(0.45, 1.8, 0.35), math.vec3(0, 0, -1)));
    var half = full;
    half.limbs[0].weight = 0.5;
    var full_pose = try Pose.initRest(allocator, &model);
    defer full_pose.deinit(allocator);
    try limb_ik.apply(allocator, &model, &full_pose, &full);
    var half_pose = try Pose.initRest(allocator, &model);
    defer half_pose.deinit(allocator);
    try limb_ik.apply(allocator, &model, &half_pose, &half);
    const upper = climb.node("LeftUpperArm");
    const halfway: [4]f32 = limb_ik.slerpShort(math.qidentity, full_pose.rotations[upper], 0.5);
    const found: [4]f32 = half_pose.rotations[upper];
    for (0..4) |lane| try testing.expectApproxEqAbs(halfway[lane], found[lane], 1e-5);
    full.limbs[0].weight = 0;
    var none = try Pose.initRest(allocator, &model);
    defer none.deinit(allocator);
    try limb_ik.apply(allocator, &model, &none, &full);
    var rest = try Pose.initRest(allocator, &model);
    defer rest.deinit(allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(rest.rotations), std.mem.sliceAsBytes(none.rotations));
}

test "a finger closes toward the palm by its curl, every joint of it" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var limb = leftArm(math.vec3(0.5, 1.4, 0.4), math.vec3_zero);
    limb.fingers[0] = climb.node("LeftIndex1");
    limb.curls[0] = std.math.degreesToRadians(30);
    const solve = one(limb);
    var pose = try Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    try limb_ik.apply(allocator, &model, &pose, &solve);
    const world = try limb_ik.worldOf(allocator, &model, &pose);
    defer allocator.free(world);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const hand = limb_ik.contactOf(&model, world, rest, &limb).?;
    const knuckle = at(world, climb.node("LeftIndex1"));
    const tip = at(world, climb.node("LeftIndexTip"));
    // Three joints of 30°: the tip ends 90° from the finger's line, past the
    // knuckle toward the palm side.
    try testing.expect(math.dot3(tip - knuckle, hand.sole)[0] > 0.05);
    // The middle finger, not listed, stays straight along the hand.
    const middle = at(world, climb.node("LeftMiddle1"));
    const middle_tip = at(world, climb.node("LeftMiddleTip"));
    try testing.expect(@abs(math.dot3(middle_tip - middle, hand.sole)[0]) < 1e-4);
    // What the tick predicts for the curl is where the pose put it.
    var points: [limb_ik.max_finger_joints + 1]Vec = undefined;
    var flat = try Pose.initRest(allocator, &model);
    defer flat.deinit(allocator);
    var unfingered = solve;
    unfingered.limbs[0].curls[0] = 0;
    try limb_ik.apply(allocator, &model, &flat, &unfingered);
    const flat_world = try limb_ik.worldOf(allocator, &model, &flat);
    defer allocator.free(flat_world);
    const predicted = limb_ik.fingerPoints(&model, &flat, flat_world, rest, climb.node("LeftIndex1"), limb_ik.vec(limb.sole), limb.curls[0], &points);
    try expectNear(tip, predicted[predicted.len - 1], 1e-4);
}

test "a chain of three bends, spine to head, brings the head to a point it can reach" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const goal = math.vec3(0, 1.52, 0.18);
    const solve = one(.{
        .end = climb.node("Head"),
        .bends = 3,
        .goal = limb_ik.lanesOf(goal),
        .bend = std.math.degreesToRadians(45),
        .weight = 1,
    });
    const world = try solved(&model, &solve);
    defer allocator.free(world);
    try testing.expect(math.length3(at(world, climb.node("Head")) - goal)[0] < 0.01);
    // The spine bent: the chest is not where it stood.
    try testing.expect(math.length3(at(world, climb.node("Neck")) - math.vec3(0, 1.5, 0))[0] > 0.02);
}

/// What the chains of the next test hash to.
const pinned_chains: u64 = 0x25937fcc76c3e227;

test "chains of three to six bones bend to the bit as they did before longer ones could" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var hash = std.hash.Wyhash.init(0);
    for (3..7) |bends| {
        // From a finger, by way of the hand, the arm and the back, down to the hips.
        const solve = one(.{
            .end = climb.node("LeftMiddle1"),
            .bends = @intCast(bends),
            .goal = limb_ik.lanesOf(math.vec3(0.35, 0.95, 0.4)),
            .bend = std.math.degreesToRadians(40),
            .weight = 1,
        });
        var pose = try Pose.initRest(allocator, &model);
        defer pose.deinit(allocator);
        try limb_ik.apply(allocator, &model, &pose, &solve);
        const world = try limb_ik.worldOf(allocator, &model, &pose);
        defer allocator.free(world);
        const joint = at(world, climb.node("LeftMiddle1"));
        std.debug.print("[chain] {d} bones: the finger comes to {d:.6} {d:.6} {d:.6}\n", .{ bends, joint[0], joint[1], joint[2] });
        const rest = climb.restOf(climb.node("LeftMiddle1"));
        try testing.expect(math.length3(joint - math.vec3(rest[0], rest[1], rest[2]))[0] > 0.3);
        hash.update(std.mem.sliceAsBytes(pose.rotations));
    }
    const got = hash.final();
    if (got != pinned_chains) std.debug.print("chains: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_chains });
    try testing.expectEqual(pinned_chains, got);
}

test "the body moves by its offset, through its parent's frame" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var solve = limb_ik.Solve{ .body = climb.node("Hips"), .offset = .{ 0, 0.1, 0.05, 0 } };
    const world = try solved(&model, &solve);
    defer allocator.free(world);
    try expectNear(math.vec3(0, 1.1, 0.05), at(world, climb.node("Hips")), 1e-5);
    try expectNear(math.vec3(0.1, 0.18, 0.05), at(world, climb.node("LeftFoot")), 1e-5);
    solve.offset = .{ 0, 0, 0, 0 };
    try testing.expect(!solve.any());
}
