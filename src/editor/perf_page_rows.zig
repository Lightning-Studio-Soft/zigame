//! What the pages of the performance panel share: the column a page is laid
//! out in, words in its size, the row with a thing's name, its number and the
//! button that selects its entity, and the buttons one of which is on.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const welcome_pages = @import("welcome_pages.zig");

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
fn choice(src: std.builtin.SourceLocation, label: []const u8, is_on: bool, tag: []const u8, index: usize) bool {
    var cell = layout.snappedCell(src, index);
    defer cell.deinit();
    return layout.button(@src(), label, if (is_on) .accent_ghost else .ghost).padding(sides()).tag(tag).draw();
}

/// The gap between two choices: with what each has around its word, as far
/// apart as the words of the editor's other buttons.
fn choiceGap() f32 {
    return layout.snap(ds.tokens.current.space_md);
}

/// How many of the words of `Choice`, from the one at `from` on, stand side by
/// side in `width`.
fn sideBySide(comptime Choice: type, from: usize, width: f32) usize {
    const left = std.enums.values(Choice)[from..];
    var used: f32 = 0;
    for (left, 0..) |value, index| {
        // The font of the button that `choice` draws.
        const word = ds.fontBold(ds.tokens.current.font_size_sm).textSize(value.label()).w;
        used += layout.snapUp(word + 2 * inset()) + if (index == 0) 0 else choiceGap();
        // The first has no other place to go.
        if (index != 0 and used > width + 0.01) return index;
    }
    return left.len;
}

/// On how many lines the words of `Choice` stand in `width`.
pub fn choiceLines(comptime Choice: type, width: f32) usize {
    var lines: usize = 0;
    var from: usize = 0;
    while (from < std.enums.values(Choice).len) : (lines += 1) from += sideBySide(Choice, from, width);
    return lines;
}

/// **A few words to choose from** (the `label` of each value of `Choice`), side
/// by side, and on a line under them those that have no room beside the others:
/// what the edge of the panel cuts off cannot be pressed. `tagOf` names a
/// button. The one that was pressed, or null.
pub fn choices(
    src: std.builtin.SourceLocation,
    comptime Choice: type,
    on: Choice,
    comptime tagOf: fn (Choice) []const u8,
    column: ?*Column,
) ?Choice {
    const all = std.enums.values(Choice);
    var pressed: ?Choice = null;
    // The lines are as close as the buttons' own height makes them.
    var group = dvui.box(src, .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer group.deinit();
    const width = group.data().contentRect().w;
    const height = layout.snap(layout.control_height);
    var from: usize = 0;
    while (from < all.len) {
        const count = sideBySide(Choice, from, width);
        var line = dvui.box(@src(), .{}, .{
            .id_extra = from,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        });
        defer line.deinit();
        if (column) |drawn_in| drawn_in.drew(line.data());
        // One group of buttons, not a row of a table over the next one.
        var side = dvui.box(@src(), .{ .dir = .horizontal, .gap = choiceGap() }, .{ .expand = .vertical });
        defer side.deinit();
        for (all[from..][0..count], from..) |value, index| {
            if (choice(@src(), value.label(), value == on, tagOf(value), index)) pressed = value;
        }
        from += count;
    }
    return pressed;
}

/// **A name on one line, and what is said after it**, in what a row has left
/// for them: drawn last, so that no number and no button gives way to it. A
/// file's name is cut at its front, folder by folder, for its end says which
/// file it is; any other name, and what is said after one, at its end. True
/// when something was cut.
pub fn oneLineName(src: std.builtin.SourceLocation, name: []const u8, after: []const u8, options: dvui.Options) bool {
    var room = dvui.box(src, .{}, .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer room.deinit();
    const shown = shownIn(dvui.currentWindow().arena(), name, after, room.data().contentRect().w, .{ .font = options.fontGet() });
    chrome.oneLine(@src(), shown.text, .{}, options.override(.{
        .expand = .horizontal,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .gravity_y = 0.5,
    }));
    return shown.cut;
}

const Shown = struct { text: []const u8, cut: bool = true };

fn shownIn(arena: std.mem.Allocator, name: []const u8, after: []const u8, width: f32, measure: TextWidth) Shown {
    const whole = std.mem.concat(arena, u8, &.{ name, after }) catch return .{ .text = name };
    if (measure.of(whole) <= width) return .{ .text = whole, .cut = false };
    var file = name;
    var shown = whole;
    while (std.mem.findScalarPos(u8, file, 1, '/')) |folder| {
        file = file[folder..];
        shown = std.mem.concat(arena, u8, &.{ welcome_pages.ellipsis, file, after }) catch return .{ .text = whole };
        if (measure.of(shown) <= width) return .{ .text = shown };
    }
    if (file.len == name.len or after.len != 0) return .{ .text = shown };
    // Not even the file's own name has the room.
    const buffer = arena.alloc(u8, shown.len + welcome_pages.ellipsis.len) catch return .{ .text = shown };
    return .{ .text = welcome_pages.elideMiddle(buffer, file[1..], 0, width, measure) };
}

/// A text's width as dvui's label measures it.
const TextWidth = struct {
    font: dvui.Font,

    pub fn of(self: TextWidth, text: []const u8) f32 {
        return self.font.textSize(text).w;
    }
};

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
        // From the right: the button, the number, and the name what is left.
        const pressed = self.drawButton();
        if (self.value.len != 0) dvui.labelNoFmt(@src(), self.value, .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = chrome.onGlass(.secondary) },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .gravity_x = 1,
            .gravity_y = 0.5,
        });
        const beside = row.data().contentRectScale();
        const is_cut = oneLineName(@src(), self.name, "", .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = chrome.onGlass(.primary) },
            .tag = self.tag,
        });
        if (is_cut) {
            // Not over the button, which has its own words.
            const left = beside.r.w - layout.snap(layout.control_height) * beside.s;
            ds.tooltip(@src(), .{ .x = beside.r.x, .y = beside.r.y, .w = @max(0, left), .h = beside.r.h }).text(self.name).draw();
        }
        return pressed;
    }

    fn drawButton(self: *const NameRow) bool {
        const select_tag = self.select_tag orelse {
            if (self.buttons_beside) _ = dvui.spacer(@src(), .{ .gravity_x = 1, .min_size_content = .{ .w = layout.snap(layout.control_height), .h = 0 } });
            return false;
        };
        var cell = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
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
