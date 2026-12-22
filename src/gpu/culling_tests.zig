//! The culling maths without a device (`gpu/culling.zig`): boxes through a
//! matrix, the frustum a camera sees, and what the shadow passes still need.
const std = @import("std");
const culling = @import("culling.zig");
const math = @import("../math/vec.zig");

const Box = culling.Box;
const unit = Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };

/// A camera at `eye` looking down -Z with a 60-degree lens, as the renderer builds it.
fn cameraMatrix(eye: math.Vec) math.Mat {
    const view = math.lookAtRh(eye, eye + math.vec3(0, 0, -1), math.vec3_up);
    return math.mul(view, math.perspectiveFovRh(math.toRadians(60.0), 1.0, 0.1, 100.0));
}

fn cameraFrustum(eye: math.Vec) culling.Frustum {
    return culling.Frustum.fromViewProj(cameraMatrix(eye));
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
    const reach = culling.ShadowReach{ .lights = &.{.{ .holds = .{ .boxes = &.{sun} } }} };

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
    const reach = culling.ShadowReach{ .lights = &.{.{ .holds = .{ .ball = .{ .center = .{ 0, 0, 10 }, .radius = 3 } } }} };
    const near_lamp = culling.transformBox(unit, math.translation(0, 0, 12));
    const past_lamp = culling.transformBox(unit, math.translation(0, 0, 14));
    try std.testing.expectEqual(culling.Visibility.shadow_only, culling.classify(near_lamp, frustum, true, reach));
    try std.testing.expectEqual(culling.Visibility.culled, culling.classify(past_lamp, frustum, true, reach));
}

test "a caster behind the camera is kept when its shadow comes into view, and left out when it goes away" {
    const sight = culling.Sight.of(cameraMatrix(math.vec3(0, 0, 0)));
    const behind = culling.transformBox(unit, math.translation(0, 4, 20));
    // Under a sun ahead of the camera its shadow falls further back, and under
    // one behind it ahead: 4 m up and 20 m away, only a low sun's reaches the view.
    try std.testing.expect(!culling.castersInto(&sight, .{ 0, 0.3, -1, 0 }, 0.1).intersects(behind));
    try std.testing.expect(culling.castersInto(&sight, .{ 0, 0.3, 1, 0 }, 0.1).intersects(behind));
    try std.testing.expect(!culling.castersInto(&sight, .{ 0, 1, 1, 0 }, 0.1).intersects(culling.transformBox(unit, math.translation(0, 0, 20))));
    // The same for a lamp ahead of the camera, and one behind the caster.
    try std.testing.expect(!culling.castersInto(&sight, .{ 0, 1, -10, 1 }, 0.1).intersects(behind));
    try std.testing.expect(culling.castersInto(&sight, .{ 0, 5, 30, 1 }, 0.1).intersects(behind));
    // How far from a point its shadow is looked up counts.
    const beside = culling.transformBox(unit, math.translation(0, 0, 2));
    try std.testing.expect(!culling.castersInto(&sight, .{ 0, 0.3, -1, 0 }, 1).intersects(beside));
    try std.testing.expect(culling.castersInto(&sight, .{ 0, 0.3, -1, 0 }, 2).intersects(beside));
}

/// Whether the shadow of the point `caster` crosses the view: where it goes from
/// there, away from `light` (a place and 1, or the way to a sun and 0).
fn shadowCrosses(view_proj: math.Mat, caster: math.Vec, light: math.Vec) bool {
    const away = caster * @as(math.Vec, @splat(light[3])) - light;
    const start: [4]f32 = math.mul(math.vec4(caster[0], caster[1], caster[2], 1), view_proj);
    const step: [4]f32 = math.mul(math.vec4(away[0], away[1], away[2], 0), view_proj);
    // What is left of the way inside each plane of clip space, in turn.
    var from: f64 = 0;
    var to: f64 = std.math.inf(f64);
    for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ -1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, -1, 0, 1 }, .{ 0, 0, 1, 0 }, .{ 0, 0, -1, 1 } }) |plane| {
        var at: f64 = 0;
        var grows: f64 = 0;
        for (plane, start, step) |weight, value, change| {
            at += @as(f64, weight) * value;
            grows += @as(f64, weight) * change;
        }
        if (grows > 0) from = @max(from, -at / grows);
        if (grows < 0) to = @min(to, -at / grows);
        if (grows == 0 and at < 0) return false;
    }
    return from <= to;
}

test "what can throw a shadow into a view is what does, for a sun and a lamp anywhere" {
    var prng = std.Random.DefaultPrng.init(0x5aad);
    const random = prng.random();
    const within = struct {
        fn of(source: std.Random, reach: f32) math.Vec {
            return math.vec3(source.float(f32) * 2 - 1, source.float(f32) * 2 - 1, source.float(f32) * 2 - 1) * math.splat3(reach);
        }
    }.of;
    const views = 400;
    const points = 200;
    // By light: how many points do, and for how many that do not it says so.
    var throws = [2]usize{ 0, 0 };
    var left_out = [2]usize{ 0, 0 };
    var close_call: usize = 0;
    for (0..views) |round| {
        const eye = within(random, 30);
        const look = math.lookAtRh(eye, eye + within(random, 1) + math.vec3(0, 0.001, 0.01), math.vec3_up);
        const lens = if (round % 5 == 0) math.orthographicOffCenterRh(-12, 12, 9, -9, 0.1, 80) else math.perspectiveFovRh(0.3 + random.float(f32) * 1.4, 0.5 + random.float(f32) * 2, 0.1, 80);
        const view_proj = math.mul(look, lens);
        const sight = culling.Sight.of(view_proj);
        const sun = math.normalize3(within(random, 1) + math.vec3(0.001, 0, 0));
        // Every other lamp stands in the view itself, or near it.
        const lamp = if (round % 2 == 0) within(random, 40) else eye + within(random, 8);
        for ([_]math.Vec{ sun, lamp + math.vec4(0, 0, 0, 1) }, &throws, &left_out) |light, *does, *out| {
            const exact = culling.castersInto(&sight, light, 0);
            for (0..points) |_| {
                const caster = within(random, 70);
                const crosses = shadowCrosses(view_proj, caster, light);
                const says = exact.intersects(culling.quadBox(caster, math.splat3(0), math.splat3(0)));
                does.* += @intFromBool(crosses);
                out.* += @intFromBool(!says);
                if (crosses == says) continue;
                // Only within a few centimetres of where the volume ends: the sums
                // of this test are rounded too.
                close_call += 1;
                try std.testing.expectEqual(crosses, culling.castersInto(&sight, light, if (crosses) 0.05 else -0.05).intersects(culling.quadBox(caster, math.splat3(0), math.splat3(0))));
            }
        }
    }
    for (throws, left_out) |does, out| try std.testing.expect(does > 5000 and out > 5000);
    try std.testing.expect(close_call < 40);
}

test "a shadow looked up beside a point is still kept, by the box that throws it" {
    var prng = std.Random.DefaultPrng.init(0x3a11);
    const random = prng.random();
    const within = struct {
        fn of(source: std.Random, reach: f32) math.Vec {
            return math.vec3(source.float(f32) * 2 - 1, source.float(f32) * 2 - 1, source.float(f32) * 2 - 1) * math.splat3(reach);
        }
    }.of;
    for (0..400) |_| {
        const eye = within(random, 30);
        const view_proj = math.mul(math.lookAtRh(eye, eye + within(random, 1) + math.vec3(0, 0.001, 0.01), math.vec3_up), math.perspectiveFovRh(0.3 + random.float(f32) * 1.4, 0.5 + random.float(f32) * 2, 0.1, 80));
        const sight = culling.Sight.of(view_proj);
        const back = @import("zmath").inverse(view_proj);
        const sun = math.normalize3(within(random, 1) + math.vec3(0.001, 0, 0));
        const lamp = within(random, 40);
        const margin = random.float(f32) * 2;
        for (0..60) |_| {
            // Somewhere in the picture, and what stands between it and the light.
            const shown = math.mul(math.vec4(random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32), 1), back);
            const place = shown / @as(math.Vec, @splat(shown[3]));
            const under_sun = place + sun * math.splat3(random.float(f32) * 90);
            const under_lamp = lamp + (place - lamp) * math.splat3(random.float(f32));
            for ([_]math.Vec{ under_sun, under_lamp }, [_]math.Vec{ sun, lamp + math.vec4(0, 0, 0, 1) }) |caster, light| {
                const point = caster + math.normalize3(within(random, 1) + math.vec3(0.001, 0, 0)) * math.splat3(margin * 0.99);
                const below = @abs(within(random, 3));
                const above = @abs(within(random, 3));
                const box = Box{ .min = .{ point[0] - below[0], point[1] - below[1], point[2] - below[2] }, .max = .{ point[0] + above[0], point[1] + above[1], point[2] + above[2] } };
                try std.testing.expect(culling.castersInto(&sight, light, margin).intersects(box));
            }
        }
    }
}

test "a view that is broken or has no far side leaves out less, never more" {
    const view_proj = cameraMatrix(math.vec3(3, 2, 1));
    var endless = view_proj;
    // Depth 1 only at infinity: the far plane is gone.
    for (&endless) |*row| row.*[2] = row.*[3];
    endless[3][2] -= 0.1;
    var broken = view_proj;
    broken[1][1] = std.math.nan(f32);
    var prng = std.Random.DefaultPrng.init(0xb0c);
    const random = prng.random();
    const whole = culling.Sight.of(view_proj);
    for (0..2000) |_| {
        const box = culling.transformBox(unit, math.translation(random.float(f32) * 80 - 40, random.float(f32) * 80 - 40, random.float(f32) * 80 - 40));
        for ([_][4]f32{ .{ 0.4, 1, 0.2, 0 }, .{ 5, 9, -7, 1 } }) |light| {
            if (!culling.castersInto(&whole, light, 0.1).intersects(box)) continue;
            for ([_]math.Mat{ endless, broken }) |matrix| try std.testing.expect(culling.castersInto(&.of(matrix), light, 0.1).intersects(box));
        }
    }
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
