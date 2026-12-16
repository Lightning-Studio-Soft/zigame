//! Dependency-free, bounded **Radiance HDR** (`.hdr`, RGBE) codec — what an
//! `Environment`'s HDRI sky is read from (docs/RENDERING.md → "Environment").
//!
//! A Radiance file is a text header, a resolution line and a block of pixels,
//! each a shared-exponent `RGBE` quadruple (Greg Ward, *Real Pixels*, Graphics
//! Gems II):
//!
//! ```
//! #?RADIANCE
//! FORMAT=32-bit_rle_rgbe
//! EXPOSURE=1.0                  (optional; the pixels were multiplied by it)
//!                               (an empty line ends the header)
//! -Y 512 +X 1024                (rows top to bottom, columns left to right)
//! <pixels: flat, old-style RLE or new-style (per-channel) RLE scanlines>
//! ```
//!
//! **A file is untrusted input that becomes memory.** Every number in it is
//! bounded before anything is allocated: the header may not exceed
//! `max_header_bytes`, a side may not exceed `max_width` × `max_height`, a
//! run may not cross the end of its scanline, and a short file is
//! `error.Truncated` rather than a read past the end. `decode` never holds the
//! whole image as floats when it does not have to: `max_output_width` box-
//! filters by a whole factor while the scanlines are read, so an 8K HDRI costs
//! one scanline plus the (small) output.
//!
//! Only the two orientations anyone writes are accepted (`-Y h +X w`, and
//! `+Y h +X w`, which is flipped on the way in); a rotated or mirrored file is
//! `error.UnsupportedOrientation`. `FORMAT=32-bit_rle_xyze` (CIE XYZ instead
//! of RGB) is `error.UnsupportedFormat`.
//!
//! Core tier and browser-clean: bytes in, floats out, no file I/O here.
const std = @import("std");

/// Everything that can be wrong with a file, each named so `zigame check` can
/// say which.
pub const Error = error{
    /// Not a Radiance file at all: the first line is not `#?...`.
    NotRadiance,
    /// `FORMAT=` names something other than RGBE (`32-bit_rle_xyze`, …).
    UnsupportedFormat,
    /// The resolution line is rotated or mirrored (only `-Y h +X w` and
    /// `+Y h +X w` are read).
    UnsupportedOrientation,
    /// The resolution line is not two numbers the format allows (0, not a
    /// number, missing).
    BadResolution,
    /// A side is larger than `max_width` / `max_height`, or the file is
    /// larger than `max_file_bytes`.
    TooLarge,
    /// The file ends before the header, the resolution line or the pixels do.
    Truncated,
    /// A scanline that contradicts itself: a run past the end of its line, a
    /// zero-length literal, a new-style scanline announcing another width.
    Malformed,
    OutOfMemory,
};

/// Widest image accepted, in pixels. An 8K equirect is 8192 wide; this is
/// twice that.
pub const max_width: u32 = 16384;
/// Tallest image accepted, in pixels.
pub const max_height: u32 = 8192;
/// Longest header (every line before the resolution line), in bytes.
pub const max_header_bytes: usize = 64 * 1024;
/// Largest file accepted, in bytes — what a caller should pass as the read
/// limit. A 16384 × 8192 image stored flat is 512 MiB; one stored with RLE
/// (every real file) is a fraction of that.
pub const max_file_bytes: usize = 512 << 20;

/// What the header says, before any pixel is read.
pub const Header = struct {
    width: u32,
    height: u32,
    /// The product of every `EXPOSURE=` line (1 when there is none). The
    /// pixels were MULTIPLIED by it, so `decode` divides it back out.
    exposure: f32 = 1,
    /// Rows are stored bottom to top (`+Y`); `decode` flips them.
    bottom_up: bool = false,
    /// Where the first scanline starts.
    data_offset: usize,
};

/// A decoded image: linear RGB radiance, three `f32` per pixel, rows top to
/// bottom.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []f32,

    /// The pixel at (`x`, `y`), row 0 at the top.
    pub fn at(self: *const Image, x: u32, y: u32) [3]f32 {
        const index = (@as(usize, y) * self.width + x) * 3;
        return .{ self.pixels[index], self.pixels[index + 1], self.pixels[index + 2] };
    }

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

/// How much of the file `decode` keeps.
pub const DecodeOptions = struct {
    /// Box-filter by the smallest whole factor that brings the width down to
    /// at most this (the height shrinks by the same factor). The default keeps
    /// every pixel.
    max_output_width: u32 = max_width,
};

/// True when `bytes` starts like a Radiance file (`#?`). Cheap: the extension
/// is not trusted, the magic is.
pub fn looksLikeHdr(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == '#' and bytes[1] == '?';
}

/// Read the header and the resolution line. Allocates nothing.
pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len > max_file_bytes) return error.TooLarge;
    if (bytes.len < 2) return error.Truncated;
    if (!looksLikeHdr(bytes)) return error.NotRadiance;

    var cursor: usize = 0;
    var exposure: f32 = 1;
    var first = true;
    // Header lines, up to and including the empty line that ends them.
    while (true) {
        if (cursor >= max_header_bytes) return error.Malformed;
        const line = nextLine(bytes, &cursor) orelse return error.Truncated;
        if (first) {
            first = false;
            continue;
        }
        if (line.len == 0) break;
        if (std.mem.startsWith(u8, line, "FORMAT=")) {
            const format = std.mem.trim(u8, line["FORMAT=".len..], " \t");
            if (!std.mem.eql(u8, format, "32-bit_rle_rgbe")) return error.UnsupportedFormat;
        } else if (std.mem.startsWith(u8, line, "EXPOSURE=")) {
            const text = std.mem.trim(u8, line["EXPOSURE=".len..], " \t");
            const value = std.fmt.parseFloat(f32, text) catch return error.Malformed;
            // A zero, negative or non-finite exposure would divide the image
            // into infinities; it is a broken file, not a darker one.
            if (!std.math.isFinite(value) or value <= 0) return error.Malformed;
            exposure *= value;
            if (!std.math.isFinite(exposure) or exposure <= 0) return error.Malformed;
        }
        // Every other line (a comment, SOFTWARE=, GAMMA=, PRIMARIES=, VIEW=)
        // says nothing about how to read the pixels.
    }

    const resolution = nextLine(bytes, &cursor) orelse return error.Truncated;
    var words = std.mem.tokenizeAny(u8, resolution, " \t");
    const first_axis = words.next() orelse return error.BadResolution;
    const first_size = words.next() orelse return error.BadResolution;
    const second_axis = words.next() orelse return error.BadResolution;
    const second_size = words.next() orelse return error.BadResolution;
    if (words.next() != null) return error.BadResolution;

    const bottom_up = if (std.mem.eql(u8, first_axis, "-Y"))
        false
    else if (std.mem.eql(u8, first_axis, "+Y"))
        true
    else if (isAxis(first_axis))
        return error.UnsupportedOrientation
    else
        return error.BadResolution;
    if (!std.mem.eql(u8, second_axis, "+X")) {
        return if (isAxis(second_axis)) error.UnsupportedOrientation else error.BadResolution;
    }
    const height = parseSide(first_size) orelse return error.BadResolution;
    const width = parseSide(second_size) orelse return error.BadResolution;
    if (width > max_width or height > max_height) return error.TooLarge;

    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .exposure = exposure,
        .bottom_up = bottom_up,
        .data_offset = cursor,
    };
}

/// Decode `bytes` into linear RGB. Caller frees with `Image.deinit`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, options: DecodeOptions) Error!Image {
    const header = try parseHeader(bytes);
    const factor: u32 = @max(1, std.math.divCeil(u32, header.width, @max(options.max_output_width, 1)) catch unreachable);
    const out_width = std.math.divCeil(u32, header.width, factor) catch unreachable;
    const out_height = std.math.divCeil(u32, header.height, factor) catch unreachable;

    const pixels = try allocator.alloc(f32, @as(usize, out_width) * out_height * 3);
    errdefer allocator.free(pixels);
    @memset(pixels, 0);
    const scanline = try allocator.alloc(u8, @as(usize, header.width) * 4);
    defer allocator.free(scanline);

    var reader = ScanlineReader{ .bytes = bytes, .cursor = header.data_offset };
    var file_row: u32 = 0;
    while (file_row < header.height) : (file_row += 1) {
        try reader.read(scanline, header.width);
        const row = if (header.bottom_up) header.height - 1 - file_row else file_row;
        const out_row = row / factor;
        for (0..header.width) |column| {
            const rgbe = scanline[column * 4 ..][0..4];
            const rgb = rgbeToFloat(rgbe.*);
            const out_index = (@as(usize, out_row) * out_width + column / factor) * 3;
            pixels[out_index] += rgb[0];
            pixels[out_index + 1] += rgb[1];
            pixels[out_index + 2] += rgb[2];
        }
    }

    // Each output pixel averaged over the block it covers (the last block of
    // a row or column may be narrower), with the exposure divided back out.
    const inverse_exposure = 1.0 / header.exposure;
    for (0..out_height) |out_row| {
        const block_height = @min(factor, header.height - @as(u32, @intCast(out_row)) * factor);
        for (0..out_width) |out_column| {
            const block_width = @min(factor, header.width - @as(u32, @intCast(out_column)) * factor);
            const scale = inverse_exposure / @as(f32, @floatFromInt(block_width * block_height));
            const index = (out_row * out_width + out_column) * 3;
            for (pixels[index..][0..3]) |*channel| channel.* *= scale;
        }
    }
    return .{ .width = out_width, .height = out_height, .pixels = pixels };
}

/// One RGBE quadruple as linear RGB (`stb_image`'s convention: a mantissa of
/// 128 with exponent 129 is exactly 1.0; an exponent of 0 is black).
pub fn rgbeToFloat(rgbe: [4]u8) [3]f32 {
    if (rgbe[3] == 0) return .{ 0, 0, 0 };
    const scale = std.math.ldexp(@as(f32, 1.0), @as(i32, rgbe[3]) - (128 + 8));
    return .{
        @as(f32, @floatFromInt(rgbe[0])) * scale,
        @as(f32, @floatFromInt(rgbe[1])) * scale,
        @as(f32, @floatFromInt(rgbe[2])) * scale,
    };
}

/// Linear RGB as one RGBE quadruple (Ward's `float2rgbe`). Negative and
/// non-finite channels are stored as 0.
pub fn floatToRgbe(rgb: [3]f32) [4]u8 {
    var clean: [3]f32 = undefined;
    for (rgb, 0..) |value, index| clean[index] = if (std.math.isFinite(value) and value > 0) value else 0;
    const brightest = @max(clean[0], @max(clean[1], clean[2]));
    if (brightest < 1e-32) return .{ 0, 0, 0, 0 };
    const parts = std.math.frexp(brightest);
    // `brightest = significand * 2^exponent`, significand in [0.5, 1).
    const scale = parts.significand * 256.0 / brightest;
    const exponent = std.math.clamp(parts.exponent + 128, 1, 255);
    return .{
        @intFromFloat(@min(255.0, clean[0] * scale)),
        @intFromFloat(@min(255.0, clean[1] * scale)),
        @intFromFloat(@min(255.0, clean[2] * scale)),
        @intCast(exponent),
    };
}

/// How `encode` stores its scanlines.
pub const Compression = enum {
    /// Four bytes per pixel, no runs.
    flat,
    /// New-style per-channel run-length encoding (what every real file uses).
    rle,
};

/// Write `width × height` linear RGB pixels (rows top to bottom, three `f32`
/// each) as a Radiance file. The fixtures and the tests use it; the engine
/// itself only reads. Caller owns the returned bytes.
pub fn encode(allocator: std.mem.Allocator, width: u32, height: u32, rgb: []const f32, compression: Compression) Error![]u8 {
    if (width == 0 or height == 0) return error.BadResolution;
    if (width > max_width or height > max_height) return error.TooLarge;
    if (rgb.len != @as(usize, width) * height * 3) return error.BadResolution;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    writer.print("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y {d} +X {d}\n", .{ height, width }) catch return error.OutOfMemory;

    const scanline = try allocator.alloc(u8, @as(usize, width) * 4);
    defer allocator.free(scanline);
    // New-style RLE only exists for widths 8..32767; anything else is flat.
    const use_rle = compression == .rle and width >= 8 and width <= 0x7fff;
    for (0..height) |row| {
        for (0..width) |column| {
            const index = (row * width + column) * 3;
            const rgbe = floatToRgbe(.{ rgb[index], rgb[index + 1], rgb[index + 2] });
            @memcpy(scanline[column * 4 ..][0..4], &rgbe);
        }
        if (!use_rle) {
            writer.writeAll(scanline) catch return error.OutOfMemory;
            continue;
        }
        writer.writeAll(&.{ 2, 2, @intCast(width >> 8), @intCast(width & 0xff) }) catch return error.OutOfMemory;
        for (0..4) |channel| writeChannelRuns(writer, scanline, width, channel) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

// ─── Internals ──────────────────────────────────────────────────────────────

/// The next line (without its `\n`, or a `\r\n`), advancing `cursor`; null
/// when the bytes end first.
fn nextLine(bytes: []const u8, cursor: *usize) ?[]const u8 {
    const start = cursor.*;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse return null;
    cursor.* = end + 1;
    var line = bytes[start..end];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    return line;
}

fn isAxis(word: []const u8) bool {
    const axes = [_][]const u8{ "-Y", "+Y", "-X", "+X" };
    for (axes) |axis| if (std.mem.eql(u8, word, axis)) return true;
    return false;
}

/// A side of the image: a whole number from 1. Wider than `u32` still parses
/// (as the largest `u64`), so a huge side is `TooLarge` rather than a typo.
fn parseSide(text: []const u8) ?u64 {
    const value = std.fmt.parseInt(u64, text, 10) catch |err| switch (err) {
        error.Overflow => return std.math.maxInt(u64),
        error.InvalidCharacter => return null,
    };
    return if (value == 0) null else value;
}

/// Reads scanlines in any of the three encodings, never past `bytes`.
const ScanlineReader = struct {
    bytes: []const u8,
    cursor: usize,

    fn remaining(self: *const ScanlineReader) usize {
        return self.bytes.len - self.cursor;
    }

    fn read(self: *ScanlineReader, out: []u8, width: u32) Error!void {
        // A new-style scanline announces itself with 2, 2 and its own width;
        // only widths 8..32767 can be stored that way.
        if (width >= 8 and width <= 0x7fff and self.remaining() >= 4 and
            self.bytes[self.cursor] == 2 and self.bytes[self.cursor + 1] == 2 and
            (self.bytes[self.cursor + 2] & 0x80) == 0)
        {
            const announced = (@as(u32, self.bytes[self.cursor + 2]) << 8) | self.bytes[self.cursor + 3];
            if (announced != width) return error.Malformed;
            self.cursor += 4;
            return self.readRunLength(out, width);
        }
        return self.readFlat(out, width);
    }

    /// Four channel planes, each a sequence of runs (`> 128`: that many minus
    /// 128 copies of the next byte) and literals (`1..128`: that many bytes).
    fn readRunLength(self: *ScanlineReader, out: []u8, width: u32) Error!void {
        for (0..4) |channel| {
            var column: usize = 0;
            while (column < width) {
                if (self.remaining() < 1) return error.Truncated;
                const code = self.bytes[self.cursor];
                self.cursor += 1;
                if (code > 128) {
                    const count: usize = code - 128;
                    if (column + count > width) return error.Malformed;
                    if (self.remaining() < 1) return error.Truncated;
                    const value = self.bytes[self.cursor];
                    self.cursor += 1;
                    for (0..count) |_| {
                        out[column * 4 + channel] = value;
                        column += 1;
                    }
                } else {
                    const count: usize = code;
                    if (count == 0) return error.Malformed;
                    if (column + count > width) return error.Malformed;
                    if (self.remaining() < count) return error.Truncated;
                    for (self.bytes[self.cursor..][0..count]) |value| {
                        out[column * 4 + channel] = value;
                        column += 1;
                    }
                    self.cursor += count;
                }
            }
        }
    }

    /// Four bytes per pixel, with the old-style run: a pixel of `1, 1, 1, n`
    /// repeats the previous pixel `n << shift` times, and consecutive runs
    /// shift by 8 more.
    fn readFlat(self: *ScanlineReader, out: []u8, width: u32) Error!void {
        var column: usize = 0;
        var shift: u5 = 0;
        while (column < width) {
            if (self.remaining() < 4) return error.Truncated;
            const pixel = self.bytes[self.cursor..][0..4];
            self.cursor += 4;
            if (pixel[0] == 1 and pixel[1] == 1 and pixel[2] == 1) {
                if (column == 0) return error.Malformed;
                if (shift > 16) return error.Malformed;
                const count = @as(usize, pixel[3]) << shift;
                if (column + count > width) return error.Malformed;
                const previous = out[(column - 1) * 4 ..][0..4].*;
                for (0..count) |_| {
                    @memcpy(out[column * 4 ..][0..4], &previous);
                    column += 1;
                }
                shift += 8;
            } else {
                @memcpy(out[column * 4 ..][0..4], pixel);
                column += 1;
                shift = 0;
            }
        }
    }
};

/// One channel of a new-style scanline as runs and literals.
fn writeChannelRuns(writer: *std.Io.Writer, scanline: []const u8, width: u32, channel: usize) std.Io.Writer.Error!void {
    var column: usize = 0;
    while (column < width) {
        // How long the run starting here is.
        var run: usize = 1;
        while (column + run < width and run < 127 and
            scanline[(column + run) * 4 + channel] == scanline[column * 4 + channel]) run += 1;
        if (run >= 3) {
            try writer.writeByte(@intCast(128 + run));
            try writer.writeByte(scanline[column * 4 + channel]);
            column += run;
            continue;
        }
        // A literal up to the next run of three (or 128 bytes).
        var literal: usize = 0;
        while (column + literal < width and literal < 128) {
            const at = column + literal;
            if (at + 2 < width and
                scanline[at * 4 + channel] == scanline[(at + 1) * 4 + channel] and
                scanline[at * 4 + channel] == scanline[(at + 2) * 4 + channel]) break;
            literal += 1;
        }
        if (literal == 0) literal = 1;
        try writer.writeByte(@intCast(literal));
        for (0..literal) |offset| try writer.writeByte(scanline[(column + offset) * 4 + channel]);
        column += literal;
    }
}

test {
    _ = @import("hdr_tests.zig");
}
