//! **How well words stand out from what is behind them**, measured the way the
//! rules for readable pages do (WCAG 2.2, "contrast ratio"): 1 is not at all, 21 is
//! black on white. 4.5 is the least for words of common size, 3 for large ones.
const std = @import("std");
const theme_mod = @import("theme.zig");

const Color = theme_mod.Color;

/// The least for words, and for those that are large (`large_px` at 1080p).
pub const least: f32 = 4.5;
pub const least_large: f32 = 3;
pub const large_px: f32 = 32;
/// The least on a bar, which says the same as the words by how full it is.
pub const least_on_bar: f32 = 2.5;

/// How bright a colour is to the eye: 0 is black, 1 white.
pub fn brightness(color: Color) f32 {
    return 0.2126 * linear(color[0]) + 0.7152 * linear(color[1]) + 0.0722 * linear(color[2]);
}

fn linear(value: f32) f32 {
    const given = std.math.clamp(value, 0, 1);
    return if (given <= 0.04045) given / 12.92 else std.math.pow(f32, (given + 0.055) / 1.055, 2.4);
}

pub fn ratio(one: Color, other: Color) f32 {
    const first = brightness(one);
    const second = brightness(other);
    return (@max(first, second) + 0.05) / (@min(first, second) + 0.05);
}

/// `over` as it looks on `under`, which nothing shows through.
pub fn laid(over: Color, under: Color) Color {
    const share = std.math.clamp(over[3], 0, 1);
    var out: Color = under;
    for (0..3) |lane| out[lane] = over[lane] * share + under[lane] * (1 - share);
    out[3] = 1;
    return out;
}

/// `under` darker, or lighter under dark words, by no more than it takes for `words` to have
/// the contrast `wanted` on it.
pub fn awayFrom(under: Color, words: Color, wanted: f32) Color {
    const goal: f32 = if (brightness(words) > brightness(under)) 0 else 1;
    var out = under;
    for (0..65) |step| {
        const share = @as(f32, @floatFromInt(step)) / 64;
        for (0..3) |lane| out[lane] = under[lane] + (goal - under[lane]) * share;
        if (ratio(words, out) >= wanted) break;
    }
    return out;
}

/// Which of two of the theme's roles is easier to read on a third.
pub fn readable(theme: *const theme_mod.Theme, on: []const u8, one: []const u8, other: []const u8) []const u8 {
    const under = theme.role(on);
    return if (ratio(theme.role(other), under) > ratio(theme.role(one), under)) other else one;
}

test {
    _ = @import("contrast_tests.zig");
}
