//! **Text** — words on a screen, inside a box (docs/UI.md).
//!
//! `Label` is the one-line HUD tag that needs nothing but itself; `Text` is the
//! screen widget: it lives in a screen's tree, it wraps inside its own box, it
//! aligns, and it can be bold, outlined or shadowed. Both resolve the same two
//! bindings, so a line reads the same wherever it is written:
//!
//! ```
//! "text": "Coins: {coins} / {total}"   the game's variables
//! "text": "@title"                     a key in strings.json
//! ```
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");
const label_mod = @import("label.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const TextAlign = ui_common.TextAlign;
pub const Weight = ui_common.Weight;

pub const Text = struct {
    /// The words. `{name}` shows a game variable and `@key` looks the line up
    /// in `strings.json`.
    text: [ui_common.max_text_len + 1]u8 = @splat(0),
    text_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the theme's `text_md`.
    text_size: f32 = 0,
    /// A theme role or `#rrggbb`. Empty is the theme's `text`.
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    /// Where the line sits inside the box.
    text_align: TextAlign = .center,
    /// On wraps the words at the box's width; off keeps one line.
    wrap: bool = true,
    /// The words have marks in them: `[b]`, `[color=danger]`, `[icon=art/coin.png]`,
    /// `[link=quest:12]` (`ui/rich.zig`).
    rich: bool = false,
    /// What a line does that is wider than the box: goes on, or is cut and ends in
    /// `…`.
    overflow: ui_common.Overflow = .show,
    /// The face weight.
    weight: Weight = .regular,
    /// Outline thickness in pixels at 1080p (0 is none) — what makes white
    /// text readable over a bright scene.
    outline: f32 = 0,
    /// The outline's (and the shadow's) colour: a theme role or `#rrggbb`.
    /// Empty is `background`.
    outline_color: ui_common.ColorText = @splat(0),
    outline_color_len: u8 = 0,
    /// Shadow offset in pixels at 1080p, down and to the right (0 is none).
    shadow: f32 = 0,
    /// `sans`, `mono` or a project font's name, like `Label.font`.
    font: [label_mod.max_font_len + 1]u8 = @splat(0),
    font_len: u8 = 0,
    /// One of the theme's styles (`ui_common.text_look_fields`).
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// Glow width in pixels at 1080p; 0 takes the style's.
    glow: f32 = 0,
    glow_color: ui_common.ColorText = @splat(0),
    glow_color_len: u8 = 0,
    /// 1 is the default brightness; 0 takes the style's.
    glow_strength: f32 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 80, 20, 0, 0 },
    width_mode: SizeMode = .percent,
    height_mode: SizeMode = .percent,
    safe_area: bool = false,
    visible: bool = true,

    /// Runtime only (never serialised): the line after `@key` and `{name}`
    /// resolution — what is actually drawn.
    display: [ui_common.max_text_len + 1]u8 = @splat(0),
    display_len: u8 = 0,
    display_resolved: bool = false,

    pub fn getTemplate(self: *const Text) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn setText(self: *Text, line: []const u8) void {
        ui_common.setString(&self.text, &self.text_len, line);
        self.clearResolved();
    }

    /// **What is drawn**: the resolved line when there is one, the authored
    /// text otherwise.
    pub fn getText(self: *const Text) []const u8 {
        if (self.display_resolved) return self.display[0..self.display_len];
        return self.text[0..self.text_len];
    }

    pub fn setResolved(self: *Text, line: []const u8) void {
        ui_common.setString(&self.display, &self.display_len, line);
        self.display_resolved = true;
    }

    pub fn clearResolved(self: *Text) void {
        self.display_resolved = false;
        self.display_len = 0;
    }

    pub fn getColor(self: *const Text) []const u8 {
        return self.color[0..self.color_len];
    }

    pub fn getOutlineColor(self: *const Text) []const u8 {
        return self.outline_color[0..self.outline_color_len];
    }

    pub fn getFont(self: *const Text) []const u8 {
        return self.font[0..self.font_len];
    }

    pub fn getStyle(self: *const Text) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getGlowColor(self: *const Text) []const u8 {
        return self.glow_color[0..self.glow_color_len];
    }

    /// The face name the host resolves: `sans` for an empty one, like `Label`.
    pub fn fontName(self: *const Text) []const u8 {
        const authored = self.getFont();
        return if (authored.len == 0) label_mod.builtin_sans else authored;
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "text", .display_name = "Text", .field_type = .string, .len_field = "text_len", .tooltip = "The words. {name} shows a game variable; @key looks the line up in strings.json." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the theme's medium size." },
    .{ .name = "color", .display_name = "Colour", .field_type = .string, .len_field = "color_len", .tooltip = "A theme role (text, accent, danger, muted) or #rrggbb. Empty is the theme's text colour." },
    .{ .name = "text_align", .display_name = "Align", .field_type = .enum_field, .tooltip = "left, center or right inside the box." },
    .{ .name = "wrap", .display_name = "Wrap", .field_type = .bool, .tooltip = "On wraps the words at the box's width; off keeps one line." },
    .{ .name = "overflow", .display_name = "Overflow", .field_type = .enum_field, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "What a line does that is wider than the box: show (it goes on past the edge) or dots (it is cut and ends in ...)." },
    .{ .name = "rich", .display_name = "Rich", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "The words have marks in them: [b]bold[/b], [color=danger]red[/color], [size=40]big[/size], [style=epic]as the theme's style[/style], [icon=art/coin.png], [link=quest:12]a link[/link]. [[ writes one [." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .enum_field, .tooltip = "regular or bold." },
    .{ .name = "outline", .display_name = "Outline", .field_type = .float, .min = 0, .max = 16, .speed = 0.25, .tooltip = "Outline thickness in pixels at 1080p: what makes text readable over a bright scene." },
    .{ .name = "outline_color", .display_name = "Outline colour", .field_type = .string, .len_field = "outline_color_len", .tooltip = "The outline's and the shadow's colour: a theme role or #rrggbb. Empty is the background colour." },
    .{ .name = "shadow", .display_name = "Shadow", .field_type = .float, .min = 0, .max = 16, .speed = 0.25, .tooltip = "Shadow offset in pixels at 1080p, down and to the right; 0 is none." },
    .{ .name = "font", .display_name = "Font", .field_type = .string, .len_field = "font_len", .tooltip = "sans (the UI face), mono (steady digits), or a project font's name from project.json." },
};

pub const fields = ui_common.withCommon(&(own_fields ++ ui_common.text_look_fields));

pub const meta = component_meta.describe(Text, .{
    .name = "Text",
    .category = "UI",
    .description = "Words on a screen, inside a box: wrapping, alignment, weight, outline and shadow. {name} shows a game variable and @key a line from strings.json.",
    .also = "label caption title",
}, &fields);
