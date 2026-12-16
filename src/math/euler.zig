//! **Euler angles in degrees, for showing a quaternion to a person.**
//!
//! A rotation is STORED as a quaternion everywhere in zigame — the scene file,
//! the Lua API, `zigame scene`, the gizmo — because a quaternion composes and
//! interpolates without gimbal lock and has one representation per rotation
//! (up to sign). None of that helps someone who wants to turn a crate 45° about
//! Y, so the inspector shows three degree lanes and converts on the way in and
//! on the way out; the stored quaternion stays canonical.
//!
//! **The convention** is zmath's: intrinsic **Y–X–Z** — yaw about Y, then pitch
//! about X, then roll about Z — which is what `zm.quatFromRollPitchYaw(pitch,
//! yaw, roll)` builds and `zm.quatToRollPitchYaw` inverts. The lanes are named
//! after the AXES (X = pitch, Y = yaw, Z = roll), because that is what the
//! scene file, the caption ("Set Cube Transform.rotation.y to 45") and every
//! other vector field call them.
//!
//! **Ranges.** `degreesFromQuat` answers X in [−90, 90] and Y and Z in
//! (−180, 180]; the poles (|X| = 90) are a whole family of triples for one
//! rotation, and this convention picks the one with Z = 0. A person may TYPE
//! anything — 359.99, −540 — and what is stored is the rotation that names;
//! the field then shows it wrapped (−0.01, 180).
//!
//! Usage:
//!   const angles = euler.degreesFromQuat(transform.rotation); // {0, 45, 0}
//!   transform.rotation = euler.quatFromDegrees(.{ 0, 90, 0 });
const std = @import("std");
const zm = @import("zmath");
const math = @import("vec.zig");

/// Pitch (about X), yaw (about Y), roll (about Z), all in degrees.
pub const Degrees = [3]f32;

/// A quaternion in the layout everything else uses: `x, y, z, w`.
pub const Quat = [4]f32;

/// The identity rotation, as this file spells a quaternion.
pub const identity: Quat = .{ 0, 0, 0, 1 };

/// How far two quaternion lanes may differ and still be the same rotation
/// (`sameRotation`). Two conversions of `f32` sines and cosines is about six
/// digits, so this is a comfortable floor rather than a tight bound.
pub const rotation_tolerance: f32 = 1e-4;

/// **How near the pole counts as being AT it.** Past this, the sine of the
/// pitch is one to within `f32`, the yaw and the roll turn about the same axis,
/// and only their sum is knowable — so the conversion pins the pitch at ±90°,
/// puts the whole turn in Y and answers 0 for Z.
///
/// ⚠ **This is not zmath's threshold.** `zm.quatToRollPitchYaw` degenerates at
/// `0.499` of the same quantity, which is a pitch of **88.4°** — so a light
/// turned to 89° read back as 90° and the round trip lost 1.6° of rotation
/// (measured 2026-09-05, and the reason this file does the inverse itself
/// rather than calling zmath's). One part in a million is a pitch within
/// 0.081° of the pole, where the two free angles really have collapsed.
const pole_epsilon: f32 = 1e-6;

/// **A quaternion as three degree lanes.** Unnormalised input is normalised
/// first (a hand-typed scene file, or a value drifted by composition), and the
/// all-zero quaternion — which is not a rotation at all — reads as no rotation
/// rather than as three NaNs.
pub fn degreesFromQuat(quat: Quat) Degrees {
    const unit = normalised(quat);
    const lane_x = unit[0];
    const lane_y = unit[1];
    const lane_z = unit[2];
    const lane_w = unit[3];
    // The sine of the pitch, straight off the rotation matrix's X row. Clamped
    // because a quaternion normalised in `f32` can put it a bit past one, and
    // `asin` of 1.0000001 is NaN.
    const sine_pitch = std.math.clamp(2 * (lane_w * lane_x - lane_y * lane_z), -1, 1);
    if (@abs(sine_pitch) >= 1 - pole_epsilon) {
        const pitch: f32 = if (sine_pitch > 0) 90 else -90;
        const yaw = math.toDegrees(2 * std.math.atan2(lane_y, lane_w));
        return .{ pitch, wrapDegrees(yaw), 0 };
    }
    const pitch = math.toDegrees(std.math.asin(sine_pitch));
    const yaw = math.toDegrees(std.math.atan2(
        2 * (lane_w * lane_y + lane_x * lane_z),
        1 - 2 * (lane_y * lane_y + lane_x * lane_x),
    ));
    const roll = math.toDegrees(std.math.atan2(
        2 * (lane_w * lane_z + lane_x * lane_y),
        1 - 2 * (lane_x * lane_x + lane_z * lane_z),
    ));
    return .{ wrapDegrees(pitch), wrapDegrees(yaw), wrapDegrees(roll) };
}

/// **Three degree lanes as a quaternion.** Any angle is accepted: 359.99 and
/// −0.01 name the same rotation and produce the same quaternion (up to the sign
/// a quaternion is free in), which is why the lane a person typed 359.99 into
/// reads −0.01 on the next frame.
pub fn quatFromDegrees(angles: Degrees) Quat {
    const quat = zm.quatFromRollPitchYaw(
        math.toRadians(angles[0]),
        math.toRadians(angles[1]),
        math.toRadians(angles[2]),
    );
    return normalised(.{ quat[0], quat[1], quat[2], quat[3] });
}

/// Fold an angle into (−180, 180]. **Negative zero is answered as zero**: it is
/// the same angle, and "-0" in a field reads as a value that is not zero.
/// A value that is not a number is left alone rather than looped over forever.
pub fn wrapDegrees(value: f32) f32 {
    if (!std.math.isFinite(value)) return value;
    var wrapped = @mod(value, 360);
    if (wrapped > 180) wrapped -= 360;
    if (wrapped <= -180) wrapped += 360;
    if (wrapped == 0) return 0;
    return wrapped;
}

/// Whether two quaternions are the same ROTATION. `q` and `−q` are, which is
/// why this is not a lane-by-lane comparison; it is also what makes the
/// round-trip test meaningful, because the conversion is free to come back on
/// the other side of the double cover.
pub fn sameRotation(left: Quat, right: Quat) bool {
    const first = normalised(left);
    const second = normalised(right);
    var same = true;
    var opposite = true;
    for (first, second) |lane, other| {
        if (@abs(lane - other) > rotation_tolerance) same = false;
        if (@abs(lane + other) > rotation_tolerance) opposite = false;
    }
    return same or opposite;
}

/// Unit length, or the identity when the input has no length at all.
fn normalised(quat: Quat) Quat {
    var sum: f32 = 0;
    for (quat) |lane| {
        if (!std.math.isFinite(lane)) return identity;
        sum += lane * lane;
    }
    if (sum <= 1e-12) return identity;
    const inverse = 1 / @sqrt(sum);
    return .{ quat[0] * inverse, quat[1] * inverse, quat[2] * inverse, quat[3] * inverse };
}

test {
    _ = @import("euler_tests.zig");
}
