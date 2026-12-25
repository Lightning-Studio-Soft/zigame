//! Tests for where a character's face is (`face.zig`), on the puppet
//! (`puppet_fixture.zig`): its head turns on a joint 1.6 m up.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const face_mod = @import("face.zig");
const animator_mod = @import("animator.zig");
const bone_turns = @import("bone_turns.zig");
const Pose = @import("pose.zig").Pose;
const puppet = @import("puppet_fixture.zig");
const Animator = @import("../components/animator.zig").Animator;

const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const expectApproxEqAbs = testing.expectApproxEqAbs;

/// How low and how high it is drawn: with a head of 0.25 m on its joint.
const span = [2]f32{ 0, 1.85 };
const head_joint: u32 = @intCast(puppet.at(.head));

fn faceOf(model: *const gltf.Model, playing: ?*const Animator) ?face_mod.Face {
    return face_mod.of(model, math.identity(), span, playing, &.{});
}

fn expectAt(wanted: [3]f32, found: math.Vec) !void {
    for (wanted, 0..) |lane, index| {
        const lanes: [4]f32 = found;
        try expectApproxEqAbs(lane, lanes[index], 1e-4);
    }
}

fn plays(clip: []const u8, time: f32, loop: bool) Animator {
    var animator: Animator = .{ .time = time, .loop = loop };
    animator.setClip(clip);
    return animator;
}

test "the head is found by the names rigs give it, and by none that only sounds like it" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const head = &model.nodes[puppet.at(.head)];
    for ([_][]const u8{ "Head", "head", "mixamorig:Head", "Bip01 Head", "J_Bip_C_Head", "DEF-head", "Head_M", "head.x", "CharHead" }) |name| {
        head.name = name;
        try testing.expectEqual(@as(?u32, head_joint), face_mod.headOf(&model));
    }
    for ([_][]const u8{ "Forehead", "headset", "Arrowhead", "HeadTop_End", "Head_end", "HeadNub", "head_ik", "Skull", "" }) |name| {
        head.name = name;
        try testing.expectEqual(@as(?u32, null), face_mod.headOf(&model));
    }
    // Among several, the one with no other word.
    model.nodes[puppet.at(.spine)].name = "Head_M";
    head.name = "head";
    try testing.expectEqual(@as(?u32, head_joint), face_mod.headOf(&model));
}

test "at rest the eyes are a third of the way up the head; a part of the mesh that is only called Head counts for nothing" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const face = faceOf(&model, null).?;
    try expectAt(.{ 0, 1.6 + 0.35 * 0.25, 0 }, face.eyes);
    try expectApproxEqAbs(@as(f32, 1.85), face.eyes[1] + face.crown, 1e-4);
    // What it plays is not in the file.
    const lost = plays("Nothing", 3, true);
    try expectAt(.{ 0, 1.6 + 0.35 * 0.25, 0 }, faceOf(&model, &lost).?.eyes);

    // The mesh is no joint of the skin.
    model.nodes[puppet.at(.head)].name = "Skull";
    model.nodes[puppet.at(.body)].name = "Head";
    try expect(faceOf(&model, null) == null);
    // A joint of that name at the hips is no head either.
    model.nodes[puppet.at(.leg)].name = "Head";
    try expect(face_mod.of(&model, math.identity(), .{ 0, 2.4 }, null, &.{}) == null);
}

test "with a neck the eyes are measured from it, wherever the rig has the head's own joint" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    // The puppet's spine ends in a neck now, 0.1 m under the head's joint.
    model.nodes[puppet.at(.spine)].translation = math.vec3(0, 0.5, 0);
    model.nodes[head_joint].translation = math.vec3(0, 0.1, 0);
    const face = faceOf(&model, null).?;
    try expectAt(.{ 0, 1.5 + 0.45 * 0.35, 0 }, face.eyes);
    try expectApproxEqAbs(@as(f32, 1.85), face.eyes[1] + face.crown, 1e-4);
    // The joint between the eyes instead: the same face.
    model.nodes[head_joint].translation = math.vec3(0, 0.17, 0);
    try expectAt(.{ 0, 1.5 + 0.45 * 0.35, 0 }, faceOf(&model, null).?.eyes);
}

test "a clip that has ended has the face where its last pose has it" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const clip = model.findAnimation("Recoil").?;
    const locals = try animator_mod.evaluateLocals(allocator, &model, clip, clip.duration);
    defer allocator.free(locals);
    const world = try animator_mod.worldMatrices(allocator, &model, locals);
    defer allocator.free(world);
    const wanted = math.mul(math.vec4(0, 0.35 * 0.25, 0, 1), world[puppet.at(.head)]);
    // It leans forward: lower, and before its feet.
    try expect(wanted[1] < 1.6 and wanted[2] > 0.3);

    const playing = plays("Recoil", 5, false);
    try expectAt(.{ wanted[0], wanted[1], wanted[2] }, faceOf(&model, &playing).?.eyes);
}

test "the face stands still over a clip that goes round, and goes along with one that plays once" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const first = faceOf(&model, &plays("Breathe", 0, true)).?.eyes;
    for (1..60) |step| {
        const time = @as(f32, @floatFromInt(step)) / 60;
        try testing.expectEqual(first, faceOf(&model, &plays("Breathe", time, true)).?.eyes);
    }
    // Of 0 to 6 degrees, the middle.
    try expectApproxEqAbs(@as(f32, 0.4875 * 0.0523), first[2], 1e-3);

    var last: f32 = -1;
    var step: usize = 0;
    while (step <= 120) : (step += 1) {
        const eyes = faceOf(&model, &plays("Breathe", @as(f32, @floatFromInt(step)) / 60, false)).?.eyes;
        try expect(eyes[2] >= last and (last < 0 or eyes[2] - last < 0.002));
        last = eyes[2];
    }
    // All of the 6 degrees, once it is over.
    try expectApproxEqAbs(@as(f32, 0.4875 * 0.1045), last, 1e-3);
}

test "between two clips the face is on its way as the body is; the travel of a clip that moves the entity is left out" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const from = faceOf(&model, &plays("Stand", 0, true)).?.eyes;
    const to = faceOf(&model, &plays("Recoil", 5, false)).?.eyes;
    var playing = plays("Recoil", 5, false);
    playing.from_clip = plays("Stand", 0, true).clip;
    playing.from_clip_len = "Stand".len;
    playing.fade_over = 0.4;
    playing.fade_elapsed = 0.1;
    const between = faceOf(&model, &playing).?.eyes;
    try expectAt(.{ 0, from[1] + (to[1] - from[1]) * 0.25, from[2] + (to[2] - from[2]) * 0.25 }, between);

    var walks = plays("Lunge", 0.5, true);
    try expect(faceOf(&model, &walks).?.eyes[2] > 1);
    walks.root_motion = true;
    try expectAt(.{ 0, 1.6 + 0.35 * 0.25, 0 }, faceOf(&model, &walks).?.eyes);
}

test "a back bent by hand takes the face down with it, in whatever the clip plays, and it is the one of that pose" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    const half = std.math.pi / 6.0;
    const bent = [_]bone_turns.Turned{.{ .node = @intCast(puppet.at(.spine)), .adds = 1, .weight = 1, .turn = .{ @sin(half), 0, 0, @cos(half) }, .move = .{ 0, 0, 0, 0 } }};
    const upright = faceOf(&model, null).?.eyes;
    const still = face_mod.of(&model, math.identity(), span, null, &bent).?.eyes;
    try expect(still[1] < upright[1] - 0.2 and @abs(still[2]) > 0.3);
    var pose = try Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    try expectAt(.{ upright[0], upright[1], upright[2] }, face_mod.inPose(&model, math.identity(), span, &pose).?.eyes);
    bone_turns.apply(&model, &pose, &bent);
    try expectAt(.{ still[0], still[1], still[2] }, face_mod.inPose(&model, math.identity(), span, &pose).?.eyes);
    // Over a clip too, a bone it does not move or one it does.
    const breathing = face_mod.of(&model, math.identity(), span, &plays("Breathe", 0, true), &bent).?.eyes;
    try expect(breathing[1] < faceOf(&model, &plays("Breathe", 0, true)).?.eyes[1] - 0.2);
}
