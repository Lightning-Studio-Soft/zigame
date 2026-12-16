//! Shared helpers for the headless render tests of the scene features
//! (culling, transparency, LOD, decals, 2D lights, terrain, water): luma and
//! colour probes over a rectangle of an RGBA8 readback. A whole picture is
//! compared by `reference_picture.zig`. Not a test file itself.
const std = @import("std");

/// `ZIGAME_RENDER_PRINT=1`: the tests that measure also print what they measured.
pub fn printMode() bool {
    return std.c.getenv("ZIGAME_RENDER_PRINT") != null;
}

/// One RGBA8 pixel of a `width`-wide readback.
pub fn pixelAt(pixels: []const u8, width: u32, x: u32, y: u32) [4]u8 {
    const index = (@as(usize, y) * width + x) * 4;
    return .{ pixels[index], pixels[index + 1], pixels[index + 2], pixels[index + 3] };
}

/// Mean of each channel over `[x0, x1) x [y0, y1)`.
pub fn meanColor(pixels: []const u8, width: u32, x0: u32, x1: u32, y0: u32, y1: u32) [3]f64 {
    var sum = [3]f64{ 0, 0, 0 };
    var count: f64 = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const pixel = pixelAt(pixels, width, x, y);
            for (0..3) |channel| sum[channel] += @floatFromInt(pixel[channel]);
            count += 1;
        }
    }
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

/// Mean Rec. 601 luma over `[x0, x1) x [y0, y1)`.
pub fn meanLuma(pixels: []const u8, width: u32, x0: u32, x1: u32, y0: u32, y1: u32) f64 {
    const color = meanColor(pixels, width, x0, x1, y0, y1);
    return 0.299 * color[0] + 0.587 * color[1] + 0.114 * color[2];
}

/// How many bytes differ between two same-sized readbacks.
pub fn differingBytes(left: []const u8, right: []const u8) usize {
    var count: usize = 0;
    for (left, right) |a, b| {
        if (a != b) count += 1;
    }
    return count;
}
