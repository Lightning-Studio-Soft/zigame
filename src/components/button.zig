//! **Button** — the widget a person presses (docs/UI.md).
//!
//! It carries the same four-column `reactions` table every behaviour has, and
//! emits two events into it: `click` when it is pressed (by the mouse, by
//! `ui_accept` on the keyboard, or by the gamepad's south button) and `focus`
//! when the focus lands on it. So "Play starts the game" is one row —
//! `{ on: click, do: hide_screen, target: title }` — and needs no script.
//!
//! **Focus, not hover, is the model.** A button is reachable by keyboard and by
//! gamepad from the moment it exists: the focus walks between buttons by
//! position (`src/ui/navigation.zig`), the pointer moving over one focuses it,
//! and the theme draws a ring around whichever has it. A button that should not
//! be reachable sets `focusable` off.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// Where a button's picture is to its words.
pub const IconSide = enum(u8) {
    left = 0,
    right = 1,
    above = 2,
    below = 3,
};

pub const Button = struct {
    /// The words on it. `@key` looks the line up in `strings.json` and
    /// `{variable}` shows a game variable, exactly like `Text` and `Label`.
    label: [ui_common.max_text_len + 1]u8 = @splat(0),
    label_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the theme's `text_md`.
    text_size: f32 = 0,
    /// The words' colour: a theme role or `#rrggbb`. Empty is `text`.
    text_color: ui_common.ColorText = @splat(0),
    text_color_len: u8 = 0,
    /// The fill: a theme role or `#rrggbb`. Empty is `surface`; `none` draws
    /// no background (a text button).
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    /// Corner radius in pixels at 1080p; −1 takes the theme's.
    radius: f32 = -1,
    /// Off greys it out: it is drawn, it is skipped by the focus walk, and it
    /// cannot be pressed.
    enabled: bool = true,
    /// Off keeps it out of the keyboard and gamepad walk (a decorative or
    /// mouse-only control).
    focusable: bool = true,
    /// One of the theme's styles (`ui_common.text_look_fields`): its font, colour,
    /// outline and glow for the label.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// Glow width in pixels at 1080p; 0 takes the style's.
    glow: f32 = 0,
    glow_color: ui_common.ColorText = @splat(0),
    glow_color_len: u8 = 0,
    /// 1 is the default brightness; 0 takes the style's.
    glow_strength: f32 = 0,
    /// A picture beside its words, or alone: a project-relative path.
    icon: ui_common.SourceText = @splat(0),
    icon_len: u8 = 0,
    icon_side: IconSide = .left,
    /// How big, pixels at 1080p; 0 goes by the words, or by the button when there are
    /// none.
    icon_size: f32 = 0,
    /// What happens on `click` and on `focus`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 260, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    /// Runtime only (never serialised): the label after `@key` and
    /// `{variable}` resolution — what is actually drawn.
    display: [ui_common.max_text_len + 1]u8 = @splat(0),
    display_len: u8 = 0,
    display_resolved: bool = false,
    /// Runtime only: the pointer is over it this frame.
    hovered: bool = false,

    pub fn getLabel(self: *const Button) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn setLabel(self: *Button, text: []const u8) void {
        ui_common.setString(&self.label, &self.label_len, text);
        self.display_resolved = false;
        self.display_len = 0;
    }

    /// **What is drawn**: the resolved line when there is one, the authored
    /// label otherwise.
    pub fn getText(self: *const Button) []const u8 {
        if (self.display_resolved) return self.display[0..self.display_len];
        return self.label[0..self.label_len];
    }

    pub fn setResolved(self: *Button, text: []const u8) void {
        ui_common.setString(&self.display, &self.display_len, text);
        self.display_resolved = true;
    }

    pub fn clearResolved(self: *Button) void {
        self.display_resolved = false;
        self.display_len = 0;
    }

    pub fn getColor(self: *const Button) []const u8 {
        return self.color[0..self.color_len];
    }

    pub fn getTextColor(self: *const Button) []const u8 {
        return self.text_color[0..self.text_color_len];
    }

    pub fn getStyle(self: *const Button) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getGlowColor(self: *const Button) []const u8 {
        return self.glow_color[0..self.glow_color_len];
    }

    pub fn getIcon(self: *const Button) []const u8 {
        return self.icon[0..self.icon_len];
    }

    pub fn setIcon(self: *Button, path: []const u8) void {
        ui_common.setString(&self.icon, &self.icon_len, path);
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "The words on it. @key looks the line up in strings.json; {name} shows a game variable." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the theme's medium size." },
    .{ .name = "text_color", .display_name = "Text colour", .field_type = .string, .len_field = "text_color_len", .tooltip = "A theme role or #rrggbb. Empty is the theme's text colour." },
    .{ .name = "color", .display_name = "Colour", .field_type = .string, .len_field = "color_len", .tooltip = "The fill: a theme role or #rrggbb. Empty is surface; none draws a text-only button." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = -1, .max = 256, .speed = 0.5, .tooltip = "Corner radius in pixels at 1080p; -1 takes the theme's." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off greys it out: it cannot be focused and cannot be pressed." },
    .{ .name = "focusable", .display_name = "Focusable", .field_type = .bool, .tooltip = "Off keeps it out of the keyboard and gamepad walk (a mouse-only control)." },
};

const icon_fields = [_]FieldDescriptor{
    .{ .name = "icon", .display_name = "Icon", .field_type = .string, .len_field = "icon_len", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "A picture beside its words, or alone when it has none: a project-relative path. In a list's row a {item.icon} may be in it." },
    .{ .name = "icon_side", .display_name = "Icon side", .field_type = .enum_field, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "Where the picture is to the words: left, right, above or below." },
    .{ .name = "icon_size", .display_name = "Icon size", .field_type = .float, .min = 0, .max = 1024, .speed = 0.5, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "How big the picture is, in pixels at 1080p; 0 goes by the words, or fills the button when there are none." },
};

pub const fields = ui_common.withCommon(&(own_fields ++ ui_common.text_look_fields ++ icon_fields));

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Button, .{
    .name = "Button",
    .category = "UI",
    .description = "A button on a screen: pressed, it runs its click rows, and a script hears it with no row at all: zigame.on(\"ui_click\", function(event) if event.widget == \"Play\" then ... end end). It emits focus when the focus lands on it. Reachable by mouse, keyboard and gamepad.",
    .also = "click menu press",
}, &fields, &rows);
