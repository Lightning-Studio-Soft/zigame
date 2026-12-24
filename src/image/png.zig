//! Dependency-free PNG codec for the engine's screenshots: 8-bit RGBA, one IDAT,
//! zlib via `std.compress.flate`, CRC-32 via `std.hash.Crc32`. The decoder is the
//! encoder's mirror (8-bit gray / gray+alpha / RGB / RGBA, non-interlaced, every
//! filter type), enough to verify screenshots in tests and to load them back.
//!
//! Layout of a file we write (PNG 1.2, ISO/IEC 15948):
//!   signature · IHDR(13) · IDAT(zlib(filter byte + row, per row)) · IEND
const std = @import("std");
const flate = std.compress.flate;
const span = @import("../util/span.zig");

/// The eight-byte file signature.
pub const signature = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// Per-row filter (PNG 1.2 §6). `paeth` is the usual best trade-off for renders.
pub const Filter = enum(u8) {
    none = 0,
    sub = 1,
    up = 2,
    average = 3,
    paeth = 4,
};

pub const EncodeOptions = struct {
    filter: Filter = .paeth,
    /// Deflate effort; `.default` (level 6) unless the caller trades size for speed.
    compression: flate.Compress.Options = .default,
};

pub const EncodeError = error{ InvalidSize, OutOfMemory, WriteFailed };

/// A decoded image; `rgba` is `width * height * 4` bytes, rows top to bottom.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
        self.* = undefined;
    }
};

/// Encode tightly packed RGBA8 pixels (rows top to bottom) into a PNG file image.
/// Caller owns the returned bytes.
pub fn encodeRgba(allocator: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) EncodeError![]u8 {
    return encodeRgbaOptions(allocator, width, height, rgba, .{});
}

/// `encodeRgba` with an explicit filter and compression level.
pub fn encodeRgbaOptions(allocator: std.mem.Allocator, width: u32, height: u32, rgba: []const u8, options: EncodeOptions) EncodeError![]u8 {
    if (width == 0 or height == 0) return error.InvalidSize;
    const stride = @as(usize, width) * 4;
    if (rgba.len != stride * height) return error.InvalidSize;

    // zlib stream of the filtered scanlines.
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var zlib: std.Io.Writer.Allocating = try .initCapacity(allocator, @max(64, rgba.len / 4));
    defer zlib.deinit();
    var compress = try flate.Compress.init(&zlib.writer, window, .zlib, options.compression);

    const filtered = try allocator.alloc(u8, stride);
    defer allocator.free(filtered);
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const line = rgba[row * stride ..][0..stride];
        const above: ?[]const u8 = if (row == 0) null else rgba[(row - 1) * stride ..][0..stride];
        filterRow(options.filter, 4, line, above, filtered);
        try compress.writer.writeByte(@backingInt(options.filter));
        try compress.writer.writeAll(filtered);
    }
    try compress.finish();

    // The file.
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(&signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: RGBA
    ihdr[10] = 0; // compression: deflate
    ihdr[11] = 0; // filter method: adaptive
    ihdr[12] = 0; // no interlace
    try writeChunk(&out.writer, "IHDR", &ihdr);
    try writeChunk(&out.writer, "IDAT", zlib.written());
    try writeChunk(&out.writer, "IEND", &.{});
    return out.toOwnedSlice();
}

/// One chunk with its length and CRC, for a writer of another kind of PNG
/// (`png_gray.zig`).
pub fn writeChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) error{WriteFailed}!void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

/// Apply `filter` to one scanline (`bpp` bytes per pixel) into `out`.
///
/// A block of `block` bytes at a time: no byte's filter depends on another's
/// result, and a test build runs unoptimized, where a call per byte made the
/// encoder's filtering a quarter of a second for a 2450x1505 picture.
fn filterRow(filter: Filter, bpp: usize, line: []const u8, above: ?[]const u8, out: []u8) void {
    switch (filter) {
        inline else => |kind| filterRowWith(kind, bpp, line, above, out),
    }
}

const block = 32;
const Block = @Vector(block, u8);

fn filterRowWith(comptime filter: Filter, bpp: usize, line: []const u8, above: ?[]const u8, out: []u8) void {
    // The first pixel has no left neighbour: 0, and so has its up-left one.
    const lead = @min(bpp, line.len);
    for (0..lead) |index| {
        const up: u8 = if (above) |prev| prev[index] else 0;
        out[index] = line[index] -% predict(filter, 0, up, 0);
    }
    var index = lead;
    while (index + block <= line.len) : (index += block) {
        const left: Block = line[index - bpp ..][0..block].*;
        const up: Block = if (above) |prev| prev[index..][0..block].* else @splat(0);
        const up_left: Block = if (above) |prev| prev[index - bpp ..][0..block].* else @splat(0);
        const current: Block = line[index..][0..block].*;
        out[index..][0..block].* = current -% predictBlock(block, filter, left, up, up_left);
    }
    while (index < line.len) : (index += 1) {
        const up: u8 = if (above) |prev| prev[index] else 0;
        const up_left: u8 = if (above) |prev| prev[index - bpp] else 0;
        out[index] = line[index] -% predict(filter, line[index - bpp], up, up_left);
    }
}

inline fn predict(filter: Filter, left: u8, up: u8, up_left: u8) u8 {
    return predictBlock(1, filter, .{left}, .{up}, .{up_left})[0];
}

/// What `filter` predicts for `count` bytes from their left, up and up-left
/// neighbours (PNG 1.2 §6.6 for paeth, with its tie order: left, up, up-left).
inline fn predictBlock(comptime count: usize, filter: Filter, left: @Vector(count, u8), up: @Vector(count, u8), up_left: @Vector(count, u8)) @Vector(count, u8) {
    const Wide = @Vector(count, i16);
    switch (filter) {
        .none => return @splat(0),
        .sub => return left,
        .up => return up,
        .average => {
            // Unsigned lanes: the pinned Zig's LLVM backend turns a Debug
            // `@intCast` from signed 16-bit lanes to unsigned bytes into a
            // `trunc nsw`, which x86 lowers to a signed saturating pack, so a
            // mean of 150 came out 127 (png_tests's per-byte comparisons).
            const sum = @as(@Vector(count, u16), left) + @as(@Vector(count, u16), up);
            return @intCast(sum >> @splat(1));
        },
        .paeth => {
            const wide_left: Wide = left;
            const wide_up: Wide = up;
            const wide_up_left: Wide = up_left;
            const estimate = wide_left + wide_up - wide_up_left;
            const to_left = @abs(estimate - wide_left);
            const to_up = @abs(estimate - wide_up);
            const to_up_left = @abs(estimate - wide_up_left);
            const up_or_up_left = @select(u8, to_up <= to_up_left, up, up_left);
            return @select(u8, to_left <= @min(to_up, to_up_left), left, up_or_up_left);
        },
    }
}

/// The most decoded bytes one image may need, for either buffer (the filtered
/// scanlines or the RGBA output). A screenshot of a 16k × 16k display is 1 GiB;
/// anything past this is a hostile or broken IHDR, not a picture.
pub const max_pixel_bytes: usize = 2 << 30;

/// Deflate's ceiling: no stream inflates to more than 1032 bytes per byte (a
/// 258-byte match costs at least two bits). An IHDR claiming more filtered
/// bytes than `1032 x` the IDAT is lying, and is refused before its buffer is
/// allocated — an 86-byte file used to claim 34 MB this way (found by the fuzz
/// harness, docs/TESTING.md -> "Fuzzing").
pub const max_deflate_ratio: usize = 1032;

pub const DecodeError = error{
    NotPng,
    /// Truncated or mis-sized chunk, IHDR/IEND missing, or a second IHDR.
    BadChunk,
    BadCrc,
    /// The IHDR's dimensions need more memory than `max_pixel_bytes` (or than
    /// a `usize` can even count), or more pixels than the compressed data
    /// could possibly hold (`max_deflate_ratio`).
    TooLarge,
    /// Bit depth, colour type or interlacing this decoder does not handle.
    Unsupported,
    /// The pixel stream uses an unknown filter.
    BadData,
    OutOfMemory,
    ReadFailed,
    EndOfStream,
} || flate.Decompress.Error;

/// One chunk as `ChunkIterator` walks them.
pub const Chunk = struct {
    kind: [4]u8,
    data: []const u8,
};

/// Iterate the chunks of a PNG file image, verifying each CRC, and that the
/// header is the first of them and no other is one. A file with a second would
/// be of two sizes: the one whoever read its start made room for, and the one
/// that came.
pub const ChunkIterator = struct {
    bytes: []const u8,
    pos: usize,

    pub fn init(bytes: []const u8) DecodeError!ChunkIterator {
        if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], &signature)) return error.NotPng;
        return .{ .bytes = bytes, .pos = signature.len };
    }

    /// The next chunk, or null after IEND / at the end of the bytes.
    pub fn next(self: *ChunkIterator) DecodeError!?Chunk {
        if (self.pos >= self.bytes.len) return null;
        if (self.pos + 8 > self.bytes.len) return error.BadChunk;
        const len: usize = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .big);
        const kind = self.bytes[self.pos + 4 ..][0..4];
        // The length (plus the 4-byte CRC) against what is LEFT of the file,
        // never `pos + 12 + len`: on wasm32 that sum wraps for a length near
        // 4 GiB and the check passed (`png_wasm32_tests.zig`).
        if (!span.fits(usize, self.pos, 12, self.bytes.len) or !span.fits(usize, self.pos + 12, len, self.bytes.len)) return error.BadChunk;
        const is_header = std.mem.eql(u8, kind, "IHDR");
        if (is_header != (self.pos == signature.len) or (is_header and len != header_length)) return error.BadChunk;
        const data = self.bytes[self.pos + 8 ..][0..len];
        const expected = std.mem.readInt(u32, self.bytes[self.pos + 8 + len ..][0..4], .big);
        var crc = std.hash.Crc32.init();
        crc.update(kind);
        crc.update(data);
        if (crc.final() != expected) return error.BadCrc;
        self.pos += 12 + len;
        if (std.mem.eql(u8, kind, "IEND")) self.pos = self.bytes.len;
        return .{ .kind = kind.*, .data = data };
    }
};

/// What a file's header chunk says of its picture.
pub const Header = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
};

const header_length = 13;

/// The start of a file that holds its header.
pub const header_bytes = signature.len + 12 + header_length;

/// What the first `header_bytes` of a file say. `decode` goes by the same.
pub fn readHeader(start: []const u8) DecodeError!Header {
    var chunks = try ChunkIterator.init(start);
    const chunk = try chunks.next() orelse return error.BadChunk;
    const header = Header{
        .width = std.mem.readInt(u32, chunk.data[0..4], .big),
        .height = std.mem.readInt(u32, chunk.data[4..8], .big),
        .bit_depth = chunk.data[8],
        .color_type = chunk.data[9],
        .interlace = chunk.data[12],
    };
    return if (header.width == 0 or header.height == 0) error.BadChunk else header;
}

/// Decode a PNG file image into RGBA8. Caller owns the result (`Image.deinit`).
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Image {
    const header = try readHeader(bytes);
    const width = header.width;
    const height = header.height;
    var chunks = try ChunkIterator.init(bytes);
    var seen_iend = false;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);

    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.kind, "IDAT")) {
            try idat.appendSlice(allocator, chunk.data);
        } else if (std.mem.eql(u8, &chunk.kind, "IEND")) {
            seen_iend = true;
        }
    }
    if (!seen_iend) return error.BadChunk;
    if (header.bit_depth != 8 or header.interlace != 0) return error.Unsupported;
    const channels: usize = switch (header.color_type) {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.Unsupported,
    };

    // Checked: `width` and `height` are `u32` straight out of a hostile IHDR,
    // so `(width * channels + 1) * height` reaches 7e19 — past a 64-bit
    // `usize`, and past a 32-bit one (wasm32, the browser-clean tier) with room
    // to spare. An overflow here wrapped into a small allocation the row loop
    // then walked off the end of.
    const stride = std.math.mul(usize, width, channels) catch return error.TooLarge;
    const row_bytes = std.math.add(usize, stride, 1) catch return error.TooLarge;
    const raw_len = std.math.mul(usize, row_bytes, height) catch return error.TooLarge;
    if (raw_len > max_pixel_bytes) return error.TooLarge;
    if (raw_len / max_deflate_ratio > idat.items.len) return error.TooLarge;
    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);
    {
        var input = std.Io.Reader.fixed(idat.items);
        const window = try allocator.alloc(u8, flate.max_window_len);
        defer allocator.free(window);
        var inflate = flate.Decompress.init(&input, .zlib, window);
        inflate.reader.readSliceAll(raw) catch |err| {
            if (inflate.err) |inner| return inner;
            return err;
        };
    }

    const row_out = std.math.mul(usize, width, 4) catch return error.TooLarge;
    const rgba_len = std.math.mul(usize, row_out, height) catch return error.TooLarge;
    if (rgba_len > max_pixel_bytes) return error.TooLarge;
    const rgba = try allocator.alloc(u8, rgba_len);
    errdefer allocator.free(rgba);
    var above: ?[]const u8 = null;
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const filter: Filter = switch (raw[row * (stride + 1)]) {
            0 => .none,
            1 => .sub,
            2 => .up,
            3 => .average,
            4 => .paeth,
            else => return error.BadData,
        };
        const line = raw[row * (stride + 1) + 1 ..][0..stride];
        unfilterRow(filter, channels, line, above);
        expandRow(channels, line, rgba[row * row_out ..][0..row_out]);
        above = line;
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// Reverse `filter` in place on one scanline of `bpp` (1 to 4) bytes per pixel.
///
/// A pixel at a time, or a block for `up`: each pixel needs its left
/// neighbour's result. A test build runs unoptimized, where a call per byte
/// made this 0.3 s of every 2450x1505 reference picture a test compared with.
pub fn unfilterRow(filter: Filter, bpp: usize, line: []u8, above: ?[]const u8) void {
    switch (filter) {
        .none => {},
        .up => if (above) |prev| {
            var index: usize = 0;
            while (index + block <= line.len) : (index += block) {
                const current: Block = line[index..][0..block].*;
                const up: Block = prev[index..][0..block].*;
                line[index..][0..block].* = current +% up;
            }
            while (index < line.len) : (index += 1) line[index] +%= prev[index];
        },
        inline .sub, .average, .paeth => |kind| switch (bpp) {
            inline 1, 2, 3, 4 => |width| unfilterPixels(width, kind, line, above),
            else => unreachable, // `decode` reads 1 to 4 channels of 8 bits
        },
    }
}

fn unfilterPixels(comptime bpp: usize, comptime filter: Filter, line: []u8, above: ?[]const u8) void {
    const Pixel = @Vector(bpp, u8);
    var left: Pixel = @splat(0);
    var up_left: Pixel = @splat(0);
    var index: usize = 0;
    while (index + bpp <= line.len) : (index += bpp) {
        const up: Pixel = if (above) |prev| prev[index..][0..bpp].* else @splat(0);
        const current: Pixel = line[index..][0..bpp].*;
        const value = current +% predictBlock(bpp, filter, left, up, up_left);
        line[index..][0..bpp].* = value;
        left = value;
        up_left = up;
    }
}

fn expandRow(channels: usize, line: []const u8, out: []u8) void {
    if (channels == 4) return @memcpy(out, line);
    const pixels = out.len / 4;
    for (0..pixels) |index| {
        const src = line[index * channels ..][0..channels];
        const dst = out[index * 4 ..][0..4];
        switch (channels) {
            1 => dst.* = .{ src[0], src[0], src[0], 255 },
            2 => dst.* = .{ src[0], src[0], src[0], src[1] },
            3 => dst.* = .{ src[0], src[1], src[2], 255 },
            else => dst.* = .{ src[0], src[1], src[2], src[3] },
        }
    }
}

test {
    _ = @import("png_tests.zig");
    _ = @import("png_wasm32_tests.zig");
}
