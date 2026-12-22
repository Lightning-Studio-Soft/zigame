//! The transcript's walk as numbers (`transcript_window.zig`): which entries a
//! pass draws, which become one spacer, and that the spacers add up to exactly
//! the rows they stand in for.
const std = @import("std");
const transcript_window = @import("transcript_window.zig");

const Band = transcript_window.Band;
const Heights = transcript_window.Heights;
const Walker = transcript_window.Walker;
const Step = transcript_window.Step;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Every entry may be skipped, except the ones listed.
const Rows = struct {
    pinned: []const usize = &.{},

    pub fn canSkip(self: Rows, index: usize) bool {
        return std.mem.indexOfScalar(usize, self.pinned, index) == null;
    }
};

/// What a walk did: the entries drawn, the spacers, and the column's height.
const Walk = struct {
    drawn: std.ArrayListUnmanaged(usize) = .empty,
    spacers: std.ArrayListUnmanaged(transcript_window.Spacer) = .empty,
    /// The column's content height as dvui would lay it out: every child's
    /// height plus a gap between each two (a drawn row is laid out at its
    /// remembered height).
    column_height: f32 = 0,

    fn deinit(self: *Walk) void {
        self.drawn.deinit(std.testing.allocator);
        self.spacers.deinit(std.testing.allocator);
    }
};

fn walk(heights: []const f32, band: Band, gap: f32, scale: f32, rows: Rows) !Walk {
    var result: Walk = .{};
    errdefer result.deinit();
    var walker: Walker = .{ .heights = heights, .top = 0, .gap = gap, .scale = scale, .band = band };
    var children: usize = 0;
    var visited: usize = 0;
    while (walker.next(rows)) |step| {
        switch (step) {
            .draw => |index| {
                try expectEqual(visited, index);
                visited += 1;
                try result.drawn.append(std.testing.allocator, index);
                result.column_height += heights[index];
            },
            .spacer => |run| {
                try expectEqual(visited, run.first);
                try expect(run.count > 0);
                visited += run.count;
                try result.spacers.append(std.testing.allocator, run);
                result.column_height += run.height;
            },
        }
        children += 1;
    }
    try expectEqual(heights.len, visited);
    if (children > 1) result.column_height += gap * @as(f32, @floatFromInt(children - 1));
    return result;
}

fn fullHeight(heights: []const f32, gap: f32) f32 {
    var total: f32 = 0;
    for (heights) |height| total += height;
    if (heights.len > 1) total += gap * @as(f32, @floatFromInt(heights.len - 1));
    return total;
}

test "three hundred measured cards at the bottom of the chat draw only the ones near the viewport" {
    var heights: [300]f32 = @splat(40);
    // The viewport shows the last 500 px of a 300 * 48 - 8 = 14392 px column.
    const column = fullHeight(&heights, 8);
    const band = Band.aroundBy(column - 500, 500, 500);
    var result = try walk(&heights, band, 8, 1, .{});
    defer result.deinit();
    // 500 px visible + 500 above it in the margin: ~21 rows of 48 px.
    try expect(result.drawn.items.len <= 24);
    try expect(result.drawn.items.len >= 20);
    // Everything above is ONE spacer, and nothing below the last row.
    try expectEqual(@as(usize, 1), result.spacers.items.len);
    try expectEqual(@as(usize, 0), result.spacers.items[0].first);
    try expectEqual(@as(usize, 299), result.drawn.items[result.drawn.items.len - 1]);
    // The column is exactly as tall as the full draw.
    try std.testing.expectApproxEqAbs(column, result.column_height, 0.001);
}

test "the viewport in the middle draws the middle, with a spacer on each side" {
    var heights: [300]f32 = @splat(40);
    const band = Band.aroundBy(48 * 150, 480, 480);
    var result = try walk(&heights, band, 8, 1, .{});
    defer result.deinit();
    try expectEqual(@as(usize, 2), result.spacers.items.len);
    try expect(result.spacers.items[0].first == 0);
    const last = result.spacers.items[1];
    try expectEqual(@as(usize, 300), last.first + last.count);
    // The band is 6720 .. 8160 px; at 48 px a row, rows 140..169 touch it.
    try expectEqual(@as(usize, 30), result.drawn.items.len);
    try expectEqual(@as(usize, 140), result.drawn.items[0]);
    try expectEqual(@as(usize, 169), result.drawn.items[29]);
    try std.testing.expectApproxEqAbs(fullHeight(&heights, 8), result.column_height, 0.001);
}

test "an entry never measured is drawn wherever it is, and splits the run around it" {
    var heights: [40]f32 = @splat(40);
    heights[5] = 0;
    const band = Band.aroundBy(48 * 35, 96, 96);
    var result = try walk(&heights, band, 8, 1, .{});
    defer result.deinit();
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 5) != null);
    try expectEqual(@as(usize, 0), result.spacers.items[0].first);
    try expectEqual(@as(usize, 5), result.spacers.items[0].count);
    try expectEqual(@as(usize, 6), result.spacers.items[1].first);
}

test "an entry the pane pins is drawn even far out of view" {
    var heights: [60]f32 = @splat(40);
    const band = Band.aroundBy(48 * 55, 96, 96);
    var result = try walk(&heights, band, 8, 1, .{ .pinned = &.{3} });
    defer result.deinit();
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 3) != null);
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 2) == null);
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 4) == null);
    try std.testing.expectApproxEqAbs(fullHeight(&heights, 8), result.column_height, 0.001);
}

test "a spacer ends on a whole physical pixel at 1.75" {
    // Heights dvui measured at 1.75 are whole physical pixels: 70 px = 40 logical.
    var heights: [200]f32 = @splat(40);
    const band = Band.aroundBy(48 * 1.75 * 190, 300, 300);
    var result = try walk(&heights, band, 8, 1.75, .{});
    defer result.deinit();
    for (result.spacers.items) |run| {
        const physical = run.height * 1.75;
        try std.testing.expectApproxEqAbs(@round(physical), physical, 0.01);
    }
    try std.testing.expectApproxEqAbs(fullHeight(&heights, 8), result.column_height, 0.01);
}

test "a short conversation inside the viewport draws every entry and no spacer" {
    var heights: [6]f32 = @splat(40);
    var result = try walk(&heights, Band.aroundBy(0, 600, 600), 8, 1, .{});
    defer result.deinit();
    try expectEqual(@as(usize, 6), result.drawn.items.len);
    try expectEqual(@as(usize, 0), result.spacers.items.len);
}

test "a viewport with no height yet draws nothing it has measured outside it, and every new entry" {
    var heights: [4]f32 = .{ 40, 0, 40, 0 };
    var result = try walk(&heights, Band.aroundBy(1000, 0, 0), 8, 1, .{});
    defer result.deinit();
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 1) != null);
    try expect(std.mem.indexOfScalar(usize, result.drawn.items, 3) != null);
}

test "another width keeps every height as a guess to measure again; a cleared chat forgets them; a longer one keeps them" {
    const allocator = std.testing.allocator;
    var heights: Heights = .{};
    defer heights.deinit(allocator);
    try expect(heights.sync(allocator, 3, 300, 1));
    try expectEqual(@as(usize, 0), heights.first_new);
    measured(&heights, 0, 40);
    measured(&heights, 2, 60);
    try expect(heights.sync(allocator, 5, 300, 1));
    try expectEqual(@as(usize, 3), heights.first_new);
    try expectEqual(@as(f32, 40), heights.slice()[0]);
    try expectEqual(@as(f32, 60), heights.slice()[2]);
    try expectEqual(@as(f32, 0), heights.slice()[4]);
    try expect(heights.sure(0) and !heights.sure(1) and heights.sure(2));
    // The pane was dragged wider: the replies wrap differently, but a column
    // that forgot its heights would be a screen tall for a pass.
    const epoch = heights.epoch;
    try expect(heights.sync(allocator, 5, 420, 1));
    try expect(heights.epoch != epoch);
    try expectEqual(@as(f32, 40), heights.slice()[0]);
    try expect(!heights.sure(0) and !heights.sure(2));
    // Another scale: the same.
    measured(&heights, 0, 44);
    try expect(heights.sync(allocator, 5, 420, 1.75));
    try expect(!heights.sure(0));
    // `/clear`: fewer entries than remembered.
    try expect(heights.sync(allocator, 2, 420, 1.75));
    for (heights.slice()) |height| try expectEqual(@as(f32, 0), height);
    try expectEqual(@as(usize, 2), heights.slice().len);
    // A note past the end is ignored, never written out of bounds.
    heights.note(9, 10);
    heights.drew(9, true, 0);
}

/// Row `index` drawn on two passes running and measured `height`.
fn measured(heights: *Heights, index: usize, height: f32) void {
    heights.drew(index, true, 0);
    heights.note(index, 0);
    heights.drew(index, false, 0);
    heights.note(index, height);
}

test "guessed rows are measured a few a pass, the nearest above the reader first, and each stays picked until it is" {
    const allocator = std.testing.allocator;
    var heights: Heights = .{};
    defer heights.deinit(allocator);
    const rows: Rows = .{};
    try expect(heights.sync(allocator, 100, 300, 1));
    for (0..100) |index| heights.guess(index, 30);
    heights.plan(60, rows);
    for (0..100) |index| try expectEqual(index >= 60 - Heights.batch_rows and index < 60, heights.planned(index));
    // One pass drawn is not measured yet: the same rows again.
    for (0..100) |index| if (heights.planned(index)) heights.drew(index, true, 0);
    for (0..100) |index| if (heights.planned(index)) heights.note(index, 30);
    heights.plan(60, rows);
    try expect(heights.planned(59) and heights.planned(60 - Heights.batch_rows) and heights.guessing);
    // Every pass after that: all of them measured in a bounded number.
    var passes: usize = 0;
    while (heights.guessing) : (passes += 1) {
        for (0..100) |index| if (heights.planned(index)) {
            heights.drew(index, false, 0);
            heights.note(index, 42);
        };
        heights.plan(60, rows);
    }
    try expect(passes <= 2 * (100 / Heights.batch_rows + 1));
    for (heights.slice()) |height| try expectEqual(@as(f32, 42), height);
}

test "a row that holds other things than it was measured with is a guess again, and is measured again" {
    var heights: Heights = .{};
    defer heights.deinit(std.testing.allocator);
    try expect(heights.sync(std.testing.allocator, 2, 400, 1));
    try expect(!heights.shownBefore(0));
    measured(&heights, 0, 90);
    measured(&heights, 1, 40);
    try expect(heights.sure(0) and heights.sure(1));
    // A strip that gained a row of pictures: as tall as they make it, at once.
    heights.guess(0, 200);
    try expectEqual(@as(f32, 90), heights.slice()[0]);
    heights.stale(0);
    heights.guess(0, 200);
    try expectEqual(@as(f32, 200), heights.slice()[0]);
    try expect(!heights.sure(0) and heights.sure(1));
    // Drawn on the last pass, and not since.
    try expect(heights.sync(std.testing.allocator, 2, 400, 1));
    heights.drew(1, false, 12);
    try expect(heights.sync(std.testing.allocator, 2, 400, 1));
    try expect(heights.shownBefore(1) and !heights.shownBefore(0));
    try expect(heights.sync(std.testing.allocator, 2, 400, 1));
    try expect(!heights.shownBefore(1));
}

test "rows are laid one under the other, a folded one takes no room, and the row at an offset is the first that ends below it" {
    const allocator = std.testing.allocator;
    var heights: Heights = .{};
    defer heights.deinit(allocator);
    try expect(heights.sync(allocator, 4, 300, 1));
    for (0..4) |index| heights.guess(index, 40);
    const rows: FoldedRows = .{ .from = 1, .to = 2 };
    try expectEqual(@as(f32, 152), heights.lay(16, 8, rows));
    try std.testing.expectEqualSlices(f32, &.{ 16, 64, 64, 112 }, heights.tops.items);
    try expectEqual(@as(?usize, 0), heights.rowAt(0, 8, rows));
    try expectEqual(@as(?usize, 0), heights.rowAt(60, 8, rows));
    try expectEqual(@as(?usize, 2), heights.rowAt(64, 8, rows));
    try expectEqual(@as(?usize, 3), heights.rowAt(5000, 8, rows));
}

/// Every entry may be skipped; the ones from `from` to `to` have no row.
const FoldedRows = struct {
    from: usize,
    to: usize,

    pub fn canSkip(_: FoldedRows, _: usize) bool {
        return true;
    }

    pub fn hidden(self: FoldedRows, index: usize) bool {
        return index >= self.from and index < self.to;
    }
};

test "calls folded into one card have no row, no gap and no part of a spacer" {
    // 100 cards of 40 px, 8 px apart; 10 ..< 90 are folded into card 9, so the
    // column is the 20 cards left and the 19 gaps between them.
    var heights: [100]f32 = @splat(40);
    const rows: FoldedRows = .{ .from = 10, .to = 90 };
    for ([_]f32{ 0, 48 * 8, 48 * 19 }) |top| {
        var walker: Walker = .{ .heights = &heights, .top = 0, .gap = 8, .scale = 1, .band = .aroundBy(top, 96, 48) };
        var column: f32 = 0;
        var children: usize = 0;
        var visited: usize = 0;
        while (walker.next(rows)) |step| {
            switch (step) {
                .draw => |index| {
                    try expect(!rows.hidden(index));
                    try expect(index >= visited);
                    visited = index + 1;
                    column += heights[index];
                },
                .spacer => |run| {
                    try expect(run.first >= visited);
                    try expect(!rows.hidden(run.first));
                    visited = run.first + run.count;
                    column += run.height;
                },
            }
            children += 1;
        }
        column += 8 * @as(f32, @floatFromInt(children - 1));
        try expectEqual(@as(f32, 20 * 40 + 19 * 8), column);
    }
}
