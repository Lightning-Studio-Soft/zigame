//! The culling maths without a device (`gpu/culling.zig`): boxes through a
//! matrix, the frustum a camera sees, and what the shadow passes still need.
const std = @import("std");
const culling = @import("culling.zig");
const math = @import("../math/vec.zig");

const Box = culling.Box;
const unit = Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };

/// A camera at `eye` looking down -Z with a 60-degree lens, as the renderer builds it.
fn cameraFrustum(eye: math.Vec) culling.Frustum {
    const view = math.lookAtRh(eye, eye + math.vec3(0, 0, -1), math.vec3_up);
    const projection = math.perspectiveFovRh(math.toRadians(60.0), 1.0, 0.1, 100.0);
    return culling.Frustum.fromViewProj(math.mul(view, projection));
}

fn expectBox(expected: Box, actual: Box) !void {
    for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(expected.min[axis], actual.min[axis], 1e-5);
        try std.testing.expectApproxEqAbs(expected.max[axis], actual.max[axis], 1e-5);
    }
}

test "a box through a translation, a scale and a quarter turn is the box of its corners" {
    try expectBox(.{ .min = .{ 2.5, -0.5, -0.5 }, .max = .{ 3.5, 0.5, 0.5 } }, culling.transformBox(unit, math.translation(3, 0, 0)));
    try expectBox(.{ .min = .{ -1, -0.25, -2 }, .max = .{ 1, 0.25, 2 } }, culling.transformBox(unit, math.scaling(2, 0.5, 4)));
    // A long box turned a quarter about Y lies along the other axis.
    const long = Box{ .min = .{ -2, -0.5, -0.5 }, .max = .{ 2, 0.5, 0.5 } };
    try expectBox(.{ .min = .{ -0.5, -0.5, -2 }, .max = .{ 0.5, 0.5, 2 } }, culling.transformBox(long, math.rotationY(std.math.pi / 2.0)));
}

test "a box turned 45 degrees grows to hold every corner, never less" {
    const turned = culling.transformBox(unit, math.rotationY(std.math.pi / 4.0));
    const half_diagonal: f32 = @sqrt(0.5);
    try expectBox(.{ .min = .{ -half_diagonal, -0.5, -half_diagonal }, .max = .{ half_diagonal, 0.5, half_diagonal } }, turned);
}

test "the camera sees what is in front of it and nothing behind, beside or past the far plane" {
    const frustum = cameraFrustum(math.vec3(0, 0, 0));
    const at = struct {
        fn box(x: f32, y: f32, z: f32) Box {
            return culling.transformBox(unit, math.translation(x, y, z));
        }
    };
    try std.testing.expect(frustum.intersects(at.box(0, 0, -5)));
    try std.testing.expect(!frustum.intersects(at.box(0, 0, 5)));
    try std.testing.expect(!frustum.intersects(at.box(30, 0, -5)));
    try std.testing.expect(!frustum.intersects(at.box(0, 0, -150)));
    // Straddling the edge of the view counts as in view: conservative.
    try std.testing.expect(frustum.intersects(at.box(3.2, 0, -5)));
}

test "classify: in view is drawn; a caster out of view the sun reaches is shadow-only; the rest is culled" {
    const frustum = cameraFrustum(math.vec3(0, 0, 0));
    const behind = culling.transformBox(unit, math.translation(0, 0, 8));
    const ahead = culling.transformBox(unit, math.translation(0, 0, -8));
    // A sun volume that holds everything within 20 m of the origin.
    const sun = culling.Frustum.fromViewProj(math.orthographicOffCenterRh(-20, 20, 20, -20, -20, 20));
    const reach = culling.ShadowReach{ .sun = sun };

    try std.testing.expectEqual(culling.Visibility.drawn, culling.classify(ahead, frustum, true, reach));
    try std.testing.expectEqual(culling.Visibility.shadow_only, culling.classify(behind, frustum, true, reach));
    // One that casts no shadow has nothing left to do.
    try std.testing.expectEqual(culling.Visibility.culled, culling.classify(behind, frustum, false, reach));
    // Nothing receives a shadow: culled.
    try std.testing.expectEqual(culling.Visibility.culled, culling.classify(behind, frustum, true, .{}));
    // Past the sun's volume: culled. (`Frustum.fromViewProj` takes the near
    // plane at NDC -1, generous by one depth range for WebGPU's [0, 1] — so
    // "past" here is past 20 + 40 m.)
    const far_behind = culling.transformBox(unit, math.translation(0, 0, 100));
    try std.testing.expectEqual(culling.Visibility.culled, culling.classify(far_behind, frustum, true, reach));
}

test "a point light reaches a caster its sphere touches and no other" {
    const frustum = cameraFrustum(math.vec3(0, 0, 0));
    const spheres = [_]culling.Sphere{.{ .center = .{ 0, 0, 10 }, .radius = 3 }};
    const reach = culling.ShadowReach{ .points = &spheres };
    const near_lamp = culling.transformBox(unit, math.translation(0, 0, 12));
    const past_lamp = culling.transformBox(unit, math.translation(0, 0, 14));
    try std.testing.expectEqual(culling.Visibility.shadow_only, culling.classify(near_lamp, frustum, true, reach));
    try std.testing.expectEqual(culling.Visibility.culled, culling.classify(past_lamp, frustum, true, reach));
}

test "a NaN transform is drawn, never culled" {
    const frustum = cameraFrustum(math.vec3(0, 0, 0));
    const nan = std.math.nan(f32);
    const broken = culling.transformBox(unit, math.translation(nan, 0, 5));
    try std.testing.expectEqual(culling.Visibility.drawn, culling.classify(broken, frustum, false, .{}));
    try std.testing.expect(culling.sphereIntersectsBox(.{ .center = .{ nan, 0, 0 }, .radius = 1 }, unit));
}

test "a mesh's box holds its vertices, and a mesh with none has no box" {
    const Point = struct { px: f32, py: f32, pz: f32 };
    const points = [_]Point{ .{ .px = -1, .py = 0, .pz = 2 }, .{ .px = 3, .py = -2, .pz = 0 }, .{ .px = 0, .py = 5, .pz = 1 } };
    const box = culling.boxOfVertices(@as([]const Point, &points)) orelse return error.NoBox;
    try expectBox(.{ .min = .{ -1, -2, 0 }, .max = .{ 3, 5, 2 } }, box);
    try std.testing.expectEqual(@as(?Box, null), culling.boxOfVertices(@as([]const Point, &.{})));
}

test "a quad's and a billboard's boxes hold every corner" {
    const center = math.vec3(1, 2, 3);
    const quad = culling.quadBox(center, math.vec3(2, 0, 0), math.vec3(0, 1, 0));
    try expectBox(.{ .min = .{ -1, 1, 3 }, .max = .{ 3, 3, 3 } }, quad);
    const ball = culling.billboardBox(center, 3, 4);
    try expectBox(.{ .min = .{ -4, -3, -2 }, .max = .{ 6, 7, 8 } }, ball);
}
