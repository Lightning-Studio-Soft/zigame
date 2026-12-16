const std = @import("std");
const expect = std.testing.expect;
const math = @import("../../math/vec.zig");
const zm = @import("zmath");
const OrthographicCamera = @import("orthographic.zig").OrthographicCamera;
const Camera = @import("camera.zig").Camera;

test "OrthographicCamera default position" {
    const cam = OrthographicCamera{};
    try expect(math.x(cam.pos) == 0);
    try expect(math.y(cam.pos) == 10);
    try expect(math.z(cam.pos) == 0);
}

test "OrthographicCamera's view puts the camera at the origin, its target ahead" {
    // ⚠ This file was in no test root until 2026-09-06, and this test asserted
    // `view[3][1] != 0` — "looking down from y=10, the view matrix should
    // translate". It does, but not in the Y LANE: the translation row of a
    // right-handed look-at is (-dot(eye, right), -dot(eye, up), -dot(eye,
    // forward)), so a camera 10 m above its target has that 10 in the DEPTH
    // lane and exactly zero in Y. The claim was never run and was never true;
    // what a view matrix promises is below.
    const cam = OrthographicCamera{};
    const view = cam.viewMatrix();

    // The camera itself lands on the view-space origin…
    const eye = zm.mul(math.vec4(math.x(cam.pos), math.y(cam.pos), math.z(cam.pos), 1.0), view);
    try expectApprox(0.0, eye[0]);
    try expectApprox(0.0, eye[1]);
    try expectApprox(0.0, eye[2]);

    // …and what it looks at lands straight ahead, at the distance between them
    // (right-handed: forward is -Z).
    const target = zm.mul(math.vec4(0, 0, 0, 1.0), view);
    try expectApprox(0.0, target[0]);
    try expectApprox(0.0, target[1]);
    try expectApprox(-10.0, target[2]);
}

/// 1e-5 is far below any error a 4x4 basis change introduces and far above
/// float noise.
fn expectApprox(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 1e-5);
}

test "OrthographicCamera projectionMatrix is valid" {
    const cam = OrthographicCamera{};
    const proj = cam.projectionMatrix(16.0 / 9.0);
    // Orthographic has scaling but no perspective divide
    try expect(proj[0][0] != 0);
    try expect(proj[1][1] != 0);
    // [2][3] should be 0 for orthographic (no perspective)
    try expect(proj[2][3] == 0);
}

test "OrthographicCamera as Camera interface" {
    const cam = OrthographicCamera{};
    const iface = cam.camera();
    const proj = iface.projectionMatrix(1.0);
    try expect(proj[0][0] != 0);

    const pos = iface.position();
    try expect(math.y(pos) == 10);
}
