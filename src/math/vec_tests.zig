const std = @import("std");
const math = @import("vec.zig");
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

test "vec3 creates correct lanes" {
    const v = math.vec3(1, 2, 3);
    try expect(v[0] == 1.0);
    try expect(v[1] == 2.0);
    try expect(v[2] == 3.0);
    try expect(v[3] == 0.0);
}

test "vec2 creates correct lanes" {
    const v = math.vec2(5, 7);
    try expect(v[0] == 5.0);
    try expect(v[1] == 7.0);
    try expect(v[2] == 0.0);
    try expect(v[3] == 0.0);
}

test "vec4 creates correct lanes" {
    const v = math.vec4(1, 2, 3, 4);
    try expect(v[0] == 1.0);
    try expect(v[1] == 2.0);
    try expect(v[2] == 3.0);
    try expect(v[3] == 4.0);
}

test "accessors x/y/z/w" {
    const v = math.vec4(10, 20, 30, 40);
    try expect(math.x(v) == 10.0);
    try expect(math.y(v) == 20.0);
    try expect(math.z(v) == 30.0);
    try expect(math.w(v) == 40.0);
}

test "vec3_up points positive Y" {
    try expect(math.vec3_up[0] == 0.0);
    try expect(math.vec3_up[1] == 1.0);
    try expect(math.vec3_up[2] == 0.0);
}

test "toRadians converts degrees" {
    try expectApprox(math.toRadians(180.0), std.math.pi, 0.0001);
    try expectApprox(math.toRadians(90.0), std.math.pi / 2.0, 0.0001);
}

test "toDegrees converts radians" {
    try expectApprox(math.toDegrees(std.math.pi), 180.0, 0.0001);
}

test "lerpf interpolates" {
    try expect(math.lerpf(0, 10, 0.5) == 5.0);
    try expect(math.lerpf(0, 10, 0.0) == 0.0);
    try expect(math.lerpf(0, 10, 1.0) == 10.0);
}

test "clampf clamps values" {
    try expect(math.clampf(-1, 0, 1) == 0.0);
    try expect(math.clampf(2, 0, 1) == 1.0);
    try expect(math.clampf(0.5, 0, 1) == 0.5);
}

test "smoothstep edges" {
    try expect(math.smoothstep(0, 1, 0) == 0.0);
    try expect(math.smoothstep(0, 1, 1) == 1.0);
    try expectApprox(math.smoothstep(0, 1, 0.5), 0.5, 0.0001);
}

test "identity matrix is diagonal ones" {
    const m = math.identity();
    try expect(m[0][0] == 1.0);
    try expect(m[1][1] == 1.0);
    try expect(m[2][2] == 1.0);
    try expect(m[3][3] == 1.0);
    try expect(m[0][1] == 0.0);
    try expect(m[1][0] == 0.0);
}

test "matToColMajor keeps zmath rows as GPU columns" {
    const identity = math.matToColMajor(math.identity());
    try expect(identity[0] == 1.0);
    try expect(identity[5] == 1.0);
    try expect(identity[10] == 1.0);
    try expect(identity[15] == 1.0);
    // A translation lives in row 3 for zmath and must land in the GPU's column 3.
    const moved = math.matToColMajor(math.translation(5, 6, 7));
    try expect(moved[12] == 5.0);
    try expect(moved[13] == 6.0);
    try expect(moved[14] == 7.0);
    try expect(moved[15] == 1.0);
}

test "the eye of a camera is its place, and without perspective the way to it" {
    const place = math.vec3(3, 4, 5);
    const view = math.lookToRh(math.vec4(3, 4, 5, 1), math.vec4(0, -0.6, -0.8, 0), math.vec4(0, 1, 0, 0));
    const near = math.eyeOf(math.mul(view, math.perspectiveFovRh(1, 1.5, 0.1, 100)), place);
    try std.testing.expectEqual([4]f32{ 3, 4, 5, 1 }, near);
    const flat = math.eyeOf(math.mul(view, math.orthographicOffCenterRh(-8, 8, 4, -4, 0.1, 100)), place);
    for (flat, [4]f32{ 0, 0.6, 0.8, 0 }) |lane, wanted| try expectApprox(wanted, lane, 1e-6);
}

test "matToBytes produces 64 bytes" {
    const m = math.identity();
    const bytes = math.matToBytes(m);
    try expect(bytes.len == 64);
}
