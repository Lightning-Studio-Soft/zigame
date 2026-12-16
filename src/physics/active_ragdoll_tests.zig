//! The active ragdoll's arithmetic on paper (docs/PHYSICS.md → "Active
//! ragdolls"): the string pulls toward the target and lifts most of the
//! weight, the upright torque turns a tilted body back and damps its spin,
//! and the two-bone reach lands the hand on the target.
const std = @import("std");
const active = @import("active_ragdoll.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "the hover force pulls toward the target, carries most of the weight and is capped" {
    const gains = active.default_gains;
    // At the target and still: only the lift, 70 % of the weight, upward.
    const rest = active.hoverForce(70, math.vec3(0, 1, 0), math.vec3_zero, math.vec3(0, 1, 0), 9.81, 1, gains);
    try expectApproxEqAbs(@as(f32, 0), rest[0], 1e-5);
    try expectApproxEqAbs(@as(f32, 70 * 9.81 * 0.7), rest[1], 1e-2);
    // Ten centimetres too low: more lift; moving up fast: less.
    const low = active.hoverForce(70, math.vec3(0, 0.9, 0), math.vec3_zero, math.vec3(0, 1, 0), 9.81, 1, gains);
    try expect(low[1] > rest[1]);
    const rising = active.hoverForce(70, math.vec3(0, 0.9, 0), math.vec3(0, 3, 0), math.vec3(0, 1, 0), 9.81, 1, gains);
    try expect(rising[1] < low[1]);
    // Pushed a metre sideways it pulls back, and never past the cap.
    const aside = active.hoverForce(70, math.vec3(1, 1, 0), math.vec3_zero, math.vec3(0, 1, 0), 9.81, 1, gains);
    try expect(aside[0] < 0);
    const far = active.hoverForce(70, math.vec3(50, 1, 0), math.vec3_zero, math.vec3(0, 1, 0), 9.81, 1, gains);
    try expectApproxEqAbs(@as(f32, 70 * gains.max_accel), active.length(far), 1e-2);
    // Balance 0 is no force at all.
    const off = active.hoverForce(70, math.vec3(1, 0, 0), math.vec3_zero, math.vec3(0, 1, 0), 9.81, 0, gains);
    try expectApproxEqAbs(@as(f32, 0), active.length(off), 1e-6);
}

test "the upright torque turns a tilted body back and damps its spin" {
    const gains = active.default_gains;
    // Upright and still: nothing.
    const still = active.uprightTorque(10, math.qidentity, math.vec3_zero, 1, 1000, gains);
    try expectApproxEqAbs(@as(f32, 0), active.length(still), 1e-6);
    // Tilted 30 degrees about +Z (its up leans toward -X): the torque turns
    // it about -Z, back toward upright.
    const lean = math.quatFromAxisAngle(math.vec3(0, 0, 1), math.toRadians(30));
    const torque = active.uprightTorque(10, lean, math.vec3_zero, 1, 1000, gains);
    try expect(torque[2] < 0);
    try expectApproxEqAbs(@as(f32, 0), torque[0], 1e-5);
    // Spinning about +Y while upright: damped about -Y.
    const spinning = active.uprightTorque(10, math.qidentity, math.vec3(0, 2, 0), 1, 1000, gains);
    try expect(spinning[1] < 0);
}

test "the upright damping never turns a light part's spin back past zero in one step (the live check's finding)" {
    const gains = active.default_gains;
    // The humanoid's pelvis: 10.85 kg, least inertia about 0.065 kg m², a
    // 1/60 s step. Undamped by the limit, 10 per kilogram is 108.5 N m s:
    // one step would turn a spin back 28 times over.
    const pelvis_mass: f32 = 10.85;
    const inertia: f32 = 0.065;
    const dt: f32 = 1.0 / 60.0;
    const limit = active.dampingLimit(inertia, dt);
    try expectApproxEqAbs(@as(f32, 0.5 * inertia / dt), limit, 1e-6);
    const spin = math.vec3(0, 3, 0);
    const torque = active.uprightTorque(pelvis_mass, math.qidentity, spin, 1, limit, gains);
    // The spin one step of that torque takes away is at most half of it.
    const taken = -torque[1] / inertia * dt;
    try expect(taken > 0 and taken <= 0.5 * spin[1] + 1e-4);
    // A heavy, slow part is damped as before: the limit does not bind.
    const heavy = active.uprightTorque(1, math.qidentity, spin, 1, active.dampingLimit(5, dt), gains);
    try expectApproxEqAbs(-gains.upright_kd * spin[1], heavy[1], 1e-4);
    // No inertia or no step: no damping at all rather than a division by zero.
    try expectApproxEqAbs(@as(f32, 0), active.dampingLimit(0, dt), 1e-9);
    try expectApproxEqAbs(@as(f32, 0), active.dampingLimit(inertia, 0), 1e-9);
}

test "the two-bone reach lands the hand on a reachable target and folds the elbow the positive way" {
    const shoulder = math.vec3(0.24, 1.52, 0);
    const targets = [_]math.Vec{
        math.vec3(0.24, 1.2, -0.4), // forward and down
        math.vec3(0.5, 1.6, -0.2), // out and up
        math.vec3(0.24, 1.0, -0.1), // nearly straight down
    };
    for (targets) |target| {
        const answer = active.reach(shoulder, math.qidentity, target, 0.32, 0.30);
        const hand = shoulder + answer.hand;
        const gap = hand - target;
        try expect(active.length(gap) < 0.01);
        try expect(answer.elbow >= 0);
        try expect(answer.elbow <= 180);
        // A unit quaternion that carries the upper arm's own −Y onto the
        // direction to the elbow and its +X onto the hinge the forearm folds
        // about by +elbow — so that walking the arm with the answer's own
        // rotations lands the hand too.
        const q: math.Quat = answer.shoulder;
        try expectApproxEqAbs(@as(f32, 1), @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]), 1e-4);
        const upper_direction = math.rotate(q, math.vec3(0, -1, 0));
        const hinge = math.rotate(q, math.vec3(1, 0, 0));
        const fore_direction = math.rotate(math.quatFromNormAxisAngle(hinge, math.toRadians(answer.elbow)), upper_direction);
        const walked = shoulder + upper_direction * math.splat(0.32) + fore_direction * math.splat(0.30);
        try expect(active.length(walked - target) < 0.01);
    }
    // Out of reach: the arm points at it, straight, as far as it goes.
    const far = active.reach(shoulder, math.qidentity, math.vec3(0.24, 1.52, -5), 0.32, 0.30);
    try expect(far.elbow < 5);
    try expectApproxEqAbs(@as(f32, 0.62), active.length(far.hand), 0.01);
    // A rotated chest: the answer is in its frame, so the hand still lands.
    const turned = math.quatFromAxisAngle(math.vec3(0, 1, 0), math.toRadians(90));
    const target = math.vec3(-0.1, 1.2, 0.1);
    const answer = active.reach(shoulder, turned, target, 0.32, 0.30);
    try expect(active.length(shoulder + answer.hand - target) < 0.01);
}

test "a pose orientation from degrees is a unit quaternion and zero is the identity" {
    const identity = active.orientationFromDegrees(.{ 0, 0, 0 });
    try expectApproxEqAbs(@as(f32, 1), identity[3], 1e-6);
    const turned = active.orientationFromDegrees(.{ 0, 0, 90 });
    try expectApproxEqAbs(@as(f32, @sqrt(0.5)), turned[3], 1e-4);
}
