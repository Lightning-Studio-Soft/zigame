//! Fuzz target: a project's font file, as the numbers a screen is laid out by
//! (`ui/font_metrics.zig`). Whatever the file claims, words measured with it have a
//! width a layout can be made of.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const font_metrics = @import("../../ui/font_metrics.zig");

pub const target = fuzz.Target{
    .name = "ui_font",
    .format = .binary,
    .run = runFont,
    .dictionary = &.{ "head", "hhea", "hmtx", "maxp", "cmap", "GPOS", "kern", "ttcf" },
};

fn runFont(_: std.mem.Allocator, input: []const u8) anyerror!void {
    const face = font_metrics.Face.init(input) orelse return error.NoFont;
    const metrics: font_metrics.Metrics = .{ .file = &face };
    var whole: f32 = 0;
    for ([_][]const u8{ "AVA B\u{301}", "\u{1F600}V A", "\xff\xc3(", "" }) |text| {
        const wide = metrics.width(text, 20);
        if (!std.math.isFinite(wide)) return common.oracle("ui_font: a word has no width", text, "");
        whole += wide;
    }
    if (!std.math.isFinite(whole + metrics.lineHeight(20) + metrics.baseline(20))) return common.oracle("ui_font: a line has no height", "", "");
}
