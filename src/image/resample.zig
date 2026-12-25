//! **A picture resampled to the pixels it is shown at.**
//!
//! A thumbnail handed to the GPU bigger than its slot is shrunk by the
//! sampler, and the UI's sampler is bilinear with no mipmaps: each drawn
//! pixel reads the two source texels nearest its centre and ignores the rest,
//! so at 128 -> 84 some one-pixel lines land on a sample and shine while their
//! neighbours fall between samples and fade (moiré). A browser prefilters an
//! image it shows smaller; this is that prefilter, done once on the CPU, so
//! the texture is exactly the slot's physical pixels and the sampler copies.
//!
//! Shrinking averages every source pixel by the share of the drawn pixel it
//! covers (an exact box), so no line vanishes and none doubles; enlarging is
//! bilinear. Colour is averaged premultiplied, so a transparent pixel's
//! colour never bleeds into an edge. Pure and allocation-explicit: the core
//! tier, and the editor's thumbnails call it (`editor/thumbnail.zig`).
const std = @import("std");

/// How the answer's colour relates to its alpha.
pub const Alpha = enum {
    /// Colour as it is seen (what a PNG stores).
    straight,
    /// Colour already multiplied by alpha (what dvui's textures take).
    premultiplied,
    /// Four numbers that have nothing to do with each other (a sheet whose
    /// fourth is heat): each averaged by itself.
    apart,
};

/// What `fit` refuses.
pub const Error = error{
    /// A side of zero, in the picture or the slot.
    EmptyImage,
    /// Fewer bytes than `width * height * 4`.
    ShortImage,
} || std.mem.Allocator.Error;

/// The size a `source_width` x `source_height` picture is drawn at inside a
/// `width` x `height` slot: aspect kept, as big as fits, never under 1 x 1.
pub fn fittedSize(source_width: u32, source_height: u32, width: u32, height: u32) struct { width: u32, height: u32 } {
    const scale = @min(
        @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(@max(1, source_width))),
        @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(@max(1, source_height))),
    );
    const drawn_width: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(source_width)) * scale));
    const drawn_height: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(source_height)) * scale));
    return .{ .width = std.math.clamp(drawn_width, 1, width), .height = std.math.clamp(drawn_height, 1, height) };
}

/// `source` (RGBA8, straight alpha, `source_width` x `source_height`, row by
/// row) fitted inside a `width` x `height` slot: aspect kept, centred on whole
/// pixels, the rest transparent. Answers `width * height * 4` bytes in the
/// `output` alpha form; the caller frees them with `allocator`.
pub fn fit(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_width: u32,
    source_height: u32,
    width: u32,
    height: u32,
    output: Alpha,
) Error![]u8 {
    return into(allocator, source, source_width, source_height, width, height, .fitted, output);
}

/// `source` made exactly `width` x `height`, its shape given up; the rest as
/// `fit`.
pub fn stretch(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_width: u32,
    source_height: u32,
    width: u32,
    height: u32,
    output: Alpha,
) Error![]u8 {
    return into(allocator, source, source_width, source_height, width, height, .whole, output);
}

fn into(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_width: u32,
    source_height: u32,
    width: u32,
    height: u32,
    covers: enum { fitted, whole },
    output: Alpha,
) Error![]u8 {
    if (source_width == 0 or source_height == 0 or width == 0 or height == 0) return error.EmptyImage;
    if (source.len / 4 / source_width < source_height) return error.ShortImage;

    const size = fittedSize(source_width, source_height, width, height);
    const drawn: @TypeOf(size) = if (covers == .fitted) size else .{ .width = width, .height = height };
    const left = (width - drawn.width) / 2;
    const top = (height - drawn.height) / 2;

    const columns = try Taps.init(allocator, source_width, drawn.width);
    defer columns.deinit(allocator);
    const rows = try Taps.init(allocator, source_height, drawn.height);
    defer rows.deinit(allocator);

    // Pass 1: every source row resampled across, premultiplied.
    const across = try allocator.alloc([4]f32, @as(usize, source_height) * drawn.width);
    defer allocator.free(across);
    for (0..source_height) |row| {
        const line = source[row * source_width * 4 ..][0 .. source_width * 4];
        for (0..drawn.width) |column| {
            var sum: [4]f32 = @splat(0);
            const first = columns.first[column];
            for (columns.weights(column), 0..) |weight, offset| {
                const pixel = line[(first + offset) * 4 ..][0..4];
                const alpha = @as(f32, @floatFromInt(pixel[3])) / 255.0;
                const share = if (output == .apart) weight else weight * alpha;
                inline for (0..3) |lane| sum[lane] += share * @as(f32, @floatFromInt(pixel[lane])) / 255.0;
                sum[3] += weight * alpha;
            }
            across[row * drawn.width + column] = sum;
        }
    }

    // Pass 2: down every column, into the slot.
    const out = try allocator.alloc(u8, @as(usize, width) * height * 4);
    @memset(out, 0);
    for (0..drawn.height) |row| {
        const first = rows.first[row];
        for (0..drawn.width) |column| {
            var sum: [4]f32 = @splat(0);
            for (rows.weights(row), 0..) |weight, offset| {
                const value = across[(first + offset) * drawn.width + column];
                inline for (0..4) |lane| sum[lane] += weight * value[lane];
            }
            const target = ((top + row) * width + left + column) * 4;
            const alpha = std.math.clamp(sum[3], 0, 1);
            out[target + 3] = toByte(alpha);
            inline for (0..3) |lane| {
                const colour = switch (output) {
                    .premultiplied => @min(sum[lane], alpha),
                    .apart => sum[lane],
                    .straight => if (alpha > 0) sum[lane] / alpha else 0,
                };
                out[target + lane] = toByte(colour);
            }
        }
    }
    return out;
}

fn toByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255.0));
}

/// For each drawn index along one axis, the run of source indices it reads
/// and their weights (summing to 1).
const Taps = struct {
    first: []u32,
    count: []u32,
    /// `stride` weights per drawn index, the first `count[index]` used.
    weight: []f32,
    stride: usize,

    fn init(allocator: std.mem.Allocator, source_len: u32, drawn_len: u32) std.mem.Allocator.Error!Taps {
        const ratio = @as(f64, @floatFromInt(source_len)) / @as(f64, @floatFromInt(drawn_len));
        // a box `ratio` wide touches at most ceil(ratio) + 1 source pixels
        const stride: usize = if (ratio > 1) @as(usize, @intFromFloat(@ceil(ratio))) + 1 else 2;
        const first = try allocator.alloc(u32, drawn_len);
        errdefer allocator.free(first);
        const count = try allocator.alloc(u32, drawn_len);
        errdefer allocator.free(count);
        const weight = try allocator.alloc(f32, drawn_len * stride);
        errdefer allocator.free(weight);
        @memset(weight, 0);
        const taps: Taps = .{ .first = first, .count = count, .weight = weight, .stride = stride };
        const last: i64 = @as(i64, source_len) - 1;

        for (0..drawn_len) |index| {
            const row = weight[index * stride ..][0..stride];
            const drawn: f64 = @floatFromInt(index);
            if (ratio > 1) {
                // shrinking: the exact box [index, index + 1) * ratio
                const from = drawn * ratio;
                const to = @min((drawn + 1) * ratio, @as(f64, @floatFromInt(source_len)));
                const start: u32 = @intFromFloat(@floor(from));
                var taken: u32 = 0;
                var pixel = start;
                while (pixel < source_len and @as(f64, @floatFromInt(pixel)) < to) : (pixel += 1) {
                    const covered = @min(to, @as(f64, @floatFromInt(pixel + 1))) - @max(from, @as(f64, @floatFromInt(pixel)));
                    row[taken] = @floatCast(covered / ratio);
                    taken += 1;
                }
                first[index] = start;
                count[index] = taken;
            } else {
                // enlarging (or the same size): bilinear between the two
                // source pixels around the drawn pixel's centre
                const centre = (drawn + 0.5) * ratio - 0.5;
                const below: i64 = @intFromFloat(@floor(centre));
                const share: f32 = @floatCast(centre - @floor(centre));
                if (below < 0) {
                    first[index] = 0;
                    count[index] = 1;
                    row[0] = 1;
                } else if (below >= last) {
                    first[index] = @intCast(last);
                    count[index] = 1;
                    row[0] = 1;
                } else {
                    first[index] = @intCast(below);
                    count[index] = 2;
                    row[0] = 1 - share;
                    row[1] = share;
                }
            }
        }
        return taps;
    }

    fn deinit(self: Taps, allocator: std.mem.Allocator) void {
        allocator.free(self.first);
        allocator.free(self.count);
        allocator.free(self.weight);
    }

    fn weights(self: Taps, index: usize) []const f32 {
        return self.weight[index * self.stride ..][0..self.count[index]];
    }
};

test {
    _ = @import("resample_tests.zig");
}
