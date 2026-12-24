//! **The layout measures words as the painter draws them** (`ui/font_metrics.zig`
//! against dvui): a caret, a cut word and a column's right edge are worked out with
//! no window, so the two must not differ by a pixel.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const project_fonts = @import("../project/fonts.zig");
const bundled = @import("../project/bundled_fonts.zig");
const font_metrics = @import("../ui/font_metrics.zig");

const allocator = std.testing.allocator;

const samples = [_][]const u8{
    "Iron sword",
    "AVATAR Tomorrow Wave",
    "1,234,567 gold",
    "Épée à deux mains, œuvre",
    "Zażółć gęślą jaźń",
    "!?;: (12.50%) \"quoted\" - it's",
    "W",
    "",
};

/// The most one line's two widths may differ, in pixels.
const slack: f32 = 0.05;

/// The painter answers how far the INK goes, a pixel or so past the last letter's
/// own width; the layout goes by the pen, as a browser does. Between two letters
/// `n` the ink is out of it: what is left is where the pen went.
const mark = "n";

/// `taller` is how much taller than its own line the painter may make one: a
/// capital's ink above and below an ascent it cut to whole pixels, in a face drawn
/// on a grid of its own (Press Start 2P).
fn hold(overlay: *hud_dvui.HudOverlay, name: []const u8, face: []const u8, bold: bool, metrics: font_metrics.Metrics, taller: f32) !void {
    for ([_]u16{ 6, 10, 13, 18, 24, 41 }) |size| {
        const tall: f32 = @floatFromInt(size);
        const own = (try overlay.measure(face, size, bold, mark)).w;
        inline for (samples) |text| {
            const line = mark ++ text ++ mark;
            const drawn = (try overlay.measure(face, size, bold, line)).w - own;
            const wide = metrics.width(line, tall) - metrics.width(mark, tall);
            if (@abs(drawn - wide) > slack) {
                std.debug.print("{s}, {d} px, bold {}: \"{s}\" is drawn {d} wide and measured {d}\n", .{ name, size, bold, text, drawn, wide });
                return error.MeasuredOtherwise;
            }
        }
        const drawn = try overlay.measure(face, size, bold, "");
        const more = drawn.h - metrics.lineHeight(tall);
        if (more < -slack or more > taller + slack) {
            std.debug.print("{s}, {d} px, bold {}: a line is {d} tall and measured {d}\n", .{ name, size, bold, drawn.h, metrics.lineHeight(tall) });
            return error.MeasuredOtherwise;
        }
    }
}

test "gpu.hud_fonts: the engine's faces are as wide in the layout as on the glass" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    project_fonts.reset();
    for ([_]bool{ false, true }) |bold| {
        try hold(overlay, "sans", "", bold, font_metrics.builtin(false, bold), 0);
        try hold(overlay, "mono", "mono", bold, font_metrics.builtin(true, bold), 0);
    }
}

test "gpu.hud_fonts: every font zigame bundles is as wide in the layout as on the glass" {
    if (!bundled.carried) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    project_fonts.reset();
    defer project_fonts.reset();
    for (bundled.all) |*font| try project_fonts.add(font.name, font.ttf);
    for (bundled.all) |*font| {
        const face = font_metrics.Face.init(font.ttf) orelse return error.FontNotRead;
        try hold(overlay, font.name, font.name, false, .{ .file = &face }, 2);
    }
}
