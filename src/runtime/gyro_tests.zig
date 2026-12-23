//! Tests for turning the controller (`runtime/gyro.zig`).
const std = @import("std");
const gyro = @import("gyro.zig");

const expect = std.testing.expect;
const frame: f32 = 1.0 / 60.0;

fn radians(degrees: f32) f32 {
    return std.math.degreesToRadians(degrees);
}

test "a turn to the right is to the right, a tilt up is up, and a view turns as far as the hands" {
    var one: gyro.Gyro = .{};
    var right: f32 = 0;
    var down: f32 = 0;
    // A quarter turn to the right in a quarter of a second, against the clock
    // about the axis that points up being to the left.
    for (0..15) |_| {
        const turned = one.step(.{ 0, radians(-360), 0 }, frame);
        right += turned[0] * gyro.full_speed * frame;
        down += turned[1] * gyro.full_speed * frame;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 90), right, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), down, 1e-6);
    // Its far end up is against the clock about the axis to its right.
    try expect(one.step(.{ radians(90), 0, 0 }, frame)[1] < 0);
    // Rolling it turns nothing.
    try expect(one.step(.{ 0, 0, radians(200) }, frame)[0] == 0);
}

test "what it says on the table is learned there, and never from a hand" {
    var one: gyro.Gyro = .{};
    const wrong: [3]f32 = .{ 0.01, -0.03, 0.02 };
    const before = one.step(wrong, frame);
    try expect(before[0] > 0);
    for (0..120) |index| {
        const wobble: f32 = if (index % 2 == 0) 0.002 else -0.002;
        _ = one.step(.{ wrong[0] + wobble, wrong[1] - wobble, wrong[2] }, frame);
    }
    const after = one.step(wrong, frame);
    try expect(@abs(after[0]) < @abs(before[0]) * 0.01 and @abs(after[1]) < 1e-5);
    // A hand that turns it slowly for as long is not a sensor that is out.
    var other: gyro.Gyro = .{};
    for (0..600) |index| {
        const tremble = 0.01 * @sin(@as(f32, @floatFromInt(index)) * 0.7);
        _ = other.step(.{ 0, 0.05 + tremble, 0 }, frame);
    }
    try std.testing.expectEqual(@as([3]f32, @splat(0)), other.zero);
    for (0..600) |_| _ = other.step(.{ 0, 0.2, 0 }, frame);
    try std.testing.expectEqual(@as([3]f32, @splat(0)), other.zero);
}

test "a hand that holds nearly still moves nearly nothing, and a broken number nothing at all" {
    var one: gyro.Gyro = .{};
    const calm = one.step(.{ 0, radians(-0.3), 0 }, frame);
    const quick = one.step(.{ 0, radians(-3), 0 }, frame);
    try std.testing.expectApproxEqAbs(calm[0] * 50, quick[0], 1e-4);
    try std.testing.expectEqual([2]f32{ 0, 0 }, one.step(.{ std.math.nan(f32), 1, 1 }, frame));
    try std.testing.expectEqual([2]f32{ 0, 0 }, one.step(.{ 1, std.math.inf(f32), 1 }, frame));
}
