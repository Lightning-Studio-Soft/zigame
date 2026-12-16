//! Looking at a frame **by the numbers** (docs/TESTING.md → "Seeing").
//!
//! The rule this file exists for was learned expensively elsewhere: *do not gamma-boost a near-black frame and call it
//! verification*. A screenshot proves "something rendered"; a statistic over a
//! named rectangle proves "the sky is bright in the top third and the crate is
//! not black", and a golden comparison proves "nothing changed".
//!
//! Two tools, both pure over an RGBA8 buffer:
//!
//! - `stats(pixels, width, height, rect)` — mean/min/max luma and per-channel
//!   means over a rectangle. This is `probe_pixels` and `t.expect_pixels`.
//! - `compare(expected, actual, tolerance)` — a golden-PNG diff that reports
//!   *how* different, so a test can allow a one-bit dither difference between
//!   two GPUs without allowing a black frame.
const std = @import("std");
const png = @import("../image/png.zig");
const picture_compare = @import("../image/compare.zig");

/// A rectangle in pixels. A zero width or height means "to the edge", so
/// `.{}` is the whole frame.
pub const Rect = struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,

    /// The rectangle clipped to a `width` × `height` image.
    pub fn clamp(self: Rect, width: u32, height: u32) Rect {
        const left = @min(self.x, width);
        const top = @min(self.y, height);
        // Saturating: a width as large as a u32 (an MCP argument) is "to the
        // edge", not an overflow.
        const right = if (self.width == 0) width else @min(left +| self.width, width);
        const bottom = if (self.height == 0) height else @min(top +| self.height, height);
        return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    }
};

/// What a rectangle of a frame looks like, as numbers.
pub const Stats = struct {
    /// Pixels the statistics cover (0 when the rectangle is empty).
    pixels: u32 = 0,
    rect: Rect = .{},
    luma_mean: f64 = 0,
    luma_min: f64 = 0,
    luma_max: f64 = 0,
    red_mean: f64 = 0,
    green_mean: f64 = 0,
    blue_mean: f64 = 0,
    alpha_mean: f64 = 0,

    /// True when every channel mean is under `threshold` — the "did anything
    /// render at all" check, worth making explicit because a black frame is the
    /// most common false pass in a render test.
    pub fn isBlack(self: Stats, threshold: f64) bool {
        return self.red_mean <= threshold and self.green_mean <= threshold and self.blue_mean <= threshold;
    }
};

/// Rec. 709 luma of one pixel, 0 … 1.
pub fn luma(red: u8, green: u8, blue: u8) f64 {
    const r: f64 = @floatFromInt(red);
    const g: f64 = @floatFromInt(green);
    const b: f64 = @floatFromInt(blue);
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
}

pub const Error = error{
    /// The buffer is not `width * height * 4` bytes.
    SizeMismatch,
    /// The rectangle has no pixels in the image.
    EmptyRect,
};

/// Statistics over `rect` of an RGBA8 buffer. Channel means are 0 … 1.
pub fn stats(pixels: []const u8, width: u32, height: u32, rect: Rect) Error!Stats {
    if (pixels.len != @as(usize, width) * @as(usize, height) * 4) return error.SizeMismatch;
    const area = rect.clamp(width, height);
    if (area.width == 0 or area.height == 0) return error.EmptyRect;

    var result = Stats{ .rect = area, .pixels = area.width * area.height, .luma_min = 1, .luma_max = 0 };
    var totals: [4]f64 = @splat(0);
    var luma_total: f64 = 0;
    var row = area.y;
    while (row < area.y + area.height) : (row += 1) {
        var column = area.x;
        while (column < area.x + area.width) : (column += 1) {
            const offset = (@as(usize, row) * @as(usize, width) + @as(usize, column)) * 4;
            const texel = pixels[offset .. offset + 4];
            for (&totals, texel) |*total, value| total.* += @floatFromInt(value);
            const value = luma(texel[0], texel[1], texel[2]);
            luma_total += value;
            result.luma_min = @min(result.luma_min, value);
            result.luma_max = @max(result.luma_max, value);
        }
    }
    const count: f64 = @floatFromInt(result.pixels);
    result.luma_mean = luma_total / count;
    result.red_mean = totals[0] / count / 255.0;
    result.green_mean = totals[1] / count / 255.0;
    result.blue_mean = totals[2] / count / 255.0;
    result.alpha_mean = totals[3] / count / 255.0;
    return result;
}

/// How two frames differ.
pub const Difference = struct {
    /// True when the difference is within the tolerance it was compared at.
    ok: bool = true,
    /// Largest single-channel difference, 0 … 1.
    max_delta: f64 = 0,
    /// Mean absolute difference over every channel of every pixel, 0 … 1.
    mean_delta: f64 = 0,
    /// Fraction of pixels that differ at all, 0 … 1.
    differing_ratio: f64 = 0,
    /// Where the largest difference is (image coordinates).
    worst_x: u32 = 0,
    worst_y: u32 = 0,
    /// True when the two images are not the same size — never "ok".
    size_mismatch: bool = false,
};

/// Compare two RGBA8 buffers of the same size with the comparison every picture
/// check in zigame shares (`image/compare.zig`), so a golden recorded on one GPU
/// holds on another. `tolerance` is how far a channel may be off in a flat
/// colour, 0 … 1 (0.02 ≈ 5/255); a pixel on an edge may be off by a quarter of
/// its own contrast more, and a few stray pixels may be off too, though
/// not side by side. A tolerance of 0 asks for every byte.
pub fn compare(
    expected: []const u8,
    actual: []const u8,
    width: u32,
    height: u32,
    tolerance: f64,
) Error!Difference {
    const wanted = @as(usize, width) * @as(usize, height) * 4;
    if (expected.len != wanted or actual.len != wanted) return error.SizeMismatch;
    const allowed: picture_compare.Tolerance = if (!(tolerance > 0)) // a NaN too
        .exact
    else
        .{ .channel = @intFromFloat(@round(std.math.clamp(tolerance, 0, 1) * 255)) };
    const measured = picture_compare.compare(
        .{ .pixels = expected, .width = width, .height = height },
        .{ .pixels = actual, .width = width, .height = height },
        allowed,
    );
    const pixels: f64 = @floatFromInt(@as(u64, width) * @as(u64, height));
    return .{
        .ok = measured.ok,
        .max_delta = @as(f64, @floatFromInt(measured.worst)) / 255.0,
        .mean_delta = @as(f64, @floatFromInt(measured.sum)) / 255.0 / (pixels * 4),
        .differing_ratio = @as(f64, @floatFromInt(measured.differing)) / pixels,
        .worst_x = measured.worst_x,
        .worst_y = measured.worst_y,
    };
}

/// Compare a rendered frame against a golden PNG's bytes. The PNG is decoded
/// here so a caller only has to read the file.
pub fn compareGoldenPng(
    allocator: std.mem.Allocator,
    golden_png: []const u8,
    actual: []const u8,
    width: u32,
    height: u32,
    tolerance: f64,
) !Difference {
    var image = try png.decode(allocator, golden_png);
    defer image.deinit(allocator);
    if (image.width != width or image.height != height) {
        return Difference{ .ok = false, .size_mismatch = true, .max_delta = 1 };
    }
    return compare(image.rgba, actual, width, height, tolerance);
}

/// Where a project keeps its golden frames.
pub const golden_dir = "tests/golden";
/// Where a test run writes what it actually saw.
pub const output_dir = ".zigame/test-out";
/// The default `t.expect_golden` tolerance: five 8-bit steps.
pub const default_tolerance: f64 = 5.0 / 255.0;

test {
    _ = @import("golden_tests.zig");
}
