const std = @import("std");
const math = @import("vec.zig");
const Transform = @import("transform.zig").Transform;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

test "Transform.ident is at origin with no rotation and unit scale" {
    const t = Transform.ident;
    try expect(t.position[0] == 0.0);
    try expect(t.position[1] == 0.0);
    try expect(t.position[2] == 0.0);
    try expect(t.scale[0] == 1.0);
    try expect(t.scale[1] == 1.0);
    try expect(t.scale[2] == 1.0);
    // Identity quaternion: (0,0,0,1)
    try expect(t.rotation[3] == 1.0);
}

test "Transform.translate moves position" {
    const t = Transform.ident.translate(math.vec3(1, 2, 3));
    try expect(t.position[0] == 1.0);
    try expect(t.position[1] == 2.0);
    try expect(t.position[2] == 3.0);
}

test "Transform.withScale sets uniform scale" {
    const t = Transform.ident.withScale(3.0);
    try expect(t.scale[0] == 3.0);
    try expect(t.scale[1] == 3.0);
    try expect(t.scale[2] == 3.0);
}

test "Transform.toMat4 identity produces identity matrix" {
    const m = Transform.ident.toMat4();
    try expectApprox(m[0][0], 1.0, 0.0001);
    try expectApprox(m[1][1], 1.0, 0.0001);
    try expectApprox(m[2][2], 1.0, 0.0001);
    try expectApprox(m[3][3], 1.0, 0.0001);
    try expectApprox(m[0][1], 0.0, 0.0001);
}

test "Transform.toMat4 translation appears in last row" {
    // zmath row-major: translation is row 3 (index 3)
    const t = Transform.ident.translate(math.vec3(5, 6, 7));
    const m = t.toMat4();
    try expectApprox(m[3][0], 5.0, 0.0001);
    try expectApprox(m[3][1], 6.0, 0.0001);
    try expectApprox(m[3][2], 7.0, 0.0001);
}

test "Transform.forward returns -Z for identity rotation" {
    const t = Transform.ident;
    const fwd = t.forward();
    try expectApprox(fwd[0], 0.0, 0.0001);
    try expectApprox(fwd[1], 0.0, 0.0001);
    try expectApprox(fwd[2], -1.0, 0.0001);
}

test "Transform.up returns +Y for identity rotation" {
    const t = Transform.ident;
    const u = t.up();
    try expectApprox(u[0], 0.0, 0.0001);
    try expectApprox(u[1], 1.0, 0.0001);
    try expectApprox(u[2], 0.0, 0.0001);
}

test "Transform.right returns +X for identity rotation" {
    const t = Transform.ident;
    const r = t.right();
    try expectApprox(r[0], 1.0, 0.0001);
    try expectApprox(r[1], 0.0, 0.0001);
    try expectApprox(r[2], 0.0, 0.0001);
}
