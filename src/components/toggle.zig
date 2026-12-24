//! **Toggle** — yes or no, or one of a few: a tick box, a switch, a radio button
//! (docs/UI.md -> "Values").
//!
//! ```json
//! "Toggle": { "label": "Invert the camera", "kind": "switch", "bind": "invert_camera" }
//! "Toggle": { "label": "Hard", "kind": "radio", "bind": "difficulty", "value": "hard" }
//! ```
//!
//! A tick box and a switch turn what they are bound to on and off. Radio buttons share
//! what they are bound to, and each puts its own `value` there: exactly one is on.
//! Those with no `bind` go together when they stand in the same panel.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// What it looks like, and what it means.
pub const Kind = enum(u8) {
    /// A box with a tick in it.
    tick = 0,
    /// A knob that goes from one side to the other.
    @"switch" = 1,
    /// A ring with a dot in it, one of several.
    radio = 2,
};

pub const Toggle = struct {
    /// The words beside it; `@key` and `{name}` as in a `Text`.
    label: [ui_common.max_text_len + 1]u8 = @splat(0),
    label_len: u8 = 0,
    kind: Kind = .tick,
    /// What it changes (`ui_common.bind_field`).
    bind: ui_common.SourceText = @splat(0),
    bind_len: u8 = 0,
    /// What a radio button stands for; empty is its label.
    value: ui_common.SourceText = @splat(0),
    value_len: u8 = 0,
    /// Whether it is on until somebody presses it, when what it is bound to says
    /// nothing.
    on: bool = false,
    /// Off greys it out: it can be read, not pressed.
    enabled: bool = true,
    /// The theme's style for its row. Empty takes the one named `toggle`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    text_color: ui_common.ColorText = @splat(0),
    text_color_len: u8 = 0,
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
    size: math.Vec = .{ 320, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getLabel(self: *const Toggle) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn setLabel(self: *Toggle, words: []const u8) void {
        ui_common.setString(&self.label, &self.label_len, words);
    }

    pub fn getBind(self: *const Toggle) []const u8 {
        return self.bind[0..self.bind_len];
    }

    pub fn setBind(self: *Toggle, name: []const u8) void {
        ui_common.setString(&self.bind, &self.bind_len, name);
    }

    /// What a radio button puts where it is bound to.
    pub fn getValue(self: *const Toggle) []const u8 {
        return if (self.value_len != 0) self.value[0..self.value_len] else self.getLabel();
    }

    pub fn setValue(self: *Toggle, name: []const u8) void {
        ui_common.setString(&self.value, &self.value_len, name);
    }

    pub fn getStyle(self: *const Toggle) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getTextColor(self: *const Toggle) []const u8 {
        return self.text_color[0..self.text_color_len];
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "The words beside it; @key looks them up in strings.json, {name} shows a value." },
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "tick (a box with a tick), switch (a knob that goes from side to side) or radio (one of several: exactly one of those with the same bind is on)." },
    ui_common.bind_field,
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "A radio button only: what it puts where it is bound to when it is chosen (hard). Empty is its label." },
    .{ .name = "on", .display_name = "On", .field_type = .bool, .tooltip = "Whether it is on until somebody presses it, when what it is bound to says nothing yet." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off greys it out: it can be read, not pressed." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for its row and its words. Empty takes the one named toggle. Its box takes <style>_tick (_switch, _radio), else tick (switch, radio), whose selected part says how it looks when it is on." },
    .{ .name = "text_color", .display_name = "Text colour", .field_type = .string, .len_field = "text_color_len", .tooltip = "A theme role or #rrggbb. Empty takes the style's, else the theme's text colour." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Toggle, .{
    .name = "Toggle",
    .category = "UI",
    .description = "Yes or no, or one of a few: a tick box, a switch or a radio button with its words. bind says what it sets; {Name.on} says whether it is on. Pressed with the pointer, Enter or the pad's south button; it emits change.",
    .also = "checkbox check mark option setting",
}, &fields, &rows);

test {
    _ = @import("ui_values_tests.zig");
}
