//! **Tabs** — one page of several (docs/UI.md -> "Values"): Bag, Map, Quests across the
//! top of a window.
//!
//! ```json
//! "Tabs": { "tabs": [ { "label": "Bag", "value": "bag" }, { "label": "Map", "value": "map" } ] }
//! ```
//!
//! The pages are ordinary panels that show when their tab is chosen: a `ShowWhen` with
//! `{Pages.value} = map`, where `Pages` is the tabs' own name. The shoulder buttons of a
//! pad and Ctrl+Tab turn them from anywhere on the screen.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// The most tabs one row of them has.
pub const max_tabs: usize = 16;
/// Longest label, and longest value.
pub const max_label_len: usize = 47;
pub const max_when_len: usize = 95;

/// One of the tabs.
pub const Tab = struct {
    label: [max_label_len + 1]u8 = @splat(0),
    label_len: u8 = 0,
    /// What it stands for; empty is its label.
    value: [max_label_len + 1]u8 = @splat(0),
    value_len: u8 = 0,
    /// A picture before its words, a project-relative path.
    icon: ui_common.SourceText = @splat(0),
    icon_len: u8 = 0,
    /// It is there only while this holds (`{quests} > 0`).
    when: [max_when_len + 1]u8 = @splat(0),
    when_len: u8 = 0,

    pub fn getLabel(self: *const Tab) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn getValue(self: *const Tab) []const u8 {
        return if (self.value_len != 0) self.value[0..self.value_len] else self.getLabel();
    }

    pub fn getIcon(self: *const Tab) []const u8 {
        return self.icon[0..self.icon_len];
    }

    pub fn getWhen(self: *const Tab) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn of(label: []const u8, value: []const u8) Tab {
        var out: Tab = .{};
        ui_common.setString(&out.label, &out.label_len, label);
        ui_common.setString(&out.value, &out.value_len, value);
        return out;
    }
};

/// Which way they go.
pub const Way = enum(u8) {
    row = 0,
    column = 1,
};

pub const Tabs = struct {
    tabs: [max_tabs]Tab = @splat(.{}),
    tab_count: u8 = 0,
    /// What it changes (`ui_common.bind_field`).
    bind: ui_common.SourceText = @splat(0),
    bind_len: u8 = 0,
    /// The one that is chosen until somebody turns to another; empty is the first.
    value: [max_label_len + 1]u8 = @splat(0),
    value_len: u8 = 0,
    way: Way = .row,
    /// Between two tabs, pixels at 1080p.
    gap: f32 = 4,
    /// The tabs share the whole of its length alike; off, each is as wide as its words.
    fill: bool = false,
    /// The shoulder buttons of a pad and Ctrl+Tab turn it.
    shoulders: bool = true,
    /// The theme's style for the strip behind them. Empty takes the one named `tabs`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the style's, else the theme's medium
    /// size.
    text_size: f32 = 0,
    /// What happens on `change` and `focus`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 100, 0, 0, 0 },
    width_mode: SizeMode = .percent,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getTabs(self: *const Tabs) []const Tab {
        return self.tabs[0..@min(self.tab_count, max_tabs)];
    }

    /// One more tab. False when there is no room.
    pub fn add(self: *Tabs, tab: Tab) bool {
        if (self.tab_count >= max_tabs) return false;
        self.tabs[self.tab_count] = tab;
        self.tab_count += 1;
        return true;
    }

    pub fn getBind(self: *const Tabs) []const u8 {
        return self.bind[0..self.bind_len];
    }

    pub fn setBind(self: *Tabs, name: []const u8) void {
        ui_common.setString(&self.bind, &self.bind_len, name);
    }

    /// The one it begins with.
    pub fn getValue(self: *const Tabs) []const u8 {
        if (self.value_len != 0) return self.value[0..self.value_len];
        return if (self.tab_count != 0) self.tabs[0].getValue() else "";
    }

    pub fn getStyle(self: *const Tabs) []const u8 {
        return self.style[0..self.style_len];
    }
};

const tab_fields = [_]FieldDescriptor{
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "Its words; @key looks them up in strings.json, {name} shows a value." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "What it stands for (map): the page's ShowWhen asks for it. Empty is its label." },
    .{ .name = "icon", .display_name = "Icon", .field_type = .string, .len_field = "icon_len", .tooltip = "A picture before its words, a project-relative path." },
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "It is there only while this holds ({quests} > 0). Empty is always." },
};

const own_fields = [_]FieldDescriptor{
    ui_common.bind_field,
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "The tab that is chosen until somebody turns to another; empty is the first." },
    .{ .name = "way", .display_name = "Way", .field_type = .enum_field, .tooltip = "row (side by side) or column (one under the other, for a page of options)." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Between two tabs, pixels at 1080p." },
    .{ .name = "fill", .display_name = "Fill", .field_type = .bool, .tooltip = "The tabs share the whole of its length alike; off, each is as wide as its words." },
    .{ .name = "shoulders", .display_name = "Shoulders", .field_type = .bool, .tooltip = "A pad's shoulder buttons and Ctrl+Tab turn it from anywhere on the screen. With several on one screen the first one shown is turned." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for the strip behind them. Empty takes the one named tabs. A tab takes <style>_tab, else tab, whose selected part is the chosen one." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{
    .{
        .name = "tabs",
        .display_name = "Tabs",
        .row_name = "Tab",
        .count_field = "tab_count",
        .fields = &tab_fields,
        .tooltip = "The tabs, in their order.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(Tabs, .{
    .name = "Tabs",
    .category = "UI",
    .description = "One page of several: Bag, Map, Quests across the top of a window. A page is a panel whose ShowWhen asks {Name.value} = map. Pressed, walked, or turned with a pad's shoulder buttons and Ctrl+Tab; it emits change.",
    .also = "pages tab bar sections",
}, &fields, &rows);

test {
    _ = @import("ui_values_tests.zig");
}
