//! `assets/texture.zig`'s CPU half: the mip-chain arithmetic. No GPU needed —
//! `downsample` and `mipLevelCount` are plain functions, and the one thing that
//! is easy to get wrong (averaging sRGB bytes instead of linear light) is
//! exactly what a number can pin.
const std = @import("std");
const texture = @import("texture.zig");

const allocator = std.testing.allocator;

test "mipLevelCount goes down to 1x1, on both axes and at odd sizes" {
    try std.testing.expectEqual(@as(u32, 1), texture.mipLevelCount(1, 1));
    try std.testing.expectEqual(@as(u32, 2), texture.mipLevelCount(2, 1));
    try std.testing.expectEqual(@as(u32, 4), texture.mipLevelCount(8, 8));
    try std.testing.expectEqual(@as(u32, 4), texture.mipLevelCount(8, 2));
    // 5 -> 2 -> 1 is three levels; the chain is driven by the LARGER side.
    try std.testing.expectEqual(@as(u32, 3), texture.mipLevelCount(5, 3));
    try std.testing.expectEqual(@as(u32, 12), texture.mipLevelCount(2048, 1024));
}

/// A 2x2 image of `first`/`second` in a checker, as RGBA bytes.
fn checker2x2(first: [4]u8, second: [4]u8) [16]u8 {
    var pixels: [16]u8 = undefined;
    @memcpy(pixels[0..4], &first);
    @memcpy(pixels[4..8], &second);
    @memcpy(pixels[8..12], &second);
    @memcpy(pixels[12..16], &first);
    return pixels;
}

test "an sRGB mip averages in LINEAR light: black and white make 188, not 128" {
    // This is the bug the whole `space` parameter exists for. Half black and
    // half white is 0.5 in linear light, and 0.5 linear encodes to 188 in sRGB
    // (0.5 ^ (1/2.4) with the linear toe). Averaging the encoded bytes instead
    // gives 128 — a level that is visibly, wrongly dark, and every level below
    // it compounds the error.
    const pixels = checker2x2(.{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 });
    var out: [4]u8 = undefined;
    texture.downsample(&pixels, 2, 2, &out, 1, 1, .srgb);
    try std.testing.expectEqual(@as(u8, 188), out[0]);
    try std.testing.expectEqual(@as(u8, 188), out[1]);
    try std.testing.expectEqual(@as(u8, 188), out[2]);
    try std.testing.expectEqual(@as(u8, 255), out[3]);
}

test "a LINEAR texture averages its bytes exactly as stored" {
    // A metallic-roughness or normal map holds numbers, and 0 and 255 average
    // to 128 (127.5 rounded), not to 188.
    const pixels = checker2x2(.{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 });
    var out: [4]u8 = undefined;
    texture.downsample(&pixels, 2, 2, &out, 1, 1, .linear);
    try std.testing.expectEqual(@as(u8, 128), out[0]);
}

test "alpha is averaged linearly whatever the colour space" {
    const pixels = checker2x2(.{ 200, 200, 200, 0 }, .{ 200, 200, 200, 255 });
    var out: [4]u8 = undefined;
    texture.downsample(&pixels, 2, 2, &out, 1, 1, .srgb);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
    // A flat colour survives the halving unchanged, which is the sanity check
    // that the linear round trip is a round trip.
    try std.testing.expectEqual(@as(u8, 200), out[0]);
}

test "an odd-sized level clamps its taps instead of reading past the row" {
    // 3x1 -> 1x1: the second column pair is (2, 2) because column 3 does not
    // exist. Nothing may read outside the source.
    const pixels = [_]u8{
        0,   0,   0,   255,
        255, 255, 255, 255,
        255, 255, 255, 255,
    };
    var out: [4]u8 = undefined;
    texture.downsample(&pixels, 3, 1, &out, 1, 1, .linear);
    // Rows are clamped to the single row, so the taps are (0, 255, 0, 255).
    try std.testing.expectEqual(@as(u8, 128), out[0]);
}

test "a whole chain halves to 1x1 without leaving a level empty" {
    // 8x8 -> 4x4 -> 2x2 -> 1x1: four levels, and the flat colour is preserved
    // at every one of them.
    const side: u32 = 8;
    const source = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(source);
    for (0..side * side) |index| {
        source[index * 4 + 0] = 90;
        source[index * 4 + 1] = 140;
        source[index * 4 + 2] = 200;
        source[index * 4 + 3] = 255;
    }

    var current = try allocator.dupe(u8, source);
    defer allocator.free(current);
    var width = side;
    var height = side;
    var levels: u32 = 1;
    while (width > 1 or height > 1) {
        const next_width = @max(width / 2, 1);
        const next_height = @max(height / 2, 1);
        const next = try allocator.alloc(u8, next_width * next_height * 4);
        texture.downsample(current, width, height, next, next_width, next_height, .srgb);
        allocator.free(current);
        current = next;
        width = next_width;
        height = next_height;
        levels += 1;
        try std.testing.expectEqual(@as(u8, 90), current[0]);
        try std.testing.expectEqual(@as(u8, 140), current[1]);
        try std.testing.expectEqual(@as(u8, 200), current[2]);
    }
    try std.testing.expectEqual(texture.mipLevelCount(side, side), levels);
}
