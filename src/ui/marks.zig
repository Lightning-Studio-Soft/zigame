//! **The small drawings that need no font** (`layout.Mark`), as lines in a box of 1 by 1:
//! what the painter draws (`gpu/hud_dvui.zig`), and what the web page's own table says
//! again (`markLines` in web/zigame-ui.js). The triangles are theirs.
const std = @import("std");
const Mark = @import("layout.zig").Mark;

/// One line through some points, `thick` of the box's width wide.
pub const Line = struct {
    points: []const [2]f32,
    thick: f32,
};

const cross = [_]Line{
    .{ .points = &.{ .{ 0.1, 0.1 }, .{ 0.9, 0.9 } }, .thick = 0.13 },
    .{ .points = &.{ .{ 0.9, 0.1 }, .{ 0.1, 0.9 } }, .thick = 0.13 },
};
/// The body of a lock is one thick line.
const body = Line{ .points = &.{ .{ 0.12, 0.74 }, .{ 0.88, 0.74 } }, .thick = 0.5 };
const lock = [_]Line{
    body,
    .{ .points = &.{ .{ 0.27, 0.56 }, .{ 0.27, 0.3 }, .{ 0.34, 0.14 }, .{ 0.5, 0.07 }, .{ 0.66, 0.14 }, .{ 0.73, 0.3 }, .{ 0.73, 0.56 } }, .thick = 0.12 },
};
const unlock = [_]Line{
    body,
    .{ .points = &.{ .{ 0.27, 0.56 }, .{ 0.27, 0.3 }, .{ 0.34, 0.14 }, .{ 0.5, 0.07 }, .{ 0.66, 0.14 }, .{ 0.73, 0.28 } }, .thick = 0.12 },
};
const grip = [_]Line{
    .{ .points = &.{ .{ 0.86, 0.2 }, .{ 0.2, 0.86 } }, .thick = 0.08 },
    .{ .points = &.{ .{ 0.86, 0.5 }, .{ 0.5, 0.86 } }, .thick = 0.08 },
    .{ .points = &.{ .{ 0.86, 0.78 }, .{ 0.78, 0.86 } }, .thick = 0.08 },
};

/// The lines of a mark; none for one that is drawn another way.
pub fn linesOf(mark: Mark) []const Line {
    return switch (mark) {
        .cross => &cross,
        .lock => &lock,
        .unlock => &unlock,
        .grip => &grip,
        .none, .up, .down, .left, .right, .tick => &.{},
    };
}

/// The most points one of them has.
pub const max_points: usize = 8;

test "ui.marks: every line of a mark is in its box and has room in the painter" {
    for (std.enums.values(Mark)) |mark| for (linesOf(mark)) |line| {
        try std.testing.expect(line.points.len >= 2 and line.points.len <= max_points);
        try std.testing.expect(line.thick > 0 and line.thick <= 0.5);
        for (line.points) |point| for (point) |number| try std.testing.expect(number >= 0 and number <= 1);
    };
    try std.testing.expect(linesOf(.lock).len != 0 and linesOf(.tick).len == 0);
}
