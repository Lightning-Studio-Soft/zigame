//! `Pose`: one clip through a pose is bit for bit the old `evaluateLocals`,
//! and blending two poses interpolates in TRS (docs/RENDERING.md →
//! "Animation" → "Blending").
const std = @import("std");
const zm = @import("zmath");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const animator = @import("animator.zig");
const pose_mod = @import("pose.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const testing = std.testing;
const Pose = pose_mod.Pose;
const Mat = math.Mat;
const Vec = math.Vec;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

/// `evaluateLocals` as it was written before poses existed, kept here as the
/// reference the pose path must match bit for bit.
fn referenceLocals(allocator: std.mem.Allocator, model: *const gltf.Model, clip: *const gltf.Animation, time: f32) ![]Mat {
    const count = model.nodes.len;
    const translations = try allocator.alloc(Vec, count);
    defer allocator.free(translations);
    const rotations = try allocator.alloc(math.Quat, count);
    defer allocator.free(rotations);
    const scales = try allocator.alloc(Vec, count);
    defer allocator.free(scales);
    for (model.nodes, 0..) |node, i| {
        translations[i] = node.translation;
        rotations[i] = node.rotation;
        scales[i] = node.scale;
    }
    for (clip.channels) |channel| {
        if (channel.node >= count) continue;
        const sampler = clip.samplers[channel.sampler];
        switch (channel.path) {
            .translation => translations[channel.node] = animator.sampleVec3(sampler, time),
            .rotation => rotations[channel.node] = animator.sampleQuat(sampler, time),
            .scale => scales[channel.node] = animator.sampleVec3(sampler, time),
            .weights => {},
        }
    }
    const locals = try allocator.alloc(Mat, count);
    for (model.nodes, 0..) |node, i| {
        locals[i] = if (node.has_matrix)
            node.matrix
        else
            math.mul(math.scalingV(scales[i]), math.mul(math.quatToMat(rotations[i]), math.translationV(translations[i])));
    }
    return locals;
}

test "one clip through a pose is bit for bit the evaluateLocals of before (Fox, every clip, 9 times)" {
    const allocator = testing.allocator;
    var model = try gltf.parse(allocator, fox_bytes, null, null);
    defer model.deinit();
    for (model.animations) |*clip| {
        for (0..9) |step| {
            const time = clip.duration * @as(f32, @floatFromInt(step)) / 8.0;
            const expected = try referenceLocals(allocator, &model, clip, time);
            defer allocator.free(expected);
            const actual = try animator.evaluateLocals(allocator, &model, clip, time);
            defer allocator.free(actual);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(actual));
        }
    }
}

fn walker(allocator: std.mem.Allocator) !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    return gltf.parse(allocator, bytes, null, null);
}

test "blendToward: 0 leaves the pose, 1 copies the other exactly, 0.5 is halfway in TRS" {
    const allocator = testing.allocator;
    var model = try walker(allocator);
    defer model.deinit();
    var idle = try Pose.initRest(allocator, &model);
    defer idle.deinit(allocator);
    idle.sample(model.findAnimation("Idle").?, 0);
    var walk = try Pose.initRest(allocator, &model);
    defer walk.deinit(allocator);
    walk.sample(model.findAnimation("Walk").?, 1);

    var blended = try Pose.initRest(allocator, &model);
    defer blended.deinit(allocator);
    blended.sample(model.findAnimation("Idle").?, 0);
    blended.blendToward(&walk, 0);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(idle.translations), std.mem.sliceAsBytes(blended.translations));

    blended.blendToward(&walk, 0.5);
    // Hips halfway: z 0 → 2 is 1. The leg 0° → 90° about X is 45° (slerp).
    try testing.expectApproxEqAbs(@as(f32, 1), blended.translations[0][2], 1e-6);
    const half: [4]f32 = blended.rotations[1];
    try testing.expectApproxEqAbs(@sin(std.math.pi / 8.0), half[0], 1e-6);
    try testing.expectApproxEqAbs(@cos(std.math.pi / 8.0), half[3], 1e-6);

    blended.blendToward(&walk, 1);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(walk.rotations), std.mem.sliceAsBytes(blended.rotations));
}

test "blendToward takes the short arc between quaternions of opposite sign" {
    const allocator = testing.allocator;
    var model = try walker(allocator);
    defer model.deinit();
    var one = try Pose.initRest(allocator, &model);
    defer one.deinit(allocator);
    var other = try Pose.initRest(allocator, &model);
    defer other.deinit(allocator);
    // The same rotation written with the opposite sign: blending must not
    // swing the long way round through 180°.
    other.rotations[1] = -one.rotations[1];
    one.blendToward(&other, 0.5);
    const got: [4]f32 = zm.normalize4(one.rotations[1]);
    try testing.expectApproxEqAbs(@as(f32, 1), @abs(got[3]), 1e-5);
}
