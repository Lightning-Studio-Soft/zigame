//! **TextField** — where a player types: a name, a chat line, a search, a room's
//! code (docs/UI.md -> "Typing").
//!
//! It has the caret, the selection, the clipboard and the way back that every text
//! field has, takes what an input method makes (Japanese, Chinese, a dead key), and
//! is written from right to left where the language is. With a pad it brings up a
//! keyboard of the engine's.
//!
//! What is typed is not in this component: a screen's file says what a field begins
//! with, and what stands in it is asked by its name, `{Name.value}` in a line, a
//! condition or a list's filter, `zigame.ui.get_text("Name")` in a script. It emits
//! `change` with every letter and `submit` on Enter.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// Longest `allow`, and longest `pattern`.
pub const max_rule_len: usize = 127;

/// Where the words stand in the field.
pub const Align = enum(u8) {
    /// At the side the writing begins: the left, and the right for Hebrew and
    /// Arabic.
    start = 0,
    center = 1,
    right = 2,
    left = 3,
};

pub const TextField = struct {
    /// Said in a quiet colour while nothing is typed; `@key` looks the line up in
    /// strings.json.
    placeholder: [ui_common.max_text_len + 1]u8 = @splat(0),
    placeholder_len: u8 = 0,
    /// What stands in it when the screen comes up.
    text: [ui_common.max_text_len + 1]u8 = @splat(0),
    text_len: u8 = 0,
    /// The most letters it takes, as a person counts them; 0 is as many as a field
    /// holds (16 KB of text).
    max_length: i32 = 0,
    /// The characters that may be typed: `0-9`, `a-zA-Z0-9_`, `^<>`. Empty is all.
    allow: [max_rule_len + 1]u8 = @splat(0),
    allow_len: u8 = 0,
    /// What the whole of it must look like to be right: `\w{3,16}`. Empty is
    /// anything.
    pattern: [max_rule_len + 1]u8 = @splat(0),
    pattern_len: u8 = 0,
    /// Lines that break to fit, and Enter for a new one.
    multiline: bool = false,
    /// Each letter shows as a dot, and nothing can be copied out of it.
    password: bool = false,
    /// Enter empties it: a chat.
    clear_on_submit: bool = false,
    /// Off greys it out: it can be read, not typed in.
    enabled: bool = true,
    /// The theme's style for it; its focus, invalid and disabled parts say how it
    /// looks then. Empty takes the one named `field`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// The box behind the words: a theme role or `#rrggbb`.
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    text_color: ui_common.ColorText = @splat(0),
    text_color_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the style's, else the theme's
    /// medium size.
    text_size: f32 = 0,
    text_align: Align = .start,
    /// What happens on `change`, `submit` and `focus`; `{Name.value}` in a row's
    /// value is what stands in it.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 420, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getPlaceholder(self: *const TextField) []const u8 {
        return self.placeholder[0..self.placeholder_len];
    }

    pub fn setPlaceholder(self: *TextField, words: []const u8) void {
        ui_common.setString(&self.placeholder, &self.placeholder_len, words);
    }

    /// What it begins with; what stands in it now is the screen's
    /// (`ui/view.zig`).
    pub fn getText(self: *const TextField) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn setText(self: *TextField, words: []const u8) void {
        ui_common.setString(&self.text, &self.text_len, words);
    }

    pub fn getAllow(self: *const TextField) []const u8 {
        return self.allow[0..self.allow_len];
    }

    pub fn setAllow(self: *TextField, rule: []const u8) void {
        ui_common.setString(&self.allow, &self.allow_len, rule);
    }

    pub fn getPattern(self: *const TextField) []const u8 {
        return self.pattern[0..self.pattern_len];
    }

    pub fn setPattern(self: *TextField, rule: []const u8) void {
        ui_common.setString(&self.pattern, &self.pattern_len, rule);
    }

    pub fn getStyle(self: *const TextField) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getColor(self: *const TextField) []const u8 {
        return self.color[0..self.color_len];
    }

    pub fn getTextColor(self: *const TextField) []const u8 {
        return self.text_color[0..self.text_color_len];
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "placeholder", .display_name = "Placeholder", .field_type = .string, .len_field = "placeholder_len", .tooltip = "Said in a quiet colour while nothing is typed; @key looks it up in strings.json." },
    .{ .name = "text", .display_name = "Text", .field_type = .string, .len_field = "text_len", .tooltip = "What stands in it when the screen comes up. What is typed later is {Name.value}." },
    .{ .name = "max_length", .display_name = "Max length", .field_type = .int, .min = 0, .max = 16384, .tooltip = "The most letters it takes, as a person counts them; 0 is as many as a field holds." },
    .{ .name = "allow", .display_name = "Allow", .field_type = .string, .len_field = "allow_len", .tooltip = "The characters that may be typed: 0-9, a-zA-Z0-9_, ^<> (all but these), \\w\\s (letters of any language, digits, spaces). Empty is all." },
    .{ .name = "pattern", .display_name = "Pattern", .field_type = .string, .len_field = "pattern_len", .tooltip = "What the whole of it must look like to be right: \\w{3,16}, [A-Z]{4}, .+@.+\\..+. Until it does it wears the style's invalid part and Enter submits nothing." },
    .{ .name = "multiline", .display_name = "Many lines", .field_type = .bool, .tooltip = "Lines that break to fit the field, and Enter for a new one; Ctrl+Enter submits." },
    .{ .name = "password", .display_name = "Password", .field_type = .bool, .tooltip = "Each letter shows as a dot, and nothing can be copied out of it." },
    .{ .name = "clear_on_submit", .display_name = "Clear on submit", .field_type = .bool, .tooltip = "Enter empties it: a chat." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off greys it out: it can be read, not typed in." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for it; its focus, invalid and disabled parts say how it looks then. Empty takes the one named field." },
    .{ .name = "color", .display_name = "Colour", .field_type = .string, .len_field = "color_len", .tooltip = "The box behind the words: a theme role or #rrggbb. Empty takes the style's; none draws no box." },
    .{ .name = "text_color", .display_name = "Text colour", .field_type = .string, .len_field = "text_color_len", .tooltip = "A theme role or #rrggbb. Empty takes the style's, else the theme's text colour." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size." },
    .{ .name = "text_align", .display_name = "Align", .field_type = .enum_field, .tooltip = "Where the words stand: start (where the writing begins: left, and right for Hebrew and Arabic), center, right or left." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(TextField, .{
    .name = "TextField",
    .category = "UI",
    .description = "A field the player types in: a name, a chat line, a search, a room's code. What stands in it is {Name.value} and zigame.ui.get_text; it emits change with every letter and submit on Enter. With a pad it brings up a keyboard.",
    .also = "input textbox text box write password chat",
}, &fields, &rows);
