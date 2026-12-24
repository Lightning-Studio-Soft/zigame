//! **Pictures the agent saw, small enough to keep**.
//! A tool result's picture arrives as a PNG
//! file's bytes (`agent.api.Event.tool_result.image`); the transcript shows
//! it as a thumbnail and the document sheet shows it whole.
//!
//! Decoded with the engine's own decoders (`image/picture.zig`, fuzzed), never
//! a C one: a PNG the agent read may be a stranger's file. The thumbnail is
//! box-filtered down to `max_thumbnail_side`, so a long turn's screenshots
//! cost a few hundred kilobytes each and a 2:1 draw samples whole texels.
const std = @import("std");
const picture_codec = @import("../image/picture.zig");
const mip_chain = @import("../assets/mip_chain.zig");

/// Longest side of a transcript thumbnail, in pixels.
pub const max_thumbnail_side: u32 = 640;
/// Largest picture file the chat decodes.
pub const max_png_bytes: usize = 32 * 1024 * 1024;

/// Pixels, rows top to bottom, straight (not premultiplied) RGBA8.
pub const Picture = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    /// Free the pixels (with the allocator that made them).
    pub fn deinit(self: *Picture, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
        self.* = undefined;
    }
};

/// Decode a PNG's or a JPEG's bytes. Fails on anything else, and on a picture
/// the decoder refuses (an interlaced PNG, a CMYK JPEG, too large). One longer
/// on a side than a texture may be comes back halved until it fits.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Picture {
    if (bytes.len > max_png_bytes) return error.TooLarge;
    const image = try picture_codec.decode(allocator, bytes);
    if (image.width == 0 or image.height == 0) {
        allocator.free(image.rgba);
        return error.Empty;
    }
    const chain = try mip_chain.build(allocator, image.rgba, image.width, image.height, .srgb, false);
    defer allocator.free(chain.slots);
    const drawn = chain.slots[0];
    return .{ .width = drawn.width, .height = drawn.height, .rgba = drawn.rgba };
}

/// The size `width` × `height` shrinks to with its longer side at most
/// `max_side`, keeping the aspect ratio (never grown, never below 1).
pub fn fittedSize(width: u32, height: u32, max_side: u32) struct { width: u32, height: u32 } {
    const longer = @max(width, height);
    if (longer <= max_side or longer == 0) return .{ .width = width, .height = height };
    const ratio = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(longer));
    return .{
        .width = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(width)) * ratio)))),
        .height = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(height)) * ratio)))),
    };
}

/// A copy of `picture` no larger than `max_side` on its longer side. Each
/// pixel is the alpha-weighted mean of the source pixels it covers (a box
/// filter), so stripes average to grey instead of aliasing. A picture already
/// small enough is copied as it is. Caller frees with `Picture.deinit`.
pub fn thumbnail(allocator: std.mem.Allocator, picture: Picture, max_side: u32) !Picture {
    const size = fittedSize(picture.width, picture.height, max_side);
    const out = try allocator.alloc(u8, @as(usize, size.width) * size.height * 4);
    errdefer allocator.free(out);
    if (size.width == picture.width and size.height == picture.height) {
        @memcpy(out, picture.rgba[0..out.len]);
        return .{ .width = size.width, .height = size.height, .rgba = out };
    }
    const source_width: usize = picture.width;
    const source_height: usize = picture.height;
    for (0..size.height) |row| {
        const top = row * source_height / size.height;
        const bottom = @max(top + 1, (row + 1) * source_height / size.height);
        for (0..size.width) |column| {
            const left = column * source_width / size.width;
            const right = @max(left + 1, (column + 1) * source_width / size.width);
            var sums: [3]u64 = @splat(0);
            var alpha: u64 = 0;
            var covered: u64 = 0;
            for (top..bottom) |source_row| {
                const line = picture.rgba[source_row * source_width * 4 ..][0 .. source_width * 4];
                for (left..right) |source_column| {
                    const pixel = line[source_column * 4 ..][0..4];
                    const weight: u64 = pixel[3];
                    sums[0] += @as(u64, pixel[0]) * weight;
                    sums[1] += @as(u64, pixel[1]) * weight;
                    sums[2] += @as(u64, pixel[2]) * weight;
                    alpha += weight;
                    covered += 1;
                }
            }
            const at = (row * size.width + column) * 4;
            for (0..3) |channel| {
                out[at + channel] = if (alpha == 0) 0 else @intCast((sums[channel] + alpha / 2) / alpha);
            }
            out[at + 3] = @intCast((alpha + covered / 2) / covered);
        }
    }
    return .{ .width = size.width, .height = size.height, .rgba = out };
}

test {
    _ = @import("chat_images_tests.zig");
}
