//! The pure half of the time controls (docs/TESTING.md → "Time controls"):
//! what a stretch of real time is worth at a speed, the preset ladder, and the
//! transform that points a camera along a pose.
const std = @import("std");
const api = @import("api.zig");
const time_controls = @import("time_controls.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a real second is sixty steps at 1x, fifteen at 0.25x and two hundred and forty at 4x" {
    // Summed frame by frame, the way a host folds its frames in: sixty 1/60 s
    // frames. The f32 `fixed_dt` is a hair over 1/60, which is why steps are
    // counted rather than seconds.
    for ([_]struct { scale: f32, steps: f64 }{
        .{ .scale = 1, .steps = 60 },
        .{ .scale = 0.25, .steps = 15 },
        .{ .scale = 0.5, .steps = 30 },
        .{ .scale = 4, .steps = 240 },
    }) |case| {
        var owed: f64 = 0;
        for (0..60) |_| owed += time_controls.stepsFor(1.0 / 60.0, case.scale);
        try expectApproxEqAbs(case.steps, owed, 1e-6);
    }
}

test "a stall is capped before it is scaled, and nothing is worth nothing" {
    // A two-second breakpoint is worth `max_advance_seconds` of play at any
    // speed — fast-forward does not turn a hitch into a burst of 120 steps.
    try expectApproxEqAbs(time_controls.max_advance_seconds * 60, time_controls.stepsFor(2.0, 1), 1e-9);
    try expectApproxEqAbs(time_controls.max_advance_seconds * 60 * 4, time_controls.stepsFor(2.0, 4), 1e-9);
    try expectEqual(@as(f64, 0), time_controls.stepsFor(0, 1));
    try expectEqual(@as(f64, 0), time_controls.stepsFor(-1, 1));
    try expectEqual(@as(f64, 0), time_controls.stepsFor(std.math.nan(f64), 1));
}

test "the speeds the op accepts are finite and inside the bounds" {
    try expect(time_controls.validScale(1));
    try expect(time_controls.validScale(api.min_time_scale));
    try expect(time_controls.validScale(api.max_time_scale));
    try expect(!time_controls.validScale(0));
    try expect(!time_controls.validScale(-1));
    try expect(!time_controls.validScale(api.max_time_scale + 0.5));
    try expect(!time_controls.validScale(std.math.inf(f32)));
    try expect(!time_controls.validScale(std.math.nan(f32)));
    for (time_controls.presets) |preset| try expect(time_controls.validScale(preset));
}

test "faster and slower walk the presets and stop at either end" {
    try expectEqual(@as(f32, 2), time_controls.faster(1));
    try expectEqual(@as(f32, 4), time_controls.faster(2));
    try expectEqual(@as(f32, 4), time_controls.faster(4));
    try expectEqual(@as(f32, 0.5), time_controls.slower(1));
    try expectEqual(@as(f32, 0.25), time_controls.slower(0.5));
    try expectEqual(@as(f32, 0.25), time_controls.slower(0.25));
    // A speed the agent set off the ladder moves to the next rung, not past it.
    try expectEqual(@as(f32, 1), time_controls.faster(0.7));
    try expectEqual(@as(f32, 0.5), time_controls.slower(0.7));
    try expectEqual(@as(f32, 0.25), time_controls.slower(0.1));
}

test "a speed is written the way the menu shows it" {
    var buffer: [16]u8 = undefined;
    try expectEqualStrings("0.25×", time_controls.label(&buffer, 0.25));
    try expectEqualStrings("1×", time_controls.label(&buffer, 1));
    try expectEqualStrings("4×", time_controls.label(&buffer, 4));
}

fn expectVec(expected: [3]f32, actual: math.Vec) !void {
    inline for (0..3) |lane| try expectApproxEqAbs(expected[lane], actual[lane], 1e-4);
}

test "a pose becomes a transform that looks where the pose looks" {
    // Level, looking down -X: forward and up come back exactly.
    const level = time_controls.poseTransform(.{ .position = .{ 1, 2, 3 }, .forward = .{ -1, 0, 0 }, .up = .{ 0, 1, 0 } }, math.vec3_one).?;
    try expectVec(.{ 1, 2, 3 }, level.position);
    try expectVec(.{ -1, 0, 0 }, level.forward());
    try expectVec(.{ 0, 1, 0 }, level.up());

    // An oblique view with an up that is not perpendicular: the forward is
    // kept and the up is made perpendicular to it in the plane they share.
    const oblique = time_controls.poseTransform(.{ .position = .{ 4.2, 3, 5.2 }, .forward = .{ -4.2, -2.4, -5.2 }, .up = .{ 0, 1, 0 } }, math.vec3_one).?;
    const forward = math.normalize3(math.vec3(-4.2, -2.4, -5.2));
    try expectVec(.{ forward[0], forward[1], forward[2] }, oblique.forward());
    try expectApproxEqAbs(@as(f32, 0), math.dot3(oblique.forward(), oblique.up())[0], 1e-5);
    try expect(oblique.up()[1] > 0);

    // Straight down, top-down: the up hint says which way -Z lies on screen.
    const down = time_controls.poseTransform(.{ .position = .{ 0, 14, 0 }, .forward = .{ 0, -1, 0 }, .up = .{ 0, 0, -1 } }, math.vec3_one).?;
    try expectVec(.{ 0, -1, 0 }, down.forward());
    try expectVec(.{ 0, 0, -1 }, down.up());

    // The camera's own scale is carried, not the view's (a view has none).
    const scaled = time_controls.poseTransform(.{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 0, -1 }, .up = .{ 0, 1, 0 } }, math.vec3(2, 2, 2)).?;
    try expectVec(.{ 2, 2, 2 }, scaled.scale);
}

test "a pose that cannot be a view is refused" {
    try expect(time_controls.poseTransform(.{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 0, 0 }, .up = .{ 0, 1, 0 } }, math.vec3_one) == null);
    try expect(time_controls.poseTransform(.{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 1, 0 }, .up = .{ 0, 1, 0 } }, math.vec3_one) == null);
    try expect(time_controls.poseTransform(.{ .position = .{ std.math.nan(f32), 0, 0 }, .forward = .{ 0, 0, -1 }, .up = .{ 0, 1, 0 } }, math.vec3_one) == null);
    try expect(time_controls.poseTransform(.{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 0, std.math.inf(f32) }, .up = .{ 0, 1, 0 } }, math.vec3_one) == null);
}
