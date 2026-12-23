const std = @import("std");
const steady = @import("steady.zig");

const testing = std.testing;
const ms = std.time.ns_per_ms;

fn meanMsOf(comptime costs_ms: []const u64, from_start: bool) f64 {
    var costs: [costs_ms.len]u64 = undefined;
    for (&costs, costs_ms) |*cost, value| cost.* = value * ms;
    var counts: [costs_ms.len]bool = undefined;
    steady.mark(&costs, from_start, &counts);
    return steady.mean(&costs, &counts) / ms;
}

test "the first frames after a start are left out as soon as one is quicker" {
    // A level loaded, shaders made, and the graphics card woken up.
    try testing.expectEqual(2, meanMsOf(&.{ 300, 88, 20, 2, 2, 2 }, true));
    try testing.expectEqual(2, meanMsOf(&.{ 300, 88, 20, 9, 2 }, true));
    try testing.expectEqual(20, meanMsOf(&.{ 300, 88, 20 }, true));
    // One alone is all there is.
    try testing.expectEqual(300, meanMsOf(&.{300}, true));
    try testing.expectEqual(0, meanMsOf(&.{}, true));
    // Not the first there were: a game that takes that long now.
    try testing.expectEqual(155, meanMsOf(&.{ 300, 300, 10, 10 }, false));
}

test "one long frame in a second is left out, and a game that has many of them is like that" {
    var costs: [steady.frames]u64 = @splat(5 * ms);
    var counts: [steady.frames]bool = undefined;
    costs[40] = 900 * ms;
    steady.mark(&costs, false, &counts);
    try testing.expectEqual(5 * ms, steady.mean(&costs, &counts));
    try testing.expect(!counts[40] and counts[39] and counts[41]);
    // A step that takes 40 ms every third frame.
    for (&costs, 0..) |*cost, index| cost.* = if (index % 3 == 0) 40 * ms else 5 * ms;
    steady.mark(&costs, false, &counts);
    try testing.expectApproxEqAbs(@as(f64, 50.0 / 3.0), steady.mean(&costs, &counts) / ms, 1e-9);
    // And a game that is slow in all of them.
    @memset(&costs, 45 * ms);
    steady.mark(&costs, true, &counts);
    try testing.expectEqual(45 * ms, steady.mean(&costs, &counts));
}

test "a little longer than the others is no stutter" {
    try testing.expectApproxEqAbs(@as(f64, 1.6), meanMsOf(&.{ 1, 1, 4, 1, 1 }, false), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 12), meanMsOf(&.{ 10, 10, 16, 12 }, false), 1e-9);
}

test "steady: any number of costs, second by second, without the first ones and those that stood out" {
    var running: steady.Running = .{};
    try std.testing.expectEqual(null, running.meanMs());
    for (0..200) |frame| running.add(switch (frame) {
        // Drawn cold.
        0 => 300 * std.time.ns_per_ms,
        1 => 40 * std.time.ns_per_ms,
        // A level, and garbage.
        90, 150 => 80 * std.time.ns_per_ms,
        else => 3 * std.time.ns_per_ms,
    });
    try std.testing.expectApproxEqAbs(@as(f64, 3), running.meanMs().?, 1e-9);
}
