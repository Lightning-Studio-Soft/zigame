const std = @import("std");
const expect = std.testing.expect;
const math = @import("../../math/vec.zig");
const PerspectiveCamera = @import("perspective.zig").PerspectiveCamera;
const Camera = @import("camera.zig").Camera;

test "PerspectiveCamera default position" {
    const cam = PerspectiveCamera{};
    try expect(math.x(cam.pos) == 0);
    try expect(math.y(cam.pos) == 2);
    try expect(math.z(cam.pos) == 5);
}

test "PerspectiveCamera viewMatrix is valid" {
    const cam = PerspectiveCamera{};
    const view = cam.viewMatrix();
    // View matrix should not be identity (camera is offset)
    try expect(view[3][2] != 0);
}

test "PerspectiveCamera projectionMatrix is valid" {
    const cam = PerspectiveCamera{};
    const proj = cam.projectionMatrix(16.0 / 9.0);
    // Perspective projection has non-zero [0][0] and [1][1]
    try expect(proj[0][0] != 0);
    try expect(proj[1][1] != 0);
}

test "PerspectiveCamera as Camera interface" {
    const cam = PerspectiveCamera{};
    const iface = cam.camera();
    const view = iface.viewMatrix();
    try expect(view[3][2] != 0);

    const pos = iface.position();
    try expect(math.y(pos) == 2);
}

test "PerspectiveCamera viewProjection" {
    const cam = PerspectiveCamera{};
    const vp = cam.viewProjection(1.0);
    // Combined matrix should have non-trivial values
    try expect(vp[0][0] != 0);
    try expect(vp[1][1] != 0);
}
