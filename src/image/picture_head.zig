//! **What the first bytes of a picture tell**: how large it is, whether the
//! engine reads its kind, and how light its first rows are. For whoever asks a
//! whole project's pictures (`zigame check`), and has no use for their texels.
//!
//! Core tier. A stranger's file: every length is checked against what is there.
const std = @import("std");
const picture = @import("picture.zig");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const span = @import("../util/span.zig");

const flate = std.compress.flate;

/// The bytes that say all of it for a PNG.
pub const png_bytes = 33;
/// As many of a JPEG: a small picture and colour profiles may come first.
pub const jpeg_bytes = 256 * 1024;

pub const Head = struct {
    width: u32,
    height: u32,
    /// Why the engine does not read it, after "x.png is "; "" when it does, as
    /// far as its head says.
    refused: []const u8 = "",
};

/// What `start`, the first bytes of a file, says. Null when that is no picture
/// or ends before it says how large it is.
pub fn of(start: []const u8) ?Head {
    const format = picture.formatOf(start) orelse return null;
    const head: Head = switch (format) {
        .png => blk: {
            // The signature, and then always the header chunk.
            if (start.len < png_bytes or !std.mem.eql(u8, start[12..16], "IHDR")) return null;
            const reads = start[24] == 8 and start[28] == 0 and switch (start[25]) {
                0, 2, 4, 6 => true,
                else => false,
            };
            break :blk .{
                .width = std.mem.readInt(u32, start[16..20], .big),
                .height = std.mem.readInt(u32, start[20..24], .big),
                .refused = if (reads) "" else picture.explain(start, error.Unsupported),
            };
        },
        .jpeg => blk: {
            const info = jpeg.readInfo(start) catch return null;
            break :blk .{ .width = info.width, .height = info.height };
        },
    };
    return if (head.width == 0 or head.height == 0) null else head;
}

/// The widest picture `meanOf` reads a row of.
const most_wide = 32768;

/// The mean red, green and blue, 0 to 255, over those rows of a PNG that are
/// whole in the first bytes of its file. Null for a JPEG, for a PNG the engine
/// does not read, and where not one row is there.
pub fn meanOf(allocator: std.mem.Allocator, start: []const u8) error{OutOfMemory}!?[3]f32 {
    if (picture.formatOf(start) != .png) return null;
    const head = of(start) orelse return null;
    if (head.refused.len > 0 or head.width > most_wide) return null;
    const channels: usize = switch (start[25]) {
        0 => 1,
        2 => 3,
        4 => 2,
        else => 4,
    };
    var packed_rows: std.ArrayList(u8) = .empty;
    defer packed_rows.deinit(allocator);
    var at: usize = png.signature.len;
    while (span.fits(usize, at, 8, start.len)) {
        const long: usize = std.mem.readInt(u32, start[at..][0..4], .big);
        const kind = start[at + 4 ..][0..4];
        const rest = start[at + 8 ..];
        // The last one is cut where the bytes end.
        if (std.mem.eql(u8, kind, "IDAT")) try packed_rows.appendSlice(allocator, rest[0..@min(long, rest.len)]);
        if (std.mem.eql(u8, kind, "IEND") or !span.fits(usize, 0, long, rest.len) or rest.len - long < 4) break;
        at += 12 + long;
    }

    const stride = head.width * channels;
    const memory = try allocator.alloc(u8, stride * 3 + 1 + flate.max_window_len);
    defer allocator.free(memory);
    var line = memory[0..stride];
    var above = memory[stride..][0..stride];
    var input = std.Io.Reader.fixed(packed_rows.items);
    var inflate = flate.Decompress.init(&input, .zlib, memory[stride * 2 ..]);
    var totals: [3]u64 = @splat(0);
    var whole: u64 = 0;
    while (whole < head.height) : (whole += 1) {
        const row = next(&inflate.reader, stride + 1) orelse break;
        if (row[0] > @backingInt(png.Filter.paeth)) return null;
        @memcpy(line, row[1..]);
        png.unfilterRow(@fromBackingInt(@intCast(row[0])), channels, line, if (whole > 0) above else null);
        for (0..head.width) |x| for (&totals, 0..) |*total, channel| {
            total.* += line[x * channels + if (channels < 3) 0 else channel];
        };
        std.mem.swap([]u8, &line, &above);
    }
    if (whole == 0) return null;
    var mean: [3]f32 = undefined;
    for (&mean, totals) |*out, total| out.* = @floatCast(@as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(whole * head.width)));
    return mean;
}

/// The next `count` bytes, or null when there are not as many. What was unpacked
/// before the packed ones ran out counts, though the reader calls that an error.
fn next(reader: *std.Io.Reader, count: usize) ?[]const u8 {
    reader.fill(count) catch if (reader.bufferedLen() < count) return null;
    return reader.take(count) catch null;
}

test {
    _ = @import("picture_head_tests.zig");
}
