//! Tests for the camera's line through points (`camera_path.zig`).
const std = @import("std");
const testing = std.testing;
const camera_path = @import("camera_path.zig");
const math = @import("../math/vec.zig");

fn distance(first: math.Vec, second: math.Vec) f32 {
    return math.length3(second - first)[0];
}

test "the line starts at the first point, goes through every one and ends at the last" {
    const points = [_][3]f32{ .{ 0, 2, 8 }, .{ 4, 2, 4 }, .{ 6, 3, 0 }, .{ 6, 5, -9 } };
    try testing.expect(distance(camera_path.at(&points, 0).position, math.vec3(0, 2, 8)) < 1e-4);
    try testing.expect(distance(camera_path.at(&points, 1).position, math.vec3(6, 5, -9)) < 1e-3);
    for (points) |each| {
        var nearest: f32 = 1000;
        for (0..2001) |step| {
            const spot = camera_path.at(&points, @as(f32, @floatFromInt(step)) / 2000);
            nearest = @min(nearest, distance(spot.position, math.vec3(each[0], each[1], each[2])));
        }
        try testing.expect(nearest < 0.02);
    }
}

test "the pace is even though the points are not" {
    // A metre, then twenty: by the points alone the camera would crawl and then fly.
    const points = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 21, 0, 3 } };
    const total = camera_path.length(&points);
    try testing.expect(total > 21 and total < 22.5);
    var before = camera_path.at(&points, 0).position;
    for (1..101) |step| {
        const now = camera_path.at(&points, @as(f32, @floatFromInt(step)) / 100).position;
        try testing.expectApproxEqAbs(total / 100, distance(before, now), total / 100 * 0.05);
        before = now;
    }
}

test "one point is a place, two are a straight line, and points on top of each other break nothing" {
    const one = [_][3]f32{.{ 3, 4, 5 }};
    try testing.expectEqual(math.vec3(3, 4, 5), camera_path.at(&one, 0.7).position);
    const two = [_][3]f32{ .{ 0, 0, 0 }, .{ 10, 0, 0 } };
    const middle = camera_path.at(&two, 0.5);
    try testing.expect(distance(middle.position, math.vec3(5, 0, 0)) < 1e-3);
    try testing.expect(distance(middle.direction, math.vec3(1, 0, 0)) < 1e-4);
    const same = [_][3]f32{ .{ 1, 1, 1 }, .{ 1, 1, 1 }, .{ 1, 1, 1 } };
    const spot = camera_path.at(&same, 0.5);
    inline for (0..3) |axis| try testing.expect(std.math.isFinite(spot.position[axis]) and std.math.isFinite(spot.direction[axis]));
}
