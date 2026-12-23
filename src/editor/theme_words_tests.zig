//! **Words that wrap end each line between two words**, in a column of any
//! width (`theme_dvui.words`): dvui does so only in a column of ten letters M
//! or more, and breaks at any letter in a narrower one ("net/work"), which is
//! what a row of Settings and the head of `/features` have in a small window.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const theme_dvui = @import("theme_dvui.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const sentence = "Write a crash report if the editor stops by itself.\nOnly on this computer.";

/// That text in a column `width` wide.
const Column = struct {
    width: f32,

    fn font() dvui.Font {
        return ds.font(ds.tokens.current.font_size_md);
    }

    pub fn draw(self: *Column) void {
        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .rect = .{ .x = 8, .y = 8, .w = self.width, .h = 400 }, .name = "Box" });
        defer column.deinit();
        theme_dvui.words(@src(), sentence, .{ .font = font() });
    }
};

fn drawnWords(dump: *const ui_dump.Dump) !*const ui_lint.Widget {
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.name, "TextLayout") and widget.text.len > 0) return widget;
    }
    return error.NoWords;
}

test "theme_words: a line ends between two words in a column of any width, as in a small window's features_sheet" {
    var harness = try harness_mod.openShared(allocator, 700, 740);
    defer harness.deinit();
    harness.drawn = false;
    var broken: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        harness.scale = scale;
        for ([_]f32{ 60, 80, 96, 100, 104, 110, 120, 130, 160, 240 }) |width| {
            var column: Column = .{ .width = width };
            for (0..3) |_| {
                try harness.open();
                column.draw();
                try harness.close();
            }
            var dump = try ui_dump.captureUi(allocator, &harness, &column, .{ .pane = .shell, .scale = scale });
            defer dump.deinit();
            const words = try drawnWords(&dump);

            try harness.open();
            defer harness.close() catch {};
            const font = Column.font();
            // The lines dvui is left to make are between words from here on.
            const dvui_can = words.content.w > font.sizeM(10, 1).w;
            var lines = std.mem.splitScalar(u8, words.text, '\n');
            while (lines.next()) |line| {
                if (dvui_can or font.textSize(line).w <= words.content.w + 1) continue;
                // One word that is wider than the column has nowhere else to break.
                if (std.mem.indexOfScalar(u8, line, ' ') == null) continue;
                std.debug.print("{d} px at {d}: \"{s}\" is broken inside a word\n", .{ width, scale, line });
                broken += 1;
            }

            // Every word is there, in its order.
            var said = std.mem.tokenizeAny(u8, words.text, " \n");
            var meant = std.mem.tokenizeAny(u8, sentence, " \n");
            while (meant.next()) |word| try std.testing.expectEqualStrings(word, said.next() orelse "");
            try expect(said.next() == null);

            // It goes on asking for the width of its longest paragraph, so a
            // box as wide as its words grows back when there is room again.
            const natural = font.textSize(sentence).w + words.border.w - words.content.w;
            try expect(words.min_size.?.w > natural - 1);
            // And it has the height of all its lines.
            try expect(words.min_size.?.h <= words.margin.?.h + 1);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), broken);
}
