//! Tests for the hand-held camera and the shake (`sway.zig`).
const std = @import("std");
const testing = std.testing;
const sway = @import("sway.zig");

test "noise is smooth, stays between -1 and 1, and a seed and a channel each make their own" {
    var before = sway.noise(0, 1, 0);
    var furthest_step: f32 = 0;
    var lowest: f32 = 1;
    var highest: f32 = -1;
    for (1..20_000) |step| {
        const now = sway.noise(@as(f64, @floatFromInt(step)) / 100, 1, 0);
        furthest_step = @max(furthest_step, @abs(now - before));
        lowest = @min(lowest, now);
        highest = @max(highest, now);
        before = now;
    }
    try testing.expect(lowest >= -1 and highest <= 1);
    try testing.expect(lowest < -0.8 and highest > 0.8);
    // A hundredth of a cell never moves it more than a few hundredths.
    try testing.expect(furthest_step < 0.05);
    try testing.expect(sway.noise(3.5, 1, 0) != sway.noise(3.5, 2, 0));
    try testing.expect(sway.noise(3.5, 1, 0) != sway.noise(3.5, 1, 1));
    try testing.expectEqual(sway.noise(3.5, 1, 0), sway.noise(3.5, 1, 0));
}

test "a hand-held camera sways centimetres and about a degree, and none at no strength" {
    var furthest: f32 = 0;
    var turned: f32 = 0;
    for (0..6000) |step| {
        const now = sway.handheld(@as(f64, @floatFromInt(step)) / 60, 1, 7);
        for (now.shift) |metres| furthest = @max(furthest, @abs(metres));
        for (now.turn) |degrees| turned = @max(turned, @abs(degrees));
    }
    try testing.expect(furthest > 0.015 and furthest < 0.035);
    try testing.expect(turned > 0.5 and turned < 1.0);
    try testing.expectEqual(sway.Sway{}, sway.handheld(12, 0, 7));
}

test "a shake dies away and is over at its end" {
    try testing.expectEqual(sway.Sway{}, sway.shake(3, 1, 0.5, 0));
    try testing.expectEqual(sway.Sway{}, sway.shake(3, 0.5, 0, 0));
    var early: f32 = 0;
    var late: f32 = 0;
    for (0..60) |step| {
        const time = @as(f64, @floatFromInt(step)) / 60;
        const first = sway.shake(time, 0.05, 0.5, 0);
        const last = sway.shake(time, 0.9, 0.5, 0);
        early = @max(early, @abs(first.shift[0]));
        late = @max(late, @abs(last.shift[0]));
    }
    try testing.expect(early > 0.3 and early <= 0.5);
    try testing.expect(late < 0.006);
}
