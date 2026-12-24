//! **The one search field of the editor's lists**: a magnifier, the words and
//! the button that clears them, one control tall. What the words mean is
//! `list_find.zig`'s.
//!
//! `draw` is the field alone, for a list that has its own way with what it
//! finds. `Search` is all a sheet needs: it has the keyboard as the sheet opens,
//! Up and Down move through the rows that are left, Enter takes the one they are
//! on, and Esc clears the words before it closes anything.
//!
//! ```zig
//! self.search.draw(@src(), self.count, .{ .tag = search_tag, .clear_tag = clear_tag });
//! var left = list_find.order(self.search.text(), Row, self.visibleRows(), entryOf);
//! const taken = self.search.settle(left.count());
//! var position: usize = 0;
//! while (left.next()) |index| : (position += 1) {
//!     var strip = dvui.box(…);
//!     self.search.mark(position, strip.data());
//!     …
//! }
//! if (position == 0) search_field.nothing(@src(), "prefab", self.search.text());
//! ```
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const keyboard_focus = @import("keyboard_focus.zig");
/// What the field shows, for the UI dump and the lint.
const ui_dump = @import("ui_dump.zig");

/// The longest text that can be typed, with its end.
pub const capacity: usize = 64;

/// The room over and under the control: a form field's.
const margin: f32 = 4;

/// The field's cell: the control and the room it keeps over and under it.
pub fn height() f32 {
    return layout.snap(layout.control_height) + 2 * layout.snap(margin);
}

pub const Options = struct {
    /// Tells two fields drawn from one place apart.
    id: usize = 0,
    placeholder: []const u8 = "Search",
    /// The cell's tag, and the clear button's.
    tag: ?[]const u8 = null,
    clear_tag: ?[]const u8 = null,
    /// Take the keyboard this frame. Asking again changes nothing, so a caller
    /// asks until `Answer.focused`.
    focus_now: bool = false,
    /// Up and Down are the list's, not the field's.
    walks: bool = false,
    /// `Search`: shown however short the list is, where it has always been.
    always: bool = false,
    /// No room over and under it: it stands in a row of other controls.
    in_row: bool = false,
    /// It starts under a sheet's title and ends over its last button, where the
    /// sheet's own controls do.
    under_title: bool = false,
};

pub const Answer = struct {
    focused: bool = false,
    /// The words are not what they were before this frame.
    changed: bool = false,
    /// Enter was pressed in the field.
    entered: bool = false,
    /// Up and Down, as steps down the list (`Options.walks`).
    steps: i32 = 0,
};

/// What `buffer` holds, without the blanks around it.
pub fn textOf(buffer: []const u8) []const u8 {
    return list_find.trimmed(std.mem.sliceTo(buffer, 0));
}

/// Draw the field over the caller's zero-ended `buffer`.
pub fn draw(src: std.builtin.SourceLocation, buffer: []u8, options: Options) Answer {
    const theme = ds.tokens.current;
    const around: f32 = if (options.in_row) 0 else layout.snap(margin);
    const beside: f32 = if (options.under_title) layout.snap(layout.text_inset) else 0;
    const tall = layout.snap(layout.control_height) + 2 * around;
    const cell = dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = options.id,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
        .tag = options.tag,
    });
    defer cell.deinit();
    const edge = layout.snap(theme.border_width);
    const inside = layout.snap(layout.control_height) - 2 * edge;
    const was_focused = dvui.dataGetPtrDefault(null, cell.data().id, "_zg_focus", bool, false);
    const box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .margin = .{ .x = beside, .y = around, .w = beside, .h = around },
        .min_size_content = .{ .w = 0, .h = inside },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = inside },
        .border = dvui.Rect.all(edge),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .background = true,
        .color_fill = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        // The accent itself, as `textFieldEx` shows the keyboard.
        .color_border = .{ .color = if (was_focused.*) theme.accent else theme.border_input },
    });
    defer box.deinit();
    drawGlyph(@src(), "search_field", ds.icons.search, inside);

    var answer: Answer = .{};
    const font = ds.font(theme.font_size_md);
    const line = font.textHeight();
    // Snapped down, and the text gets what is left: the entry fills the field,
    // and its edges are whole pixels.
    const above = layout.snapDown(@max(0, (inside - line) / 2));
    const line_box = @max(line, inside - 2 * above);
    var entry: dvui.TextEntryWidget = undefined;
    entry.init(@src(), .{
        .text = .{ .buffer = buffer },
        .placeholder = options.placeholder,
        .placeholder_color = chrome.onGlass(.weak),
        .focus_border = false,
    }, .{
        .expand = .horizontal,
        .background = false,
        .border = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .padding = .{ .y = above, .w = layout.snap(margin), .h = above },
        .font = font,
        .color_text = .{ .color = theme.text_primary },
        .min_size_content = .{ .w = layout.snap(layout.name_least), .h = line_box },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = line_box },
    });
    const field_id = entry.data().id;
    keyboard_focus.ringAround(field_id, box.data().borderRectScale().r);
    if (options.focus_now) {
        // Its panel too: one opened with the mouse has not got the keys yet.
        dvui.focusSubwindow(dvui.subwindowCurrentId(), null);
        dvui.focusWidget(field_id, null, null);
    }
    for (dvui.events()) |*event| {
        if (!entry.matchEvent(event)) continue;
        if (event.evt == .key) {
            const key = event.evt.key;
            if (key.action == .down or key.action == .repeat) switch (key.code) {
                .enter, .kp_enter => {
                    event.handle(@src(), entry.data());
                    if (key.action == .down) answer.entered = true;
                    continue;
                },
                .up, .down => if (options.walks) {
                    event.handle(@src(), entry.data());
                    answer.steps += if (key.code == .down) 1 else -1;
                    continue;
                },
                else => {},
            };
        }
        entry.processEvent(event);
    }
    entry.draw();
    answer.changed = entry.text_changed;
    const typed = textOf(buffer);
    const shown = if (typed.len > 0) typed else options.placeholder;
    ui_dump.noteTextBox(field_id.asU64(), shown, font.textSize(shown).w + layout.snap(margin), line + 2 * above);
    entry.deinit();

    if (typed.len > 0 and clearButton(@src(), options.clear_tag, inside)) {
        @memset(buffer, 0);
        answer.changed = true;
        dvui.focusWidget(field_id, null, null);
    }
    answer.focused = dvui.focusedWidgetId() == field_id;
    was_focused.* = answer.focused;
    return answer;
}

/// An icon in the middle of a square as tall as the field's inside.
fn drawGlyph(src: std.builtin.SourceLocation, comptime name: [:0]const u8, svg: []const u8, side: f32) void {
    const holder = dvui.box(src, .{}, .{
        .min_size_content = .{ .w = side, .h = side },
        .max_size_content = .{ .w = side, .h = side },
    });
    defer holder.deinit();
    const resolved = ds.Source.namedIcon(name, svg).resolveToTvg() orelse return;
    const size = layout.snap(ds.tokens.current.icon_sm);
    const color = chrome.onGlass(.weak);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = color },
        .stroke_color = .{ .color = color },
    }, .{
        .min_size_content = .{ .w = size, .h = size },
        .margin = dvui.Rect.all(0),
        .padding = dvui.Rect.all(layout.snapDown((side - size) / 2)),
    });
}

fn clearButton(src: std.builtin.SourceLocation, tag: ?[]const u8, side: f32) bool {
    const theme = ds.tokens.current;
    var button: dvui.ButtonWidget = undefined;
    button.init(src, .{ .draw_focus = ds.focusVisible() }, .{
        .min_size_content = .{ .w = side, .h = side },
        .max_size_content = .{ .w = side, .h = side },
        .margin = dvui.Rect.all(0),
        .padding = dvui.Rect.all(0),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.round(layout.snap(theme.radius_sm)),
        .background = false,
        .color_fill = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        .color_fill_hover = .{ .color = theme.surface_3 },
        .color_fill_press = .{ .color = theme.surface_4 },
        .label = .{ .text = "Clear the search" },
        .tag = tag,
    });
    defer button.deinit();
    button.processEvents();
    button.drawBackground();
    drawGlyph(@src(), "clear_search", ds.icons.x, side);
    button.drawFocus();
    ds.tooltip(@src(), button.data().borderRectScale().r).text("Clear the search (Esc)").draw();
    return button.clicked();
}

/// **Nothing is left**: the words that were typed, and how to get it all back.
/// `what` is one entry of the list: "prefab".
pub fn nothing(src: std.builtin.SourceLocation, what: []const u8, query: []const u8) void {
    nothingWithin(src, what, query, layout.text_inset);
}

/// `nothing` in a list that keeps the title's inset at its sides itself.
pub fn nothingInset(src: std.builtin.SourceLocation, what: []const u8, query: []const u8) void {
    nothingWithin(src, what, query, 0);
}

fn nothingWithin(src: std.builtin.SourceLocation, what: []const u8, query: []const u8, sides: f32) void {
    var buffer: [2 * capacity + 80]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "No {s} matches \u{201c}{s}\u{201d}. Press Esc to see them all.", .{ what, query }) catch "Nothing matches. Press Esc to see them all.";
    chrome.words(src, text, .{
        .tag = freeTag(),
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = chrome.onGlass(.weak) },
        .padding = .{ .x = layout.snap(sides), .y = layout.snap(layout.text_inset), .w = layout.snap(sides), .h = layout.snap(layout.text_inset) },
    });
}

/// The line that says nothing is left; with two of them in one window, the first.
pub const nothing_tag = "search.nothing";

/// `nothing_tag`, unless another list has it in this frame: the chat's sheet and the
/// preview's can both be up, and dvui outlines a second widget of one tag in red.
fn freeTag() ?[]const u8 {
    const line = dvui.currentWindow().tags.map.get(nothing_tag) orelse return nothing_tag;
    return if (line.used) null else nothing_tag;
}

/// **The rows a menu makes room for** with `count` left: as tall as they are, and
/// `nothing`'s two lines when there are none.
pub fn rowsShown(count: usize) f32 {
    return @floatFromInt(if (count == 0) 2 else count);
}

/// Whether a search over `total` entries leaves a sheet hardly a row: in a window
/// this low it stands beside the title, and the sheet's hint is left out.
pub fn crowds(total: usize) bool {
    return list_find.needed(total) and dvui.windowRect().h < low_window;
}
const low_window: f32 = 440;

/// **A list's search**, as long as the list is open: the words, and the row the
/// keys are on.
pub const Search = struct {
    buffer: [capacity]u8 = @splat(0),
    /// The row the keys are on, counted through what is left. Null until
    /// something is typed or an arrow is pressed: Enter takes nothing nobody
    /// pointed at.
    at: ?usize = null,
    /// The list has just opened: the field asks for the keyboard.
    opening: bool = true,
    steps: i32 = 0,
    entered: bool = false,
    /// The field had the keyboard as it was drawn last.
    focused: bool = false,
    /// The words are others than the frame before.
    typed: bool = false,
    /// The row is brought into view this frame.
    follow: bool = false,

    /// What was typed.
    pub fn text(self: *const Search) []const u8 {
        return textOf(&self.buffer);
    }

    /// The list opened, or closed: no words, and the field asks for the keyboard.
    pub fn reset(self: *Search) void {
        self.* = .{};
    }

    /// Forget the words. True when there were some: Esc does this before it
    /// closes the list.
    pub fn clear(self: *Search) bool {
        const had = self.buffer[0] != 0;
        self.buffer = @splat(0);
        if (had) self.at = null;
        return had;
    }

    /// **Esc, where nothing else closes before the list does**: the words go, and
    /// with none left the answer is true, and the list should close. Asked before
    /// the list draws anything, because the field would take the key.
    pub fn escaped(self: *Search) bool {
        while (takeEscape()) if (!self.clear()) return true;
        return false;
    }

    /// Put `words` in the field, as if they were typed.
    pub fn set(self: *Search, words: []const u8) void {
        chrome.fillField(&self.buffer, words);
        self.at = if (self.buffer[0] != 0) 0 else null;
    }

    /// **Draw the field over a list of `total` entries**, and read its keys. A list
    /// short enough to read at a glance has none (`list_find.needed`), unless
    /// `options.always`.
    pub fn draw(self: *Search, src: std.builtin.SourceLocation, total: usize, options: Options) void {
        if (!options.always and !list_find.needed(total)) {
            self.* = .{ .opening = false };
            return;
        }
        var asked = options;
        asked.walks = true;
        asked.focus_now = options.focus_now or self.opening;
        const answer = search_field.draw(src, &self.buffer, asked);
        self.focused = answer.focused;
        if (answer.focused) self.opening = false;
        self.steps = answer.steps;
        self.entered = answer.entered;
        self.typed = answer.changed;
        self.follow = answer.changed or answer.steps != 0;
        if (answer.changed) self.at = if (self.text().len > 0) 0 else null;
    }

    /// `count` rows are left: put the keys' row among them. Answers the row that
    /// Enter took.
    pub fn settle(self: *Search, count: usize) ?usize {
        self.at = step(self.at, self.steps, count);
        self.steps = 0;
        defer self.entered = false;
        return if (self.entered) self.at else null;
    }

    /// Show that the keys are on this row, before anything is drawn in it, and
    /// keep it in view.
    pub fn mark(self: *const Search, position: usize, row: *const dvui.WidgetData) void {
        if (self.at == position) pointAt(row, self.follow);
    }
};

/// **What is left of rows whose names are edited in them** (the physics layers):
/// worked out when the words change, so a row does not go while somebody types
/// its new name.
pub fn Left(comptime most: usize) type {
    return struct {
        rows: [most]bool = @splat(true),
        total: usize = 0,

        const Self = @This();

        /// Asked each frame after the field was drawn. `list.name(index)` is a row's
        /// name. Answers how many are left of the first `total`.
        pub fn update(self: *Self, search: *const Search, total: usize, list: anytype) usize {
            const words = search.text();
            const stale = search.typed or words.len == 0 or self.total != total;
            self.total = @min(total, most);
            var count: usize = 0;
            for (self.rows[0..self.total], 0..) |*row, index| {
                if (stale) row.* = list_find.matches(words, .{ .name = list.name(index) });
                count += @intFromBool(row.*);
            }
            return count;
        }
    };
}

/// Take one Esc that nobody has taken yet this frame. False when there is none.
pub fn takeEscape() bool {
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        if (key.action != .down or key.code != .escape) continue;
        event.handled = true;
        return true;
    }
    return false;
}

/// The look of the row the keys are on, drawn before anything in it; `follow`
/// brings it into view.
pub fn pointAt(row: *const dvui.WidgetData, follow: bool) void {
    const theme = ds.tokens.current;
    const area = row.borderRectScale();
    area.r.fill(dvui.CornerRect.Physical.round(theme.radius_sm * area.s), .{ .color = .{ .color = theme.surface_3 } });
    // Its start: a row wider than the list would push it sideways.
    var start = area.r;
    start.w = @min(start.w, 1);
    if (follow) dvui.scrollTo(.{ .screen_rect = start });
}

const search_field = @This();

/// `steps` rows on from `at` among `count`, stopping at both ends. The first
/// step from nowhere is onto the first row, or up onto the last.
pub fn step(at: ?usize, steps: i32, count: usize) ?usize {
    if (count == 0) return null;
    const last: i64 = @intCast(count - 1);
    if (at) |row| return @intCast(std.math.clamp(@as(i64, @intCast(row)) + steps, 0, last));
    if (steps == 0) return null;
    return if (steps > 0) @intCast(@min(steps - 1, last)) else @intCast(@max(last + 1 + steps, 0));
}

test {
    _ = @import("search_field_tests.zig");
    _ = @import("searchable_lists_tests.zig");
}
