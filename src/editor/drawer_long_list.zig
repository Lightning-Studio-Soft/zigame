//! **A dropdown's list with more entries than a person reads at a glance**
//! (`list_find.needed`): "Add component", an entity by its name, a reaction's
//! actions. The search is on top and has the keyboard; the list is as tall as it
//! needs or the window has room for, and scrolls.
//!
//! The words, the row the keys are on and the scroll offset live in dvui's data
//! under the dropdown, which drops them a frame after nobody asks: a list that
//! opens again starts afresh.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const drawer_widgets = @import("drawer_widgets.zig");

const EntryInfo = drawer_widgets.EntryInfo;

/// The search field's cell, its clear button and the list under it. One list
/// can be open at a time.
pub const search_tag = "dropdown.search";
pub const clear_tag = "dropdown.search.clear";
pub const list_tag = "dropdown.list";

/// One row's height, a heading's too: where a row is follows from its number.
const row_height: f32 = 28;
/// The list is as wide as its dropdown, and between these.
const least_width: f32 = 260;
const most_width: f32 = 420;
/// What the list keeps from the window's edges.
const window_margin: f32 = 8;
/// Rows drawn over and under the part in view of a list too long to draw whole.
const overscan: usize = 2;

/// What is remembered while a list is open.
const State = struct {
    query: [search_field.capacity]u8 = @splat(0),
    /// The entry the keys are on, by its number in the whole list.
    active: usize = 0,
    /// Wide enough for the longest entry, measured as it opened.
    width: f32,
    scroll: dvui.ScrollInfo = .{},
    /// The keys' row is brought into view until the offset holds: a scroll area
    /// does not know its size on its first frame.
    follow: bool = true,
    /// Tab was pressed: the keyboard may leave the field.
    left_by_tab: bool = false,
};

/// The dropdown's entries as `list_find.grouped` reads them.
pub const List = struct {
    entries: []const []const u8,
    info: *const EntryInfo,
    len: usize,

    pub fn isHeading(self: List, index: usize) bool {
        return self.info.isHeading(index);
    }

    pub fn isHidden(self: List, index: usize) bool {
        return self.info.invitation and index == 0;
    }

    pub fn entry(self: List, index: usize) list_find.Entry {
        return .{
            .name = self.entries[index],
            .group = self.groupOf(index),
            .about = self.info.tooltipAt(index),
            .also = self.info.alsoAt(index),
        };
    }

    fn groupOf(self: List, index: usize) []const u8 {
        if (self.info.headings.len == 0) return "";
        var at = index;
        while (at > 0) {
            at -= 1;
            if (self.isHeading(at)) return self.entries[at];
        }
        return "";
    }
};

/// How many of a dropdown's entries can be picked.
pub fn choicesIn(entries: []const []const u8, info: *const EntryInfo) usize {
    const all = entries.len - @intFromBool(info.invitation and entries.len > 0);
    var headings: usize = 0;
    for (info.headings) |heading| headings += @intFromBool(heading);
    return all -| headings;
}

/// **Draw the list of an open dropdown.** Answers the entry that was picked;
/// the dropdown closes itself then.
pub fn draw(dropped: *dvui.DropdownWidget, choice: usize, entries: []const []const u8, info: *const EntryInfo) ?usize {
    const anchor = dropped.menuItem.activeRect() orelse return null;
    const owner = dropped.menuItem.data().id;
    const state = dvui.dataGetPtr(null, owner, "_zg_long_list", State) orelse {
        // Drawn from the next frame on: a popup closes at a press outside
        // itself, and this frame has the press that opened it.
        dvui.dataSet(null, owner, "_zg_long_list", State{ .active = choice, .width = widestOf(entries) });
        dvui.refresh(null, @src(), owner);
        return null;
    };
    const list: List = .{ .entries = entries, .info = info, .len = entries.len };
    const tall = layout.snap(row_height);

    // Placed for the whole list, so the field stays where it opened while the
    // list under it gets shorter.
    const defaults = dvui.FloatingMenuWidget.defaults;
    const around = 2 * (defaults.borderGet().y + defaults.paddingGet().y);
    const scale = dvui.parentGet().screenRectScale(dvui.Rect{}).s / dvui.windowNaturalScale();
    const window = dvui.windowRect();
    const whole = @as(f32, @floatFromInt(entries.len - @intFromBool(info.invitation))) * tall;
    const wide = std.math.clamp(@max(anchor.w / scale - around, state.width), least_width, most_width);
    const place = placeFor(anchor, .{ .w = (wide + around) * scale, .h = (search_field.height() + whole + around) * scale }, window);
    const width = layout.snapDown(place.w / scale - around);
    const room = layout.snapDown(@max(tall, place.h / scale - around - search_field.height()));

    var popup: dvui.FloatingMenuWidget = undefined;
    popup.init(@src(), .{ .from = place, .avoid = .none, .style = .popup }, .{ .role = .none });
    defer popup.deinit();
    const column = dvui.box(@src(), .{ .dir = .vertical }, .{
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
    });
    defer column.deinit();

    if (dvui.focusedSubwindowId() == popup.data().id) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            switch (event.evt) {
                .key => |key| if (key.action == .down) switch (key.code) {
                    .tab => state.left_by_tab = true,
                    // The words first; without any, the popup's own Esc closes it.
                    .escape => if (search_field.textOf(&state.query).len > 0) {
                        event.handle(@src(), column.data());
                        state.* = .{ .active = choice, .width = state.width };
                    },
                    else => {},
                },
                .mouse => |mouse| if (mouse.action == .press) {
                    state.left_by_tab = false;
                },
                else => {},
            }
        }
    }
    const answer = search_field.draw(@src(), &state.query, .{
        .tag = search_tag,
        .clear_tag = clear_tag,
        .placeholder = info.placeholder,
        .focus_now = !state.left_by_tab,
        .walks = true,
    });

    var buffer: [list_find.most_grouped]u16 = undefined;
    const query = search_field.textOf(&state.query);
    const rows = list_find.grouped(query, list, &buffer);
    if (answer.changed) {
        // The best of what is left, or the entry that is chosen now.
        state.active = if (query.len == 0) choice else firstChoice(rows, list) orelse choice;
        state.follow = true;
        state.scroll.viewport.y = 0;
    }
    if (answer.steps != 0) {
        state.active = walk(rows, list, state.active, answer.steps);
        state.follow = true;
    }
    if (rows.len == 0) {
        search_field.nothing(@src(), info.noun, query);
        return null;
    }

    const height = @min(room, @as(f32, @floatFromInt(rows.len)) * tall);
    const viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .tag = list_tag,
    });
    defer viewport.deinit();
    const active_row = std.mem.indexOfScalar(u16, rows, @intCast(state.active));
    if (state.follow) {
        const wanted = offsetFor(state.scroll.viewport.y, height, active_row orelse 0, rows.len, tall);
        if (state.scroll.viewport.h > 1 and state.scroll.viewport.y == wanted and !answer.changed) state.follow = false;
        state.scroll.viewport.y = wanted;
        if (state.follow) dvui.refresh(null, @src(), owner);
    }
    const scroll = dvui.scrollArea(@src(), .{
        .scroll_info = &state.scroll,
        // On whole pixels, or every line under it blurs.
        .frame_viewport = .{ .x = 0, .y = layout.snapDown(state.scroll.viewport.y) },
        .vertical_bar = .auto_overlay,
    }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
    defer scroll.deinit();

    // A list whose every entry has a tag is drawn whole; a longer one only
    // where it is in view, between two blanks as tall as the rest.
    var first: usize = 0;
    var end: usize = rows.len;
    if (entries.len > drawer_widgets.max_tagged_items) {
        first = @min(rows.len, @as(usize, @intFromFloat(@max(0, @floor(state.scroll.viewport.y / tall)))) -| overscan);
        end = @min(rows.len, first + @as(usize, @intFromFloat(@ceil(height / tall))) + 2 * overscan + 1);
    }
    drawer_widgets.verticalSpace(@src(), @as(f32, @floatFromInt(first)) * tall);
    var picked: ?usize = if (answer.entered and active_row != null) state.active else null;
    for (rows[first..end]) |row| {
        const index: usize = row;
        if (info.isHeading(index)) {
            drawHeading(index, entries[index], tall);
            continue;
        }
        switch (drawEntry(index, entries[index], info.tooltipAt(index), .{
            .tall = tall,
            .active = index == state.active,
            .chosen = index == choice and !info.mixed and !info.invitation,
        })) {
            .none => {},
            // The keys go on from where the pointer went last.
            .pointed => state.active = index,
            .clicked => picked = index,
        }
    }
    drawer_widgets.verticalSpace(@src(), @as(f32, @floatFromInt(rows.len - end)) * tall);
    if (picked != null) dropped.close();
    return picked;
}

const Look = struct { tall: f32, active: bool, chosen: bool };

fn drawHeading(index: usize, title: []const u8, tall: f32) void {
    const theme = ds.tokens.current;
    const cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
    });
    defer cell.deinit();
    dvui.labelNoFmt(@src(), title, .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.accent },
        .padding = ds.paddingXY(layout.snap(theme.space_sm), 0),
        .gravity_y = 0.5,
    });
}

/// One entry, tagged by its number in the whole list whatever is left of it.
fn drawEntry(index: usize, name: []const u8, tooltip: []const u8, look: Look) enum { none, pointed, clicked } {
    const theme = ds.tokens.current;
    const clear: dvui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = ds.focusVisible() }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = look.tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = look.tall },
        .margin = dvui.Rect.all(0),
        .border = dvui.Rect.all(0),
        .padding = .{ .x = layout.snap(theme.space_md), .w = layout.snap(theme.space_md) },
        .corners = dvui.CornerRect.round(layout.snap(theme.radius_sm)),
        .background = look.active,
        .color_fill = .{ .color = if (look.active) theme.surface_3 else clear },
        .color_fill_hover = .{ .color = theme.surface_3 },
        .color_fill_press = .{ .color = theme.surface_4 },
        .label = .{ .text = name },
        .tag = if (index < drawer_widgets.max_tagged_items) drawer_widgets.item_tags[index] else null,
    });
    defer button.deinit();
    button.processEvents();
    button.drawBackground();
    const area = button.data().borderRectScale().r;
    {
        const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
        defer line.deinit();
        if (look.chosen) {
            const holder = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
            defer holder.deinit();
            ds.icon(@src(), .namedIcon("dropdown_chosen", ds.icons.check)).style(.accent).draw();
        }
        // A project's own names can be longer than the list is wide.
        chrome.oneLine(@src(), name, .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = chrome.onGlass(.primary) },
            .padding = dvui.Rect.all(0),
            .gravity_y = 0.5,
        });
    }
    button.drawFocus();
    if (tooltip.len > 0) drawer_widgets.fieldTooltip(@src(), index, area, tooltip);
    if (button.clicked()) return .clicked;
    // Only as it moves: a pointer that rests does not take the row from the keys.
    for (dvui.events()) |*event| {
        if (event.evt == .mouse and event.evt.mouse.action == .motion and button.hover and area.contains(event.evt.mouse.p)) return .pointed;
    }
    return .none;
}

/// The width the longest entry needs, with its insets, the check mark and the
/// scroll bar's room.
fn widestOf(entries: []const []const u8) f32 {
    const theme = ds.tokens.current;
    const font = ds.font(theme.font_size_md);
    var widest: f32 = 0;
    for (entries) |entry| {
        // Longer than the list gets, however narrow its letters.
        if (entry.len > most_width) return most_width;
        widest = @max(widest, font.textSize(entry).w);
        if (widest >= most_width) return most_width;
    }
    return @ceil(widest + 4 * theme.space_md + theme.icon_sm);
}

/// The first entry of what is left that can be picked.
fn firstChoice(rows: []const u16, list: anytype) ?usize {
    for (rows) |row| if (!list.isHeading(row)) return row;
    return null;
}

/// The entry `steps` further than `active` among `rows`, over the headings, and
/// not past either end.
pub fn walk(rows: []const u16, list: anytype, active: usize, steps: i32) usize {
    var at = std.mem.indexOfScalar(u16, rows, @intCast(active)) orelse {
        return firstChoice(rows, list) orelse active;
    };
    var found = active;
    for (0..@abs(steps)) |_| {
        while (true) {
            if (steps < 0 and at == 0) return found;
            at = if (steps > 0) at + 1 else at - 1;
            if (at >= rows.len) return found;
            if (!list.isHeading(rows[at])) break;
        }
        found = rows[at];
    }
    return found;
}

/// The offset that shows row `at` of `count`, moved no further than it takes.
/// The first entry under the first heading brings the heading with it.
pub fn offsetFor(offset: f32, height: f32, at: usize, count: usize, tall: f32) f32 {
    const top = if (at == 1) 0 else @as(f32, @floatFromInt(at)) * tall;
    const bottom = @as(f32, @floatFromInt(at + 1)) * tall;
    const most = @max(0, @as(f32, @floatFromInt(count)) * tall - height);
    if (top < offset) return @min(top, most);
    if (bottom > offset + height) return @min(bottom - height, most);
    return @min(offset, most);
}

/// **Where the list goes**, in the window's logical pixels: under its dropdown
/// when it fits there, over it when it fits there, and else over the dropdown
/// itself, as tall as the window lets it be.
pub fn placeFor(anchor: dvui.Rect.Natural, size: dvui.Size, window: dvui.Rect.Natural) dvui.Rect.Natural {
    const top = window.y + window_margin;
    const bottom = window.y + window.h - window_margin;
    const height = @min(size.h, @max(0, bottom - top));
    const width = @min(size.w, @max(0, window.w - 2 * window_margin));
    const left = std.math.clamp(anchor.x, window.x + window_margin, @max(window.x + window_margin, window.x + window.w - window_margin - width));
    const under = anchor.y + anchor.h;
    const y = if (under + height <= bottom) under else if (anchor.y - height >= top) anchor.y - height else bottom - height;
    return .{ .x = left, .y = y, .w = width, .h = height };
}

test {
    _ = @import("drawer_long_list_tests.zig");
}
