//! **Panel** — a box on a screen: a background, a border, and somewhere to put
//! the other widgets (docs/UI.md).
//!
//! A panel is the only widget that arranges its children: `absolute` lets each
//! child place itself with its own anchor and offset, while `column`, `row` and
//! `grid` lay them `gap` apart inside the padded box. That is the whole layout
//! model — a menu is a column of buttons, a HUD corner is an absolute panel —
//! and everything else about it is colour.
//!
//! A panel whose `scroll` is on shows as much of its children as it has room for:
//! the wheel, a drag, the right stick and the keys move the rest into sight
//! (docs/UI.md -> "Scrolling").
//!
//! Colours are **theme roles** (`surface`, `accent`, …) or `#rrggbb` literals,
//! so a whole game restyles from `project.json`'s `theme` with no widget edited
//! (docs/UI.md → "Theme").
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Layout = ui_common.Layout;

pub const Panel = struct {
    /// The fill: a theme role or `#rrggbb`. Empty is the `surface` role;
    /// `none` draws no background at all (a bare layout box).
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    /// The border's colour; empty follows `color`, `none` draws no border.
    border_color: ui_common.ColorText = @splat(0),
    border_color_len: u8 = 0,
    /// Border thickness in pixels at 1080p.
    border: f32 = 0,
    /// Corner radius in pixels at 1080p; −1 takes the theme's.
    radius: f32 = -1,
    /// Inset for the children, in pixels at 1080p; −1 takes the theme's.
    padding: f32 = -1,
    /// How the children are arranged.
    layout: Layout = .absolute,
    /// Space between children in a `column` or a `row`, pixels at 1080p.
    gap: f32 = 8,
    /// A `grid`: how many cells side by side; 0 is as many as fit.
    across: i32 = 0,
    /// Where the children go when they do not fill a `column`, a `row` or a
    /// `grid`.
    justify: ui_common.Justify = .center,
    /// Which ways it scrolls when they are bigger than it is.
    scroll: ui_common.ScrollMode = .none,
    /// One of the theme's styles: its fill colour, picture and glow for every
    /// one of these left unset (docs/UI.md -> "Styles and glow").
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// A picture drawn over the fill, under the border: a project-relative
    /// path (`assets/ui/card.png`). Empty takes the style's.
    image: [ui_common.max_source_len + 1]u8 = @splat(0),
    image_len: u8 = 0,
    /// The picture's border, in its own pixels, kept unstretched (nine-slice);
    /// 0 covers the box with the whole picture, cropped to keep its shape.
    image_slice: f32 = 0,
    /// A soft light around the border (the box when it has none), pixels at
    /// 1080p; 0 takes the style's.
    glow: f32 = 0,
    glow_color: ui_common.ColorText = @splat(0),
    glow_color_len: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 100, 100, 0, 0 },
    width_mode: SizeMode = .percent,
    height_mode: SizeMode = .percent,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getColor(self: *const Panel) []const u8 {
        return self.color[0..self.color_len];
    }

    pub fn getBorderColor(self: *const Panel) []const u8 {
        return self.border_color[0..self.border_color_len];
    }

    pub fn setColor(self: *Panel, text: []const u8) void {
        ui_common.setString(&self.color, &self.color_len, text);
    }

    pub fn getStyle(self: *const Panel) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getImage(self: *const Panel) []const u8 {
        return self.image[0..self.image_len];
    }

    pub fn getGlowColor(self: *const Panel) []const u8 {
        return self.glow_color[0..self.glow_color_len];
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "color", .display_name = "Colour", .field_type = .string, .len_field = "color_len", .tooltip = "The fill: a theme role (background, surface, text, accent, danger, muted) or #rrggbb. Empty is surface; none draws no background." },
    .{ .name = "border_color", .display_name = "Border colour", .field_type = .string, .len_field = "border_color_len", .tooltip = "A theme role or #rrggbb. Empty follows the fill; none draws no border." },
    .{ .name = "border", .display_name = "Border", .field_type = .float, .min = 0, .max = 64, .speed = 0.5, .tooltip = "Border thickness in pixels at 1080p." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = -1, .max = 256, .speed = 0.5, .tooltip = "Corner radius in pixels at 1080p; -1 takes the theme's." },
    .{ .name = "padding", .display_name = "Padding", .field_type = .float, .min = -1, .max = 256, .speed = 0.5, .tooltip = "Inset for the children in pixels at 1080p; -1 takes the theme's." },
    .{ .name = "layout", .display_name = "Layout", .field_type = .enum_field, .tooltip = "absolute (every child places itself), column (stacked down), row (laid across) or grid (lines of cells)." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 256, .speed = 0.5, .tooltip = "Space between children in a column, a row or a grid, pixels at 1080p." },
    .{ .name = "across", .display_name = "Across", .field_type = .int, .min = 0, .max = 64, .omit_default = true, .since = "1.1.0", .tooltip = "A grid: how many cells side by side; 0 is as many as fit." },
    .{ .name = "justify", .display_name = "Justify", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "Where the children go when they do not fill a column, a row or a grid: center, start (top or left), end, or spread (evenly from edge to edge)." },
    .{ .name = "scroll", .display_name = "Scroll", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "Which ways it scrolls when its children are bigger than it is: none, vertical, horizontal or both." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .presentation = true, .omit_default = true, .tooltip = "One of the theme's styles: its fill colour, picture and glow for each of those left unset here." },
    .{ .name = "image", .display_name = "Image", .field_type = .string, .len_field = "image_len", .presentation = true, .omit_default = true, .tooltip = "A picture drawn over the fill and under the border: a project-relative path under assets/. Empty takes the style's." },
    .{ .name = "image_slice", .display_name = "Image slice", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .presentation = true, .omit_default = true, .tooltip = "The picture's border in its own pixels, kept unstretched at any size (nine-slice). 0 covers the box with the whole picture, cropped to keep its shape." },
    .{ .name = "glow", .display_name = "Glow", .field_type = .float, .min = 0, .max = 64, .speed = 0.5, .presentation = true, .omit_default = true, .tooltip = "A soft light around the border (around the box when it has none), pixels at 1080p: a neon frame. 0 takes the style's." },
    .{ .name = "glow_color", .display_name = "Glow colour", .field_type = .string, .len_field = "glow_color_len", .presentation = true, .omit_default = true, .tooltip = "The glow's colour: a theme role or #rrggbbaa. Empty is the style's, else the border's (the fill's without a border)." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(Panel, .{
    .name = "Panel",
    .category = "UI",
    .description = "A box on a screen: a background, a border and somewhere to put the other widgets, arranged absolutely or as a column, a row or a grid, and scrolled when they are bigger than it is.",
    .also = "window menu container",
}, &fields);
