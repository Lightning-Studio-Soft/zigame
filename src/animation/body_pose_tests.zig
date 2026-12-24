//! What a physics body makes of a character's pose (`body_pose.zig`): the
//! turns it lays over the clips, where the pelvis goes, how two of them blend,
//! and the same body told from an entity that stands somewhere else.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const climb = @import("climb_fixture.zig");
const body_pose = @import("body_pose.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const BodyPose = body_pose.BodyPose;

fn turnOf(axis: math.Vec, angle: f32) [4]f32 {
    return math.quatFromNormAxisAngle(axis, angle);
}

/// The angle from one turn to another, radians.
fn apart(first: math.Quat, second: math.Quat) f32 {
    var between = math.qmul(limb_ik.conjugate(first), second);
    if (between[3] < 0) between = -between;
    return 2 * std.math.atan2(math.length3(between)[0], between[3]);
}

/// The hips at `pelvis` turned by `hips`, and the left forearm by `forearm`,
/// both in the model's space.
fn bodyOf(pelvis: [3]f32, hips: [4]f32, forearm: [4]f32) BodyPose {
    var body = BodyPose{ .count = 2, .hold = .limp, .placed = 1, .pelvis = pelvis };
    body.bones[0] = climb.node("Hips");
    body.bones[1] = climb.node("LeftForearm");
    body.turns[0] = hips;
    body.turns[1] = forearm;
    body.shares[0] = 1;
    body.shares[1] = 1;
    return body;
}

const Posed = struct {
    model: @import("../assets/gltf.zig").Model,
    arena: std.heap.ArenaAllocator,

    fn init() !Posed {
        return .{ .model = try climb.climberModel(allocator), .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *Posed) void {
        self.arena.deinit();
        self.model.deinit();
    }

    /// Every node's matrix in the clip "Hang" with `body` over it.
    fn with(self: *Posed, body: ?*const BodyPose) ![]math.Mat {
        const scratch = self.arena.allocator();
        var pose = try pose_mod.Pose.initRest(scratch, &self.model);
        pose.sample(&self.model.animations[1], 0);
        if (body) |over| try body_pose.apply(scratch, &self.model, &pose, over);
        return limb_ik.worldOf(scratch, &self.model, &pose);
    }
};

test "each part's bone is turned as its body is, the pelvis is where the body is, and every bone keeps its length" {
    var posed = try Posed.init();
    defer posed.deinit();
    const hips = turnOf(math.vec3(1, 0, 0), 1.2);
    const forearm = turnOf(math.vec3(0, 0, 1), -0.7);
    const body = bodyOf(.{ 0.3, 0.2, -0.5 }, hips, forearm);
    const clip = try posed.with(null);
    const lies = try posed.with(&body);
    const pelvis = limb_ik.positionOf(lies[climb.node("Hips")]);
    try expectApproxEqAbs(@as(f32, 0.3), pelvis[0], 1e-5);
    try expectApproxEqAbs(@as(f32, 0.2), pelvis[1], 1e-5);
    try expectApproxEqAbs(@as(f32, -0.5), pelvis[2], 1e-5);
    try expect(apart(limb_ik.rotationOf(lies[climb.node("Hips")]), hips) < 1e-3);
    try expect(apart(limb_ik.rotationOf(lies[climb.node("LeftForearm")]), forearm) < 1e-3);
    // The upper arm between them has no part here: it goes with the hips, and
    // no bone is longer or shorter for it.
    for (posed.model.nodes, 0..) |*node, index| {
        const above = node.parent orelse continue;
        if (index == climb.node("Hips")) continue;
        const before = math.length3(limb_ik.positionOf(clip[index]) - limb_ik.positionOf(clip[above]))[0];
        const after = math.length3(limb_ik.positionOf(lies[index]) - limb_ik.positionOf(lies[above]))[0];
        try expectApproxEqAbs(before, after, 1e-5);
    }
}

test "a part that shows by half is halfway from the clip, and one that doesn't leaves the clip byte for byte" {
    var posed = try Posed.init();
    defer posed.deinit();
    const forearm = climb.node("LeftForearm");
    const clip = try posed.with(null);
    var body = bodyOf(.{ 0, 1, 0 }, math.qidentity, turnOf(math.vec3(0, 1, 0), 1.0));
    body.placed = 0;
    body.shares[0] = 0;
    body.shares[1] = 0.5;
    const half = try posed.with(&body);
    const from = limb_ik.rotationOf(clip[forearm]);
    const whole = apart(from, body.turns[1]);
    try expectApproxEqAbs(whole * 0.5, apart(from, limb_ik.rotationOf(half[forearm])), 2e-3);
    body.shares[1] = 0;
    try expect(!body.any());
    const none = try posed.with(&body);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(clip), std.mem.sliceAsBytes(none));
}

test "the clip that gets it up shows under the body, on the parts' bones and the others by their own shares" {
    var posed = try Posed.init();
    defer posed.deinit();
    var body = bodyOf(.{ 0, 1, 0 }, math.qidentity, math.qidentity);
    body.placed = 0;
    body.shares = @splat(0);
    body.clip = 0; // "Idle", over "Hang".
    body.clip_share = 1;
    body.clip_rest = 0;
    try expect(body.any());
    const hang = try posed.with(null);
    const shown = try posed.with(&body);
    // The forearm is a part and turns as Idle has it; the thigh is not.
    const scratch = posed.arena.allocator();
    var idle = try pose_mod.Pose.initRest(scratch, &posed.model);
    idle.sample(&posed.model.animations[0], 0);
    const thigh = climb.node("LeftThigh");
    try expect(apart(limb_ik.rotationOf(hang[thigh]), limb_ik.rotationOf(shown[thigh])) < 1e-3);
    body.clip_rest = 1;
    const all = try posed.with(&body);
    const matrices = try limb_ik.worldOf(scratch, &posed.model, &idle);
    for (all, matrices) |*own, *wanted| {
        try expect(math.length3(limb_ik.positionOf(own.*) - limb_ik.positionOf(wanted.*))[0] < 1e-4);
    }
}

test "between two steps a body is between its two poses; another body, or none before, is drawn at once" {
    const first = bodyOf(.{ 0, 1, 0 }, math.qidentity, turnOf(math.vec3(1, 0, 0), 0.4));
    const second = bodyOf(.{ 0, 0.8, 0.2 }, math.qidentity, turnOf(math.vec3(1, 0, 0), 0.8));
    const between = first.toward(&second, 0.25);
    try expectApproxEqAbs(@as(f32, 0.95), between.pelvis[1], 1e-6);
    try expect(apart(between.turns[1], turnOf(math.vec3(1, 0, 0), 0.5)) < 1e-3);
    try expect(first.toward(&second, 1).eql(&second) or apart(first.toward(&second, 1).turns[1], second.turns[1]) < 1e-4);
    var other = second;
    other.bones[1] = climb.node("RightForearm");
    try expect(first.toward(&other, 0.25).eql(&other));
    // One that starts (nothing of it showed) comes in from nothing.
    var nothing = first;
    nothing.placed = 0;
    nothing.shares = @splat(0);
    const starting = nothing.toward(&second, 0.5);
    try expectEqual(@as(f32, 0.5), starting.placed);
    try expectEqual(second.pelvis, starting.pelvis);
    try expectEqual(second.turns[1], starting.turns[1]);
}

test "a body told from an entity that was moved is in the same place in the world" {
    var posed = try Posed.init();
    defer posed.deinit();
    const body = bodyOf(.{ 0.3, 0.2, -0.5 }, turnOf(math.vec3(1, 0, 0), 1.2), turnOf(math.vec3(0, 0, 1), -0.7));
    const from = limb_ik.localMatrix(math.vec3(4, 0, 2), turnOf(math.vec3(0, 1, 0), 0.9), math.vec3(1.4, 1.4, 1.4));
    const to = limb_ik.localMatrix(math.vec3(-3, 1, 7), turnOf(math.vec3(0, 1, 0), -2.2), math.vec3(1.4, 1.4, 1.4));
    const moved = body.carried(from, to);
    const before = try posed.with(&body);
    const after = try posed.with(&moved);
    for (body.bones[0..2]) |bone| {
        const was = math.mul(before[bone], from);
        const is = math.mul(after[bone], to);
        try expect(math.length3(limb_ik.positionOf(was) - limb_ik.positionOf(is))[0] < 2e-5);
        try expect(apart(limb_ik.rotationOf(was), limb_ik.rotationOf(is)) < 1e-3);
    }
}

test "how much of a pose is its own: none of it limp, all of it with no body, more and more as it gets up" {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try expectEqual(@as(f32, 1), body_pose.freedom(&world, entity));
    try expectEqual(body_pose.Hold.none, body_pose.holdOf(&world, entity));
    var body = bodyOf(.{ 0, 0, 0 }, math.qidentity, math.qidentity);
    try world.setComponent(entity, BodyPose, body);
    try expectEqual(@as(f32, 0), body_pose.freedom(&world, entity));
    body.hold = .rising;
    body.placed = 0.25;
    try world.setComponent(entity, BodyPose, body);
    try expectEqual(@as(f32, 0.75), body_pose.freedom(&world, entity));
    try expectEqual(body_pose.Hold.rising, body_pose.holdOf(&world, entity));
    // Nothing of it shows: nobody is handed it.
    try world.setComponent(entity, BodyPose, .{ .hold = .rising });
    try expect(body_pose.of(&world, entity) == null);
}

test "a body that names bones the model doesn't have changes nothing it shouldn't" {
    var posed = try Posed.init();
    defer posed.deinit();
    var body = bodyOf(.{ 0, 1, 0 }, math.qidentity, math.qidentity);
    body.bones[1] = 60_000;
    body.clip = 900;
    body.clip_share = 1;
    body.count = 40;
    _ = try posed.with(&body);
}
