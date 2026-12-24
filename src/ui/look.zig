//! **How a widget's own fields, its style and the theme become what is drawn**
//! (docs/UI.md -> "Styles and glow"): one rule for every field of every widget --
//! the widget's own, else its style's, else the theme's default.
const std = @import("std");
const theme_mod = @import("theme.zig");
const layout = @import("layout.zig");

const Theme = theme_mod.Theme;
const Style = theme_mod.Style;
const Color = theme_mod.Color;

/// **An outline or a shadow, in whole pixels of this window.** Authored at
/// 1080p and scaled like everything else, then rounded — but never to nothing:
/// a stroke someone turned on is at least one pixel, or a 1 px outline would
/// vanish in a small preview while the same line at 1080p has one. The one
/// rule for a screen's `Text` and a HUD `Label` (`gpu/hud.zig`).
pub fn strokePixels(authored: f32, scale: f32) f32 {
    if (!(authored > 0) or !std.math.isFinite(authored)) return 0;
    return @max(1, @round(authored * scale));
}

/// **A glow's width in whole pixels of this window**, like a stroke: never
/// rounded to nothing, never past the theme's cap (a stranger's file is
/// hostile: a glow of 1e30 must not ask the GPU for a texture that wide).
pub fn glowPixels(authored: f32, scale: f32) f32 {
    return strokePixels(sanePositive(authored, theme_mod.max_style_glow), scale);
}

/// `value` when it is a finite number above 0, else 0; never past `limit`.
pub fn sanePositive(value: f32, limit: f32) f32 {
    if (!(value > 0) or !std.math.isFinite(value)) return 0;
    return @min(value, limit);
}

/// The first of two words that says anything.
pub fn firstOf(own: []const u8, styled: []const u8) []const u8 {
    return if (own.len != 0) own else styled;
}

pub fn glowStrength(own: f32, look: ?*const Style) f32 {
    const chosen = if (own > 0) own else if (look) |found| found.glow_strength else 0;
    const sane = sanePositive(chosen, theme_mod.max_style_glow_strength);
    return if (sane > 0) sane else 1;
}

/// What a widget itself says about its words; 0 and empty are "unset".
pub const OwnLook = struct {
    size: f32 = 0,
    color: []const u8 = "",
    bold: bool = false,
    outline: f32 = 0,
    outline_color: []const u8 = "",
    shadow: f32 = 0,
    font: []const u8 = "",
    glow: f32 = 0,
    glow_color: []const u8 = "",
    glow_strength: f32 = 0,
};

/// **The words' look, resolved**: the widget's own field, else its style's,
/// else the theme's default — one rule for every field, for a `Text` and a
/// `Button` alike (docs/UI.md -> "Styles and glow").
pub fn applyWords(
    node: *layout.Node,
    theme: *const Theme,
    scale: f32,
    own: OwnLook,
    look: ?*const Style,
    default_color: []const u8,
) void {
    const empty: Style = .{};
    const style = look orelse &empty;
    const size = if (own.size > 0) own.size else style.size;
    node.text_size = @round(theme.textSizeOf(size) * scale);
    node.text_color = theme.color(firstOf(own.color, style.getColor()), default_color);
    node.bold = own.bold or style.bold;
    node.outline = strokePixels(if (own.outline > 0) own.outline else style.outline, scale);
    node.outline_color = theme.color(firstOf(own.outline_color, style.getOutlineColor()), "background");
    node.shadow = strokePixels(if (own.shadow > 0) own.shadow else style.shadow, scale);
    const font = firstOf(own.font, style.getFont());
    node.font = if (font.len != 0) font else theme.getFont();
    node.glow = glowPixels(if (own.glow > 0) own.glow else style.glow, scale);
    const glow_color = firstOf(own.glow_color, style.getGlowColor());
    node.glow_color = if (glow_color.len != 0) theme.color(glow_color, "accent") else node.text_color;
    node.glow_strength = glowStrength(own.glow_strength, look);
}

/// What a widget itself says about its box; −1, 0 and empty are "unset".
pub const OwnBox = struct {
    fill: []const u8 = "",
    border: f32 = 0,
    border_color: []const u8 = "",
    radius: f32 = -1,
    image: []const u8 = "",
    image_slice: f32 = 0,
    glow: f32 = 0,
    glow_color: []const u8 = "",
};

/// **The box behind a widget, resolved** the same way: its fill, border, corners,
/// picture and light. `default_fill` is what nobody saying anything means.
pub fn applyBox(node: *layout.Node, theme: *const Theme, scale: f32, own: OwnBox, look: ?*const Style, default_fill: []const u8) void {
    const empty: Style = .{};
    const style = look orelse &empty;
    const fill = firstOf(own.fill, style.getFill());
    node.color = theme.color(fill, default_fill);
    const border = if (own.border > 0) own.border else style.border;
    node.border = @round(sanePositive(border, layout.max_coordinate) * scale);
    node.border_color = theme.color(firstOf(own.border_color, style.getBorderColor()), fill);
    node.radius = @round(theme.radiusOf(if (own.radius >= 0) own.radius else style.radius) * scale);
    node.texture = firstOf(own.image, style.getImage());
    node.image_slice = sanePositive(if (own.image_slice > 0) own.image_slice else style.image_slice, theme_mod.max_style_size);
    node.image_inset = @round(node.image_slice * scale);
    applyBoxGlow(node, theme, scale, own, look);
}

/// A box's light is its border's, or its fill's when it has none.
pub fn applyBoxGlow(node: *layout.Node, theme: *const Theme, scale: f32, own: OwnBox, look: ?*const Style) void {
    const glow = if (own.glow > 0) own.glow else if (look) |found| found.glow else 0;
    node.glow = glowPixels(glow, scale);
    const glow_color = firstOf(own.glow_color, if (look) |found| found.getGlowColor() else "");
    node.glow_color = if (glow_color.len != 0)
        theme.color(glow_color, "accent")
    else if (node.border > 0 and node.border_color[3] > 0) node.border_color else node.color;
    node.glow_strength = glowStrength(0, look);
}

/// A colour a little lighter: a control under the pointer.
pub fn brighter(color: Color) Color {
    return .{
        @min(color[0] * 1.15 + 0.05, 1.0),
        @min(color[1] * 1.15 + 0.05, 1.0),
        @min(color[2] * 1.15 + 0.05, 1.0),
        color[3],
    };
}

/// A colour with this much of its own solidity.
pub fn faded(color: Color, share: f32) Color {
    return .{ color[0], color[1], color[2], color[3] * share };
}

test {
    std.testing.refAllDecls(@This());
}
