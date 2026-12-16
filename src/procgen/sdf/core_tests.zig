const std = @import("std");
const testing = std.testing;
const sdf = @import("core.zig");
const SdfVolume = sdf.SdfVolume;
const Bounds = sdf.Bounds;
const Shape = sdf.Shape;
const CsgOp = sdf.CsgOp;
const Modifier = sdf.Modifier;
const SdfNode = sdf.SdfNode;
const SdfScene = sdf.SdfScene;
const Generator = sdf.Generator;
const GeneratorParams = sdf.GeneratorParams;
const SceneBasedGenerator = sdf.SceneBasedGenerator;
const applyCsg = sdf.applyCsg;

// ─── Shape Tests ────────────────────────────────────────────────────────────

test "ShapeSphere distance at center is negative radius" {
    const sphere = Shape{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 5.0 } };
    try testing.expectApproxEqAbs(@as(f32, -5.0), sphere.distance(.{ 0, 0, 0 }), 0.001);
}

test "ShapeSphere distance at surface is zero" {
    const sphere = Shape{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 5.0 } };
    try testing.expectApproxEqAbs(@as(f32, 0.0), sphere.distance(.{ 5, 0, 0 }), 0.001);
}

test "ShapeSphere distance outside is positive" {
    const sphere = Shape{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 5.0 } };
    try testing.expectApproxEqAbs(@as(f32, 5.0), sphere.distance(.{ 10, 0, 0 }), 0.001);
}

test "ShapeSphere offset center" {
    const sphere = Shape{ .sphere = .{ .center = .{ 3, 0, 0 }, .radius = 2.0 } };
    try testing.expectApproxEqAbs(@as(f32, -2.0), sphere.distance(.{ 3, 0, 0 }), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), sphere.distance(.{ 5, 0, 0 }), 0.001);
}

test "ShapePlane distance above is positive" {
    const plane = Shape{ .plane = .{ .point = .{ 0, 0, 0 }, .normal = .{ 0, 1, 0 } } };
    try testing.expectApproxEqAbs(@as(f32, 3.0), plane.distance(.{ 0, 3, 0 }), 0.001);
}

test "ShapePlane distance below is negative" {
    const plane = Shape{ .plane = .{ .point = .{ 0, 0, 0 }, .normal = .{ 0, 1, 0 } } };
    try testing.expectApproxEqAbs(@as(f32, -2.0), plane.distance(.{ 0, -2, 0 }), 0.001);
}

test "ShapeBox distance inside is negative" {
    const box = Shape{ .box = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 2, 2, 2 } } };
    const d = box.distance(.{ 0, 0, 0 });
    try testing.expect(d < 0);
}

test "ShapeBox distance on face is zero" {
    const box = Shape{ .box = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 2, 2, 2 } } };
    try testing.expectApproxEqAbs(@as(f32, 0.0), box.distance(.{ 2, 0, 0 }), 0.001);
}

test "ShapeBox distance outside is positive" {
    const box = Shape{ .box = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 2, 2, 2 } } };
    try testing.expectApproxEqAbs(@as(f32, 1.0), box.distance(.{ 3, 0, 0 }), 0.001);
}

test "ShapeCylinder distance at center is negative" {
    const cyl = Shape{ .cylinder = .{ .center = .{ 0, 0, 0 }, .radius = 2.0, .height = 4.0 } };
    const d = cyl.distance(.{ 0, 0, 0 });
    try testing.expect(d < 0);
}

test "ShapeTorus distance at ring center is zero" {
    const torus = Shape{ .torus = .{ .center = .{ 0, 0, 0 }, .major_radius = 3.0, .minor_radius = 1.0 } };
    // On the torus ring (3,0,0) should be at the tube center → distance = -minor_radius
    try testing.expectApproxEqAbs(@as(f32, -1.0), torus.distance(.{ 3, 0, 0 }), 0.001);
}

test "ShapeInfinitePlane distance" {
    const plane = Shape{ .infinite_plane = .{ .height = 5.0 } };
    try testing.expectApproxEqAbs(@as(f32, -3.0), plane.distance(.{ 99, 2, -50 }), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 5.0), plane.distance(.{ 0, 10, 0 }), 0.001);
}

test "ShapeCapsule distance at midpoint" {
    const cap = Shape{ .capsule = .{ .a = .{ 0, 0, 0 }, .b = .{ 0, 4, 0 }, .radius = 1.0 } };
    // Point on capsule surface at midpoint
    try testing.expectApproxEqAbs(@as(f32, 0.0), cap.distance(.{ 1, 2, 0 }), 0.001);
    // Inside
    try testing.expect(cap.distance(.{ 0, 2, 0 }) < 0);
}

// ─── CSG Operation Tests ────────────────────────────────────────────────────

test "CSG union takes minimum" {
    try testing.expectApproxEqAbs(@as(f32, -2.0), applyCsg(.union_op, -2.0, 3.0, 0.0), 0.001);
    try testing.expectApproxEqAbs(@as(f32, -5.0), applyCsg(.union_op, 1.0, -5.0, 0.0), 0.001);
}

test "CSG subtract carves" {
    // subtract(solid, carver) = max(d1, -d2)
    // d1=-2 (inside A), d2=-1 (inside B) → max(-2, 1) = 1 (carved out)
    try testing.expectApproxEqAbs(@as(f32, 1.0), applyCsg(.subtract, -2.0, -1.0, 0.0), 0.001);
    // d1=-2 (inside A), d2=3 (outside B) → max(-2, -3) = -2 (not carved)
    try testing.expectApproxEqAbs(@as(f32, -2.0), applyCsg(.subtract, -2.0, 3.0, 0.0), 0.001);
}

test "CSG intersect takes maximum" {
    try testing.expectApproxEqAbs(@as(f32, 3.0), applyCsg(.intersect, -2.0, 3.0, 0.0), 0.001);
    try testing.expectApproxEqAbs(@as(f32, -1.0), applyCsg(.intersect, -2.0, -1.0, 0.0), 0.001);
}

test "CSG smooth union blends" {
    // Smooth union should be less than or equal to min
    const hard = applyCsg(.union_op, 1.0, 1.0, 0.0);
    const smooth = applyCsg(.smooth_union, 1.0, 1.0, 2.0);
    try testing.expect(smooth <= hard);
}

// ─── Modifier Tests ─────────────────────────────────────────────────────────

test "UniformScale modifies point" {
    const mod = Modifier{ .uniform_scale = .{ .factor = 2.0 } };
    const result = mod.apply(.{ 4, 6, 8 }, 0);
    try testing.expectApproxEqAbs(@as(f32, 2.0), result.point[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), result.point[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 4.0), result.point[2], 0.001);
}

test "Round modifier gives negative offset" {
    const mod = Modifier{ .round = .{ .radius = 0.5 } };
    const result = mod.apply(.{ 1, 2, 3 }, 0);
    try testing.expectApproxEqAbs(@as(f32, -0.5), result.distance_offset, 0.001);
    // Point unchanged
    try testing.expectApproxEqAbs(@as(f32, 1.0), result.point[0], 0.001);
}

test "Shell modifier sets abs flag" {
    const mod = Modifier{ .shell = .{ .thickness = 0.2 } };
    const result = mod.apply(.{ 0, 0, 0 }, 0);
    try testing.expect(result.abs_distance);
    try testing.expectApproxEqAbs(@as(f32, 0.2), result.shell_thickness, 0.001);
}

test "Repeat modifier wraps coordinates" {
    const mod = Modifier{ .repeat = .{ .spacing = .{ 10, 10, 10 } } };
    // Point at 15 should wrap to 5 offset → within [-5, 5]
    const result = mod.apply(.{ 15, 0, 0 }, 0);
    try testing.expect(@abs(result.point[0]) <= 5.0);
}

test "TwistY at y=0 does not twist" {
    const mod = Modifier{ .twist_y = .{ .strength = 1.0 } };
    const result = mod.apply(.{ 3, 0, 0 }, 0);
    // At y=0, angle=0, so cos=1, sin=0 → point unchanged
    try testing.expectApproxEqAbs(@as(f32, 3.0), result.point[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), result.point[2], 0.001);
}

// ─── SdfNode Tests ──────────────────────────────────────────────────────────

test "SdfNode fromShape evaluates correctly" {
    const node = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 3.0 } });
    try testing.expectApproxEqAbs(@as(f32, -3.0), node.evaluate(.{ 0, 0, 0 }), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), node.evaluate(.{ 3, 0, 0 }), 0.001);
}

test "SdfNode combine union" {
    const a = SdfNode.fromShape(.{ .sphere = .{ .center = .{ -2, 0, 0 }, .radius = 2.0 } });
    const b = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 2, 0, 0 }, .radius = 2.0 } });
    const combined = SdfNode.combine(.union_op, &a, &b);
    // At origin, both spheres contribute — union takes min
    const dist = combined.evaluate(.{ 0, 0, 0 });
    try testing.expect(dist <= 0.0); // inside at least one sphere
}

test "SdfNode combine subtract" {
    const a = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 5.0 } });
    const b = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 3.0 } });
    const subtracted = SdfNode.combine(.subtract, &a, &b);
    // Center should be carved out (positive because B is subtracted)
    const dist = subtracted.evaluate(.{ 0, 0, 0 });
    try testing.expect(dist > 0);
    // Edge of large sphere should still be solid
    const edge_dist = subtracted.evaluate(.{ 4, 0, 0 });
    try testing.expect(edge_dist < 0);
}

test "SdfNode disabled returns max float" {
    var node = SdfNode.fromShape(.{ .sphere = .{ .radius = 5.0 } });
    node.enabled = false;
    try testing.expect(node.evaluate(.{ 0, 0, 0 }) == std.math.floatMax(f32));
}

test "SdfNode with modifier" {
    var node = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 5.0 } });
    _ = node.addModifier(.{ .round = .{ .radius = 1.0 } });
    // Round subtracts 1.0 from distance → center becomes -5 - 1 = -6
    try testing.expectApproxEqAbs(@as(f32, -6.0), node.evaluate(.{ 0, 0, 0 }), 0.001);
}

// ─── SdfScene Tests ─────────────────────────────────────────────────────────

test "SdfScene evaluate produces volume" {
    const node = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 4.0 } });
    const scene = SdfScene.init(&node);
    const bounds = Bounds.cube(.{ 0, 0, 0 }, 6.0);
    var volume = try scene.evaluate(testing.allocator, bounds, 8);
    defer volume.deinit();

    try testing.expectEqual(@as(u32, 8), volume.resolution);
    // Center voxel should be inside (negative)
    const center_dist = volume.get(4, 4, 4);
    try testing.expect(center_dist != null);
    try testing.expect(center_dist.? < 0);
}

test "SdfScene volume worldPos" {
    const node = SdfNode.fromShape(.{ .sphere = .{ .radius = 1.0 } });
    const scene = SdfScene.init(&node);
    const bounds = Bounds{ .min = .{ -5, -5, -5 }, .max = .{ 5, 5, 5 } };
    var volume = try scene.evaluate(testing.allocator, bounds, 16);
    defer volume.deinit();

    const pos = volume.worldPos(0, 0, 0);
    try testing.expectApproxEqAbs(@as(f32, -5.0), pos[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -5.0), pos[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -5.0), pos[2], 0.001);
}

// ─── Bounds Tests ───────────────────────────────────────────────────────────

test "Bounds size" {
    const b = Bounds{ .min = .{ -3, -2, -1 }, .max = .{ 3, 2, 1 } };
    const s = b.size();
    try testing.expectApproxEqAbs(@as(f32, 6.0), s[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 4.0), s[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2.0), s[2], 0.001);
}

test "Bounds cube" {
    const b = Bounds.cube(.{ 1, 2, 3 }, 5.0);
    try testing.expectApproxEqAbs(@as(f32, -4.0), b.min[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 6.0), b.max[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -3.0), b.min[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 7.0), b.max[1], 0.001);
}

// ─── Generator Interface Tests ──────────────────────────────────────────────

test "SceneBasedGenerator produces valid volume" {
    const node = SdfNode.fromShape(.{ .sphere = .{ .center = .{ 0, 0, 0 }, .radius = 3.0 } });
    const gen_obj = SceneBasedGenerator.init(&node);
    const gen = gen_obj.generator();

    const params = GeneratorParams{
        .bounds = Bounds.cube(.{ 0, 0, 0 }, 5.0),
        .resolution = 8,
    };

    var volume = try gen.generate(testing.allocator, params);
    defer volume.deinit();

    try testing.expectEqual(@as(u32, 8), volume.resolution);
    // Center should be inside
    const center = volume.get(4, 4, 4);
    try testing.expect(center != null);
    try testing.expect(center.? < 0);
}

test "Generator.from creates valid trait object" {
    const TestGen = struct {
        value: f32,
        pub fn generate(self: *const @This(), allocator: std.mem.Allocator, params: GeneratorParams) !SdfVolume {
            const res = params.resolution;
            const total = @as(usize, res) * res * res;
            const distances = try allocator.alloc(f32, total);
            @memset(distances, self.value);
            const vol_size = params.bounds.size();
            return SdfVolume{
                .distances = distances,
                .resolution = res,
                .cell_size = vol_size[0] / @as(f32, @floatFromInt(res - 1)),
                .origin = params.bounds.min,
                .allocator = allocator,
            };
        }
    };

    const test_gen = TestGen{ .value = -1.0 };
    const gen = Generator.from(TestGen, &test_gen);

    const params = GeneratorParams{
        .bounds = Bounds.cube(.{ 0, 0, 0 }, 10.0),
        .resolution = 4,
    };
    var volume = try gen.generate(testing.allocator, params);
    defer volume.deinit();

    // All distances should be -1.0
    try testing.expectApproxEqAbs(@as(f32, -1.0), volume.get(0, 0, 0).?, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -1.0), volume.get(3, 3, 3).?, 0.001);
}
