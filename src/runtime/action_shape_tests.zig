//! Tests for how a stick and the mouse count (`runtime/action_shape.zig`).
const std = @import("std");
const shape = @import("action_shape.zig");
const input = @import("../scripting/input.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

fn at(rule: *const shape.Shape, x: f32, y: f32) ![2]f32 {
    var snapshot = input.InputSnapshot{};
    try snapshot.setAxis("leftx", x);
    try snapshot.setAxis("lefty", y);
    return .{ shape.shaped(rule, &snapshot, "leftx", x), shape.shaped(rule, &snapshot, "lefty", y) };
}

test "a shape of defaults is the dead zone alone, to the bit" {
    const plain = shape.Shape{};
    var step: f32 = -1;
    while (step <= 1) : (step += 0.01) {
        const read = try at(&plain, step, 0.4);
        try expectEqual(shape.applyDeadZone(step, 0.15), read[0]);
    }
}

test "a curve of 2 is gentle near the middle and still gets all the way" {
    const gentle = shape.Shape{ .dead_zone = 0, .curve = 2 };
    try expectApprox(@as(f32, 0.25), (try at(&gentle, 0.5, 0))[0], 1e-5);
    try expectApprox(@as(f32, -0.25), (try at(&gentle, -0.5, 0))[0], 1e-5);
    try expectEqual(@as(f32, 1), (try at(&gentle, 1, 0))[0]);
    // A curve nobody could mean is a straight line, never a NaN.
    for ([_]f32{ 0, -3, std.math.nan(f32) }) |nonsense| {
        try expectEqual(@as(f32, 0.5), shape.bend(0.5, nonsense));
    }
    try expect(std.math.isFinite(shape.bend(0.5, std.math.inf(f32))));
}

test "a stick that never gets there counts as all the way from its reach" {
    const worn = shape.Shape{ .dead_zone = 0.1, .reach = 0.8 };
    try expectEqual(@as(f32, 1), (try at(&worn, 0.8, 0))[0]);
    try expectEqual(@as(f32, 1), (try at(&worn, 0.95, 0))[0]);
    try expectEqual(@as(f32, 0), (try at(&worn, 0.1, 0))[0]);
    try expectApprox(@as(f32, 0.5), (try at(&worn, 0.45, 0))[0], 1e-5);
}

test "a round dead zone lets a stick pushed one way keep its small sideways part" {
    const cross = shape.Shape{ .dead_zone = 0.2 };
    const circle = shape.Shape{ .dead_zone = 0.2, .round = true };
    // Pushed almost straight up: each axis alone loses the sideways part.
    try expectEqual(@as(f32, 0), (try at(&cross, 0.15, 0.9))[0]);
    const read = try at(&circle, 0.15, 0.9);
    try expect(read[0] > 0.1);
    // The direction is the stick's own.
    try expectApprox(@as(f32, 0.15) / 0.9, read[0] / read[1], 1e-5);
    // Inside the circle nothing counts, whichever way.
    try expectEqual([2]f32{ 0, 0 }, try at(&circle, 0.13, 0.13));
    try expectEqual([2]f32{ 0, 0 }, try at(&circle, 0, 0));
}

test "the mouse has its own scale and curve and no dead zone" {
    var snapshot = input.InputSnapshot{};
    const rule = shape.Shape{ .dead_zone = 0.5, .curve = 3, .mouse_scale = 2 };
    try expectEqual(@as(f32, 0.2), shape.shaped(&rule, &snapshot, "mousedx", 0.1));
    const quick = shape.Shape{ .mouse_curve = 2 };
    try expectApprox(@as(f32, 0.01), shape.shaped(&quick, &snapshot, "mousedy", 0.1), 1e-6);
}

test "an axis at rest counts for nothing, whatever the shape and wherever the stick's other half is" {
    var snapshot = input.InputSnapshot{};
    try snapshot.setAxis("lefty", 0.9);
    for ([_]bool{ false, true }) |round| for ([_]f32{ 0, 0.2, 1, 2 }) |dead_zone| for ([_]f32{ 0, 0.5, 1 }) |reach| for ([_]f32{ 0, 0.5, 1, 3 }) |curve| {
        const any = shape.Shape{ .dead_zone = dead_zone, .reach = reach, .curve = curve, .round = round, .mouse_scale = 4, .mouse_curve = curve, .stick_scale = 3, .gyro_scale = 5 };
        for ([_][]const u8{ "leftx", "mousedx", "gyrox", "lefttrigger" }) |name| for ([_]f32{ 0, -0.0 }) |raw| {
            try expectEqual(0, @abs(shape.shaped(&any, &snapshot, name, raw)));
        };
    };
}
