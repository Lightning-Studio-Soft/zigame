//! **A matrix taken apart** into a move, a turn and a size: the three an entity
//! and a bone are kept by, out of a matrix that was made of them.
const std = @import("std");
const zm = @import("zmath");
const math = @import("vec.zig");

const Mat = math.Mat;
const Quat = math.Quat;
const Vec = math.Vec;

/// What a matrix does, one after the other: it sizes, turns and moves.
pub const Parts = struct {
    move: Vec = math.vec3_zero,
    turn: Quat = math.qidentity,
    size: Vec = math.vec3(1, 1, 1),
};

/// The parts of an affine matrix of row vectors, as `Transform.toMat4` makes
/// one. One that mirrors has it in its x size. One that shears has no such
/// parts and gives the nearest: its place and the ways its axes point stay, the
/// shear doesn't (`comesApart`).
pub fn of(matrix: Mat) Parts {
    var basis = [3]Vec{
        math.vec3(matrix[0][0], matrix[0][1], matrix[0][2]),
        math.vec3(matrix[1][0], matrix[1][1], matrix[1][2]),
        math.vec3(matrix[2][0], matrix[2][1], matrix[2][2]),
    };
    var size = [3]f32{
        math.length3(basis[0])[0],
        math.length3(basis[1])[0],
        math.length3(basis[2])[0],
    };
    // A mirrored basis: fold the flip into X so the turn stays a turn.
    if (math.dot3(math.cross3(basis[0], basis[1]), basis[2])[0] < 0) {
        size[0] = -size[0];
        basis[0] = -basis[0];
    }
    var turned: Mat = math.identity();
    inline for (0..3) |lane| {
        const length = @abs(size[lane]);
        const unit = if (length > flat) basis[lane] / math.splat3(length) else axisUnit(lane);
        turned[lane] = math.vec4(unit[0], unit[1], unit[2], 0);
    }
    return .{
        .move = math.vec3(matrix[3][0], matrix[3][1], matrix[3][2]),
        .turn = zm.normalize4(zm.quatFromMat(turned)),
        .size = math.vec3(size[0], size[1], size[2]),
    };
}

/// Along an axis of this size there is nothing left to say where it points.
const flat: f32 = 1e-8;

/// The cosine two axes may have and still count as square: what is left of a
/// file whose numbers were rounded (0.3 degrees).
const askew: f32 = 0.005;

/// Whether a move, a turn and a size make `matrix`. They don't when it shears,
/// is flat, or holds what is no number.
pub fn comesApart(matrix: Mat) bool {
    for (0..3) |axis| {
        const size = math.length3(matrix[axis])[0];
        if (!(size > flat and std.math.isFinite(size))) return false;
        for (0..axis) |other| {
            const cosine = math.dot3(matrix[axis], matrix[other])[0] / size / math.length3(matrix[other])[0];
            if (!(@abs(cosine) <= askew)) return false;
        }
    }
    return true;
}

fn axisUnit(lane: usize) Vec {
    return switch (lane) {
        0 => math.vec3(1, 0, 0),
        1 => math.vec3(0, 1, 0),
        else => math.vec3(0, 0, 1),
    };
}

test {
    _ = @import("matrix_parts_tests.zig");
}
