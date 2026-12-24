//! `Timeline`'s own parts: its clock, and the hold on the skip button.
const std = @import("std");
const testing = std.testing;
const timeline = @import("timeline.zig");
const Timeline = timeline.Timeline;

test "a new time line does nothing, and is skipped with a held ui_back" {
    const line: Timeline = .{};
    try testing.expect(!line.isOn());
    try testing.expectEqualStrings("ui_back", line.getSkipAction());
    try testing.expectEqualStrings("", line.getFile());
    try testing.expectEqual(@as(f32, 0), line.skipProgress());
}

test "a restart goes to the end the clock runs from; a seek only moves the clock" {
    var line: Timeline = .{ .state = .done, .time = 8, .seen_time = 8, .seen_state = .done, .waiting = true };
    line.held[3] = 0.3;
    line.asked = 1;
    try testing.expectApproxEqAbs(@as(f32, 0.5), line.skipProgress(), 1e-6);
    line.restart(8);
    try testing.expectEqual(@as(f64, 0), line.time);
    try testing.expectEqual(timeline.State.playing, line.state);
    try testing.expect(!line.waiting and line.asked == 0 and line.skipProgress() == 0);
    line.speed = -1;
    line.restart(8);
    try testing.expectEqual(@as(f64, 8), line.time);
    line.state = .paused;
    line.seek(3.5);
    try testing.expectEqual(timeline.State.paused, line.state);
    try testing.expectEqual(@as(f64, 3.5), line.time);
}

test "a path longer than its room is cut, never written past it" {
    var line: Timeline = .{};
    const long: [300]u8 = @splat('a');
    line.setFile(&long);
    try testing.expectEqual(timeline.path_capacity - 1, line.getFile().len);
    line.setFile("timelines/a.timeline.json");
    try testing.expectEqualStrings("timelines/a.timeline.json", line.getFile());
    line.setSkipAction("skip");
    try testing.expectEqualStrings("skip", line.getSkipAction());
}
