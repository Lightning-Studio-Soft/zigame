//! What the pages of the performance panel share: the column a page is laid
//! out in, words in its size, the row with a thing's name, its number and the
//! button that selects its entity, and the buttons one of which is on.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");

/// From a page's edge to its words. A button begins at the edge and has as
/// much before its own word (`choice`), so every word begins at one x.
pub fn inset() f32 {
    return layout.snap(ds.tokens.current.space_sm);
}

/// The inset of everything that is not a button.
pub fn sides() dvui.Rect {
    return .{ .x = inset(), .w = inset() };
}

/// Between two paragraphs, and over the first: well over what is between the
/// lines of one.
pub fn paragraphGap() f32 {
    return layout.snap(ds.tokens.current.space_md);
}

/// **A page's column.** It knows the room there is before a page has to scroll,
/// and where the last line ends that is whole in it: the panel shows a longer
/// page down to there, and never half a line. What is the head of something
/// does not tell it that it was drawn, for a head is no end.
pub const Column = struct {
    box: *dvui.BoxWidget,
    room: f32,
    whole: f32 = 0,

    /// What the next thing in it has.
    pub fn left(self: *const Column) f32 {
        return self.room - self.box.child_rect.y;
    }

    /// A paragraph. It may end under any of its lines.
    pub fn words(self: *Column, src: std.builtin.SourceLocation, text: []const u8, options: dvui.Options) void {
        const place = chrome.wordsAt(src, text, options);
        const font = options.fontGet();
        var line = self.at(place.y) + font.textHeight();
        const end = self.at(place.y + place.h);
        while (line < end - 0.5) : (line += font.lineHeight()) self.endsAt(line);
        self.endsAt(end);
    }

    /// Anything else was drawn in it: all of it is shown, or nothing.
    pub fn drew(self: *Column, thing: *const dvui.WidgetData) void {
        const place = thing.borderRectScale().r;
        self.endsAt(self.at(place.y + place.h));
    }

    fn endsAt(self: *Column, bottom: f32) void {
        if (bottom <= self.room + 0.01) self.whole = @max(self.whole, bottom);
    }

    /// A height of the window as one of the column.
    fn at(self: *const Column, physical: f32) f32 {
        const place = self.box.data().contentRectScale();
        return (physical - place.r.y) / place.s;
    }
};

/// For a page's words.
pub fn wordOptions(color: dvui.Color, tag: ?[]const u8, id_extra: usize) dvui.Options {
    return .{
        .id_extra = id_extra,
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = color },
        .padding = sides(),
        .tag = tag,
    };
}

/// One of a few words to choose from, side by side. True when it was pressed.
pub fn choice(src: std.builtin.SourceLocation, label: []const u8, is_on: bool, tag: []const u8, index: usize) bool {
    var cell = layout.snappedCell(src, index);
    defer cell.deinit();
    return layout.button(@src(), label, if (is_on) .accent_ghost else .ghost).padding(sides()).tag(tag).draw();
}

/// The gap between two choices: with what each has around its word, as far
/// apart as the words of the editor's other buttons.
pub fn choiceGap() f32 {
    return layout.snap(ds.tokens.current.space_md);
}

/// A name and a number, the head of a paragraph. One to a parent, or its ids
/// are its neighbour's.
pub const NameRow = struct {
    /// An entity's or a file's: as long as somebody made it.
    name: []const u8,
    tag: ?[]const u8 = null,
    /// At the right. Empty: there is none.
    value: []const u8 = "",
    /// The button that selects its entity. Null: it is about none.
    select_tag: ?[]const u8 = null,
    /// A row of the list has that button (`anySelects`): the numbers of all of
    /// them end at one x.
    buttons_beside: bool = false,

    /// True when the button was pressed.
    pub fn draw(self: NameRow) bool {
        const theme = ds.tokens.current;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            .padding = sides(),
        });
        defer row.deinit();
        chrome.oneLine(@src(), self.name, .{}, .{
            .expand = .horizontal,
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = chrome.onGlass(.primary) },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .gravity_y = 0.5,
            .tag = self.tag,
        });
        if (self.value.len != 0) dvui.labelNoFmt(@src(), self.value, .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = chrome.onGlass(.secondary) },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .gravity_y = 0.5,
        });
        const select_tag = self.select_tag orelse {
            if (self.buttons_beside) _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = layout.snap(layout.control_height), .h = 0 } });
            return false;
        };
        var cell = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
        const rect = cell.data().borderRectScale().r;
        const pressed = ds.iconButton(@src(), "perf_select", ds.icons.crosshair).variant(.ghost).tag(select_tag).draw();
        cell.deinit();
        ds.tooltip(@src(), rect).text("Select it in the scene").draw();
        return pressed;
    }
};

/// Whether one of `findings` has an entity to select.
pub fn anySelects(findings: anytype) bool {
    return for (findings) |*finding| {
        if (finding.entity != null) break true;
    } else false;
}
