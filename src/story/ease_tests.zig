//! Tests for the eases (`ease.zig`): each starts at 0 and ends at 1, and has
//! the shape its name promises.
const std = @import("std");
const testing = std.testing;
const ease = @import("ease.zig");

test "every ease starts at nothing and ends at everything, and stays there outside its time" {
    for (std.enums.values(ease.Ease)) |each| {
        try testing.expectApproxEqAbs(@as(f64, 0), ease.apply(each, 0), 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 1), ease.apply(each, 1), 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 0), ease.apply(each, -3), 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 1), ease.apply(each, 3), 1e-9);
    }
}

test "an ease has the shape its name says" {
    try testing.expectEqual(@as(f64, 0.25), ease.apply(.linear, 0.25));
    try testing.expectEqual(@as(f64, 0), ease.apply(.step, 0.99));
    try testing.expect(ease.apply(.in, 0.25) < 0.1);
    try testing.expect(ease.apply(.out, 0.25) > 0.5);
    try testing.expectApproxEqAbs(@as(f64, 0.5), ease.apply(.smooth, 0.5), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.5), ease.apply(.in_out, 0.5), 1e-12);
    var highest: f64 = 0;
    var turns: usize = 0;
    var before: f64 = 0;
    var rising = true;
    for (1..1001) |step| {
        const progress = @as(f64, @floatFromInt(step)) / 1000;
        highest = @max(highest, ease.apply(.overshoot, progress));
        const now = ease.apply(.bounce, progress);
        if ((now > before) != rising) {
            turns += 1;
            rising = !rising;
        }
        before = now;
        try testing.expect(now <= 1 + 1e-9);
    }
    try testing.expectApproxEqAbs(@as(f64, 1.1), highest, 0.001);
    // Down and up twice more after the first landing, and up for the last: 6.
    try testing.expectEqual(@as(usize, 6), turns);
}

test "a drawn curve passes where its handles pull it, and a straight one is linear" {
    for (0..11) |step| {
        const progress = @as(f64, @floatFromInt(step)) / 10;
        try testing.expectApproxEqAbs(progress, ease.drawn(.{ 0.25, 0.25, 0.75, 0.75 }, progress), 1e-6);
    }
    // The web's `ease` at half its time is a known number.
    try testing.expectApproxEqAbs(@as(f64, 0.8024), ease.drawn(.{ 0.25, 0.1, 0.25, 1.0 }, 0.5), 0.0005);
    // Time never runs backwards, whatever the handles say.
    var before: f64 = 0;
    for (0..101) |step| {
        const now = ease.drawn(.{ 5, 0, -5, 1 }, @as(f64, @floatFromInt(step)) / 100);
        try testing.expect(now >= before - 1e-9);
        before = now;
    }
}
