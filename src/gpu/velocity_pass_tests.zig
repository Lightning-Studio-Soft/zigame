//! The camera's own motion between two frames (`velocity_pass.reprojection`),
//! on the CPU. The motion vectors themselves are drawn in
//! `velocity_render_tests.zig`.
const std = @import("std");
const zm = @import("zmath");
const velocity_pass = @import("velocity_pass.zig");
const math = @import("../math/vec.zig");

fn camera(eye: math.Vec) math.Mat {
    const view = zm.lookAtRh(eye, math.vec3(0, 0, 0), math.vec3(0, 1, 0));
    return zm.mul(view, zm.perspectiveFovRh(1.0, 16.0 / 9.0, 0.05, 2000));
}

test "a camera that stood still moves nothing, to the last bit" {
    const still = camera(math.vec3(3, 2, 5));
    try std.testing.expectEqual(math.identity(), velocity_pass.reprojection(still, still));
}

test "a point that stood still goes from this frame's clip space to where the last frame drew it" {
    const now = camera(math.vec3(3, 2, 5));
    const before = camera(math.vec3(3.01, 2, 5));
    const across = velocity_pass.reprojection(now, before);
    var worst: f32 = 0;
    for ([_]f32{ 0.5, 3, 40, 900 }) |distance| {
        const point = math.vec4(0.3 * distance, -0.2 * distance, -distance, 1);
        const seen = zm.mul(point, now);
        const drawn = zm.mul(point, before);
        const moved = zm.mul(seen / zm.splat(zm.Vec, seen[3]), across);
        inline for (0..2) |axis| worst = @max(worst, @abs(moved[axis] / moved[3] - drawn[axis] / drawn[3]));
    }
    // A hundredth of a pixel at 4K is 5e-6 of the picture's half width. Worked
    // out in f32, the two matrices' rounding alone moves a point by more.
    errdefer std.debug.print("\n[reprojection] worst {e}\n", .{worst});
    try std.testing.expect(worst < 5e-6);
}
