//! **Grey PNG at its own depth**: what a height map is (docs/RENDERING.md →
//! "Height maps"). `image/png.zig` answers RGBA8, which drops the low byte of a
//! 16-bit grey; this keeps it. An 8-bit grey is widened (`value * 257`), and
//! the answer says so, because 256 steps show as terraces on a hillside.
//!
//! Made for the largest map the engine takes (8193 x 8193, 134 MB of samples):
//! the pixels are inflated a row at a time, so decoding holds the file, the
//! answer and two rows, never the filtered stream as well.
//!
//! A stranger's file: the chunk walk checks every length against what is left
//! (`png.ChunkIterator`), and a header claiming more pixels than its data could
//! inflate to is refused before anything is allocated.
const std = @import("std");
const png = @import("png.zig");
const flate = std.compress.flate;

pub const Error = png.DecodeError || error{
    /// A colour or a palette picture: no one channel of it is the height.
    NotGray,
};

/// What the header says, before any pixel is read.
pub const Header = struct {
    width: u32,
    height: u32,
    /// 8 or 16 bits a sample.
    bits: u8,
    /// Grey, or grey with an alpha channel nobody reads.
    channels: u8,

    fn bytesPerPixel(self: Header) usize {
        return @as(usize, self.channels) * (self.bits / 8);
    }
};

/// A decoded grey picture: `samples` is `width * height`, rows top to bottom.
pub const Image = struct {
    width: u32,
    height: u32,
    /// The depth the file had: at 8 the samples are its 256 steps, spread out.
    bits: u8,
    samples: []u16,

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
        self.* = undefined;
    }
};

/// Read the header alone. The first 33 bytes of a file are enough.
pub fn header(bytes: []const u8) Error!Header {
    var chunks = try png.ChunkIterator.init(bytes);
    const first = try chunks.next() orelse return error.BadChunk;
    if (!std.mem.eql(u8, &first.kind, "IHDR") or first.data.len != 13) return error.BadChunk;
    const width = std.mem.readInt(u32, first.data[0..4], .big);
    const height = std.mem.readInt(u32, first.data[4..8], .big);
    if (width == 0 or height == 0) return error.BadChunk;
    const bits = first.data[8];
    const channels: u8 = switch (first.data[9]) {
        0 => 1,
        4 => 2,
        else => return error.NotGray,
    };
    if ((bits != 8 and bits != 16) or first.data[12] != 0) return error.Unsupported;
    return .{ .width = width, .height = height, .bits = bits, .channels = channels };
}

/// Decode a grey PNG of at most `max_side` samples a side. `bytes` is the
/// file, and is written over: the pieces of its pixel stream are joined in
/// place, so a map of many small pieces needs no second copy of the file.
pub fn decode(allocator: std.mem.Allocator, bytes: []u8, max_side: u32) Error!Image {
    const head = try header(bytes);
    if (head.width > max_side or head.height > max_side) return error.TooLarge;
    const packed_pixels = try joinPixelStream(bytes);

    const stride = std.math.mul(usize, head.width, head.bytesPerPixel()) catch return error.TooLarge;
    const row_bytes = std.math.add(usize, stride, 1) catch return error.TooLarge;
    const raw_len = std.math.mul(usize, row_bytes, head.height) catch return error.TooLarge;
    if (raw_len / png.max_deflate_ratio > packed_pixels.len) return error.TooLarge;
    const count = std.math.mul(usize, head.width, head.height) catch return error.TooLarge;

    const samples = try allocator.alloc(u16, count);
    errdefer allocator.free(samples);
    const rows = try allocator.alloc(u8, 2 * row_bytes);
    defer allocator.free(rows);
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);

    var input = std.Io.Reader.fixed(packed_pixels);
    var inflate = flate.Decompress.init(&input, .zlib, window);
    var current = rows[0..row_bytes];
    var previous = rows[row_bytes..];
    var above: ?[]const u8 = null;
    for (0..head.height) |row| {
        inflate.reader.readSliceAll(current) catch |err| {
            if (inflate.err) |inner| return inner;
            return err;
        };
        const filter: png.Filter = switch (current[0]) {
            0...4 => |kind| @fromBackingInt(@as(u8, kind)),
            else => return error.BadData,
        };
        png.unfilterRow(filter, head.bytesPerPixel(), current[1..], above);
        takeRow(head, current[1..], samples[row * head.width ..][0..head.width]);
        std.mem.swap([]u8, &current, &previous);
        above = previous[1..];
    }
    return .{ .width = head.width, .height = head.height, .bits = head.bits, .samples = samples };
}

/// Every `IDAT`'s data as one run at the front of `bytes`.
fn joinPixelStream(bytes: []u8) Error![]const u8 {
    var chunks = try png.ChunkIterator.init(bytes);
    var length: usize = 0;
    var ended = false;
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.kind, "IDAT")) {
            // The run written so far ends before this chunk's data begins: each
            // chunk before it held its data and twelve bytes more.
            std.mem.copyForwards(u8, bytes[length..][0..chunk.data.len], chunk.data);
            length += chunk.data.len;
        } else if (std.mem.eql(u8, &chunk.kind, "IEND")) {
            ended = true;
        }
    }
    if (!ended) return error.BadChunk;
    return bytes[0..length];
}

fn takeRow(head: Header, line: []const u8, out: []u16) void {
    const step = head.bytesPerPixel();
    if (head.bits == 16) {
        for (out, 0..) |*sample, index| sample.* = std.mem.readInt(u16, line[index * step ..][0..2], .big);
    } else {
        for (out, 0..) |*sample, index| sample.* = @as(u16, line[index * step]) * 257;
    }
}

/// Encode 16-bit grey samples (rows top to bottom) as a PNG: what a test and a
/// project script write a height map with. Caller owns the bytes.
pub fn encode(allocator: std.mem.Allocator, width: u32, height: u32, samples: []const u16) png.EncodeError![]u8 {
    if (width == 0 or height == 0) return error.InvalidSize;
    if (samples.len != @as(usize, width) * height) return error.InvalidSize;
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var zlib: std.Io.Writer.Allocating = try .initCapacity(allocator, @max(64, samples.len));
    defer zlib.deinit();
    var compress = try flate.Compress.init(&zlib.writer, window, .zlib, .fastest);
    const line = try allocator.alloc(u8, @as(usize, width) * 2 + 1);
    defer allocator.free(line);
    line[0] = @backingInt(png.Filter.up);
    for (0..height) |row| {
        for (samples[row * width ..][0..width], 0..) |sample, index| {
            const up: u16 = if (row > 0) samples[(row - 1) * width + index] else 0;
            line[1 + index * 2] = @as(u8, @truncate(sample >> 8)) -% @as(u8, @truncate(up >> 8));
            line[2 + index * 2] = @as(u8, @truncate(sample)) -% @as(u8, @truncate(up));
        }
        try compress.writer.writeAll(line);
    }
    try compress.finish();

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(&png.signature);
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    try png.writeChunk(&out.writer, "IHDR", &ihdr);
    try png.writeChunk(&out.writer, "IDAT", zlib.written());
    try png.writeChunk(&out.writer, "IEND", &.{});
    return out.toOwnedSlice();
}

test {
    _ = @import("png_gray_tests.zig");
}
