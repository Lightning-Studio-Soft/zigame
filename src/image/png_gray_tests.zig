//! The 16-bit grey decoder: both bytes of a sample kept, an 8-bit picture
//! widened and named as one, the pixel stream in pieces, and what is refused.
const std = @import("std");
const png = @import("png.zig");
const png_gray = @import("png_gray.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const steps = [_]u16{ 0, 1, 255, 256, 257, 32768, 65534, 65535, 4660, 22136, 39612, 57072 };

/// A PNG of `raw` (filter bytes included) under this header.
fn fileOf(width: u32, height: u32, bits: u8, color: u8, raw: []const u8, pieces: usize) ![]u8 {
    var zlib: std.Io.Writer.Allocating = try .initCapacity(allocator, 64);
    defer zlib.deinit();
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var compress = try std.compress.flate.Compress.init(&zlib.writer, window, .zlib, .fastest);
    try compress.writer.writeAll(raw);
    try compress.finish();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(&png.signature);
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, bits, color, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    try png.writeChunk(&out.writer, "IHDR", &ihdr);
    const stream = zlib.written();
    var start: usize = 0;
    while (start < stream.len) {
        const end = @min(stream.len, start + @max(1, (stream.len + pieces - 1) / pieces));
        try png.writeChunk(&out.writer, "IDAT", stream[start..end]);
        start = end;
    }
    try png.writeChunk(&out.writer, "IEND", &.{});
    return out.toOwnedSlice();
}

test "png_gray: a 16-bit grey picture keeps both bytes of every sample" {
    const bytes = try png_gray.encode(allocator, 4, 3, &steps);
    defer allocator.free(bytes);
    // What the RGBA8 decoder makes of the same file: nothing.
    try expectError(error.Unsupported, png.decode(allocator, bytes));
    var picture = try png_gray.decode(allocator, bytes, 4);
    defer picture.deinit(allocator);
    try expectEqual(@as(u32, 4), picture.width);
    try expectEqual(@as(u32, 3), picture.height);
    try expectEqual(@as(u8, 16), picture.bits);
    try std.testing.expectEqualSlices(u16, &steps, picture.samples);
}

test "png_gray: every row filter and a stream in many pieces read the same" {
    // Two samples a row, five rows, one filter each: values worked out by hand
    // from the filters' definitions over a picture of one value.
    const value = [2]u8{ 0x12, 0x34 };
    const raw = [_]u8{
        0, value[0], value[1], value[0], value[1], // none
        1, value[0], value[1], 0, 0, // sub: the second sample repeats the first
        2, 0, 0, 0, 0, // up
        3, value[0] - value[0] / 2, value[1] - value[1] / 2, 0, 0, // average
        4, 0, 0, 0, 0, // paeth
    };
    for ([_]usize{ 1, 3, 100 }) |pieces| {
        const bytes = try fileOf(2, 5, 16, 0, &raw, pieces);
        defer allocator.free(bytes);
        var picture = try png_gray.decode(allocator, bytes, 16);
        defer picture.deinit(allocator);
        for (picture.samples) |sample| try expectEqual(@as(u16, 0x1234), sample);
    }
}

test "png_gray: 8 bits are widened to the whole range and named as 8; alpha is not a height" {
    const gray = try fileOf(3, 1, 8, 0, &.{ 0, 0, 128, 255 }, 1);
    defer allocator.free(gray);
    var picture = try png_gray.decode(allocator, gray, 16);
    defer picture.deinit(allocator);
    try expectEqual(@as(u8, 8), picture.bits);
    try std.testing.expectEqualSlices(u16, &.{ 0, 128 * 257, 65535 }, picture.samples);

    const with_alpha = try fileOf(2, 1, 16, 4, &.{ 0, 1, 2, 255, 255, 3, 4, 0, 0 }, 1);
    defer allocator.free(with_alpha);
    var second = try png_gray.decode(allocator, with_alpha, 16);
    defer second.deinit(allocator);
    try std.testing.expectEqualSlices(u16, &.{ 0x0102, 0x0304 }, second.samples);
}

test "png_gray: a second header, which would say another size, is refused wherever it is" {
    const whole = try png_gray.encode(allocator, 4, 3, &steps);
    defer allocator.free(whole);
    const start = png.signature.len;
    var narrow: [13]u8 = whole[start + 8 ..][0..13].*;
    std.mem.writeInt(u32, narrow[0..4], 2, .big);
    for ([_]usize{ start, start + 25, whole.len - 12 }) |at| {
        var twice: std.Io.Writer.Allocating = .init(allocator);
        defer twice.deinit();
        try twice.writer.writeAll(whole[0..at]);
        try png.writeChunk(&twice.writer, "IHDR", &narrow);
        try twice.writer.writeAll(whole[at..]);
        errdefer std.debug.print("at byte {d}\n", .{at});
        try expectError(error.BadChunk, png_gray.decode(allocator, twice.written(), 16));
    }
}

test "png_gray: a colour picture, a palette, odd depths and a lying header are refused" {
    const raw = [_]u8{ 0, 1, 2, 3 };
    const cases = [_]struct { bits: u8, color: u8, err: anyerror }{
        .{ .bits = 8, .color = 2, .err = error.NotGray },
        .{ .bits = 8, .color = 3, .err = error.NotGray },
        .{ .bits = 16, .color = 6, .err = error.NotGray },
        .{ .bits = 4, .color = 0, .err = error.Unsupported },
    };
    for (cases) |case| {
        const bytes = try fileOf(1, 1, case.bits, case.color, &raw, 1);
        defer allocator.free(bytes);
        try expectError(case.err, png_gray.decode(allocator, bytes, 16));
    }
    // Larger than its data could inflate to, and larger than the caller takes.
    const lying = try fileOf(8000, 8000, 16, 0, &raw, 1);
    defer allocator.free(lying);
    try expectError(error.TooLarge, png_gray.decode(allocator, lying, 8193));
    const wide = try fileOf(40, 1, 8, 0, &@as([41]u8, @splat(0)), 1);
    defer allocator.free(wide);
    try expectError(error.TooLarge, png_gray.decode(allocator, wide, 39));
    // Cut short, and not a PNG at all.
    var short = "not a png".*;
    try expectError(error.NotPng, png_gray.decode(allocator, &short, 16));
    const whole = try png_gray.encode(allocator, 4, 3, &steps);
    defer allocator.free(whole);
    try expectError(error.BadChunk, png_gray.decode(allocator, whole[0 .. whole.len - 12], 16));
}
