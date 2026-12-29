//! **A matrix taken back in double precision**, for two matrices that nearly cancel: what
//! 32 bits lose of a camera kilometres from the world's middle is then all that is left.
const std = @import("std");
const math = @import("vec.zig");

const Mat = math.Mat;

/// `matrix` in double precision.
pub fn doubled(matrix: Mat) [4][4]f64 {
    var out: [4][4]f64 = undefined;
    for (matrix, 0..) |row, index| out[index] = @as(@Vector(4, f64), row);
    return out;
}

/// What undoes `matrix`, or null where nothing does (Gauss and Jordan's, with the largest
/// number of each column in its middle).
pub fn ofDoubles(matrix: [4][4]f64) ?[4][4]f64 {
    var left = matrix;
    var right: [4][4]f64 = @splat(@splat(0));
    for (0..4) |row| right[row][row] = 1;
    for (0..4) |column| {
        var pivot = column;
        for (column + 1..4) |row| {
            if (@abs(left[row][column]) > @abs(left[pivot][column])) pivot = row;
        }
        if (!(@abs(left[pivot][column]) > 0)) return null;
        if (pivot != column) {
            std.mem.swap([4]f64, &left[column], &left[pivot]);
            std.mem.swap([4]f64, &right[column], &right[pivot]);
        }
        const share = 1.0 / left[column][column];
        for (0..4) |index| {
            left[column][index] *= share;
            right[column][index] *= share;
        }
        for (0..4) |row| {
            if (row == column) continue;
            const times = left[row][column];
            for (0..4) |index| {
                left[row][index] -= times * left[column][index];
                right[row][index] -= times * right[column][index];
            }
        }
    }
    return right;
}

test "exact inverse: a camera seven kilometres off and its inverse are nothing, and what cannot be undone is null" {
    const eye = math.vec3(7498, 210, 2077);
    const lens = math.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 100000);
    const camera = doubled(math.mul(math.lookToRh(eye, math.normalize3(math.vec3(-0.9, -0.3, 0.1)), math.vec3(0, 1, 0)), lens));
    const back = ofDoubles(camera).?;
    for (0..4) |row| for (0..4) |column| {
        var sum: f64 = 0;
        for (0..4) |lane| sum += camera[row][lane] * back[lane][column];
        try std.testing.expectApproxEqAbs(@as(f64, if (row == column) 1 else 0), sum, 1e-5);
    };
    var flat = doubled(math.identity());
    flat[1] = @splat(0);
    try std.testing.expectEqual(null, ofDoubles(flat));
}
