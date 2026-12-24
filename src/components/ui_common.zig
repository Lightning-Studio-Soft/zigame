//! **What every UI widget has** (docs/UI.md): where it sits, how big it is,
//! and whether it is drawn at all.
//!
//! `Panel`, `Bar`, `Image`, `Button` and `Text` each declare the same eight
//! fields, with their own defaults, and share the descriptors below — so the
//! drawer, the schema, the generated table and `zigame check` describe an
//! anchor once, and `src/ui/layout.zig` can place any widget without knowing
//! which one it is.
//!
//! Nothing here does arithmetic: this file is the vocabulary, the layout pass
//! is `src/ui/layout.zig`, and both are pure (no GPU, no dvui, no fonts) so a
//! screen's geometry is testable with no device.
//!
//! **Units.** `offset` and a pixel `size` are authored in pixels at a
//! 1080-pixel-tall window and multiplied by `height / 1080` when the screen is
//! laid out, exactly like `Label` (docs/HUD.md → "Units"). One screen therefore
//! reads the same at 800×600, 1280×720 and 4K, and every resolved edge is
//! rounded to a whole physical pixel.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const letters = @import("../util/letters.zig");
const label_mod = @import("label.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// The nine points a widget is pinned to and pinned by — the same nine
/// `Label` uses, so "top right" means one thing across the whole engine.
pub const Anchor = label_mod.Anchor;

/// How a `size` lane is read.
pub const SizeMode = enum(u8) {
    /// Pixels at 1080p, scaled by the window's height.
    pixels = 0,
    /// A percentage of the parent's content box (100 = fill it).
    percent = 1,
    /// As big as what is in it, and never smaller than `size` (pixels at 1080p).
    fit = 2,
    /// What the others leave of a `column` or a `row`, shared alike by the ones
    /// that say so and never smaller than `size` (pixels at 1080p). Anywhere
    /// else, all of it.
    fill = 3,
};

/// How a `Panel` arranges its children.
pub const Layout = enum(u8) {
    /// Each child places itself with its own anchor, pivot and offset.
    absolute = 0,
    /// Children are stacked top to bottom, `gap` apart.
    column = 1,
    /// Children are laid left to right, `gap` apart.
    row = 2,
    /// Children fill lines of `across` cells, `gap` apart.
    grid = 3,
};

/// Where a `Panel` puts its children when they do not fill it, along the way it
/// lays them.
pub const Justify = enum(u8) {
    /// In the middle, as one group.
    center = 0,
    /// From the top of a column, the left of a row.
    start = 1,
    /// Against the bottom, or the right.
    end = 2,
    /// The first and the last at the two edges, the rest evenly between.
    spread = 3,
};

/// Which ways a `Panel` scrolls when its children are bigger than it is.
pub const ScrollMode = enum(u8) {
    none = 0,
    vertical = 1,
    horizontal = 2,
    both = 3,

    pub fn isVertical(self: ScrollMode) bool {
        return self == .vertical or self == .both;
    }

    pub fn isHorizontal(self: ScrollMode) bool {
        return self == .horizontal or self == .both;
    }
};

/// Which way a `Bar` fills.
pub const Direction = enum(u8) {
    left_to_right = 0,
    right_to_left = 1,
    bottom_to_top = 2,
    top_to_bottom = 3,
};

/// How an `Image` fits its box.
pub const Fit = enum(u8) {
    /// Fill the box, distorting the picture if it has to.
    stretch = 0,
    /// The whole picture: smaller when its box is, and in a bigger one at its own size.
    contain = 1,
    /// Fill the box, cropping what does not fit.
    cover = 2,
};

/// Where a line of text sits inside its box.
pub const TextAlign = enum(u8) {
    left = 0,
    center = 1,
    right = 2,
};

/// What a line does when it is wider than its box.
pub const Overflow = enum(u8) {
    /// Goes on past the edge.
    show = 0,
    /// Is cut there, and ends in `…`.
    dots = 1,
};

/// Which face weight a `Text` asks for.
pub const Weight = enum(u8) {
    regular = 0,
    bold = 1,
};

/// Longest colour a widget field holds: a theme role (`accent`) or a literal
/// (`#rrggbbaa`).
pub const max_color_len: usize = 23;
/// Longest string a widget field holds that names something in the project (a
/// binding source, a texture path, a font).
pub const max_source_len: usize = 63;
/// Longest text a `Button` label or a `Text` line holds.
pub const max_text_len: usize = 191;

/// A colour field: a **theme role** (`background`, `surface`, `text`, `accent`,
/// `danger`, `muted`) or a literal `#rrggbb` / `#rrggbbaa`. Empty means the
/// widget's own default role, so a whole game restyles from `project.json`'s
/// `theme` without touching a single widget (docs/UI.md → "Theme").
pub const ColorText = [max_color_len + 1]u8;

/// Longest style name a widget names (`ui/theme.zig` `max_style_name_len`).
pub const max_style_len: usize = 23;
/// A widget's `style` field: the name of one of the theme's `styles`.
pub const StyleText = [max_style_len + 1]u8;

/// **The glow and style fields words carry** (docs/UI.md -> "Styles and
/// glow"), shared by `Text` and `Button` so the wording is written once. All
/// draw-only: the state digest skips them. Newer than 1.0.0, so a scene
/// leaves them out while they hold their defaults (`omit_default`).
pub const text_look_fields = [_]FieldDescriptor{
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .presentation = true, .omit_default = true, .tooltip = "One of the theme's styles (title, heading, hint, or the game's own): every field left unset here takes the style's. Empty takes the style named text (a Button: button) when the theme has one." },
    .{ .name = "glow", .display_name = "Glow", .field_type = .float, .min = 0, .max = 64, .speed = 0.5, .presentation = true, .omit_default = true, .tooltip = "A soft light around the words, this many pixels wide at 1080p: neon lettering. 0 takes the style's (none without one)." },
    .{ .name = "glow_color", .display_name = "Glow colour", .field_type = .string, .len_field = "glow_color_len", .presentation = true, .omit_default = true, .tooltip = "The glow's colour: a theme role or #rrggbbaa. Empty is the style's, else the words' own colour." },
    .{ .name = "glow_strength", .display_name = "Glow strength", .field_type = .float, .min = 0, .max = 4, .speed = 0.05, .presentation = true, .omit_default = true, .tooltip = "How bright the glow is: 1 is the default, 2 about twice as bright. 0 takes the style's (1 without one)." },
};

/// A field that names something in the project.
pub const SourceText = [max_source_len + 1]u8;

/// **What a widget with a value changes** (`Slider`, `Toggle`, `Tabs`, `Dropdown`;
/// docs/UI.md -> "Values"), one wording for all of them.
pub const bind_field = FieldDescriptor{ .name = "bind", .display_name = "Bind", .field_type = .string, .len_field = "bind_len", .tooltip = "What it shows and changes: a variable (difficulty), a field (Player/Health.current), an option of the player's (setting.volume.music), a value of its list's row (item.on), or a name of this screen's alone (screen.page). Empty is only the widget's own, {Name.value}." };

/// The eight fields every widget declares. Copied into each component struct
/// (Zig has no struct mixin) with its own defaults; the descriptors are shared
/// from here, so the wording is written once.
pub const common_fields = [_]FieldDescriptor{
    .{ .name = "anchor", .display_name = "Anchor", .field_type = .enum_field, .tooltip = "Which point of the parent this widget is pinned to: one of the nine corners, edges and centre." },
    .{ .name = "pivot", .display_name = "Pivot", .field_type = .enum_field, .tooltip = "Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec2, .speed = 1.0, .tooltip = "Nudge from the anchor in pixels at 1080p: +x right, +y down." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec2, .speed = 1.0, .min = 0, .tooltip = "Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill." },
    .{ .name = "width_mode", .display_name = "Width mode", .field_type = .enum_field, .tooltip = "pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row)." },
    .{ .name = "height_mode", .display_name = "Height mode", .field_type = .enum_field, .tooltip = "pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column)." },
    .{ .name = "safe_area", .display_name = "Safe area", .field_type = .bool, .tooltip = "Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off." },
    .{ .name = "visible", .display_name = "Visible", .field_type = .bool, .tooltip = "Off hides this widget and everything under it, and costs nothing to draw." },
};

/// `own ++ common`: a widget's own fields first (they are what a person came
/// to change), then the placement it shares with every other widget.
pub fn withCommon(comptime own: []const FieldDescriptor) [own.len + common_fields.len]FieldDescriptor {
    return (own ++ common_fields).*;
}

/// The placement of one widget, read out of whichever component it is. Plain
/// numbers, so `src/ui/layout.zig` places a `Bar` and a `Button` with one
/// function.
pub const Box = struct {
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,
};

/// Read the eight common fields off any widget component. Comptime over the
/// type rather than generic over descriptors: every widget spells the fields
/// the same way, so a component that forgot one is a compile error here.
pub fn boxOf(widget: anytype) Box {
    return .{
        .anchor = widget.anchor,
        .pivot = widget.pivot,
        .offset = .{ widget.offset[0], widget.offset[1] },
        .size = .{ widget.size[0], widget.size[1] },
        .width_mode = widget.width_mode,
        .height_mode = widget.height_mode,
        .safe_area = widget.safe_area,
        .visible = widget.visible,
    };
}

/// The default a colour field takes when it is empty, per widget. Kept here so
/// `src/ui/theme.zig` and the components agree on which role is which.
pub const Role = enum {
    background,
    surface,
    text,
    accent,
    danger,
    muted,
};

/// Copy a fixed-size string field, NUL-terminating it (the one spelling every
/// widget's setter uses). A text too long for it ends with a whole letter.
pub fn setString(buffer: []u8, len: *u8, text: []const u8) void {
    const kept = letters.whole(text, buffer.len - 1);
    @memcpy(buffer[0..kept.len], kept);
    buffer[kept.len] = 0;
    len.* = @intCast(kept.len);
}

/// A vec2 field as two floats (the layout never wants the other two lanes).
pub fn vec2(x: f32, y: f32) math.Vec {
    return .{ x, y, 0, 0 };
}

test {
    @import("std").testing.refAllDecls(@This());
}
