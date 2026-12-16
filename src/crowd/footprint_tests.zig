const std = @import("std");
const footprint = @import("footprint.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Footprint = footprint.Footprint;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const identity = math.vec4(0, 0, 0, 1);

test "a box's footprint: inside, the distance to its edge and to its corner" {
    const collider = components.Collider{ .shape = .box, .size = math.vec3(2, 1, 1) };
    const shape = Footprint.of(&collider, math.vec3(10, 1, 0), identity, math.vec3(1, 1, 1)).?;
    try expect(shape.contains(10, 0));
    try expect(shape.contains(11.9, 0.9));
    try expect(!shape.contains(12.1, 0));
    try expectEqual(@as(f32, 0), shape.distanceTo(10.5, 0.5));
    try expectApprox(@as(f32, 3), shape.distanceTo(15, 0), 1e-6);
    try expectApprox(@as(f32, 2), shape.distanceTo(10, -3), 1e-6);
    // Past the corner: the diagonal to it.
    try expectApprox(@as(f32, 5), shape.distanceTo(15, 5), 1e-5);
    try expectEqual(@as(f32, 0), shape.bottom());
    try expectEqual(@as(f32, 2), shape.top());
    const box = shape.bounds();
    try expect(box[0] <= 8 and box[2] >= 12 and box[1] <= -1 and box[3] >= 1);
}

test "a turned box, a scaled sphere and the shapes with no footprint" {
    const turned = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0);
    const long = components.Collider{ .shape = .box, .size = math.vec3(4, 1, 0.5) };
    const wall = Footprint.of(&long, math.vec3(0, 1, 0), turned, math.vec3(1, 1, 1)).?;
    // Its length now runs along Z.
    try expect(wall.contains(0, 3.5));
    try expect(!wall.contains(3.5, 0));
    try expectApprox(@as(f32, 1.5), wall.distanceTo(2, 0), 1e-5);

    const ball = components.Collider{ .shape = .sphere, .radius = 1, .scaled = true };
    const round = Footprint.of(&ball, math.vec3(0, 0, 0), identity, math.vec3(3, 1, 2)).?;
    try expect(round.round);
    try expect(round.contains(2.9, 0));
    try expectApprox(@as(f32, 2), round.distanceTo(0, 5), 1e-6);

    for ([_]components.Collider{ .{ .shape = .plane }, .{ .shape = .mesh }, .{ .shape = .convex } }) |flat| {
        try expect(Footprint.of(&flat, math.vec3(0, 0, 0), identity, math.vec3(1, 1, 1)) == null);
    }
}
