//! Tests for `euler.zig`: the quaternion ↔ Euler-degrees pair the inspector
//! shows a rotation with. The property that matters is the ROUND TRIP — a
//! quaternion read as degrees and written back is the same rotation — plus the
//! two gimbal poles, where a whole family of Euler triples means one rotation
//! and only the canonical one may come back.
const std = @import("std");
const euler = @import("euler.zig");
const math = @import("vec.zig");
const zm = @import("zmath");

const expect = std.testing.expect;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// How far apart two angles in degrees may be and still be the same angle. The
/// conversion runs through `f32` sines and cosines twice, so a thousandth of a
/// degree is the honest floor.
const degree_tolerance: f32 = 0.01;

fn quatOf(x: f32, y: f32, z: f32, w: f32) [4]f32 {
    return .{ x, y, z, w };
}

test "identity is all zeros, and zero degrees is the identity" {
    const angles = euler.degreesFromQuat(.{ 0, 0, 0, 1 });
    try expectApproxEqAbs(@as(f32, 0), angles[0], degree_tolerance);
    try expectApproxEqAbs(@as(f32, 0), angles[1], degree_tolerance);
    try expectApproxEqAbs(@as(f32, 0), angles[2], degree_tolerance);

    const quat = euler.quatFromDegrees(.{ 0, 0, 0 });
    try expect(euler.sameRotation(quat, .{ 0, 0, 0, 1 }));
}

test "45 degrees about Y is the quaternion the scene file stores" {
    // The gate's own number (`gate7_tests.zig`): 45° about +Y is
    // (0, sin 22.5°, 0, cos 22.5°).
    const quat = euler.quatFromDegrees(.{ 0, 45, 0 });
    const half = math.toRadians(22.5);
    try expectApproxEqAbs(@as(f32, 0), quat[0], 1e-5);
    try expectApproxEqAbs(@sin(half), quat[1], 1e-5);
    try expectApproxEqAbs(@as(f32, 0), quat[2], 1e-5);
    try expectApproxEqAbs(@cos(half), quat[3], 1e-5);

    const back = euler.degreesFromQuat(quat);
    try expectApproxEqAbs(@as(f32, 0), back[0], degree_tolerance);
    try expectApproxEqAbs(@as(f32, 45), back[1], degree_tolerance);
    try expectApproxEqAbs(@as(f32, 0), back[2], degree_tolerance);
}

test "each axis alone comes back on its own lane" {
    const cases = [_][3]f32{
        .{ 30, 0, 0 },
        .{ 0, 30, 0 },
        .{ 0, 0, 30 },
        .{ -60, 0, 0 },
        .{ 0, -120, 0 },
        .{ 0, 0, -170 },
    };
    for (cases) |angles| {
        const back = euler.degreesFromQuat(euler.quatFromDegrees(angles));
        for (angles, back, 0..) |wanted, got, lane| {
            expectApproxEqAbs(wanted, got, degree_tolerance) catch |err| {
                std.debug.print("lane {d} of {any}: got {any}\n", .{ lane, angles, back });
                return err;
            };
        }
    }
}

test "a mixed rotation round-trips as the same rotation" {
    const cases = [_][3]f32{
        .{ 10, 20, 30 },
        .{ -35, 140, 89 },
        .{ 12.5, -179, 0.25 },
        .{ 89, 45, -45 },
        .{ -89.9, -0.5, 179.9 },
    };
    for (cases) |angles| {
        const quat = euler.quatFromDegrees(angles);
        const back = euler.degreesFromQuat(quat);
        const again = euler.quatFromDegrees(back);
        expect(euler.sameRotation(quat, again)) catch |err| {
            std.debug.print("{any} read back as {any}\n", .{ angles, back });
            return err;
        };
    }
}

test "a pitch NEAR the pole keeps all three lanes, it does not snap to 90" {
    // ⚠ The regression this file exists for: `zm.quatToRollPitchYaw`
    // degenerates at `singularity > 0.499`, which is a pitch of 88.4°, so 89°
    // read back as 90° and the rotation moved by 1.6° for looking at it.
    for ([_]f32{ 88.5, 89, 89.5, -88.5, -89, -89.5 }) |pitch| {
        const angles: [3]f32 = .{ pitch, 45, -45 };
        const back = euler.degreesFromQuat(euler.quatFromDegrees(angles));
        expectApproxEqAbs(pitch, back[0], degree_tolerance) catch |err| {
            std.debug.print("pitch {d} read back as {any}\n", .{ pitch, back });
            return err;
        };
        try expectApproxEqAbs(@as(f32, -45), back[2], degree_tolerance);
    }
}

test "the north pole: pitch pins to +90 and the roll lane collapses" {
    const quat = euler.quatFromDegrees(.{ 90, 20, 30 });
    const back = euler.degreesFromQuat(quat);
    try expectApproxEqAbs(@as(f32, 90), back[0], degree_tolerance);
    // Only ONE angle is free at the pole, and this convention keeps it in Y.
    try expectApproxEqAbs(@as(f32, 0), back[2], degree_tolerance);
    try expect(euler.sameRotation(quat, euler.quatFromDegrees(back)));
}

test "the south pole: pitch pins to -90 and the roll lane collapses" {
    const quat = euler.quatFromDegrees(.{ -90, 20, 30 });
    const back = euler.degreesFromQuat(quat);
    try expectApproxEqAbs(@as(f32, -90), back[0], degree_tolerance);
    try expectApproxEqAbs(@as(f32, 0), back[2], degree_tolerance);
    try expect(euler.sameRotation(quat, euler.quatFromDegrees(back)));
}

test "a negated quaternion is the same rotation and reads the same degrees" {
    const quat = euler.quatFromDegrees(.{ 25, -70, 15 });
    const negated = quatOf(-quat[0], -quat[1], -quat[2], -quat[3]);
    try expect(euler.sameRotation(quat, negated));
    const left = euler.degreesFromQuat(quat);
    const right = euler.degreesFromQuat(negated);
    for (left, right) |wanted, got| try expectApproxEqAbs(wanted, got, degree_tolerance);
}

test "an unnormalised quaternion still reads as its rotation" {
    // A scene file a person typed, or a value drifted by repeated composition.
    const quat = euler.quatFromDegrees(.{ 15, 40, -20 });
    const scaled = quatOf(quat[0] * 1.7, quat[1] * 1.7, quat[2] * 1.7, quat[3] * 1.7);
    const left = euler.degreesFromQuat(quat);
    const right = euler.degreesFromQuat(scaled);
    for (left, right) |wanted, got| try expectApproxEqAbs(wanted, got, degree_tolerance);
}

test "a zero quaternion is read as no rotation rather than as NaN" {
    const angles = euler.degreesFromQuat(.{ 0, 0, 0, 0 });
    for (angles) |angle| try expect(std.math.isFinite(angle));
}

test "wrapDegrees folds into (-180, 180] and never answers negative zero" {
    try expectApproxEqAbs(@as(f32, 0), euler.wrapDegrees(360), 1e-4);
    try expectApproxEqAbs(@as(f32, -0.01), euler.wrapDegrees(359.99), 1e-3);
    try expectApproxEqAbs(@as(f32, 180), euler.wrapDegrees(180), 1e-4);
    try expectApproxEqAbs(@as(f32, 180), euler.wrapDegrees(-180), 1e-4);
    try expectApproxEqAbs(@as(f32, -90), euler.wrapDegrees(270), 1e-4);
    try expectApproxEqAbs(@as(f32, 45), euler.wrapDegrees(45 + 720), 1e-3);
    // −0 prints as "-0", which reads as a value that is not zero.
    try expect(!std.math.signbit(euler.wrapDegrees(-0.0)));
    try expect(!std.math.signbit(euler.wrapDegrees(360)));
}

test "wrapDegrees leaves a value that is not a number alone rather than looping" {
    try expect(std.math.isNan(euler.wrapDegrees(std.math.nan(f32))));
    try expect(std.math.isFinite(euler.wrapDegrees(std.math.inf(f32))) or
        std.math.isInf(euler.wrapDegrees(std.math.inf(f32))));
}

test "typing a value outside the range writes the rotation it names" {
    // 359.99° about Y is a hair short of a full turn: the stored rotation is
    // the same as -0.01°, and that is what the field shows afterwards.
    const quat = euler.quatFromDegrees(.{ 0, 359.99, 0 });
    const back = euler.degreesFromQuat(quat);
    try expectApproxEqAbs(@as(f32, -0.01), back[1], degree_tolerance);
    try expect(!std.math.signbit(back[0]));
}

test "the conversion agrees with the matrix zmath builds from the same angles" {
    const angles: [3]f32 = .{ 20, -40, 65 };
    const ours = euler.quatFromDegrees(angles);
    const theirs = zm.quatFromRollPitchYaw(
        math.toRadians(angles[0]),
        math.toRadians(angles[1]),
        math.toRadians(angles[2]),
    );
    try expect(euler.sameRotation(ours, .{ theirs[0], theirs[1], theirs[2], theirs[3] }));
}
