//! Plain text that wraps at the width it is given.
const std = @import("std");
const dvui = @import("dvui");

/// Draw `text` on as many lines as it needs. A dvui label would cut it with
/// "…", and an error message or a Lua traceback is longer than a pane is wide.
pub fn draw(src: std.builtin.SourceLocation, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    var wrapped = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
    });
    defer wrapped.deinit();
    wrapped.addText(text, .{});
}
