//! `frame_clock.zig`: the compositor's jitter filtered out, hitches passed
//! through, real time kept.
const std = @import("std");
const FrameClock = @import("frame_clock.zig").FrameClock;

const refresh_60: f64 = 1.0 / 60.0;
/// One tick of a compositor running at 144 Hz.
const tick_144: f64 = 1.0 / 144.0;

/// A person's machine: a 60 Hz panel shown through a 144 Hz compositor. Five
/// refreshes are twelve ticks, and the loop wakes 2, 3, 2, 3, 2 ticks apart.
fn compositorInterval(frame: usize) f64 {
    const ticks = [_]f64{ 2, 3, 2, 3, 2 };
    return ticks[frame % ticks.len] * tick_144;
}

test "a 60 Hz panel through a 144 Hz compositor: the loop wakes 14 or 21 ms apart, the clock answers 16.7 every frame" {
    var clock = FrameClock{};
    var real: f64 = 0;
    var shown: f64 = 0;
    var widest: f64 = 0;
    for (0..3000) |frame| {
        const interval = compositorInterval(frame);
        const seconds = clock.next(interval);
        real += interval;
        shown += seconds;
        if (frame >= 120) widest = @max(widest, @abs(seconds - refresh_60));
        // Never more than a period from real time, however the ticks fall.
        try std.testing.expect(@abs(real - shown) < refresh_60);
    }
    // Raw, the frames would be 2.8 and 4.2 ms off the period; filtered they
    // are within half a millisecond.
    try std.testing.expect(widest < 0.0005);
}

test "a steady 60 Hz loop with timer jitter keeps the period and real time" {
    var clock = FrameClock{};
    var random = std.Random.DefaultPrng.init(3);
    var real: f64 = 0;
    var shown: f64 = 0;
    var carry: f64 = 0;
    for (0..2000) |frame| {
        const offset = (random.random().float(f64) - 0.5) * 0.0014;
        const interval = refresh_60 + offset - carry;
        carry = offset;
        const seconds = clock.next(interval);
        real += interval;
        shown += seconds;
        if (frame >= 60) try std.testing.expect(@abs(seconds - refresh_60) < 0.0003);
    }
    try std.testing.expect(@abs(real - shown) < refresh_60);
}

test "a missed refresh is real time lost: the frame takes all of it" {
    var clock = FrameClock{};
    for (0..200) |_| _ = clock.next(refresh_60);
    const hitch = clock.next(2 * refresh_60);
    try std.testing.expect(hitch >= 2 * refresh_60 - 0.0002);
    // …and the next frame is a period again, not a payback.
    try std.testing.expectApproxEqAbs(refresh_60, clock.next(refresh_60), 0.0002);
    // A stall (a window drag, a load) the same, whole.
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), clock.next(0.25), 0.0005);
    try std.testing.expectApproxEqAbs(refresh_60, clock.next(refresh_60), 0.0005);
}

test "a window moved to a 144 Hz display follows its period within a second" {
    var clock = FrameClock{};
    var real: f64 = 0;
    var shown: f64 = 0;
    for (0..300) |_| {
        real += refresh_60;
        shown += clock.next(refresh_60);
    }
    const period_144 = 1.0 / 144.0;
    for (0..432) |frame| {
        real += period_144;
        const seconds = clock.next(period_144);
        shown += seconds;
        try std.testing.expect(@abs(real - shown) < refresh_60 + 0.0001);
        if (frame >= 144) try std.testing.expectApproxEqAbs(period_144, seconds, 0.0003);
    }
}

test "a window moved to a 60 Hz display, or a game settled at 30 fps, is a new period, not a hitch for ever" {
    var clock = FrameClock{};
    const period_144 = 1.0 / 144.0;
    for (0..300) |_| _ = clock.next(period_144);
    var real: f64 = 0;
    var shown: f64 = 0;
    for (0..240) |frame| {
        real += refresh_60;
        const seconds = clock.next(refresh_60);
        shown += seconds;
        try std.testing.expect(@abs(real - shown) < refresh_60 + 0.0001);
        if (frame >= 60) try std.testing.expectApproxEqAbs(refresh_60, seconds, 0.0003);
    }
    // 30 fps on the 60 Hz panel: every frame two refreshes, filtered as such.
    for (0..240) |frame| {
        const seconds = clock.next(2 * refresh_60);
        if (frame >= 60) try std.testing.expectApproxEqAbs(2 * refresh_60, seconds, 0.0003);
    }
    // …and a dip back to 60 is jitter of that period's own, not a stall.
    try std.testing.expect(clock.next(refresh_60) > 0.02);
}

test "ten minutes of a 59.94 Hz panel keep real time to within a frame" {
    var clock = FrameClock{};
    const period = 1001.0 / 60000.0;
    var real: f64 = 0;
    var shown: f64 = 0;
    for (0..36_000) |_| {
        real += period;
        shown += clock.next(period);
    }
    try std.testing.expect(@abs(real - shown) < period);
}

test "the first frames take real time, and nonsense counts as none" {
    var clock = FrameClock{};
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), clock.next(0.02), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), clock.next(0.01), 1e-12);
    try std.testing.expectEqual(@as(f64, 0), clock.next(-1));
    try std.testing.expectEqual(@as(f64, 0), clock.next(std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0), clock.next(std.math.inf(f64)));
}
