//! The views' arithmetic (`lane_views_grid.zig`): the grid's shape for every
//! count the design names, the scroll below the minimum, which views a
//! maximised or compared pane shows, a lane's state and the age words.
const std = @import("std");
const grid = @import("lane_views_grid.zig");

const testing = std.testing;
const expectEqual = testing.expectEqual;

/// The default 1280×720 window's pane at scale 1.
fn defaultPane() grid.Area {
    return .{ .width = 790, .height = 620, .gap = 4, .label = 24, .min_width = 240, .min_height = 135 };
}

test "lane_views: the grid is main first in reading order: columns = ceil(sqrt(views)), rows = ceil(views / columns)" {
    const cases = [_]struct { views: usize, columns: usize, rows: usize }{
        .{ .views = 1, .columns = 1, .rows = 1 },
        // One lane: two views side by side.
        .{ .views = 2, .columns = 2, .rows = 1 },
        // Two or three: 2×2.
        .{ .views = 3, .columns = 2, .rows = 2 },
        .{ .views = 4, .columns = 2, .rows = 2 },
        // Four or five: 3×2.
        .{ .views = 5, .columns = 3, .rows = 2 },
        .{ .views = 6, .columns = 3, .rows = 2 },
        // Up to eight: 3×3.
        .{ .views = 7, .columns = 3, .rows = 3 },
        .{ .views = 9, .columns = 3, .rows = 3 },
    };
    for (cases) |case| {
        const plan = grid.plan(defaultPane(), case.views);
        try expectEqual(case.columns, plan.columns);
        try expectEqual(case.rows, plan.rows);
        try testing.expect(!plan.scrolls);
        // Every cell is inside the pane, on whole pixels, and none overlaps the next.
        for (0..case.views) |index| {
            const cell = plan.cell(index).?;
            try testing.expect(cell.x + cell.w <= 790 and cell.y + cell.h <= 620);
            try expectEqual(@round(cell.x), cell.x);
            try expectEqual(@round(cell.w), cell.w);
            if (index % plan.columns != 0) {
                const left = plan.cell(index - 1).?;
                try expectEqual(left.x + left.w + 4, cell.x);
            }
        }
        // An empty cell is left empty: there is no cell past the last view.
        try expectEqual(@as(?grid.Cell, null), plan.cell(case.views));
    }
    // The design's sizes at the default window: a 2×2 cell is about 395×310.
    const two_by_two = grid.plan(defaultPane(), 4);
    try expectEqual(@as(f32, 393), two_by_two.cell_w);
    try expectEqual(@as(f32, 308), two_by_two.cell_h);
}

test "lane_views: below a view's minimum the columns that fit are kept and the grid scrolls down" {
    // Sixteen views would be 4 columns of 196 px: under 240, so three columns of six rows.
    const plan = grid.plan(defaultPane(), 16);
    try expectEqual(@as(usize, 3), plan.columns);
    try expectEqual(@as(usize, 6), plan.rows);
    try testing.expect(plan.scrolls);
    try expectEqual(@as(f32, 135 + 24), plan.cell_h);
    try expectEqual(@as(f32, 6 * 159 + 5 * 4), plan.content_h);
    try testing.expect(plan.cell_w >= 240);
    // A pane narrower than one minimum still has its one column.
    var narrow = defaultPane();
    narrow.width = 200;
    const one = grid.plan(narrow, 3);
    try expectEqual(@as(usize, 1), one.columns);
    try expectEqual(@as(usize, 3), one.rows);
}

test "lane_views: a maximised view has the pane, a compare shows main and its lane, a gone view shows the grid" {
    var out: [8]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, grid.shown(.grid, 3, &out));
    try testing.expectEqualSlices(usize, &.{2}, grid.shown(.{ .maximised = 2 }, 3, &out));
    try testing.expectEqualSlices(usize, &.{0}, grid.shown(.{ .maximised = 0 }, 3, &out));
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, grid.shown(.{ .compare = 2 }, 3, &out));
    // The lane went away: the grid again.
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, grid.shown(.{ .maximised = 2 }, 2, &out));
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, grid.shown(.{ .compare = 5 }, 2, &out));
    // Main never compares with itself.
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, grid.shown(.{ .compare = 0 }, 2, &out));
}

test "lane_views: a lane's state: the chat's mark first, then what its worker says" {
    try expectEqual(grid.State.waiting, grid.stateOf(.waiting, .running, 1));
    try expectEqual(grid.State.done, grid.stateOf(.done, .stopped, null));
    try expectEqual(grid.State.failed, grid.stateOf(.done, .crashed, null));
    try expectEqual(grid.State.failed, grid.stateOf(.none, .crashed, null));
    try expectEqual(grid.State.working, grid.stateOf(.none, .running, 3));
    try expectEqual(grid.State.working, grid.stateOf(.none, .starting, null));
    try expectEqual(grid.State.idle, grid.stateOf(.none, .running, 60));
    try expectEqual(grid.State.idle, grid.stateOf(.none, .running, null));
    try expectEqual(grid.State.idle, grid.stateOf(.none, .stopped, null));
    try testing.expectEqualStrings("waiting for you", grid.State.waiting.word());
}

test "lane_views: ages read in the fewest words, and a picture is stale past three frames and a second" {
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("now", grid.ageText(&buffer, 0));
    try testing.expectEqualStrings("12 s", grid.ageText(&buffer, 12));
    try testing.expectEqualStrings("4 min", grid.ageText(&buffer, 4 * 60 + 59));
    try testing.expectEqualStrings("3 h", grid.ageText(&buffer, 3 * 3600 + 1));
    try testing.expectEqualStrings("2 d", grid.ageText(&buffer, 2 * 86400));
    try testing.expect(!grid.isStale(900, grid.focused_interval_ms));
    try testing.expect(grid.isStale(1001, grid.focused_interval_ms));
    try testing.expect(!grid.isStale(1001, 500));
    try testing.expect(grid.isStale(1501, 500));
    try expectEqual(@as(u32, 33), grid.intervalFor(true));
    try expectEqual(@as(u32, 100), grid.intervalFor(false));
}
