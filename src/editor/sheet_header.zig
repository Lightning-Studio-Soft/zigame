//! **The first row of a sheet**: its name at the left, one control height
//! tall, with room behind it for a search, a count and the button that closes
//! the sheet.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");

/// Open the row and draw `title`. The caller draws the rest of the row and
/// ends it with `deinit`. `src` is the caller's own, so the row belongs to the
/// sheet's file in a dump and in the layout lint.
pub fn begin(src: std.builtin.SourceLocation, title: []const u8) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    const row = dvui.box(src, .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
    });
    dvui.labelNoFmt(src, title, .{}, .{
        .font = ds.fontMedium(theme.font_size_lg),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .gravity_y = 0.5,
    });
    return row;
}
