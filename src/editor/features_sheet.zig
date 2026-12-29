//! **"What zigame can do"** (`/features`; docs/EDITOR.md → "What zigame can
//! do"): the list of features (`project/features.zig`) as a sheet, for somebody
//! who would never have asked. Areas at the left under a search, the area's
//! features at the right, one of them open at a time: how it is done, what it
//! needs and whether that is there on this computer, and its buttons.
//!
//! - **Show me** starts the tour on that one feature (`tour_steps.Request`).
//! - **Try it** puts its sentence into the chat box. It is never sent.
//! - **Open** goes to its sheet or settings page, **Connect** to the field that
//!   connects it.
//!
//! The sheet only answers what was asked (`Outcome`); the pane does it. Without a
//! project (the first screen) it is a list to read: the buttons need one.
//!
//! A feature is added in `project/features.zig` alone: its row, its search, its
//! "Show me" and its needs are here as soon as it is there.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const features = @import("../project/features.zig");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const chrome = @import("theme_dvui.zig");
const search_field = @import("search_field.zig");
const rows = @import("settings_rows.zig");
const feature_door = @import("feature_door.zig");
const feature_find = @import("feature_find.zig");
const feature_icons = @import("feature_icons.zig");
const feature_needs = @import("feature_needs.zig");
const tour_steps = @import("tour_steps.zig");
const Session = @import("../ops/ops.zig").Session;

const Feature = features.Feature;
const Area = features.Area;

/// The sheet's size, logical pixels; a smaller window gets a smaller one.
pub const sheet_width: f32 = 800;
pub const sheet_height: f32 = 640;
/// A sheet narrower than this has its list as icons.
const rail_below: f32 = 620;
const nav_width: f32 = 196;
const rail_width: f32 = 32;
const item_height: f32 = 28;

pub const sheet_tag = "features-sheet";
pub const close_tag = "features.close";
pub const search_tag = "features.search";
pub const search_clear_tag = "features.search.clear";
pub const search_open_tag = "features.search.open";
/// The features, which scroll.
pub const list_tag = "features.list";
/// The first row of the page: what the tour points at.
pub const first_row_tag = "features.first";
/// The buttons of the open row.
pub const show_tag = "features.show";
pub const try_tag = "features.try";
pub const open_tag = "features.open";
/// "Show me around", over an area's features.
pub const around_tag = "features.around";

/// A page of the sheet.
pub const Page = union(enum) {
    /// What came with this version.
    new,
    area: Area,

    fn index(self: Page) usize {
        return switch (self) {
            .new => 0,
            .area => |area| 1 + @as(usize, @backingInt(area)),
        };
    }

    fn at(position: usize) Page {
        return if (position == 0) .new else .{ .area = @fromBackingInt(@intCast(position - 1)) };
    }

    const count = 1 + std.enums.values(Area).len;

    /// The tag of its entry in the list.
    pub fn tag(self: Page) []const u8 {
        return switch (self) {
            .new => "features.page.new",
            .area => |area| switch (area) {
                inline else => |known| "features.page." ++ @tagName(known),
            },
        };
    }

    fn holds(self: Page, feature: *const Feature) bool {
        return switch (self) {
            .new => isNew(feature),
            .area => |area| feature.area == area,
        };
    }
};

/// The newest version that brought something, or null for a list of 1.0 alone.
pub fn newest() ?[]const u8 {
    return newest_version;
}

/// Found once, as this is compiled: every frame and every row asks.
const newest_version: ?[]const u8 = found: {
    @setEvalBranchQuota(200_000);
    var best: ?[]const u8 = null;
    for (features.documented) |*feature| {
        if (std.mem.eql(u8, feature.since, "1.0")) continue;
        if (best == null or later(feature.since, best.?)) best = feature.since;
    }
    break :found best;
};

/// Whether `feature` came with the newest version.
pub fn isNew(feature: *const Feature) bool {
    const version = newest() orelse return false;
    return std.mem.eql(u8, feature.since, version);
}

/// Whether version `one` is after `other` ("1.10" after "1.9").
pub fn later(one: []const u8, other: []const u8) bool {
    var ones = std.mem.splitScalar(u8, one, '.');
    var others = std.mem.splitScalar(u8, other, '.');
    while (true) {
        const left = ones.next();
        const right = others.next();
        if (left == null and right == null) return false;
        const left_number = std.fmt.parseUnsigned(u32, left orelse "0", 10) catch 0;
        const right_number = std.fmt.parseUnsigned(u32, right orelse "0", 10) catch 0;
        if (left_number != right_number) return left_number > right_number;
    }
}

/// What the sheet asked the pane to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// The tour, on a feature or on an area's chapter.
    show: tour_steps.Request,
    /// The feature's sentence into the chat box.
    ask: *const Feature,
    /// Its sheet or page.
    open: *const Feature,
    /// Its page, at the field that connects it.
    connect: *const Feature,
};

pub const Host = struct {
    /// Whether a project is open: the buttons work in one.
    has_project: bool,
    scene: ds.GlassSceneHandle,
    rect: dvui.Rect,

    /// Whether the sheet is so narrow that its list of areas is icons.
    fn rail(self: Host) bool {
        return self.rect.w < rail_below;
    }
};

/// A button of an open feature.
const Action = enum {
    connect,
    show,
    ask,
    open,

    fn title(self: Action) []const u8 {
        return switch (self) {
            .connect => "Connect",
            .show => "Show me",
            .ask => "Try it",
            .open => "Open",
        };
    }

    fn tag(self: Action) []const u8 {
        return switch (self) {
            .connect, .open => open_tag,
            .show => show_tag,
            .ask => try_tag,
        };
    }

    fn outcome(self: Action, feature: *const Feature) Outcome {
        return switch (self) {
            .connect => .{ .connect = feature },
            .show => .{ .show = .{ .feature = feature } },
            .ask => .{ .ask = feature },
            .open => .{ .open = feature },
        };
    }
};

pub const FeaturesSheet = struct {
    open: bool = false,
    page: Page = .{ .area = .make },
    /// The key of the feature that is open.
    opened: ?[]const u8 = null,
    /// The frames left in which the open one is brought into view.
    settling: u8 = 0,
    known: feature_needs.Known = .{},
    query: [search_field.capacity]u8 = @splat(0),
    /// The answer the keys are on, and whether they came to it this frame.
    at: usize = 0,
    arrived: bool = false,
    steps: i32 = 0,
    /// Enter was pressed in the field: that answer opens, or closes.
    entered: bool = false,
    /// What was found for the words in `found_for`. A search reads the whole list,
    /// so it runs when the words change, not twice a frame.
    found: feature_find.Found = .{},
    found_for: [search_field.capacity]u8 = @splat(0),
    /// A narrow sheet's search button was pressed: the field is up.
    field_open: bool = false,
    focus_field: bool = false,
    scroll: dvui.ScrollInfo = .{},
    nav_scroll: dvui.ScrollInfo = .{},
    /// The entry of the list the arrow keys went to.
    focus_page: ?usize = null,

    /// **Open it**, where it was left; with words, on what they find. What this
    /// computer has is looked at now. The search has the keyboard.
    pub fn show(self: *FeaturesSheet, words: []const u8, session: ?*const Session) void {
        self.open = true;
        self.focus_field = true;
        if (session) |live| self.known.look(live);
        if (words.len > 0) self.search(words);
    }

    /// Turn to what came with this version.
    pub fn showNew(self: *FeaturesSheet) void {
        _ = self.clearSearch();
        self.page = .new;
        self.opened = null;
        self.scroll = .{};
    }

    /// Search for `words`.
    pub fn search(self: *FeaturesSheet, words: []const u8) void {
        chrome.fillField(&self.query, words);
        self.opened = null;
        self.scroll = .{};
        self.field_open = true;
        self.focus_field = true;
    }

    /// Turn to `feature`'s area with its row open.
    pub fn reach(self: *FeaturesSheet, feature: *const Feature) void {
        _ = self.clearSearch();
        self.page = .{ .area = feature.area };
        self.opened = feature.key;
        self.settling = rows.settling_frames;
    }

    /// What the search holds, trimmed.
    pub fn text(self: *const FeaturesSheet) []const u8 {
        return std.mem.trim(u8, std.mem.sliceTo(&self.query, 0), " \t");
    }

    fn searching(self: *const FeaturesSheet) bool {
        return self.text().len > 0;
    }

    /// The features the words in the search mean, best first.
    pub fn results(self: *FeaturesSheet) []const *const Feature {
        if (!std.mem.eql(u8, &self.found_for, &self.query)) {
            self.found_for = self.query;
            self.found = feature_find.find(tour_steps.list(), self.text());
        }
        return self.found.slice();
    }

    /// Leave the search. True when there was one to leave.
    fn clearSearch(self: *FeaturesSheet) bool {
        const was = self.searching() or self.field_open;
        self.query = @splat(0);
        self.field_open = false;
        self.focus_field = false;
        if (was) self.scroll = .{};
        return was;
    }

    fn go(self: *FeaturesSheet, page: Page) void {
        _ = self.clearSearch();
        self.page = page;
        self.opened = null;
        self.scroll = .{};
    }

    /// One frame of the sheet, and what it asked for.
    pub fn draw(self: *FeaturesSheet, host: Host) Outcome {
        const theme = ds.tokens.current;
        if (self.page == .new and newest() == null) self.page = .{ .area = .make };
        var sheet = ds.glass(@src())
            .rect(host.rect)
            .scene(host.scene)
            .tag(sheet_tag)
            .gap(0)
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        if (self.escaped()) return .close;

        const rail = host.rail();
        const gap = layout.snap(theme.space_lg);
        const across = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .both });
        defer across.deinit();
        const inner = across.data().contentRect();
        const inner_pixels = across.data().contentRectScale();
        const list_width = layout.snap(if (rail) rail_width else nav_width);
        self.drawNav(rail, list_width, inner.h);
        {
            const line_x = inner_pixels.r.x + @round((list_width + gap / 2) * inner_pixels.s);
            const line: dvui.Rect.Physical = .{ .x = line_x, .y = inner_pixels.r.y, .w = 1, .h = inner_pixels.r.h };
            line.fill(.{}, .{ .color = .{ .color = theme.border_subtle } });
        }

        const content_width = layout.snapDown(@max(0, inner.w - list_width - gap));
        const content = dvui.box(@src(), .{ .dir = .vertical }, .{
            .min_size_content = .{ .w = content_width, .h = inner.h },
            .max_size_content = .{ .w = content_width, .h = inner.h },
        });
        defer content.deinit();
        rows.beginPage(content_width - rows.gutter(), false);
        return self.drawPage(host, rail, inner.h);
    }

    /// `Esc` leaves the search, then closes the open feature's sheet, as in
    /// Settings: taken before any widget draws, or a focused field eats it.
    fn escaped(self: *FeaturesSheet) bool {
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            return !self.clearSearch();
        }
        return false;
    }

    // ─── The list at the left ───────────────────────────────────────────

    fn drawNav(self: *FeaturesSheet, rail: bool, width: f32, height: f32) void {
        const theme = ds.tokens.current;
        const column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
            .min_size_content = .{ .w = width, .h = height },
            .max_size_content = .{ .w = width, .h = height },
        });
        defer column.deinit();
        var used = layout.snap(layout.control_height);
        if (rail) {
            if (ds.iconButton(@src(), "search_features", ds.icons.search).tag(search_open_tag).variant(if (self.field_open) .outlined else .ghost).size(.sm).draw()) {
                self.field_open = true;
                self.focus_field = true;
            }
        } else {
            const title = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            dvui.labelNoFmt(@src(), "What zigame can do", .{}, .{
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
        });
        defer viewport.deinit();
        const scroll = dvui.scrollArea(@src(), .{
            .scroll_info = &self.nav_scroll,
            .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.nav_scroll.viewport.y) },
            .vertical_bar = .auto_overlay,
        }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
        defer scroll.deinit();
        var pressed: ?usize = null;
        for (0..Page.count) |position| {
            if (position == 0 and newest() == null) continue;
            if (self.drawEntry(position, rail)) |next| pressed = next;
            if (position == 0) _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = layout.snap(theme.space_sm) } });
        }
        if (pressed) |position| self.go(.at(position));
    }

    /// One entry of the list; answers the page to turn to.
    fn drawEntry(self: *FeaturesSheet, position: usize, rail: bool) ?usize {
        const theme = ds.tokens.current;
        const page: Page = .at(position);
        const current = self.page.index() == position and !self.searching();
        const tall = layout.snap(item_height);
        var title_buffer: [32]u8 = undefined;
        const title = switch (page) {
            .new => std.fmt.bufPrint(&title_buffer, "New in {s}", .{newest() orelse ""}) catch "New",
            .area => |area| area.title(),
        };
        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{}, .{
            .id_extra = position,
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
            .label = .{ .text = title },
            .tag = page.tag(),
        });
        defer button.deinit();
        if (self.focus_page == position) {
            dvui.focusWidget(button.data().id, null, null);
            self.focus_page = null;
        }
        var next: ?usize = null;
        for (dvui.events()) |*event| {
            if (event.evt != .key or !button.matchEvent(event)) continue;
            const key = event.evt.key;
            if ((key.code != .up and key.code != .down) or key.action == .up or key.mod.control() or key.mod.shift() or key.mod.alt() or key.mod.command()) continue;
            event.handle(@src(), button.data());
            // As in any side list: the arrows move and open.
            const first: usize = if (newest() == null) 1 else 0;
            const to = if (key.code == .down) position + 1 else std.math.sub(usize, position, 1) catch continue;
            if (to < first or to >= Page.count) continue;
            next = to;
            self.focus_page = to;
        }
        button.processEvents();
        button.drawBackground();
        const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
        const icon = switch (page) {
            .new => ds.icons.sparkles,
            .area => |area| feature_icons.ofArea(area),
        };
        ds.icon(@src(), .namedIcon("feature_area", icon)).style(if (current or page == .new) .accent else .secondary).size(.md).draw();
        if (!rail) dvui.labelNoFmt(@src(), title, .{}, .{
            .font = if (current) ds.fontMedium(theme.font_size_md) else ds.font(theme.font_size_md),
            .color_text = .{ .color = chrome.onGlass(.primary) },
            .padding = .{},
            .gravity_y = 0.5,
        });
        line.deinit();
        if (rail) ds.tooltip(@src(), button.data().borderRectScale().r).text(title).draw();
        return if (button.clicked()) position else next;
    }

    fn drawField(self: *FeaturesSheet) void {
        const answer = search_field.draw(@src(), &self.query, .{
            .tag = search_tag,
            .clear_tag = search_clear_tag,
            .placeholder = "Search: \"music\", \"online\"",
            .focus_now = self.focus_field,
            .walks = self.searching(),
        });
        if (answer.focused) self.focus_field = false;
        if (answer.entered) self.entered = true;
        self.steps = answer.steps;
        if (!answer.changed) return;
        self.scroll = .{};
        self.opened = null;
        self.at = 0;
    }

    // ─── The features at the right ──────────────────────────────────────

    fn drawPage(self: *FeaturesSheet, host: Host, rail: bool, height: f32) Outcome {
        const theme = ds.tokens.current;
        const seeking = self.searching();
        var outcome: Outcome = .none;
        var used = layout.snap(layout.control_height);
        {
            const header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = used },
            });
            defer header.deinit();
            // Last frame's, which a name of two lines makes taller.
            used = @max(used, header.data().rect.h);
            {
                // Packed from the right, before the name: a long one takes two
                // lines of the room that is left. It pushed them out of the sheet.
                const buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .gravity_x = 1, .gravity_y = 0.5 });
                defer buttons.deinit();
                const around = if (!seeking and host.has_project) self.tourHere() else null;
                if (around) |request| {
                    if (rail) {
                        // The words would leave the name no room.
                        const cell = dvui.box(@src(), .{}, .{});
                        defer cell.deinit();
                        if (ds.iconButton(@src(), "show_around", ds.icons.map).tag(around_tag).variant(.outlined).size(.sm).draw()) outcome = .{ .show = request };
                        ds.tooltip(@src(), cell.data().borderRectScale().r).text("Show me around").draw();
                    } else if (ds.button(@src(), "Show me around").tag(around_tag).variant(.outlined).size(.sm).draw()) outcome = .{ .show = request };
                }
                if (ds.iconButton(@src(), "close_features", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
            }
            var title_buffer: [32]u8 = undefined;
            const title = if (seeking) "Search" else switch (self.page) {
                .new => std.fmt.bufPrint(&title_buffer, "New in {s}", .{newest() orelse ""}) catch "New",
                .area => |area| area.title(),
            };
            chrome.words(@src(), title, .{
                .expand = .horizontal,
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = chrome.onGlass(.primary) },
                .padding = .{ .x = rows.textColumn() },
                .gravity_y = 0.5,
            });
        }
        if (rail and self.field_open) {
            self.drawField();
            used += fieldHeight();
        }
        if (!seeking) {
            const about = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            // Last frame's words: what this frame lays the page out under.
            used += about.data().rect.h;
            const words = switch (self.page) {
                .new => "What came with this version, and where it is.",
                .area => |area| area.about(),
            };
            rows.paragraph(@src(), 0, words, chrome.onGlass(.weak), null);
            if (!host.has_project) rows.paragraph(@src(), 1, "Open a project, and each of these can be shown to you there.", chrome.onGlass(.weak), null);
            about.deinit();
        }
        used += layout.snap(theme.space_md);
        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = layout.snap(theme.space_md) } });

        const fade = motion.pageFade("features", if (seeking) Page.count else self.page.index());
        defer fade.restore();
        const body = rows.body(@src(), &self.scroll, layout.snapDown(@max(0, height - used)), list_tag);
        defer body.end();
        const asked = self.drawRows(host, seeking);
        return if (asked != .none) asked else outcome;
    }

    /// The tour of a page: the steps about what is on it, or the window's own for
    /// zigame itself. None for what is new, whose rows each show themselves.
    fn tourHere(self: *const FeaturesSheet) ?tour_steps.Request {
        return switch (self.page) {
            .new => null,
            .area => |area| if (tour_steps.countOf(area) > 0) .{ .area = area } else .basics,
        };
    }

    fn drawRows(self: *FeaturesSheet, host: Host, seeking: bool) Outcome {
        var outcome: Outcome = .none;
        var shown: usize = 0;
        const entered = self.entered;
        self.entered = false;
        if (seeking) {
            const found = self.results();
            self.arrived = self.steps != 0;
            self.at = search_field.step(self.at, self.steps, found.len) orelse 0;
            self.steps = 0;
            if (entered and found.len > 0) self.toggle(found[self.at]);
            if (found.len == 0) {
                var buffer: [160]u8 = undefined;
                rows.paragraph(@src(), 2, std.fmt.bufPrint(&buffer, "Nothing here is called \"{s}\". Press Esc for the whole list, or ask the agent: it knows more.", .{self.text()}) catch "Nothing here is called that. Press Esc for the whole list.", chrome.onGlass(.primary), null);
                return .none;
            }
            var card = rows.card(@src(), 0, null);
            defer card.end();
            for (found) |feature| {
                const asked = self.drawRow(&card, host, feature, shown);
                if (asked != .none) outcome = asked;
                shown += 1;
            }
            return outcome;
        }
        var card = rows.card(@src(), 1, null);
        defer card.end();
        for (tour_steps.list()) |*feature| {
            if (!self.page.holds(feature)) continue;
            const asked = self.drawRow(&card, host, feature, shown);
            if (asked != .none) outcome = asked;
            shown += 1;
        }
        return outcome;
    }

    /// One feature: a line to press, and under it what there is to know once it
    /// is open.
    fn drawRow(self: *FeaturesSheet, card: *rows.Card, host: Host, feature: *const Feature, index: usize) Outcome {
        const theme = ds.tokens.current;
        const is_open = if (self.opened) |key| std.mem.eql(u8, key, feature.key) else false;
        const id = std.hash.Wyhash.hash(0, feature.key);
        const group = card.open(@src(), @truncate(id));
        defer group.deinit();
        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{}, .{
            .expand = .horizontal,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.round(layout.snap(theme.radius_sm)),
            .background = false,
            .color_fill_hover = .{ .color = theme.surface_3 },
            .color_fill_press = .{ .color = theme.surface_3 },
            .label = .{ .text = feature.name },
            .tag = if (index == 0) first_row_tag else null,
        });
        button.processEvents();
        button.drawBackground();
        if (self.searching() and index == self.at) search_field.pointAt(button.data(), self.arrived);
        {
            const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            defer line.deinit();
            {
                const cell = firstLine(@src());
                defer cell.end();
                ds.icon(@src(), .namedIcon("feature", feature_icons.of(feature))).style(if (is_open) .accent else .secondary).size(.md).gravityY(0.5).draw();
            }
            const words = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer words.deinit();
            {
                const name = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
                defer name.deinit();
                chrome.words(@src(), feature.name, .{ .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = .{} });
                // A word, not a pill: the row stays as tall as the others.
                const mark_font = ds.fontMedium(theme.font_size_sm);
                if (isNew(feature) and self.page != .new) chrome.oneLine(@src(), "New", .{}, .{
                    .font = mark_font,
                    // Rounded up: a part of a pixel too narrow makes it "N…".
                    .min_size_content = .{ .w = layout.snapUp(mark_font.textSize("New").w), .h = 0 },
                    .color_text = .{ .color = theme.accent },
                    .padding = .{},
                    .gravity_y = 0.5,
                });
            }
            chrome.words(@src(), if (is_open) feature.what else firstSentence(feature.what), .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .padding = .{} });
        }
        const pressed = button.clicked();
        button.deinit();
        if (pressed) self.toggle(feature);
        if (!is_open) return .none;
        const outcome = self.drawOpened(host, feature);
        // Its first frame is still as low as the closed one.
        rows.reach(&self.settling, group.data().borderRectScale().r, dvui.clipGet().h);
        return outcome;
    }

    /// Open `feature`'s row, or close it when it is the one that is open.
    fn toggle(self: *FeaturesSheet, feature: *const Feature) void {
        const is_open = if (self.opened) |key| std.mem.eql(u8, key, feature.key) else false;
        self.opened = if (is_open) null else feature.key;
        self.settling = if (is_open) 0 else rows.settling_frames;
    }

    /// How it is done, what it needs and its buttons.
    fn drawOpened(self: *FeaturesSheet, host: Host, feature: *const Feature) Outcome {
        const theme = ds.tokens.current;
        const column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            // Under the name, past the icon.
            .margin = .{ .x = layout.snap(theme.icon_md) + layout.snap(theme.space_sm) },
        });
        defer column.deinit();
        chrome.words(@src(), feature.how, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = .{} });
        for (feature.needs, 0..) |need, index| {
            const state = self.known.of(need);
            const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal });
            defer line.deinit();
            const there = state == .there;
            {
                const cell = firstLine(@src());
                defer cell.end();
                ds.icon(@src(), .namedIcon("feature_need", if (there) ds.icons.circle_check else ds.icons.circle_dashed)).style(if (there) .accent else .secondary).size(.sm).gravityY(0.5).draw();
            }
            chrome.words(@src(), feature_needs.says(need, state), .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .padding = .{} });
        }
        if (!host.has_project) return .none;

        var outcome: Outcome = .none;
        const quote = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.surface_3 },
            .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
        });
        chrome.words(@src(), feature.ask, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .padding = .{} });
        quote.deinit();
        // One main button, the first: connect what is missing, else show it.
        const opens = feature_door.sheetOf(feature.opens) != null;
        const actions: []const Action = if (self.toConnect(feature)) &.{ .connect, .show, .ask } else if (opens) &.{ .show, .ask, .open } else &.{ .show, .ask };
        // Three beside each other don't fit the smallest window: the last one
        // had no room at all.
        const each_line: usize = if (host.rail()) 2 else actions.len;
        // In a box of its own: the buttons are no row of what it needs.
        const foot = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{});
        defer foot.deinit();
        var start: usize = 0;
        while (start < actions.len) : (start += each_line) {
            const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = start });
            defer line.deinit();
            for (actions[start..@min(start + each_line, actions.len)], start..) |action, index| {
                const pressed = ds.button(@src(), action.title()).idExtra(index).tag(action.tag()).variant(if (index == 0) .filled else .outlined).size(.sm).draw();
                if (pressed) outcome = action.outcome(feature);
            }
        }
        return outcome;
    }

    /// Whether `feature` waits for a key the person can type in now.
    fn toConnect(self: *const FeaturesSheet, feature: *const Feature) bool {
        return feature_door.canConnect(feature.opens) and self.known.of(.tripo) == .missing;
    }
};

/// **Where an icon stands beside words that may take several lines**: on the
/// first of them. The cell is as tall as the row, its line as tall as a label of
/// one line.
const FirstLine = struct {
    cell: *dvui.BoxWidget,
    line: *dvui.BoxWidget,

    fn end(self: FirstLine) void {
        self.line.deinit();
        self.cell.deinit();
    }
};

fn firstLine(src: std.builtin.SourceLocation) FirstLine {
    const cell = dvui.box(src, .{ .dir = .vertical }, .{ .expand = .vertical });
    const height = ds.font(ds.tokens.current.font_size_md).textHeight();
    return .{ .cell = cell, .line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = 0, .h = height } }) };
}

/// The field's cell: the control and the margin `textFieldEx` keeps.
fn fieldHeight() f32 {
    return search_field.height();
}

/// The first sentence of `text`: what a closed row says.
pub fn firstSentence(text: []const u8) []const u8 {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '.')) |dot| {
        if (dot + 1 == text.len or text[dot + 1] == ' ') return text[0 .. dot + 1];
        at = dot + 1;
    }
    return text;
}

/// **Every file the sheet is drawn from**, by base name, for a check that asks
/// whose a widget is.
pub const source_files = [_][]const u8{ "features_sheet.zig", "settings_rows.zig", "search_field.zig" };

test {
    _ = @import("features_sheet_tests.zig");
    _ = @import("features_picture_tests.zig");
}
