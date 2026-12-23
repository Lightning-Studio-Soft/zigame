const std = @import("std");
const perf = @import("perf.zig");
const Window = @import("frame_window.zig").Window;

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// Sixty pictures a second, and thirty.
const at_60 = perf.default_budget_ms;
const at_30 = 33.3;

fn sampleOf(scripts_ms: u64, render_ms: u64) perf.Sample {
    var sample = perf.Sample{ .tick_ns = (scripts_ms + 1) * ms, .others_ns = ms, .pictures = 1 };
    sample.systems[@backingInt(perf.System.scripts)] = scripts_ms * ms;
    sample.systems[@backingInt(perf.System.render)] = render_ms * ms;
    return sample;
}

test "a frame of the last second is the mean of those that did not stand out" {
    var samples: [30]perf.Sample = @splat(sampleOf(4, 2));
    // The level it began with, and a picture that took long to make.
    samples[0] = sampleOf(300, 90);
    samples[20] = sampleOf(4, 60);
    const window = Window.of(&samples, true, at_60);
    try testing.expectEqual(28, window.frames);
    try testing.expectApproxEqAbs(4, window.systemMs(.scripts), 1e-9);
    try testing.expectApproxEqAbs(2, window.systemMs(.render), 1e-9);
    try testing.expectApproxEqAbs(5, window.tickMs(), 1e-9);
    try testing.expectApproxEqAbs(2, window.drawMs(), 1e-9);
    try testing.expectApproxEqAbs(1, window.othersMs(), 1e-9);
    // What the slowest took is told beside it.
    try testing.expectApproxEqAbs(391, window.worst_ms, 1e-9);
}

test "the first frame there was says nothing of how fast the game is" {
    try testing.expectEqual(0, Window.of(&.{}, true, at_60).frames);
    try testing.expectEqual(0, Window.of(&.{sampleOf(300, 90)}, true, at_60).frames);
    try testing.expectEqual(0, Window.of(&.{sampleOf(300, 90)}, true, at_60).systemMs(.scripts));
    try testing.expectEqual(1, Window.of(&.{sampleOf(4, 2)}, false, at_60).frames);
    const two = Window.of(&.{ sampleOf(300, 90), sampleOf(4, 2) }, true, at_60);
    try testing.expectEqual(1, two.frames);
    try testing.expectApproxEqAbs(4, two.systemMs(.scripts), 1e-9);
}

test "thirty pictures a second owe two steps of the game each" {
    // As the editor has them: every step is a frame of its own.
    var samples: [30]perf.Sample = @splat(sampleOf(21, 2));
    for (&samples) |*sample| sample.screens_ns = ms;
    const window = Window.of(&samples, false, at_30);
    try testing.expectEqual(2, window.owed);
    try testing.expectApproxEqAbs(44, window.tickMs(), 1e-9);
    try testing.expectApproxEqAbs(42, window.systemMs(.scripts), 1e-9);
    try testing.expectApproxEqAbs(2, window.systemMs(.render), 1e-9);
    try testing.expectApproxEqAbs(1, window.screensMs(), 1e-9);
    try testing.expectApproxEqAbs(46, window.worst_ms, 1e-9);

    // As a window has them: each frame with its two steps.
    for (&samples) |*sample| {
        sample.steps = 2;
        sample.tick_ns *= 2;
        for (&sample.systems, 0..) |*ns, system| if (system != @backingInt(perf.System.render)) {
            ns.* *= 2;
        };
    }
    const whole = Window.of(&samples, false, at_30);
    try testing.expectApproxEqAbs(44, whole.tickMs(), 1e-9);
    try testing.expectApproxEqAbs(42, whole.systemMs(.scripts), 1e-9);
    try testing.expectApproxEqAbs(46, whole.worst_ms, 1e-9);
}

test "a display faster than the game has pictures between its steps" {
    // 144 pictures a second: five frames in twelve have a step.
    var samples: [48]perf.Sample = undefined;
    for (&samples, 0..) |*sample, index| {
        sample.* = sampleOf(9, 3);
        sample.screens_ns = ms;
        sample.picture_others_ns = ms / 4;
        if (index % 12 < 5) continue;
        sample.* = .{ .steps = 0, .pictures = 1, .screens_ns = ms, .others_ns = ms / 4, .picture_others_ns = ms / 4 };
        sample.systems[@backingInt(perf.System.render)] = 3 * ms;
    }
    const window = Window.of(&samples, false, at_60);
    try testing.expectEqual(48, window.frames);
    try testing.expectApproxEqAbs(10, window.tickMs(), 1e-9);
    try testing.expectApproxEqAbs(9, window.systemMs(.scripts), 1e-9);
    try testing.expectApproxEqAbs(3, window.drawMs(), 1e-9);
    try testing.expectApproxEqAbs(1, window.screensMs(), 1e-9);
    // Of a step, and of a picture.
    try testing.expectApproxEqAbs(1, window.othersMs(), 1e-9);
    // And in the editor, whose step has every picture since the last.
    for (&samples) |*sample| {
        sample.* = sampleOf(9, 6);
        sample.pictures = 2;
    }
    try testing.expectApproxEqAbs(3, Window.of(&samples, false, at_60).drawMs(), 1e-9);
}

test "a game without a picture is told by its steps" {
    var samples: [10]perf.Sample = @splat(.{ .tick_ns = 6 * ms });
    samples[4].tick_ns = 90 * ms;
    const window = Window.of(&samples, false, at_60);
    try testing.expectEqual(9, window.frames);
    try testing.expectApproxEqAbs(6, window.tickMs(), 1e-9);
    try testing.expectEqual(0, window.drawMs());
    try testing.expectApproxEqAbs(90, window.worst_ms, 1e-9);
}
