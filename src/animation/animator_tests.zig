//! Numeric proof for skinned-animation evaluation (docs/RENDERING.md →
//! "Animation"). The two fixtures are Khronos sample models
//! (`src/assets/fixtures/`, attribution + licence in docs/RENDERING.md).
//!
//! Ground-truth numbers (RiggedSimple's rotation keyframes) were extracted
//! independently with a small Python glTF reader during the spike that
//! produced this module (not derived from this Zig code), so a match here is
//! a real cross-check, not a tautology.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const animator = @import("animator.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;

const rigged_simple_bytes = @embedFile("../assets/fixtures/RiggedSimple.glb");
const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

fn loadFixture(allocator: std.mem.Allocator, bytes: []const u8) !gltf.Model {
    var diag: gltf.Diag = .{};
    return gltf.parse(allocator, bytes, null, &diag) catch |err| {
        std.debug.print("parse failed: {s}\n", .{diag.message()});
        return err;
    };
}

// ─── §1: model facts ────────────────────────────────────────────────────────

test "RiggedSimple.glb: skin/joint/animation counts match the file" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 5), model.nodes.len);
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqual(@as(usize, 2), model.skins[0].joints.len);
    try testing.expectEqual(@as(u32, 3), model.skins[0].joints[0]); // "Bone"
    try testing.expectEqual(@as(u32, 4), model.skins[0].joints[1]); // "Bone.001"
    try testing.expectEqual(@as(usize, 1), model.animations.len);
    try testing.expectEqual(@as(usize, 3), model.animations[0].channels.len); // T, R, S
    try testing.expectEqual(@as(usize, 1), model.primitives.len);
    try testing.expect(model.primitives[0].skin != null);
    try testing.expect(model.isSkinned());

    // Skinned primitives draw at identity (see gltf.zig's Primitive.transform
    // doc comment) — the joint matrices already carry the full placement.
    const identity = math.identity();
    for (0..4) |row| try testing.expect(@reduce(.And, model.primitives[0].transform[row] == identity[row]));
}

test "Fox.glb: skin/joint/animation counts match the file" {
    var model = try loadFixture(testing.allocator, fox_bytes);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 26), model.nodes.len);
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqual(@as(usize, 24), model.skins[0].joints.len);
    try testing.expectEqual(@as(usize, 3), model.animations.len);
    try testing.expect(model.findAnimation("Survey") != null);
    try testing.expect(model.findAnimation("Walk") != null);
    try testing.expect(model.findAnimation("Run") != null);
    try testing.expectApproxEqAbs(@as(f32, 0.708333), model.findAnimation("Walk").?.duration, 0.001);
}

// ─── JOINTS_0 / WEIGHTS_0 parsing ───────────────────────────────────────────

test "RiggedSimple.glb: JOINTS_0/WEIGHTS_0 decode to the file's values" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const sv = model.primitives[0].skin_vertices.?;
    try testing.expectEqual(@as(usize, 160), sv.len);

    // vertex 0 and 1: fully bound to skin-local joint 0 ("Bone").
    try testing.expectEqual(@as(u16, 0), sv[0].joints[0]);
    try testing.expectApproxEqAbs(@as(f32, 1.0), sv[0].weights[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), sv[0].weights[1], 1e-6);

    // vertex 2: blended 0.7386/0.2614 across skin-local joints 0 and 1 —
    // JOINTS_0 is [0, 1, 0, 0], i.e. skin-local indices, NOT node indices
    // (node indices for these joints are 3 and 4).
    try testing.expectEqual(@as(u16, 0), sv[2].joints[0]);
    try testing.expectEqual(@as(u16, 1), sv[2].joints[1]);
    try testing.expectApproxEqAbs(@as(f32, 0.7386), sv[2].weights[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.2614), sv[2].weights[1], 0.001);

    // Every weight row sums to 1 after the loader's renormalisation.
    for (sv) |v| {
        const sum = v.weights[0] + v.weights[1] + v.weights[2] + v.weights[3];
        try testing.expectApproxEqAbs(@as(f32, 1.0), sum, 1e-5);
    }
}

test "Fox.glb: JOINTS_0 indices stay within the skin's joint count" {
    var model = try loadFixture(testing.allocator, fox_bytes);
    defer model.deinit();

    const sv = model.primitives[0].skin_vertices.?;
    try testing.expectEqual(@as(usize, 1728), sv.len);
    const joint_count: u16 = @intCast(model.skins[0].joints.len); // 24
    for (sv) |v| {
        for (v.joints) |j| try testing.expect(j < joint_count);
    }
}

// ─── §2: animator numbers ───────────────────────────────────────────────────

test "RiggedSimple.glb: rotation sampled exactly at a keyframe matches the file" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const clip = &model.animations[0];
    var sampler: ?gltf.Sampler = null;
    for (clip.channels) |channel| {
        if (channel.path == .rotation) sampler = clip.samplers[channel.sampler];
    }
    const rot_sampler = sampler.?;

    // Keyframe 24 (0-indexed): t = 25/24 s ≈ 1.041667s, exactly the clip's
    // reported midpoint (duration 2.08333 / 2). Ground truth:
    // v[24] = [0.29534, 0.000277, -0.000086, -0.955392].
    const t = rot_sampler.times[24];
    try testing.expectApproxEqAbs(@as(f32, 1.041667), t, 0.0001);

    const q = animator.sampleQuat(rot_sampler, t);
    try testing.expectApproxEqAbs(@as(f32, 0.29534), q[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.000277), q[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -0.000086), q[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -0.955392), q[3], 1e-4);
}

test "RiggedSimple.glb: sampling the clip midpoint by duration/2 lands on the same rotation" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const clip = &model.animations[0];
    var sampler: ?gltf.Sampler = null;
    for (clip.channels) |channel| {
        if (channel.path == .rotation) sampler = clip.samplers[channel.sampler];
    }
    const q = animator.sampleQuat(sampler.?, clip.duration / 2.0);
    // Looser tolerance than the exact-keyframe test above: duration/2 is not
    // bit-identical to times[24] (both are f32 roundings of 25/24), so this
    // may land a hair off the keyframe and interpolate a whisker toward its
    // neighbour — still tight against a fast-moving channel (~0.29 rad/s of
    // quaternion-x change between adjacent keys here).
    try testing.expectApproxEqAbs(@as(f32, 0.29534), q[0], 0.002);
    try testing.expectApproxEqAbs(@as(f32, -0.955392), q[3], 0.002);
}

test "RiggedSimple.glb: t=0 rotation clamps to the first keyframe (glTF: no extrapolation)" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const clip = &model.animations[0];
    var sampler: ?gltf.Sampler = null;
    for (clip.channels) |channel| {
        if (channel.path == .rotation) sampler = clip.samplers[channel.sampler];
    }
    // The file's first keyframe is at t=0.04167s, not t=0 — sampling at t=0
    // must clamp to it rather than reading garbage before the array.
    const q = animator.sampleQuat(sampler.?, 0.0);
    try testing.expectApproxEqAbs(@as(f32, -0.0), q[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.00029), q[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -1.0), q[3], 1e-4);
}

test "Fox.glb Walk: t=0 and t=0.5 poses differ" {
    var model = try loadFixture(testing.allocator, fox_bytes);
    defer model.deinit();

    const clip = model.findAnimation("Walk").?;

    const locals0 = try animator.evaluateLocals(testing.allocator, &model, clip, 0.0);
    defer testing.allocator.free(locals0);
    const locals1 = try animator.evaluateLocals(testing.allocator, &model, clip, 0.5);
    defer testing.allocator.free(locals1);

    var max_diff: f32 = 0;
    for (locals0, locals1) |a, b| {
        for (0..4) |row| {
            const d = @abs(a[row] - b[row]);
            max_diff = @max(max_diff, @reduce(.Max, d));
        }
    }
    // The hip alone moves ~1.1 units (translation channel); 0.05 is a
    // conservative floor well above interpolation/float noise.
    try testing.expect(max_diff > 0.05);

    const world0 = try animator.worldMatrices(testing.allocator, &model, locals0);
    defer testing.allocator.free(world0);
    const world1 = try animator.worldMatrices(testing.allocator, &model, locals1);
    defer testing.allocator.free(world1);
    const joints0 = try animator.jointMatrices(testing.allocator, &model.skins[0], world0);
    defer testing.allocator.free(joints0);
    const joints1 = try animator.jointMatrices(testing.allocator, &model.skins[0], world1);
    defer testing.allocator.free(joints1);

    var joint_max_diff: f32 = 0;
    for (joints0, joints1) |a, b| {
        for (0..4) |row| joint_max_diff = @max(joint_max_diff, @reduce(.Max, @abs(a[row] - b[row])));
    }
    try testing.expect(joint_max_diff > 0.05);
}

test "RiggedSimple.glb: FIXTURE QUIRK — its Z_UP root is in no inverse bind matrix, so the loader stands the vertices up" {
    // RiggedSimple.glb (generator "COLLADA2GLTF") wraps the scene in a
    // synthetic "Z_UP" root node, but its `inverseBindMatrices` were baked
    // relative to "Armature", below that root. So as the file has them,
    // mul(inverse_bind[j], world[joint_j]) is not identity for a joint that
    // was never animated: it is exactly the Z_UP matrix, a quarter turn
    // swapping Y and Z. The formula is right (it walks each joint's REAL
    // ancestor chain, as the spec requires), and an `Animator` drew the tube
    // standing while the same model with none lay on its side.
    //
    // The loader now takes that residual out of the matrices and puts it in
    // the vertices (`gltf.zig`, `Loader.restSkins`), so the two agree.
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const clip = &model.animations[0];
    const locals = try animator.evaluateLocals(testing.allocator, &model, clip, 0.0);
    defer testing.allocator.free(locals);
    const world = try animator.worldMatrices(testing.allocator, &model, locals);
    defer testing.allocator.free(world);
    const skin = &model.skins[0];
    // Skin-local joint 0 = node 3 ("Bone"), never targeted by any channel.
    const residual = math.mul(skin.inverse_bind[0], world[skin.joints[0]]);
    const identity = math.identity();
    for (0..4) |row| {
        const identity_row: [4]f32 = identity[row];
        const residual_row: [4]f32 = residual[row];
        for (0..4) |col| try testing.expectApproxEqAbs(identity_row[col], residual_row[col], 0.001);
    }

    // Standing: the tube's length is along Y with no `Animator`, and the root
    // the file wraps it in is still the node it was.
    const box = model.bounds().?;
    try testing.expect(box.max[1] - box.min[1] > 2 * (box.max[2] - box.min[2]));
    const root_row: [4]f32 = model.nodes[0].matrix[1];
    try testing.expectApproxEqAbs(@as(f32, -1), root_row[2], 0.001);
}

// ─── §3: CPU skinning gate ──────────────────────────────────────────────────

test "RiggedSimple.glb: CPU-skinned bounding box changes between t=0 and the clip midpoint" {
    var model = try loadFixture(testing.allocator, rigged_simple_bytes);
    defer model.deinit();

    const clip = &model.animations[0];
    const skin = &model.skins[0];
    const primitive = &model.primitives[0];
    const skin_vertices = primitive.skin_vertices.?;
    try testing.expectEqual(primitive.mesh.vertices.len, skin_vertices.len);

    const BBox = struct {
        min: math.Vec,
        max: math.Vec,

        fn of(mesh_vertices: anytype, verts: []const gltf.SkinVertex, joints: []const math.Mat) @This() {
            var min = math.vec3(std.math.inf(f32), std.math.inf(f32), std.math.inf(f32));
            var max = math.vec3(-std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32));
            for (mesh_vertices, verts) |vertex, sv| {
                const rest = math.vec3(vertex.px, vertex.py, vertex.pz);
                const skinned = animator.skinPosition(sv, joints, rest);
                min = @min(min, skinned);
                max = @max(max, skinned);
            }
            return .{ .min = min, .max = max };
        }
    };

    const joints0 = try animator.evaluateSkin(testing.allocator, &model, clip, skin, 0.0);
    defer testing.allocator.free(joints0);
    const bbox0 = BBox.of(primitive.mesh.vertices, skin_vertices, joints0);

    const joints_mid = try animator.evaluateSkin(testing.allocator, &model, clip, skin, clip.duration / 2.0);
    defer testing.allocator.free(joints_mid);
    const bbox_mid = BBox.of(primitive.mesh.vertices, skin_vertices, joints_mid);

    // The CPU-skinned bounding box must change between t=0 and the clip
    // midpoint. Bone.001 bends ~34° at the midpoint (quaternion x ≈ 0.295 →
    // angle = 2·asin(0.295) ≈ 34.3°), so some extent must grow measurably.
    const dx = @abs(bbox_mid.max[0] - bbox0.max[0]) + @abs(bbox_mid.min[0] - bbox0.min[0]);
    const dy = @abs(bbox_mid.max[1] - bbox0.max[1]) + @abs(bbox_mid.min[1] - bbox0.min[1]);
    const dz = @abs(bbox_mid.max[2] - bbox0.max[2]) + @abs(bbox_mid.min[2] - bbox0.min[2]);
    try testing.expect(dx + dy + dz > 0.05);

    // Sanity check the rest-pose bbox is the right SIZE (mesh-local bbox is
    // X/Y in [-1,1], Z in [-4.575,4.575]). It is not on the same AXIS any
    // more: the previous test proved this file's joint globals carry the
    // "Z_UP" root's Y/Z swap, which the spec-correct skinning formula
    // faithfully reproduces in world space — the long axis (~9.15 units)
    // comes out on Y here, not Z. Checking total span rather than a specific
    // axis keeps this test honest about that without re-deriving which axis
    // by hand.
    const span = @reduce(.Max, bbox0.max - bbox0.min);
    try testing.expect(span > 8.5 and span < 9.5);
}
