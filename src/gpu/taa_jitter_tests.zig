const std = @import("std");
const taa_jitter = @import("taa_jitter.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");

test "the Halton sequence gives its known first terms" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), taa_jitter.halton(1, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), taa_jitter.halton(2, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), taa_jitter.halton(3, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), taa_jitter.halton(1, 3), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), taa_jitter.halton(2, 3), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 9.0), taa_jitter.halton(3, 3), 1e-6);
}

test "the jitter cycles through eight offsets inside half a pixel that average near zero" {
    var sum = [2]f32{ 0, 0 };
    for (0..taa_jitter.sequence_length) |frame| {
        const offset = taa_jitter.offset(frame);
        for (0..2) |axis| {
            try std.testing.expect(offset[axis] >= -0.5 and offset[axis] < 0.5);
            sum[axis] += offset[axis];
        }
    }
    try std.testing.expect(@abs(sum[0]) < 0.5 and @abs(sum[1]) < 0.5);
    try std.testing.expectEqual(taa_jitter.offset(3), taa_jitter.offset(3 + taa_jitter.sequence_length));
}

test "a jittered projection moves every point by exactly the pixels asked, perspective or orthographic" {
    const width: f32 = 200;
    const height: f32 = 100;
    const projections = [_]math.Mat{
        math.perspectiveFovRh(math.toRadians(60), width / height, 0.1, 100),
        math.orthographicOffCenterRh(-4, 4, 2, -2, 0.1, 100),
    };
    for (projections) |projection| {
        const moved = taa_jitter.jitterProjection(projection, .{ 0.25, -0.4 }, width, height);
        for ([_]math.Vec{ math.vec4(1, 0.5, -3, 1), math.vec4(-2, -1, -40, 1) }) |point| {
            const before = zm.mul(point, projection);
            const after = zm.mul(point, moved);
            const shift_x = (after[0] / after[3] - before[0] / before[3]) * 0.5 * width;
            const shift_y = -(after[1] / after[3] - before[1] / before[3]) * 0.5 * height;
            try std.testing.expectApproxEqAbs(@as(f32, 0.25), shift_x, 1e-3);
            try std.testing.expectApproxEqAbs(@as(f32, -0.4), shift_y, 1e-3);
            // Depth is untouched.
            try std.testing.expectApproxEqAbs(before[2] / before[3], after[2] / after[3], 1e-6);
        }
    }
}
