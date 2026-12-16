//! The sky's CPU half: the gradient, the panorama mapping, the yaw and the
//! bilinear read — the functions the image-based lighting is built from and
//! `shaders/environment.wgsl` repeats line for line.
const std = @import("std");
const sky = @import("sky.zig");

fn expectVec(expected: sky.Vec3, actual: sky.Vec3, tolerance: f32) !void {
    for (0..3) |index| try std.testing.expectApproxEqAbs(expected[index], actual[index], tolerance);
}

test "the gradient is the zenith overhead, the horizon at eye level and the ground below" {
    const gradient = sky.Gradient{ .zenith = .{ 0, 0, 1 }, .horizon = .{ 1, 1, 1 }, .ground = .{ 0, 1, 0 } };
    try expectVec(.{ 0, 0, 1 }, gradient.at(1), 1e-6);
    try expectVec(.{ 1, 1, 1 }, gradient.at(0), 1e-6);
    try expectVec(.{ 0, 1, 0 }, gradient.at(-1), 1e-6);
    // sqrt(0.25) = 0.5: halfway between horizon and zenith.
    try expectVec(.{ 0.5, 0.5, 1 }, gradient.at(0.25), 1e-6);
    try expectVec(.{ 0.5, 1, 0.5 }, gradient.at(-0.25), 1e-6);
    // Out-of-range input clamps rather than extrapolating.
    try expectVec(.{ 0, 0, 1 }, gradient.at(7), 1e-6);
    const flat = sky.Gradient.uniform(.{ 0.2, 0.3, 0.4 });
    try expectVec(.{ 0.2, 0.3, 0.4 }, flat.at(0.6), 1e-6);
    try expectVec(.{ 0.2, 0.3, 0.4 }, flat.at(-0.9), 1e-6);
}

test "the panorama mapping puts forward at the centre and round-trips" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sky.equirectUv(.{ 0, 0, -1 })[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sky.equirectUv(.{ 0, 0, -1 })[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), sky.equirectUv(.{ 0, 1, 0 })[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), sky.equirectUv(.{ 0, -1, 0 })[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), sky.equirectUv(.{ 1, 0, 0 })[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sky.equirectUv(.{ -1, 0, 0 })[0], 1e-6);
    // Not normalised is fine.
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), sky.equirectUv(.{ 5, 0, 0 })[0], 1e-6);
    // A zero direction does not divide by zero.
    try std.testing.expectEqual([2]f32{ 0.5, 0.5 }, sky.equirectUv(.{ 0, 0, 0 }));

    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..200) |_| {
        const u = random.float(f32);
        const v = 0.01 + random.float(f32) * 0.98;
        const direction = sky.directionOfUv(u, v);
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
        try std.testing.expectApproxEqAbs(@as(f32, 1), length, 1e-5);
        const back = sky.equirectUv(direction);
        try std.testing.expectApproxEqAbs(v, back[1], 1e-4);
        // u wraps: 0 and 1 are the same meridian.
        const du = @abs(u - back[0]);
        try std.testing.expect(du < 1e-4 or @abs(du - 1) < 1e-4);
    }
}

test "a panorama turned 90 degrees shows its forward on the left" {
    // Turned +90° about +Y, the file's forward (-Z) is seen looking along -X.
    const turned = sky.unrotate(.{ -1, 0, 0 }, 0, 1);
    try expectVec(.{ 0, 0, -1 }, turned, 1e-6);
    // No turn is the identity.
    try expectVec(.{ 0.3, 0.4, -0.5 }, sky.unrotate(.{ 0.3, 0.4, -0.5 }, 1, 0), 1e-6);
}

test "the bilinear read repeats around and clamps top and bottom" {
    var rgb = [_]f32{
        1, 0, 0, 0, 1, 0, // top row: red, green
        0, 0, 1, 1, 1, 1, // bottom row: blue, white
    };
    const panorama = sky.Panorama{ .width = 2, .height = 2, .rgb = &rgb };
    // Texel centres read exactly.
    try expectVec(.{ 1, 0, 0 }, panorama.sample(0.25, 0.25), 1e-6);
    try expectVec(.{ 1, 1, 1 }, panorama.sample(0.75, 0.75), 1e-6);
    // The seam at u = 0 averages the last column with the first.
    try expectVec(.{ 0.5, 0.5, 0 }, panorama.sample(0.0, 0.25), 1e-6);
    // Above the top row it clamps (no wrap into the bottom row).
    try expectVec(.{ 1, 0, 0 }, panorama.sample(0.25, 0.0), 1e-6);
}
