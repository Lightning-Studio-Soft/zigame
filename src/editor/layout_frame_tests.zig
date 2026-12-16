//! **`layout.snappedRow` and `layout.snappedCell` through real frames.**
//!
//! Both size a box from what dvui measured for it LAST frame. Fed back as the
//! box's own minimum, that measure includes the minimum it was given, so it
//! could only grow: a chat card that turned from a failing test's nine lines
//! into a passing test's one kept its old height, and the conversation under it
//! sat 300 px down behind a blank gap (the Phase 13 live drive, 2026-09-25).
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const layout = @import("layout.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// One snapped row holding `lines` labels, and one snapped cell holding a
/// label of `word`, between tagged labels that give their sizes away.
const Toy = struct {
    lines: usize,
    word: []const u8,

    pub fn draw(self: *Toy) void {
        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .rect = .{ .x = 0, .y = 0, .w = 300, .h = 400 } });
        defer column.deinit();
        dvui.labelNoFmt(@src(), "above", .{}, .{ .tag = "toy_above" });
        {
            var row = layout.snappedRow(@src(), 0);
            defer row.deinit();
            for (0..self.lines) |index| dvui.labelNoFmt(@src(), "a line of the card", .{}, .{ .id_extra = index });
        }
        dvui.labelNoFmt(@src(), "below", .{}, .{ .tag = "toy_below" });
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, .{});
            defer line.deinit();
            {
                var cell = layout.snappedCell(@src(), 0);
                defer cell.deinit();
                dvui.labelNoFmt(@src(), self.word, .{}, .{});
            }
            dvui.labelNoFmt(@src(), "after", .{}, .{ .tag = "toy_after" });
        }
    }

    /// The row's height: from the label above it to the label below it, less
    /// the one above.
    fn rowHeight(harness: *harness_mod.Harness) !f32 {
        const above = try tagged(harness, "toy_above");
        const below = try tagged(harness, "toy_below");
        return below.y - (above.y + above.h);
    }

    /// The cell's width: where the label after it starts.
    fn cellWidth(harness: *harness_mod.Harness) !f32 {
        return (try tagged(harness, "toy_after")).x;
    }
};

fn settle(harness: *harness_mod.Harness, toy: *Toy) !void {
    for (0..4) |_| {
        try harness.open();
        toy.draw();
        try harness.close();
    }
}

fn tagged(harness: *harness_mod.Harness, tag: []const u8) !dvui.Rect.Physical {
    const data = harness.window().tags.get(tag) orelse return error.TagMissing;
    return data.rect;
}

test "a snapped row and a snapped cell shrink when their content does, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 400, 480);
        defer harness.deinit();
        harness.scale = scale;

        var toy: Toy = .{ .lines = 1, .word = "Explain" };
        try settle(&harness, &toy);
        const short_row = try Toy.rowHeight(&harness);
        const short_cell = try Toy.cellWidth(&harness);

        toy = .{ .lines = 9, .word = "Explaining the failure" };
        try settle(&harness, &toy);
        const tall_row = try Toy.rowHeight(&harness);
        const wide_cell = try Toy.cellWidth(&harness);
        try expect(tall_row > 5 * short_row);
        try expect(wide_cell > 2 * short_cell);

        // Back to the short content: back to the short size.
        toy = .{ .lines = 1, .word = "Explain" };
        try settle(&harness, &toy);
        const row = try Toy.rowHeight(&harness);
        const cell = try Toy.cellWidth(&harness);
        if (@abs(row - short_row) > 1 or @abs(cell - short_cell) > 1) {
            std.debug.print("@{d}: row {d} (was {d}, tall {d}), cell {d} (was {d}, wide {d})\n", .{ scale, row, short_row, tall_row, cell, short_cell, wide_cell });
            return error.StuckAtItsLargestSize;
        }
    }
}
