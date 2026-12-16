//! `sprite_basis.fromMatrix` against the way the sprite pass used to get
//! the basis: decompose the world matrix into a `Transform`, then
//! `fromTransform`. One answer, to rounding, for rotated, scaled and
//! mirrored sprites.

const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const hierarchy = @import("../scene/hierarchy.zig");
const sprite_basis = @import("sprite_basis.zig");

fn expectNear(expected: math.Vec, actual: math.Vec, scale: f32) !void {
    const tolerance = 1e-5 * @max(scale, 1.0);
    inline for (0..3) |lane| {
        if (@abs(expected[lane] - actual[lane]) > tolerance) {
            std.debug.print("lane {d}: expected {d}, found {d} (tolerance {d})\n", .{ lane, expected[lane], actual[lane], tolerance });
            return error.TestExpectedApproxEqAbs;
        }
    }
}

fn expectSameBasis(transform: Transform, local_center: [2]f32, half_extent: [2]f32) !void {
    const world = transform.toMat4();
    const decomposed = hierarchy.decompose(world);
    const old = sprite_basis.fromTransform(&decomposed, local_center, half_extent);
    const new = sprite_basis.fromMatrix(world, local_center, half_extent);
    const reach = @abs(transform.position[0]) + @abs(transform.position[1]) + @abs(transform.position[2]) +
        (@abs(transform.scale[0]) + @abs(transform.scale[1])) * (@abs(local_center[0]) + @abs(local_center[1]) + half_extent[0] + half_extent[1]);
    try expectNear(old.center, new.center, reach);
    try expectNear(old.right, new.right, reach);
    try expectNear(old.up, new.up, reach);
}

test "an unrotated sprite and a 2D-rotated one: the matrix's rows are the basis" {
    try expectSameBasis(.{ .position = math.vec3(120, -40, 0) }, .{ 0, 0 }, .{ 16, 16 });
    try expectSameBasis(.{
        .position = math.vec3(3, 4, 0),
        .rotation = zm.quatFromAxisAngle(math.vec3(0, 0, 1), 0.7),
        .scale = math.vec3(2, 0.5, 1),
    }, .{ 4, -2 }, .{ 8, 3 });
}

test "a mirrored sprite (a negative scale on X, on Y, on both) keeps its basis" {
    for ([_][3]f32{ .{ -1, 1, 1 }, .{ 1, -1, 1 }, .{ -2, -3, 1 }, .{ 1, 1, -1 } }) |scale| {
        try expectSameBasis(.{
            .position = math.vec3(-7, 2, 1),
            .rotation = zm.quatFromAxisAngle(math.vec3(0, 0, 1), -1.2),
            .scale = math.vec3(scale[0], scale[1], scale[2]),
        }, .{ 1.5, 0.25 }, .{ 4, 6 });
    }
}

test "random positions, rotations and scales: one basis to rounding" {
    var prng = std.Random.DefaultPrng.init(0x5b1e);
    const random = prng.random();
    for (0..2000) |_| {
        const axis = zm.normalize3(math.vec3(random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5 + 1e-3));
        var scale: [3]f32 = undefined;
        for (&scale) |*lane| {
            lane.* = (0.1 + random.float(f32) * 9.9) * (if (random.boolean()) @as(f32, -1) else 1);
        }
        try expectSameBasis(.{
            .position = math.vec3((random.float(f32) - 0.5) * 2000, (random.float(f32) - 0.5) * 2000, (random.float(f32) - 0.5) * 20),
            .rotation = zm.quatFromAxisAngle(axis, random.float(f32) * 6.283),
            .scale = math.vec3(scale[0], scale[1], scale[2]),
        }, .{ (random.float(f32) - 0.5) * 64, (random.float(f32) - 0.5) * 64 }, .{ random.float(f32) * 32, random.float(f32) * 32 });
    }
}
