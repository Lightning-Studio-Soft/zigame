//! **The help button's menu** (docs/EDITOR.md → "What zigame can do"): the
//! button at the right end of the status strip, and the short list it opens over
//! itself: what zigame can do, the tour, the shortcuts, the documentation, a
//! problem to report.
//!
//! It draws and answers (`Item`); the pane does what was picked. The last two
//! open a page in the browser, and only a press on them does.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const shortcuts = @import("shortcuts.zig");
const facts = @import("../project/facts.zig");
const welcome = @import("welcome.zig");

/// The strip's button.
pub const button_tag = "preview.help";
/// The list it opens.
pub const menu_tag = "preview-help-menu";
const menu_width: f32 = 232;

pub const Item = enum {
    features,
    tour,
    shortcuts,
    docs,
    problem,

    pub fn title(self: Item) []const u8 {
        return switch (self) {
            .features => "What zigame can do",
            .tour => "Take the tour",
            .shortcuts => "Keyboard and mouse",
            .docs => "Documentation",
            .problem => "Report a problem",
        };
    }

    pub fn tag(self: Item) []const u8 {
        return switch (self) {
            inline else => |item| "help." ++ @tagName(item),
        };
    }

    /// The page a row opens in the browser, or null for one the editor shows
    /// itself.
    pub fn page(self: Item) ?[]const u8 {
        return switch (self) {
            .features, .tour, .shortcuts => null,
            .docs => welcome.docs_url,
            .problem => facts.issues_url ++ "/new/choose",
        };
    }

    fn icon(self: Item) []const u8 {
        return switch (self) {
            .features => ds.icons.sparkles,
            .tour => ds.icons.map,
            .shortcuts => ds.icons.keyboard,
            .docs => ds.icons.book_open,
            .problem => ds.icons.bug,
        };
    }
};

/// Draw the menu over `button` (a natural rect), while `open` is set. Answers
/// the row that was pressed; closes itself for that, `Esc` and a press elsewhere.
pub fn draw(button: dvui.Rect.Natural, open: *bool) ?Item {
    if (!open.*) return null;
    const theme = ds.tokens.current;
    var pop = ds.popover(@src())
        .anchor(button)
        .width(menu_width)
        .padding(theme.space_2xs)
        .tag(menu_tag)
        .open();
    defer pop.deinit();
    if (pop.dismissed()) open.* = false;
    var pressed: ?Item = null;
    var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer column.deinit();
    for (std.enums.values(Item), 0..) |item, index| {
        if (drawRow(item, index)) pressed = item;
    }
    if (pressed != null) open.* = false;
    return pressed;
}

fn drawRow(item: Item, index: usize) bool {
    const theme = ds.tokens.current;
    const tall = layout.snap(layout.control_height);
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .h = tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
        .padding = .{ .x = layout.snap(theme.space_sm), .w = layout.snap(theme.space_sm) },
        .margin = dvui.Rect.all(0),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
        .background = false,
        .color_fill_hover = .{ .color = theme.surface_3 },
        .color_fill_press = .{ .color = theme.surface_3 },
        .label = .{ .text = item.title() },
        .tag = item.tag(),
    });
    defer button.deinit();
    button.processEvents();
    button.drawBackground();
    const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
    defer line.deinit();
    ds.icon(@src(), .namedIcon("help", item.icon())).style(.secondary).size(.md).draw();
    dvui.labelNoFmt(@src(), item.title(), .{}, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
        .padding = .{},
        .gravity_y = 0.5,
    });
    ds.spacer(@src());
    if (item == .shortcuts) {
        var buffer: [16]u8 = undefined;
        dvui.labelNoFmt(@src(), shortcuts.chordText(&buffer, .show_shortcuts), .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_muted },
            .padding = .{},
            .gravity_y = 0.5,
        });
    } else if (item.page() != null) ds.icon(@src(), .namedIcon("help_page", ds.icons.external_link)).style(.muted).draw();
    return button.clicked();
}

test {
    _ = @import("help_menu_tests.zig");
}
