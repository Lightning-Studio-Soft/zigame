//! **Two pictures of the same thing, drawn by two GPUs** (docs/TESTING.md →
//! "Pictures"). The one comparison every picture check in zigame uses: the
//! editor's pictures (`gpu/reference_picture.zig`), the engine's render tests
//! and a game's `t.expect_golden` (`harness/golden.zig`).
//!
//! No test asks a GPU for an exact picture. The same shader gives
//! slightly different numbers on different GPUs, which neither Vulkan, Metal
//! nor WebGPU forbids, and the difference has a shape:
//!
//! - **Inside a shape** a colour comes out the same to a few steps of 255.
//!   `Tolerance.channel` allows that.
//! - **On an edge** (a glyph, a hairline, the rim of a glass panel, a
//!   silhouette) the pixel is a blend of both sides, and how much of each moves
//!   by a fraction of a pixel. So the allowance grows with the contrast the
//!   pixel stands in: `Tolerance.edge_percent` of the range its 3x3
//!   neighbourhood spans, in the picture where that range is smaller.
//! - **A line one pixel wide** where a blurred panel meets its border shows the
//!   blur several times as strong as the panel does, and so its drift. Such a
//!   line may come out stronger or fainter (`Tolerance.line_percent`), as long
//!   as it is there, at the same pixel, in both pictures.
//! - What is left over is a handful of pixels, `Tolerance.pixels`. One that is
//!   off by more than `Tolerance.stray_channel` has to stand alone: a corner
//!   pixel one GPU's rasteriser fills and the other's does not.
//!
//! The edge allowance is a quarter of a pixel, or one of an edge's four MSAA
//! samples. It can't hide what a person would see: text or a line one pixel
//! away differs by the whole contrast, a button of another colour or a missing
//! shadow is flat or smooth, where the neighbourhood's range is small, and a
//! missing row is thousands of pixels. A line that is gone or one pixel over is
//! no line in one of the two pictures, and gets no allowance for being one.
const std = @import("std");

/// A picture has to be this large for each stray pixel it is allowed: sixteen
/// pixels are dust in a window and the whole of a 4x4 picture.
pub const pixels_per_stray = 4096;

/// …and this large for each pixel that may lean on the line allowance.
pub const pixels_per_line_pixel = 1024;

/// What two pictures may differ by and still be the same picture.
pub const Tolerance = struct {
    /// Steps of 255 any channel may be off anywhere.
    channel: u8 = 11,
    /// …and how much of the pixel's own 3x3 contrast on top of that.
    edge_percent: u8 = 25,
    /// How much of its own height a line one pixel wide may be off instead: how
    /// far the pixel stands above both its side neighbours (or below both), in
    /// the picture where it stands out less.
    line_percent: u8 = 200,
    /// How many pixels may need that, and of a small picture one in
    /// `pixels_per_line_pixel` at most (`linePixels`): a rim or two, and less
    /// than the border of a button.
    line_pixels: u32 = 192,
    /// How many pixels may be past all of that, and of a small picture one in
    /// `pixels_per_stray` at most (`strayPixels`).
    pixels: u32 = 16,
    /// One of those that is off by more than this may have no neighbour past
    /// the allowances too. Without it the marker, the pip or the bullet a game
    /// draws in a few pixels could vanish unseen.
    stray_channel: u8 = 32,

    /// Every byte the same: what a game's `t.expect_golden` asks for with a
    /// tolerance of 0. Two drawings of one scene are `compareRedraw`'s.
    pub const exact: Tolerance = .{ .channel = 0, .edge_percent = 0, .line_percent = 0, .pixels = 0 };

    /// How many pixels of a picture of `total` may be past the allowances.
    pub fn strayPixels(self: Tolerance, total: usize) usize {
        return @min(self.pixels, total / pixels_per_stray);
    }

    /// How many pixels of a picture of `total` may lean on the line allowance.
    pub fn linePixels(self: Tolerance, total: usize) usize {
        return @min(self.line_pixels, total / pixels_per_line_pixel);
    }
};

/// The measured tolerance every recorded picture is compared with.
pub const standard: Tolerance = .{};

/// How two pictures differ.
pub const Difference = struct {
    /// Within the tolerance it was compared at.
    ok: bool = true,
    /// The pictures are not the same size, so nothing else was measured.
    size_mismatch: bool = false,
    /// Pixels compared.
    total: usize = 0,
    /// Pixels where any channel differs at all.
    differing: usize = 0,
    /// Pixels past the tolerance's channel and edge allowances.
    past: usize = 0,
    /// How many of those the line allowance covers.
    lines: usize = 0,
    /// How many of the others are past `stray_channel` with such a neighbour:
    /// part of a thing that changed, not a stray.
    specks: usize = 0,
    /// The largest difference of one channel, and the pixel it is at.
    worst: u8 = 0,
    worst_x: u32 = 0,
    worst_y: u32 = 0,
    /// The sum of every channel's difference, for a mean.
    sum: u64 = 0,
    /// The box round every pixel past the tolerance (empty when none is).
    left: u32 = std.math.maxInt(u32),
    top: u32 = std.math.maxInt(u32),
    right: u32 = 0,
    bottom: u32 = 0,

    /// Whether this is within `tolerance` for a picture of `picture_total` pixels.
    pub fn within(self: Difference, tolerance: Tolerance, picture_total: usize) bool {
        return !self.size_mismatch and self.specks == 0 and
            self.lines <= tolerance.linePixels(picture_total) and
            self.past - self.lines <= tolerance.strayPixels(picture_total);
    }

    /// One line for a failing test: how much differs and where.
    pub fn format(self: Difference, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.size_mismatch) return writer.writeAll("the pictures are not the same size");
        try writer.print("{d} of {d} pixels are past the tolerance (worst channel {d} at {d},{d})", .{ self.past, self.total, self.worst, self.worst_x, self.worst_y });
        if (self.lines > 0) try writer.print(", {d} of them on lines one pixel wide", .{self.lines});
        if (self.past > 0) try writer.print(", inside x {d}..{d}, y {d}..{d}", .{ self.left, self.right, self.top, self.bottom });
    }
};

/// An RGBA8 picture, rows top to bottom, tightly packed.
pub const Picture = struct {
    pixels: []const u8,
    width: u32,
    height: u32,

    fn valid(self: Picture) bool {
        return self.pixels.len == @as(u64, self.width) * self.height * 4;
    }

    fn at(self: Picture, x: usize, y: usize) *const [4]u8 {
        return self.pixels[(y * self.width + x) * 4 ..][0..4];
    }

    /// How far one channel ranges over the 3x3 pixels round `x`, `y`.
    fn range(self: Picture, x: usize, y: usize, channel: usize) u8 {
        var low: u8 = 255;
        var high: u8 = 0;
        for (y -| 1..@min(y + 2, self.height)) |row| {
            for (x -| 1..@min(x + 2, self.width)) |column| {
                const value = self.at(column, row)[channel];
                low = @min(low, value);
                high = @max(high, value);
            }
        }
        return high - low;
    }

    /// How far a channel at `x`, `y` stands above both its neighbours across
    /// (`step` is 1, 0 or 0, 1), or below both as a negative number. 0 is no
    /// line. On the picture's border the one neighbour there is counts.
    fn ridge(self: Picture, x: usize, y: usize, channel: usize, step: [2]usize) i16 {
        const value: i16 = self.at(x, y)[channel];
        var above: i16 = 255;
        var below: i16 = -255;
        var neighbours: usize = 0;
        if (x >= step[0] and y >= step[1]) {
            const rise = value - self.at(x - step[0], y - step[1])[channel];
            above = @min(above, rise);
            below = @max(below, rise);
            neighbours += 1;
        }
        if (x + step[0] < self.width and y + step[1] < self.height) {
            const rise = value - self.at(x + step[0], y + step[1])[channel];
            above = @min(above, rise);
            below = @max(below, rise);
            neighbours += 1;
        }
        if (neighbours == 0) return 0;
        return if (above > 0) above else if (below < 0) below else 0;
    }
};

/// Compare `actual` with `expected`.
///
/// Sixteen pixels at a time where both pictures hold the same bytes there, a
/// pixel at a time where they differ: a test build runs unoptimized, where a
/// call per channel made this 0.15 s of every 2450x1505 picture a test checked.
pub fn compare(expected: Picture, actual: Picture, tolerance: Tolerance) Difference {
    if (expected.width != actual.width or expected.height != actual.height or !expected.valid() or !actual.valid()) {
        return .{ .ok = false, .size_mismatch = true };
    }
    var result: Difference = .{ .total = @as(usize, expected.width) * expected.height };
    const run_pixels = 16;
    const Run = @Vector(run_pixels * 4, u8);
    for (0..expected.height) |y| {
        const row = y * expected.width * 4;
        var x: usize = 0;
        while (x < expected.width) {
            if (x + run_pixels <= expected.width) {
                const left: Run = expected.pixels[row + x * 4 ..][0 .. run_pixels * 4].*;
                const right: Run = actual.pixels[row + x * 4 ..][0 .. run_pixels * 4].*;
                if (@reduce(.And, left == right)) {
                    x += run_pixels;
                    continue;
                }
            }
            const end = @min(x + run_pixels, expected.width);
            while (x < end) : (x += 1) comparePixel(expected, actual, x, y, tolerance, &result);
        }
    }
    result.ok = result.within(tolerance, result.total);
    return result;
}

/// Fold one pixel into `result`; a pixel whose channels all match adds nothing.
fn comparePixel(expected: Picture, actual: Picture, x: usize, y: usize, tolerance: Tolerance, result: *Difference) void {
    const worst = worstChannel(expected, actual, x, y);
    if (worst == 0) return;
    result.differing += 1;
    for (expected.at(x, y), actual.at(x, y)) |left, right| result.sum += absDiff(left, right);
    if (worst > result.worst) {
        result.worst = worst;
        result.worst_x = @intCast(x);
        result.worst_y = @intCast(y);
    }
    const verdict = judge(expected, actual, x, y, tolerance);
    if (verdict == .within) return;
    result.past += 1;
    if (verdict == .line) result.lines += 1;
    if (verdict == .past and worst > tolerance.stray_channel and neighbourPast(expected, actual, x, y, tolerance)) result.specks += 1;
    result.left = @min(result.left, @as(u32, @intCast(x)));
    result.top = @min(result.top, @as(u32, @intCast(y)));
    result.right = @max(result.right, @as(u32, @intCast(x)));
    result.bottom = @max(result.bottom, @as(u32, @intCast(y)));
}

inline fn absDiff(left: u8, right: u8) u8 {
    return if (left > right) left - right else right - left;
}

fn worstChannel(expected: Picture, actual: Picture, x: usize, y: usize) u8 {
    const left: @Vector(4, u8) = expected.at(x, y).*;
    const right: @Vector(4, u8) = actual.at(x, y).*;
    return @reduce(.Max, @max(left, right) - @min(left, right));
}

const Verdict = enum {
    within,
    /// Past the channel and edge allowances, and within the line's.
    line,
    past,
};

/// What the allowances say about one pixel: its worst channel decides.
fn judge(expected: Picture, actual: Picture, x: usize, y: usize, tolerance: Tolerance) Verdict {
    var verdict: Verdict = .within;
    for (0..4) |channel| {
        const delta = absDiff(expected.at(x, y)[channel], actual.at(x, y)[channel]);
        if (delta <= tolerance.channel) continue;
        const over = @as(u32, delta - tolerance.channel) * 100;
        const contrast: u32 = @min(expected.range(x, y, channel), actual.range(x, y, channel));
        if (over <= contrast * tolerance.edge_percent) continue;
        if (over > @as(u32, sharedLine(expected, actual, x, y, channel)) * tolerance.line_percent) return .past;
        verdict = .line;
    }
    return verdict;
}

/// How strong a line through `x`, `y` is in the picture where it is weaker: 0
/// when either has none there, or one is light and the other dark.
fn sharedLine(expected: Picture, actual: Picture, x: usize, y: usize, channel: usize) u16 {
    var strongest: u16 = 0;
    for ([_][2]usize{ .{ 1, 0 }, .{ 0, 1 } }) |step| {
        const left = expected.ridge(x, y, channel, step);
        const right = actual.ridge(x, y, channel, step);
        if ((left > 0) != (right > 0)) continue;
        strongest = @max(strongest, @min(@abs(left), @abs(right)));
    }
    return strongest;
}

/// Whether any of the eight pixels round `x`, `y` is past all the allowances.
fn neighbourPast(expected: Picture, actual: Picture, x: usize, y: usize, tolerance: Tolerance) bool {
    for (y -| 1..@min(y + 2, expected.height)) |row| {
        for (x -| 1..@min(x + 2, expected.width)) |column| {
            if (row == y and column == x) continue;
            if (judge(expected, actual, column, row, tolerance) == .past) return true;
        }
    }
    return false;
}

/// How two drawings of one scene on one GPU differ.
pub const Redraw = struct {
    total: usize,
    /// Pixels where any channel differs at all.
    differing: usize = 0,
    /// How many of those differ by `faint_channel` at most.
    faint: usize = 0,
    /// The largest difference of one channel, and the index of its pixel.
    worst: u8 = 0,
    worst_at: usize = 0,

    /// One pixel in this many may come out different, `most` at most. The worst
    /// measured is 53 of two million.
    const pixels_per_stray = 1024;
    const most = 64;
    /// …by this much at most. The worst measured is 12.
    const channel = 16;
    /// So little a film's history leaves of a difference some frames later.
    const faint_channel = 2;

    pub fn same(self: Redraw) bool {
        return self.worst <= channel and self.differing <= @min(most, self.total / Redraw.pixels_per_stray);
    }

    /// As near as an Apple GPU comes to itself where dense meshes are a few
    /// pixels large: in 4,900 frames of 160x120 drawn both ways up to 58 values
    /// differed, by up to 24, and never one surface from another. A film that
    /// goes on from its last frames (TAA) takes each of them along, onto the
    /// pixels beside it and fainter with every frame: 97 at once, by 2 at most.
    /// For pictures that are the same bytes on every other GPU tried
    /// (`reference_picture.expectExact`).
    pub fn near(self: Redraw) bool {
        return self.worst <= 32 and self.differing - self.faint <= 96 and self.faint <= self.total / 50;
    }

    pub fn format(self: Redraw, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} of {d} pixels differ, {d} of them by {d} at most (worst channel {d}, pixel {d})", .{ self.differing, self.total, self.faint, faint_channel, self.worst, self.worst_at });
    }
};

/// Compare two RGBA8 pictures of the same size that one test drew on one GPU.
///
/// One GPU doesn't draw the same bytes twice either: an Apple M5 drew one scene
/// again with 6 to 53 pixels of a 1080p or 4K frame up to 12 of 255 off
/// (2026-12-13). What it doesn't do is move a whole surface by a step. So this
/// is tighter than `standard`, which would let an effect that should be off tint
/// the picture by eleven.
pub fn compareRedraw(one: []const u8, other: []const u8) Redraw {
    std.debug.assert(one.len == other.len and one.len % 4 == 0);
    var result: Redraw = .{ .total = one.len / 4 };
    for (0..result.total) |index| {
        var worst: u8 = 0;
        for (one[index * 4 ..][0..4], other[index * 4 ..][0..4]) |left, right| worst = @max(worst, absDiff(left, right));
        if (worst == 0) continue;
        result.differing += 1;
        result.faint += @intFromBool(worst <= Redraw.faint_channel);
        if (worst > result.worst) {
            result.worst = worst;
            result.worst_at = index;
        }
    }
    return result;
}

/// `actual` dimmed, with every pixel past the tolerance in red: what a failing
/// picture test writes as `<name>.diff.png`. Both pictures are the same size.
pub fn paint(allocator: std.mem.Allocator, expected: Picture, actual: Picture, tolerance: Tolerance) error{OutOfMemory}![]u8 {
    std.debug.assert(expected.width == actual.width and expected.height == actual.height);
    const out = try allocator.alloc(u8, actual.pixels.len);
    for (0..actual.height) |y| {
        for (0..actual.width) |x| {
            const index = (y * actual.width + x) * 4;
            const grey: u8 = @intCast(@as(u16, actual.at(x, y)[0]) / 4 + 32);
            const colour: [4]u8 = if (judge(expected, actual, x, y, tolerance) != .within) .{ 255, 0, 0, 255 } else .{ grey, grey, grey, 255 };
            out[index..][0..4].* = colour;
        }
    }
    return out;
}

test {
    _ = @import("compare_tests.zig");
}
