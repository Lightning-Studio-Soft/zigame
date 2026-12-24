//! **How a person finds a setting**: the side list of the Settings sheet's
//! pages, in its two groups, under a search over every setting.
//!
//! In a narrow sheet the list is its icons, each named by a tooltip, and the
//! search is a button that opens the field in the page's place.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const search_field = @import("search_field.zig");
const catalog = @import("settings_catalog.zig");
const rows = @import("settings_rows.zig");

const Page = catalog.Page;
const Setting = catalog.Setting;

/// The list's width, with its words and as icons alone.
pub const width: f32 = 196;
pub const rail_width: f32 = 32;
/// The search field's cell, and the button that opens it in a narrow sheet.
pub const search_tag = "settings.search";
pub const search_clear_tag = "settings.search.clear";
/// The list of pages, which scrolls in a small window.
pub const list_tag = "settings.pages";
pub const search_open_tag = "settings.search.open";
/// The search's answers, by row.
pub const result_tags = blk: {
    var tags: [catalog.max_found][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings.result.{d}", .{index});
    break :blk tags;
};

/// One entry's height: every page fits a sheet of its full height.
const item_height: f32 = 28;

pub const Nav = struct {
    query: [search_field.capacity]u8 = @splat(0),
    /// The answer the keys are on.
    at: usize = 0,
    /// They came to it this frame: it is brought into view.
    arrived: bool = false,
    steps: i32 = 0,
    /// A narrow sheet's search button was pressed: the field is up.
    field_open: bool = false,
    focus_field: bool = false,
    /// Enter was pressed in the field this frame: the answer the keys are on opens.
    entered: bool = false,
    scroll: dvui.ScrollInfo = .{},
    found_scroll: dvui.ScrollInfo = .{},
    /// The entry the arrow keys moved to: it takes the keyboard when it draws.
    focus_page: ?Page = null,

    pub fn text(self: *const Nav) []const u8 {
        return std.mem.trim(u8, std.mem.sliceTo(&self.query, 0), " \t");
    }

    /// Whether the search has the page's place.
    pub fn searching(self: *const Nav) bool {
        return self.field_open or self.text().len > 0;
    }

    /// Leave the search. True when there was one to leave.
    pub fn clear(self: *Nav) bool {
        const was = self.searching();
        self.query = @splat(0);
        self.field_open = false;
        self.focus_field = false;
        self.found_scroll = .{};
        return was;
    }

    /// The side list, `height` tall. Answers the page that was pressed.
    /// `changed` are the pages holding something that is not applied.
    pub fn draw(self: *Nav, current: Page, has_project: bool, rail: bool, height: f32, changed: std.EnumSet(Page)) ?Page {
        const theme = ds.tokens.current;
        const across = layout.snap(if (rail) rail_width else width);
        const column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
            .min_size_content = .{ .w = across, .h = height },
            .max_size_content = .{ .w = across, .h = height },
        });
        defer column.deinit();
        var used: f32 = 0;
        if (rail) {
            if (ds.iconButton(@src(), "search_settings", ds.icons.search).tag(search_open_tag).variant(if (self.searching()) .outlined else .ghost).size(.sm).draw()) {
                self.field_open = true;
                self.focus_field = true;
            }
            used += layout.snap(layout.control_height);
        } else {
            used += layout.snap(layout.control_height);
            const title = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            dvui.labelNoFmt(@src(), "Settings", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = chrome.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            title.deinit();
            self.drawField();
            used += fieldHeight() + layout.snap(theme.space_sm);
        }

        const list_height = layout.snapDown(@max(item_height, height - used - layout.snap(theme.space_sm)));
        const viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = list_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = list_height },
            .tag = list_tag,
        });
        defer viewport.deinit();
        const scroll = dvui.scrollArea(@src(), .{
            .scroll_info = &self.scroll,
            .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) },
            .vertical_bar = .auto_overlay,
        }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
        defer scroll.deinit();
        var pressed: ?Page = null;
        var group: ?catalog.Group = null;
        for (std.enums.values(Page)) |page| {
            if (!has_project and page.needsProject()) continue;
            if (group != page.group()) {
                drawGroup(page.group(), group == null, rail);
                group = page.group();
            }
            switch (self.drawItem(page, current == page and !self.searching(), rail, changed.contains(page))) {
                .none => {},
                .pressed => pressed = page,
                .up, .down => |step| if (neighbour(page, step == .down, has_project)) |next| {
                    // As in any side list: the arrows move and open.
                    self.focus_page = next;
                    pressed = next;
                },
            }
        }
        if (!has_project and !rail) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = layout.snap(theme.space_md) } });
            rows.words(@src(), 0, "A project's own settings are here once one is open.", chrome.onGlass(.weak), null);
        }
        return pressed;
    }

    /// The search field, for the list or for a narrow sheet's page.
    pub fn drawField(self: *Nav) void {
        const answer = search_field.draw(@src(), &self.query, .{
            .tag = search_tag,
            .clear_tag = search_clear_tag,
            .placeholder = "Search settings",
            .focus_now = self.focus_field,
            .walks = self.text().len > 0,
        });
        if (answer.focused) self.focus_field = false;
        if (answer.entered) self.entered = true;
        self.steps = answer.steps;
        if (!answer.changed) return;
        self.found_scroll = .{};
        self.at = 0;
    }

    /// What the search found, in the page's place, `height` tall. Answers the
    /// setting that was picked.
    pub fn drawFound(self: *Nav, open: catalog.Open, height: f32) ?Setting {
        const entered = self.entered;
        self.entered = false;
        const found = catalog.find(self.text(), open);
        const body = rows.body(@src(), &self.found_scroll, height, "settings.results");
        defer body.end();
        if (self.text().len == 0) {
            rows.paragraph(@src(), 1, "Type a setting's name, or what it is for: \"volume\", \"blur\", \"gravity\".", chrome.onGlass(.weak), null);
            return null;
        }
        if (found.count == 0) {
            var buffer: [128]u8 = undefined;
            rows.paragraph(@src(), 2, std.fmt.bufPrint(&buffer, "No setting matches \"{s}\". Press Esc for the pages.", .{self.text()}) catch "No setting matches. Press Esc for the pages.", chrome.onGlass(.primary), null);
            return null;
        }
        self.arrived = self.steps != 0;
        self.at = search_field.step(self.at, self.steps, found.count) orelse 0;
        self.steps = 0;
        var picked: ?Setting = if (entered) found.settings[self.at] else null;
        var card = rows.card(@src(), 0, null);
        defer card.end();
        for (found.slice(), 0..) |setting, index| {
            if (card.link(@src(), index, setting, result_tags[index], if (index == self.at) self.arrived else null)) picked = setting;
        }
        return picked;
    }

    const Answer = enum { none, pressed, up, down };

    /// One page's entry, and what was asked of it.
    fn drawItem(self: *Nav, page: Page, current: bool, rail: bool, changed: bool) Answer {
        const theme = ds.tokens.current;
        const tall = layout.snap(item_height);
        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{}, .{
            .id_extra = @backingInt(page),
            .expand = .horizontal,
            .min_size_content = .{ .h = tall },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
            .padding = .{ .x = layout.snap(theme.space_sm), .w = layout.snap(theme.space_sm) },
            .margin = dvui.Rect.all(0),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.round(layout.snap(theme.radius_sm)),
            .background = current,
            .color_fill = .{ .color = theme.surface_3 },
            .color_fill_hover = .{ .color = if (current) theme.surface_3 else theme.surface_2 },
            .color_fill_press = .{ .color = theme.surface_3 },
            .label = .{ .text = page.title() },
            .tag = page.tag(),
        });
        defer button.deinit();
        if (self.focus_page == page) {
            dvui.focusWidget(button.data().id, null, null);
            self.focus_page = null;
        }
        var step: ?Answer = null;
        for (dvui.events()) |*event| {
            if (event.evt != .key or !button.matchEvent(event)) continue;
            const key = event.evt.key;
            if ((key.code != .up and key.code != .down) or key.action == .up or key.mod.control() or key.mod.shift() or key.mod.alt() or key.mod.command()) continue;
            event.handle(@src(), button.data());
            step = if (key.code == .up) .up else .down;
        }
        button.processEvents();
        button.drawBackground();
        const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
        ds.icon(@src(), page.icon()).style(if (current) .accent else .secondary).draw();
        if (!rail) dvui.labelNoFmt(@src(), page.title(), .{}, .{
            .font = if (current) ds.fontMedium(theme.font_size_md) else ds.font(theme.font_size_md),
            .color_text = .{ .color = chrome.onGlass(.primary) },
            .padding = .{},
            .gravity_y = 0.5,
        });
        line.deinit();
        const area = button.data().borderRectScale();
        if (changed) {
            // Something on this page is not applied yet.
            const size = @round(6 * area.s);
            const dot: dvui.Rect.Physical = .{ .x = @round(area.r.x + area.r.w - size - 6 * area.s), .y = @round(area.r.y + (area.r.h - size) / 2), .w = size, .h = size };
            dot.fill(dvui.CornerRect.Physical.round(size / 2), .{ .color = .{ .color = theme.accent } });
        }
        if (rail) ds.tooltip(@src(), area.r).text(page.title()).draw();
        if (step) |moved| return moved;
        return if (button.clicked()) .pressed else .none;
    }
};

/// The field's cell.
pub fn fieldHeight() f32 {
    return search_field.height();
}

/// A group's name over its pages; a hairline in the rail.
fn drawGroup(group: catalog.Group, first: bool, rail: bool) void {
    const theme = ds.tokens.current;
    const tall = layout.snap(if (rail) theme.space_md else item_height);
    if (rail and first) return;
    const cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = @backingInt(group),
        .expand = .horizontal,
        .min_size_content = .{ .h = tall },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
        .margin = .{ .y = if (first or rail) 0 else layout.snap(theme.space_sm) },
    });
    defer cell.deinit();
    if (rail) {
        const area = cell.data().contentRectScale();
        const line: dvui.Rect.Physical = .{ .x = area.r.x, .y = @round(area.r.y + area.r.h / 2), .w = area.r.w, .h = 1 };
        line.fill(.{}, .{ .color = .{ .color = theme.border_subtle } });
        return;
    }
    dvui.labelNoFmt(@src(), group.title(), .{}, .{
        .font = ds.fontMedium(theme.font_size_sm),
        .color_text = .{ .color = chrome.onGlass(.weak) },
        .padding = .{ .x = layout.snap(theme.space_sm) },
        .gravity_y = 0.5,
    });
}

/// The page over or under `page` in the list, where there is one.
fn neighbour(page: Page, down: bool, has_project: bool) ?Page {
    const pages = std.enums.values(Page);
    var index: usize = @backingInt(page);
    while (true) {
        if (down) index += 1 else index = std.math.sub(usize, index, 1) catch return null;
        if (index >= pages.len) return null;
        if (has_project or !pages[index].needsProject()) return pages[index];
    }
}
