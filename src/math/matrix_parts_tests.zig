//! Tests for `matrix_parts.zig`: what a matrix was made of comes back, and one
//! that three such parts don't make is known.
const std = @import("std");
const math = @import("vec.zig");
const matrix_parts = @import("matrix_parts.zig");

const expect = std.testing.expect;
const Mat = math.Mat;
const Parts = matrix_parts.Parts;

fn made(parts: Parts) Mat {
    return math.mul(math.scalingV(parts.size), math.mul(math.quatToMat(parts.turn), math.translationV(parts.move)));
}

fn apart(one: Mat, other: Mat) f32 {
    var most: f32 = 0;
    for (one, other) |mine, theirs| most = @max(most, math.length3(mine - theirs)[0]);
    return most;
}

test "a matrix made of a move, a turn and a size comes apart into what makes it again" {
    var random = std.Random.DefaultPrng.init(7);
    const from = random.random();
    for (0..500) |round| {
        var parts = Parts{ .move = math.vec3(from.floatNorm(f32), from.floatNorm(f32) * 40, from.floatNorm(f32)) };
        parts.turn = math.quatFromNormAxisAngle(math.normalize3(math.vec3(from.floatNorm(f32), from.floatNorm(f32), from.floatNorm(f32) + 0.01)), from.float(f32) * 6.2);
        var size: [3]f32 = undefined;
        for (&size) |*lane| lane.* = (0.01 + from.float(f32) * 3) * @as(f32, if (from.boolean()) -1 else 1);
        parts.size = math.vec3(size[0], size[1], size[2]);
        const matrix = made(parts);
        try expect(matrix_parts.comesApart(matrix));
        const back = matrix_parts.of(matrix);
        errdefer std.debug.print("\nround {d}: {any} is {any}\n", .{ round, parts, back });
        try expect(apart(matrix, made(back)) < 3e-6 * (1 + math.length3(parts.move)[0]));
        // Its mirror, if it has one, is in x and nowhere else.
        try expect(back.size[1] > 0 and back.size[2] > 0);
    }
}

test "one that shears, is flat or holds what is no number does not come apart" {
    const plain = made(.{ .turn = math.quatFromNormAxisAngle(math.vec3(0, 0.6, 0.8), 1), .size = math.vec3(2, 1, 0.5) });
    try expect(matrix_parts.comesApart(plain));
    // Numbers written with three digits are no shear.
    var rounded = plain;
    for (&rounded) |*row| row.* = @round(row.* * math.splat3(1000)) / math.splat3(1000);
    try expect(matrix_parts.comesApart(rounded));
    for (0..3) |axis| {
        var sheared = plain;
        sheared[axis] += plain[(axis + 1) % 3] * math.splat3(0.05);
        try expect(!matrix_parts.comesApart(sheared));
        var flat = plain;
        flat[axis] = math.vec3_zero;
        try expect(!matrix_parts.comesApart(flat));
        for ([_]f32{ std.math.nan(f32), std.math.inf(f32) }) |no_number| {
            var broken = plain;
            broken[axis][1] = no_number;
            try expect(!matrix_parts.comesApart(broken));
        }
    }
}
