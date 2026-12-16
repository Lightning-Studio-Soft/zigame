//! **The active ragdoll's arithmetic** (docs/PHYSICS.md → "Active ragdolls"):
//! the balance controller's force and torque, a pose's orientation from three
//! angles, and the two-bone reach a grabbing hand aims its arm with. Pure and
//! engine-free (core tier): `jolt_ragdolls.zig` and `box2d_ragdolls.zig` hand
//! these numbers to their solvers, and the tests here check them on paper.
//!
//! The controller is a puppet on a soft string: a spring-damper pulls the
//! pelvis toward a point `standing` metres above the midpoint of the feet
//! (so it follows wherever the doll was pushed to), carries most of the
//! doll's weight there — most, not all, so the feet still press the floor and
//! friction still holds — and a spring-damper torque on the pelvis and the
//! chest turns them upright. The joints' pose motors do the rest: with every
//! joint chasing the standing pose the legs are straight under the pelvis
//! and the doll stands; shoved, the string gives, the doll stumbles, and the
//! spring brings it back.
const std = @import("std");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");

/// A position or direction (w unused).
pub const Vec = math.Vec;
/// A rotation (x, y, z, w).
pub const Quat = math.Quat;

/// The controller's constants, per kilogram (so a heavy doll and a light one
/// stand the same way).
pub const Gains = struct {
    /// The string's stiffness, m/s² per metre of error.
    hover_kp: f32 = 30,
    /// Its damping, m/s² per m/s.
    hover_kd: f32 = 8,
    /// How much of the weight the string carries (the rest loads the feet).
    lift_share: f32 = 0.7,
    /// The upright spring, rad/s² per radian of tilt.
    upright_kp: f32 = 80,
    /// Its damping, rad/s² per rad/s.
    upright_kd: f32 = 10,
    /// The most acceleration the string may pull with, m/s².
    max_accel: f32 = 24,
};

/// The gains every active ragdoll runs with.
pub const default_gains = Gains{};

/// The world-space up the controller keeps.
pub const up = math.vec3(0, 1, 0);

/// The force on the pelvis (newtons) that keeps the doll's `total_mass` over
/// `target`: a spring-damper on the pelvis's `position` and `velocity` plus
/// `lift_share` of the weight, capped at `max_accel`, scaled by `balance`.
pub fn hoverForce(total_mass: f32, position: Vec, velocity: Vec, target: Vec, gravity: f32, balance: f32, gains: Gains) Vec {
    const gap = target - position;
    var accel = gap * math.splat(gains.hover_kp) - velocity * math.splat(gains.hover_kd);
    accel[1] += gravity * gains.lift_share;
    accel = clampLength(accel, gains.max_accel);
    return accel * math.splat(total_mass * balance);
}

/// The torque (newton-metres) that turns a body of `mass` whose `rotation`
/// tilts its own up away from the world's back upright and damps its spin.
///
/// `damping_limit` (newton-metre-seconds) is the most damping the body takes:
/// the torque is added once a step from the spin at its start, so a damping
/// past `inertia / dt` turns the spin back further than it was — and at 10
/// per kilogram a pelvis (10.9 kg, 0.065 kg m²) was turned back 28 times its
/// spin every 1/60 s. The doll shook, and walked across the floor on the
/// shaking (the Phase 26 live check). `dampingLimit` says what a body takes.
pub fn uprightTorque(mass: f32, rotation: Quat, angular_velocity: Vec, balance: f32, damping_limit: f32, gains: Gains) Vec {
    const body_up = math.rotate(rotation, up);
    // The rotation that carries the body's up back to +Y: its axis is the
    // cross product and its size the sine of the tilt.
    const axis = cross(body_up, up);
    const damping = @min(gains.upright_kd * mass * balance, damping_limit);
    return axis * math.splat(gains.upright_kp * mass * balance) - angular_velocity * math.splat(damping);
}

/// The most damping (newton-metre-seconds) a body whose least moment of
/// inertia is `least_inertia` takes in a step of `dt` without overshooting:
/// half of what would stop its spin dead in that one step.
pub fn dampingLimit(least_inertia: f32, dt: f32) f32 {
    if (!(dt > 0) or !(least_inertia > 0)) return 0;
    return 0.5 * least_inertia / dt;
}

/// A pose target's orientation from three degrees about the part's own axes,
/// relative to the rest pose.
pub fn orientationFromDegrees(degrees: [3]f32) [4]f32 {
    return euler.quatFromDegrees(degrees);
}

/// What a two-bone reach asks of a shoulder and an elbow.
pub const Reach = struct {
    /// The upper arm's orientation relative to its parent (the chest), for a
    /// cone joint's pose target.
    shoulder: [4]f32,
    /// The elbow's hinge angle, degrees (0 straight, positive folds).
    elbow: f32,
    /// The point the hand lands on, world space, for a test.
    hand: Vec,
};

/// **Two-bone IK.** An arm hanging down at rest (the upper arm along −Y in
/// its parent's frame, the elbow a hinge about the upper arm's +X) is aimed
/// so that a hand `fore` metres past an elbow `upper` metres from `shoulder`
/// lands on `target` (world). `parent_rotation` is the chest's; the answer is
/// clamped to the arm's length (a target out of reach is pointed at) and the
/// elbow always folds the positive way, which is what the ragdoll's limits
/// allow.
pub fn reach(shoulder: Vec, parent_rotation: Quat, target: Vec, upper: f32, fore: f32) Reach {
    const epsilon: f32 = 1.0e-4;
    // In the parent's frame, where the rest arm points down.
    const inverse = conjugate(parent_rotation);
    const to_target = math.rotate(inverse, target - shoulder);
    var distance = length(to_target);
    const direction = if (distance > epsilon) to_target * math.splat(1 / distance) else math.vec3(0, -1, 0);
    distance = @min(@max(distance, epsilon), upper + fore - epsilon);
    distance = @max(distance, @abs(upper - fore) + epsilon);

    // The law of cosines: the elbow's inner angle, and the angle the upper
    // arm makes with the line to the target.
    const inner = std.math.acos(clampUnit((upper * upper + fore * fore - distance * distance) / (2 * upper * fore)));
    const alpha = std.math.acos(clampUnit((upper * upper + distance * distance - fore * fore) / (2 * upper * distance)));
    const bend = std.math.pi - inner;

    // The plane the arm bends in holds the target line and forward (−Z), so
    // the elbow sits behind the line and the forearm folds forward — the way
    // a person reaches, and the way the ragdoll's elbow limit allows (a
    // positive angle about the upper arm's +X). `swing` turns the target
    // line away from the elbow side by alpha for the upper arm; the forearm
    // turns back by the bend. For a target straight ahead any side will do.
    const swing = normalizeOr(cross(math.vec3(0, 0, -1), direction), math.vec3(-1, 0, 0));
    const upper_direction = math.rotate(math.quatFromNormAxisAngle(swing, alpha), direction);
    const fore_direction = math.rotate(math.quatFromNormAxisAngle(swing, -bend), upper_direction);
    // The hinge axis the forearm folds about by +bend is the opposite of the
    // swing axis: R(hinge, +bend) = R(swing, −bend).
    const hinge = -swing;

    // The shoulder's orientation: the arm's own −Y along `upper_direction`
    // and its +X along the hinge axis.
    const shoulder_orientation = basisQuat(hinge, -upper_direction);
    const hand_local = upper_direction * math.splat(upper) + fore_direction * math.splat(fore);
    return .{
        .shoulder = shoulder_orientation,
        .elbow = math.toDegrees(bend),
        .hand = math.rotate(parent_rotation, hand_local),
    };
}

/// The rotation whose +X is `x_axis` and whose +Y is `y_axis` (both unit,
/// perpendicular), as a quaternion (x, y, z, w).
pub fn basisQuat(x_axis: Vec, y_axis: Vec) [4]f32 {
    const z_axis = cross(x_axis, y_axis);
    // Row-major with the basis vectors as rows: this is the matrix that
    // maps the body's axes onto the world's, the way `math.quatToMat` lays
    // a rotation out.
    const m00 = x_axis[0];
    const m01 = x_axis[1];
    const m02 = x_axis[2];
    const m10 = y_axis[0];
    const m11 = y_axis[1];
    const m12 = y_axis[2];
    const m20 = z_axis[0];
    const m21 = z_axis[1];
    const m22 = z_axis[2];
    const trace = m00 + m11 + m22;
    var quat: [4]f32 = undefined;
    if (trace > 0) {
        const root = @sqrt(trace + 1) * 2;
        quat = .{ (m12 - m21) / root, (m20 - m02) / root, (m01 - m10) / root, root / 4 };
    } else if (m00 > m11 and m00 > m22) {
        const root = @sqrt(1 + m00 - m11 - m22) * 2;
        quat = .{ root / 4, (m01 + m10) / root, (m02 + m20) / root, (m12 - m21) / root };
    } else if (m11 > m22) {
        const root = @sqrt(1 + m11 - m00 - m22) * 2;
        quat = .{ (m01 + m10) / root, root / 4, (m12 + m21) / root, (m20 - m02) / root };
    } else {
        const root = @sqrt(1 + m22 - m00 - m11) * 2;
        quat = .{ (m02 + m20) / root, (m12 + m21) / root, root / 4, (m01 - m10) / root };
    }
    const size = @sqrt(quat[0] * quat[0] + quat[1] * quat[1] + quat[2] * quat[2] + quat[3] * quat[3]);
    if (!(size > 1.0e-6)) return .{ 0, 0, 0, 1 };
    return .{ quat[0] / size, quat[1] / size, quat[2] / size, quat[3] / size };
}

/// The cross product of two directions.
pub fn cross(left: Vec, right: Vec) Vec {
    return math.vec3(
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    );
}

/// The dot product of two directions (x, y, z only).
pub fn dot(left: Vec, right: Vec) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// How long a direction is.
pub fn length(value: Vec) f32 {
    return @sqrt(dot(value, value));
}

/// The inverse of a unit rotation.
pub fn conjugate(rotation: Quat) Quat {
    return .{ -rotation[0], -rotation[1], -rotation[2], rotation[3] };
}

fn normalizeOr(value: Vec, fallback: Vec) Vec {
    const size = length(value);
    if (!(size > 1.0e-6)) return fallback;
    return value * math.splat(1 / size);
}

fn clampLength(value: Vec, limit: f32) Vec {
    const size = length(value);
    if (size <= limit or !(size > 0)) return value;
    return value * math.splat(limit / size);
}

fn clampUnit(value: f32) f32 {
    return @min(1, @max(-1, value));
}

test {
    _ = @import("active_ragdoll_tests.zig");
}
