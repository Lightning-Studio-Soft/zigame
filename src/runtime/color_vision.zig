//! **Colours for eyes that see fewer of them** (docs/CONTROLS.md → "Colours"):
//! how a picture looks to somebody who has one kind of cone missing, and the
//! change that moves what they cannot tell apart into what they can.
//!
//! Both are one matrix over linear light, so the whole of a finished picture
//! goes through one pass (`gpu/color_pass.zig`, a filter on the page), and a
//! test or the `check_colorblind` tool does the same to a PNG here.
//!
//! How it looks to them is Machado, Oliveira and Fernandes, "A
//! Physiologically-based Model for Simulation of Color Vision Deficiency"
//! (2009), at its full strength. The change is Fidaner, Lin and Ozguven's
//! (2005): what their eyes lose of a colour, added to the light they do see.
//!
//! Pure: numbers in, numbers out.
const std = @import("std");

/// Which colours look alike: reds dimmer and like greens, reds like greens,
/// blues like greens.
pub const Kind = enum { protan, deutan, tritan };

/// What the player's `colors` option says, in the order of its choices.
pub const Mode = enum {
    off,
    protan,
    deutan,
    tritan,
    /// No kind of cone missing: light and dark further apart.
    contrast,

    pub fn kind(self: Mode) ?Kind {
        return switch (self) {
            .off, .contrast => null,
            .protan => .protan,
            .deutan => .deutan,
            .tritan => .tritan,
        };
    }
};

/// Each row makes one channel: its share of the red, the green and the blue
/// that go in, and a constant. All of it linear light, 0 to 1.
pub const Matrix = [3][4]f32;

pub const unchanged: Matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } };

/// How somebody sees it.
pub fn seenBy(kind: Kind) Matrix {
    return switch (kind) {
        .protan => .{ .{ 0.152286, 1.052583, -0.204868, 0 }, .{ 0.114503, 0.786281, 0.099216, 0 }, .{ -0.003882, -0.048116, 1.051998, 0 } },
        .deutan => .{ .{ 0.367322, 0.860646, -0.227968, 0 }, .{ 0.280085, 0.672501, 0.047413, 0 }, .{ -0.011820, 0.042940, 0.968881, 0 } },
        .tritan => .{ .{ 1.255528, -0.076749, -0.178779, 0 }, .{ -0.078411, 0.930809, 0.147602, 0 }, .{ 0.004733, 0.691367, 0.303900, 0 } },
    };
}

/// Where what is lost goes: into the two channels those eyes have left.
fn shiftOf(kind: Kind) [3][3]f32 {
    return switch (kind) {
        .protan, .deutan => .{ .{ 0, 0, 0 }, .{ 0.7, 1, 0 }, .{ 0.7, 0, 1 } },
        .tritan => .{ .{ 1, 0, 0.7 }, .{ 0, 1, 0.7 }, .{ 0, 0, 0 } },
    };
}

/// Middle grey in linear light, which more contrast turns about.
const middle: f32 = 0.2140;
/// How much further apart light and dark are at the full strength.
const most_contrast: f32 = 0.6;

/// **The change a player asked for**, at a strength of 0 to 1. Off, or a
/// strength of nothing, is `unchanged` to the bit.
pub fn correction(mode: Mode, strength: f32) Matrix {
    const share = if (std.math.isFinite(strength)) std.math.clamp(strength, 0, 1) else 0;
    if (mode == .off or share == 0) return unchanged;
    const kind = mode.kind() orelse {
        const gain = 1 + most_contrast * share;
        const base = middle * (1 - gain);
        return .{ .{ gain, 0, 0, base }, .{ 0, gain, 0, base }, .{ 0, 0, gain, base } };
    };
    // I + share · shift · (I − seen), row by row.
    const seen = seenBy(kind);
    const shift = shiftOf(kind);
    var out = unchanged;
    for (&out, shift) |*row, shares| {
        for (0..3) |column| {
            var lost: f32 = 0;
            for (shares, 0..) |part, channel| {
                const whole: f32 = if (channel == column) 1 else 0;
                lost += part * (whole - seen[channel][column]);
            }
            row[column] += share * lost;
        }
    }
    return out;
}

/// Whether it changes nothing.
pub fn isUnchanged(matrix: *const Matrix) bool {
    for (matrix, unchanged) |row, plain| if (!std.mem.eql(f32, &row, &plain)) return false;
    return true;
}

/// One colour of linear light through `matrix`, held to what a screen shows.
pub fn through(matrix: *const Matrix, light: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, matrix) |*channel, row| {
        channel.* = std.math.clamp(row[0] * light[0] + row[1] * light[1] + row[2] * light[2] + row[3], 0, 1);
    }
    return out;
}

/// The same for a colour as a picture's bytes have it.
pub fn throughBytes(matrix: *const Matrix, color: [3]u8) [3]u8 {
    const out = through(matrix, .{ lightOf(color[0]), lightOf(color[1]), lightOf(color[2]) });
    return .{ byteOf(out[0]), byteOf(out[1]), byteOf(out[2]) };
}

/// A whole picture of 4 bytes a pixel, in place; how see-through a pixel is
/// stays.
pub fn throughPicture(matrix: *const Matrix, pixels: []u8) void {
    if (isUnchanged(matrix)) return;
    var at: usize = 0;
    while (at + 4 <= pixels.len) : (at += 4) {
        pixels[at..][0..3].* = throughBytes(matrix, pixels[at..][0..3].*);
    }
}

// ─── How far apart two colours are ─────────────────────────────────────────

/// Linear light of a byte of a picture (sRGB).
pub fn lightOf(byte: u8) f32 {
    const value = @as(f32, @floatFromInt(byte)) / 255;
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

fn byteOf(light: f32) u8 {
    const held = std.math.clamp(light, 0, 1);
    const value = if (held <= 0.0031308) held * 12.92 else 1.055 * std.math.pow(f32, held, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(value * 255));
}

/// Lightness, green to red and blue to yellow (CIE L*a*b*, D65).
fn labOf(color: [3]u8) [3]f32 {
    const red = lightOf(color[0]);
    const green = lightOf(color[1]);
    const blue = lightOf(color[2]);
    const wide = bent((0.4124564 * red + 0.3575761 * green + 0.1804375 * blue) / 0.95047);
    const bright = bent(0.2126729 * red + 0.7151522 * green + 0.0721750 * blue);
    const deep = bent((0.0193339 * red + 0.1191920 * green + 0.9503041 * blue) / 1.08883);
    return .{ 116 * bright - 16, 500 * (wide - bright), 200 * (bright - deep) };
}

fn bent(value: f32) f32 {
    return if (value > 0.008856) std.math.cbrt(value) else 7.787 * value + 16.0 / 116.0;
}

/// **How different two colours look**, 0 for the same to about 100 for black
/// and white. Under 10 or so they are hard to tell apart when they do not
/// touch.
pub fn difference(first: [3]u8, second: [3]u8) f32 {
    const left = labOf(first);
    const right = labOf(second);
    var sum: f32 = 0;
    for (left, right) |mine, other| sum += (mine - other) * (mine - other);
    return @sqrt(sum);
}

/// How light a colour is, 0 for black to 1 for white.
fn lightness(color: [3]u8) f32 {
    return 0.2126729 * lightOf(color[0]) + 0.7151522 * lightOf(color[1]) + 0.0721750 * lightOf(color[2]);
}

/// **How well words of one colour are read on another**, from 1 for the same
/// to 21 for black on white (WCAG 2). Words want 4.5, large ones 3.
pub fn contrast(first: [3]u8, second: [3]u8) f32 {
    const left = lightness(first);
    const right = lightness(second);
    return (@max(left, right) + 0.05) / (@min(left, right) + 0.05);
}

/// The same as those eyes see it, through a player's own change first.
pub fn differenceSeen(kind: Kind, change: *const Matrix, first: [3]u8, second: [3]u8) f32 {
    const seen = seenBy(kind);
    return difference(throughBytes(&seen, throughBytes(change, first)), throughBytes(&seen, throughBytes(change, second)));
}

test {
    _ = @import("color_vision_tests.zig");
}
