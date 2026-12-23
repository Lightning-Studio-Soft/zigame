//! **Opens the doors of the list** (`project/features.zig`): a sheet over the
//! picture or a page of Settings, by the names the list gives them, and says
//! where on it the control is that the feature is about. What the tour, the
//! sheet "What zigame can do", a link in an answer and an offer open a place
//! with.
//!
//! **Nothing starts here.** Opening a sheet reads what it shows. A door that is
//! a `/` command opens nothing: a command does its work at once, so it is typed
//! by the person, never by a button that says "Show me".
const std = @import("std");
const dvui = @import("dvui");
const features = @import("../project/features.zig");
const preview_pane = @import("preview_pane.zig");
const preview_sheets = @import("preview_sheets.zig");
const settings_catalog = @import("settings_catalog.zig");
const settings_rows = @import("settings_rows.zig");
const settings_nav = @import("settings_nav.zig");

const Door = features.Door;
const PreviewPane = preview_pane.PreviewPane;
const Page = settings_catalog.Page;
const Setting = settings_catalog.Setting;
pub const Sheet = preview_sheets.Sheet;

/// The sheet a door opens, or null for one that opens none.
pub fn sheetOf(door: Door) ?Sheet {
    return switch (door) {
        .none, .command => null,
        .sheet => |name| std.meta.stringToEnum(Sheet, name),
        .settings => .settings,
    };
}

fn pageOf(door: Door) ?Page {
    return switch (door) {
        .settings => |place| std.meta.stringToEnum(Page, place.page),
        else => null,
    };
}

/// The setting a door names, or null for a door that names a page only.
fn settingOf(door: Door) ?Setting {
    return switch (door) {
        .settings => |place| std.meta.stringToEnum(Setting, place.row),
        else => null,
    };
}

/// Whether two doors open the same thing.
pub fn same(one: Door, other: Door) bool {
    if (std.meta.activeTag(one) != std.meta.activeTag(other)) return false;
    return switch (one) {
        .none => true,
        .sheet => |name| std.mem.eql(u8, name, other.sheet),
        .command => |name| std.mem.eql(u8, name, other.command),
        .settings => |place| std.mem.eql(u8, place.page, other.settings.page) and std.mem.eql(u8, place.row, other.settings.row),
    };
}

/// **Open it**, with the setting it names scrolled into view. A place that is up
/// already stays as it is. `was_up`: the person had that sheet up a moment ago
/// (`PreviewPane.putAway`), and has it again with what they typed there.
pub fn open(door: Door, preview: *PreviewPane, was_up: bool) void {
    const sheet = sheetOf(door) orelse return;
    if (was_up and !sheet.isOpen(preview)) preview.bringBack(.{ .sheet = sheet });
    if (pageOf(door)) |page| {
        preview.openSettingsAt(page);
        return settings_rows.point(settingOf(door));
    }
    if (!sheet.isOpen(preview)) preview.openSheet(sheet);
}

/// Whether what the place connects is connected already: the Tripo key is set.
pub fn isConnected(door: Door, preview: *const PreviewPane) bool {
    return canConnect(door) and preview.settings_sheet.tripo_page.state == .set;
}

/// Whether the place has a field that connects something: Tripo's key.
pub fn canConnect(door: Door) bool {
    return settingOf(door) == .tripo;
}

/// **Ready to connect**: the page that is up, with its field open where there is
/// one to fill in.
pub fn connect(door: Door, preview: *PreviewPane) void {
    if (canConnect(door)) preview.settings_sheet.tripo_page.link();
}

/// Whether what it opens is up: the sheet, and for Settings the page.
pub fn isOpen(door: Door, preview: *const PreviewPane) bool {
    const sheet = sheetOf(door) orelse return false;
    if (!sheet.isOpen(preview)) return false;
    const page = pageOf(door) orelse return true;
    return preview.settings_sheet.page == page and !preview.settings_sheet.nav.searching();
}

/// Where its control is this frame, once the panes have drawn: the setting's
/// row, or the control a sheet is known by.
pub fn control(door: Door) ?dvui.Rect.Physical {
    if (door != .settings) return firstTagged(controls(door));
    return if (settings_rows.pointed()) |setting| setting.rect else null;
}

/// The tags of that control, for `want`. A page of Settings has none: it scrolls
/// to its setting by itself.
pub fn controls(door: Door) []const []const u8 {
    if (door == .settings) return &.{};
    return controlTags(sheetOf(door) orelse return &.{});
}

/// The first of `names` that is on screen this frame.
pub fn firstTagged(names: []const []const u8) ?dvui.Rect.Physical {
    for (names) |name| {
        if (tagged(name)) |rect| return rect;
    }
    return null;
}

/// A tag's rect when it was registered THIS frame and is visible.
pub fn tagged(name: []const u8) ?dvui.Rect.Physical {
    const found = dvui.tagGet(name) orelse return null;
    if (!found.visible or found.rect.w <= 0 or found.rect.h <= 0) return null;
    return found.rect;
}

/// The controls a step waits for that are not in sight yet.
var wanted: []const []const u8 = &.{};

/// **Bring one of `names` into view**: its sheet scrolls to it when it next draws
/// it (`bringIn`). An empty list forgets what was wanted.
pub fn want(names: []const []const u8) void {
    wanted = names;
}

/// `rect` is where the control `name` was drawn in the scrolled part of a sheet:
/// scroll to it, once, when a step waits for it.
pub fn bringIn(name: []const u8, rect: dvui.RectScale) void {
    if (rect.r.h <= 0) return;
    for (wanted) |waited| {
        if (!std.mem.eql(u8, waited, name)) continue;
        wanted = &.{};
        return dvui.scrollTo(.{ .screen_rect = rect.r });
    }
}

/// **The control each sheet is known by**: the one that shows what the sheet is
/// for, high enough on it to be in sight in the smallest window. The first of a
/// list that is there counts.
fn controlTags(sheet: Sheet) []const []const u8 {
    return switch (sheet) {
        .shortcuts => &.{preview_pane.shortcut_first_key_tag},
        .snapshots => &.{ preview_pane.snapshot_row_tag, preview_pane.snapshot_sheet_tag },
        .assets => &.{@import("assets_sheet.zig").filter_tag},
        .input => &.{ @import("input_sheet.zig").first_binding_tag, @import("input_sheet.zig").filter_tag },
        .settings => &.{ settings_nav.search_tag, settings_nav.search_open_tag },
        .theme => &.{"theme.apply"},
        .style => &.{@import("style_sheet.zig").first_tag},
        .camera => &.{@import("camera_sheet.zig").save_tag},
        .prefabs => &.{@import("prefabs_sheet.zig").make_tag},
        .sound => &.{@import("sound_sheet.zig").play_tag},
        .@"state-graph" => &.{ @import("state_graph_view.zig").canvas_tag, @import("state_graph_sheet.zig").empty_tag },
        .screens => &.{ "screens.first", "screens-sheet" },
        .scenes => &.{@import("scenes_sheet.zig").new_tag},
        .publish => &.{@import("publish_sheet.zig").build_tag},
        .upgrade => &.{ @import("upgrade_card.zig").try_tag, @import("upgrade_card.zig").card_tag },
        .features => &.{ @import("features_sheet.zig").first_row_tag, @import("features_sheet.zig").sheet_tag },
    };
}

test {
    _ = @import("feature_door_tests.zig");
    _ = @import("feature_link_tests.zig");
}
