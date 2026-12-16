//! Vertex animation bakes (`vat.zig`, docs/SCALE.md → "Vertex animation"): a
//! baked frame is the skinned pose at that time — against numbers worked out
//! by hand on the walker rig, against the animator's own CPU skinning on the
//! Khronos Fox, and on Afterimage's fighters as a real-world size check.
const std = @import("std");
const vat = @import("vat.zig");
const gltf = @import("gltf.zig");
const anim_fixtures = @import("anim_fixtures.zig");
const animator = @import("../animation/animator.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Within a millimetre on every axis.
const tolerance: f32 = 0.001;

fn expectNear(expected: [3]f32, actual: [3]f32, limit: f32) !void {
    for (expected, actual) |want, got| {
        if (!(@abs(want - got) <= limit)) {
            std.debug.print("expected ({d:.4}, {d:.4}, {d:.4}), baked ({d:.4}, {d:.4}, {d:.4})\n", .{ expected[0], expected[1], expected[2], actual[0], actual[1], actual[2] });
            return error.TestExpectedApproxEqAbs;
        }
    }
}

/// The index of the rest vertex at `point`.
fn vertexAt(baked: *const vat.Vat, point: [3]f32) !u32 {
    for (baked.vertices, 0..) |vertex, index| {
        if (@abs(vertex.px - point[0]) < 1e-5 and @abs(vertex.py - point[1]) < 1e-5 and @abs(vertex.pz - point[2]) < 1e-5) return @intCast(index);
    }
    return error.NoSuchVertex;
}

test "vat: frame counts follow the clip's length and rate" {
    try expectEqual(@as(u32, 30), vat.framesFor(1.0, 30));
    try expectEqual(@as(u32, 15), vat.framesFor(0.5, 30));
    try expectEqual(@as(u32, 1), vat.framesFor(0, 30));
    try expectEqual(@as(u32, vat.max_frames_per_clip), vat.framesFor(1000, 30));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), vat.frameTime(15, 30, 1.0), 1e-6);
}

test "vat: the walker's Walk at half a cycle is the pose worked out by hand, walking in place" {
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    var baked = try vat.bake(allocator, &model, .{});
    defer baked.deinit();
    // Two triangles, one mesh; three clips of 30, 30 and 15 frames.
    try expectEqual(@as(u32, 6), baked.vertexCount());
    try expectEqual(@as(usize, 6), baked.indices.len);
    const walk = baked.clip("Walk").?;
    try expectEqual(@as(u32, 30), walk.frames);
    try expectEqual(@as(u32, 15), baked.clip("Run").?.frames);
    try expectEqual(@as(u32, 75), baked.frame_count);

    // t = 0.5 s: the leg swung 45° back about +X around the hip at (0.1, 0.9,
    // 0); the hips' forward travel (0 → 2 m) taken out, so the torso is at
    // rest. The boot's corners: the ankle 0.9 m down the leg, turned.
    const frame = walk.first + 15;
    const turn = std.math.sqrt1_2;
    const ankle = [3]f32{ 0.1, 0.9 - 0.9 * turn, -0.9 * turn };
    const toe = try vertexAt(&baked, .{ 0, 0, 0 });
    try expectNear(.{ 0, ankle[1], ankle[2] }, baked.position(frame, toe), tolerance);
    const instep = try vertexAt(&baked, .{ 0.1, 0.2, 0 });
    try expectNear(.{ 0.1, ankle[1] + 0.2 * turn, ankle[2] + 0.2 * turn }, baked.position(frame, instep), tolerance);
    // The boot faces +Z at rest; turned 45° about X it faces down-and-forward.
    try expectNear(.{ 0, -turn, turn }, baked.normal(frame, toe), tolerance);
    const hip_corner = try vertexAt(&baked, .{ -0.2, 0.8, 0 });
    try expectNear(.{ -0.2, 0.8, 0 }, baked.position(frame, hip_corner), tolerance);

    // Not in place, the hips' travel stays in: half of 2 m.
    var travelling = try vat.bake(allocator, &model, .{ .in_place = false });
    defer travelling.deinit();
    try expectNear(.{ -0.2, 0.8, 1 }, travelling.position(frame, hip_corner), tolerance);
}

test "vat: every baked frame of the Fox's clips is the animator's skinned pose within 1 mm" {
    var model = try gltf.parse(allocator, @embedFile("fixtures/Fox.glb"), null, null);
    defer model.deinit();
    var baked = try vat.bake(allocator, &model, .{ .in_place = false });
    defer baked.deinit();
    try expect(model.animations.len >= 2);
    var worst: f32 = 0;
    var checked: usize = 0;
    for (baked.clips, model.animations) |entry, *clip| {
        var frame_offset: u32 = 0;
        while (frame_offset < entry.frames) : (frame_offset += 7) {
            const time = vat.frameTime(frame_offset, entry.frames, entry.duration);
            var vertex_at: u32 = 0;
            for (model.primitives) |primitive| {
                const skin_index = primitive.skin orelse {
                    vertex_at += @intCast(primitive.mesh.vertices.len);
                    continue;
                };
                const joints = try animator.evaluateSkin(allocator, &model, clip, &model.skins[skin_index], time);
                defer allocator.free(joints);
                for (primitive.mesh.vertices, primitive.skin_vertices.?, 0..) |vertex, skin, index| {
                    const skinned = animator.skinPosition(skin, joints, math.vec3(vertex.px, vertex.py, vertex.pz));
                    const placed: [4]f32 = math.mul(math.vec4(skinned[0], skinned[1], skinned[2], 1), primitive.transform);
                    const got = baked.position(entry.first + frame_offset, vertex_at + @as(u32, @intCast(index)));
                    for (0..3) |axis| worst = @max(worst, @abs(placed[axis] - got[axis]));
                    checked += 1;
                }
                vertex_at += @intCast(primitive.mesh.vertices.len);
            }
        }
    }
    std.debug.print("vat: Fox, {d} vertices, {d} frames ({d} clips); {d} vertex-frames checked, worst {d:.6} m\n", .{ baked.vertexCount(), baked.frame_count, baked.clips.len, checked, worst });
    try expect(checked > 1000);
    // The Fox is authored in centimetres: 1 mm of the character is 0.1 of a unit.
    try expect(worst <= 0.1);
    try expect(worst <= tolerance * 100);
}

test "vat: every clip keeps the box of its own frames — the swarmling's attack and climb reach past its walk and idle, and the walk and idle's box is the same whatever else is baked" {
    var model = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb"), null, null);
    defer model.deinit();
    const four = [_][]const u8{ "walk", "idle", "attack", "climb" };
    var all = try vat.bake(allocator, &model, .{ .clips = &four });
    defer all.deinit();
    var two = try vat.bake(allocator, &model, .{ .clips = four[0..2] });
    defer two.deinit();
    const walk_idle = all.boxOf(four[0..2]) orelse return error.TestNoBox;
    const everything = all.boxOf(&four) orelse return error.TestNoBox;
    const climb = all.clip("climb").?;
    const attack = all.clip("attack").?;
    std.debug.print("vat: swarmling walking and idling {d:.3} m tall; attacking up to {d:.3}, climbing {d:.3}; every frame {d:.3}\n", .{ walk_idle.max[1] - walk_idle.min[1], attack.bounds_max[1], climb.bounds_max[1], all.bounds_max[1] });
    // Walking and idling fill the box a bake of those two alone fills, to the
    // bit: a crowd scales its unit by that box, so baking the attack and the
    // climb beside them draws the unit no smaller.
    try expectEqual(two.bounds_min, walk_idle.min);
    try expectEqual(two.bounds_max, walk_idle.max);
    // The attack rears up (0.756 m against walking's 0.681) and the climb
    // reaches its front claws over its head (0.735): both past the top a
    // crowd scales by, so they must widen what it culls by.
    try expect(attack.bounds_max[1] > walk_idle.max[1] + 0.05);
    try expect(climb.bounds_max[1] > walk_idle.max[1] + 0.03);
    // Every frame of every clip is in the bake's own box, which is their union.
    try expectEqual(all.bounds_min, everything.min);
    try expectEqual(all.bounds_max, everything.max);
    // A name the bake lacks is skipped; none at all is no box.
    try expect(all.boxOf(&.{"dance"}) == null);
    try expectEqual(walk_idle.max, (all.boxOf(&.{ "walk", "dance", "idle" }) orelse return error.TestNoBox).max);
}

test "vat: Swarmfall's swarmling bakes its two crowd clips small, walking in place, its glow on the vertices that have it" {
    var model = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb"), null, null);
    defer model.deinit();
    // The art pipeline's four clips (walk, idle, attack, climb); this bakes
    // the two every crowd plays.
    try expectEqual(@as(usize, 4), model.animations.len);
    const two = [_][]const u8{ "walk", "idle" };
    var baked = try vat.bake(allocator, &model, .{ .clips = &two });
    defer baked.deinit();
    const triangles = baked.indices.len / 3;
    std.debug.print("vat: swarmling: {d} vertices, {d} triangles, {d} frames, {d:.2} MB of frames, height {d:.3} m\n", .{ baked.vertexCount(), triangles, baked.frame_count, @as(f64, @floatFromInt(baked.frameBytes().len)) / 1e6, baked.bounds_max[1] - baked.bounds_min[1] });
    try expect(triangles <= 800);
    try expect(baked.vertexCount() <= 800);
    try expectEqual(@as(u32, 24), baked.clip("walk").?.frames);
    try expectEqual(@as(u32, 60), baked.clip("idle").?.frames);
    // Its feet on the ground, about as tall as the crowd draws it (0.7 m).
    try expect(@abs(baked.bounds_min[1]) < 0.01);
    try expect(baked.bounds_max[1] - baked.bounds_min[1] > 0.6 and baked.bounds_max[1] - baked.bounds_min[1] < 0.8);
    // Walking in place: half a cycle on, the body has not travelled (the
    // root's 1.17 m a cycle is taken out — the rows move the unit).
    const walk = baked.clip("walk").?;
    var start_z: f32 = 0;
    var half_z: f32 = 0;
    for (0..baked.vertexCount()) |vertex| {
        start_z += baked.position(walk.first, @intCast(vertex))[2];
        half_z += baked.position(walk.first + walk.frames / 2, @intCast(vertex))[2];
    }
    const count: f32 = @floatFromInt(baked.vertexCount());
    try expect(@abs(start_z - half_z) / count < 0.03);
    // The glow rides on some vertices, the shell's orange on others, and the
    // gunmetal on the most.
    var glowing: usize = 0;
    var shell: usize = 0;
    for (0..baked.vertexCount()) |vertex| {
        const worn = baked.look(@intCast(vertex));
        if (worn.emissive[0] > 4) glowing += 1;
        if (worn.emissive[0] == 0 and worn.albedo[0] > worn.albedo[2] * 4) shell += 1;
    }
    try expect(glowing > 20);
    try expect(shell > 20);
    try expect(glowing + shell < baked.vertexCount() / 2);
}

test "vat: a bake knows whether its mesh is closed — every edge between exactly two triangles, split vertices welded — so its shadow can cull back faces" {
    // The swarmling: one manifold piece, split at its four materials.
    var swarmling = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb"), null, null);
    defer swarmling.deinit();
    const two = [_][]const u8{ "walk", "idle" };
    var closed = try vat.bake(allocator, &swarmling, .{ .clips = &two });
    defer closed.deinit();
    try expect(closed.closed);
    // Two loose triangles (the walker's boot and leg) are open.
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    var walker = try gltf.parse(allocator, bytes, null, null);
    defer walker.deinit();
    var open = try vat.bake(allocator, &walker, .{});
    defer open.deinit();
    try expect(!open.closed);
}

test "vat: Afterimage's fighters bake, every clip, within the vertex and frame limits" {
    inline for (.{ "rei", "kai" }) |name| {
        var model = try gltf.parse(allocator, @embedFile("../templates/afterimage/assets/fighters/" ++ name ++ ".glb"), null, null);
        defer model.deinit();
        var baked = try vat.bake(allocator, &model, .{});
        defer baked.deinit();
        std.debug.print("vat: {s}: {d} vertices, {d} triangles, {d} clips, {d} frames, {d:.1} MB of frames\n", .{ name, baked.vertexCount(), baked.indices.len / 3, baked.clips.len, baked.frame_count, @as(f64, @floatFromInt(baked.frameBytes().len)) / 1e6 });
        try expectEqual(model.animations.len, baked.clips.len);
        try expect(baked.frame_count >= baked.clips.len);
        // A fighter stands about 1.7 m tall, feet near the ground.
        try expect(baked.bounds_max[1] - baked.bounds_min[1] > 1.0);
        // A crowd bakes the two clips it plays, a fraction of the size.
        const two = [_][]const u8{ model.animations[0].name, model.animations[1].name };
        var crowd_bake = try vat.bake(allocator, &model, .{ .clips = &two });
        defer crowd_bake.deinit();
        try expectEqual(@as(usize, 2), crowd_bake.clips.len);
        try std.testing.expectEqualStrings(two[1], crowd_bake.clips[1].name);
        std.debug.print("vat: {s}, two clips: {d} frames, {d:.1} MB\n", .{ name, crowd_bake.frame_count, @as(f64, @floatFromInt(crowd_bake.frameBytes().len)) / 1e6 });
    }
}

test "vat: a file of thousands of long clips is refused by its byte count before anything is allocated" {
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    // 4,000 clips of the longest a clip bakes: past the crowd renderer's
    // 128 MB even on six vertices (a stranger's 3 MB glTF did this with
    // 65,536 vertices and asked for 125 GB).
    const original = model.animations;
    const many = try allocator.alloc(@TypeOf(original[0]), 4000);
    defer allocator.free(many);
    for (many) |*clip| {
        clip.* = original[0];
        clip.duration = 1000;
    }
    model.animations = many;
    defer model.animations = original;
    try std.testing.expectError(error.TooManyFrames, vat.bake(allocator, &model, .{}));
}
