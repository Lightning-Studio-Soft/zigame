const std = @import("std");
const png = @import("png.zig");
const png_fixture = @import("png_fixture.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const pixels_2x2 = [_]u8{
    255, 0, 0,   255, 0,   255, 0,   255,
    0,   0, 255, 255, 255, 255, 255, 128,
};

test "encode 2x2 RGBA and decode it back" {
    const allocator = std.testing.allocator;
    const bytes = try png.encodeRgba(allocator, 2, 2, &pixels_2x2);
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 2), image.width);
    try expectEqual(@as(u32, 2), image.height);
    try expectEqualSlices(u8, &pixels_2x2, image.rgba);
}

test "a picture that is stored, for the tests, is read as the one that is compressed" {
    const allocator = std.testing.allocator;
    var pixels: [200 * 190 * 4]u8 = undefined; // more than one block of a stream holds
    var random = std.Random.DefaultPrng.init(1);
    random.random().bytes(&pixels);
    const bytes = try png_fixture.encodeStored(allocator, 200, 190, &pixels);
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual([2]u32{ 200, 190 }, [2]u32{ image.width, image.height });
    try expectEqualSlices(u8, &pixels, image.rgba);
}

test "the file has the signature, IHDR, IDAT, IEND in order with valid CRCs" {
    const allocator = std.testing.allocator;
    const bytes = try png.encodeRgba(allocator, 2, 2, &pixels_2x2);
    defer allocator.free(bytes);
    try expectEqualSlices(u8, &png.signature, bytes[0..8]);

    var chunks = try png.ChunkIterator.init(bytes);
    const ihdr = (try chunks.next()).?;
    try expectEqualSlices(u8, "IHDR", &ihdr.kind);
    try expectEqual(@as(usize, 13), ihdr.data.len);
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, ihdr.data[0..4], .big));
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, ihdr.data[4..8], .big));
    try expectEqual(@as(u8, 8), ihdr.data[8]);
    try expectEqual(@as(u8, 6), ihdr.data[9]);
    const idat = (try chunks.next()).?;
    try expectEqualSlices(u8, "IDAT", &idat.kind);
    // zlib header: CMF 0x78, and the FCHECK bits make the pair a multiple of 31.
    try expectEqual(@as(u8, 0x78), idat.data[0]);
    try expectEqual(@as(u16, 0), (@as(u16, idat.data[0]) * 256 + idat.data[1]) % 31);
    const iend = (try chunks.next()).?;
    try expectEqualSlices(u8, "IEND", &iend.kind);
    try expectEqual(@as(usize, 0), iend.data.len);
    try expect((try chunks.next()) == null);
}

test "a corrupted byte is caught by the chunk CRC" {
    const allocator = std.testing.allocator;
    const bytes = try png.encodeRgba(allocator, 2, 2, &pixels_2x2);
    defer allocator.free(bytes);
    bytes[8 + 8 + 2] ^= 0x01; // inside IHDR data
    try std.testing.expectError(error.BadCrc, png.decode(allocator, bytes));
}

test "not a PNG and truncated files are rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.NotPng, png.decode(allocator, "hello"));
    const bytes = try png.encodeRgba(allocator, 2, 2, &pixels_2x2);
    defer allocator.free(bytes);
    try std.testing.expectError(error.BadChunk, png.decode(allocator, bytes[0 .. bytes.len - 6]));
}

test "every filter type round-trips a gradient" {
    const allocator = std.testing.allocator;
    const width: u32 = 7;
    const height: u32 = 5;
    var pixels: [width * height * 4]u8 = undefined;
    for (0..height) |row| {
        for (0..width) |col| {
            const base = (row * width + col) * 4;
            pixels[base] = @intCast(col * 36);
            pixels[base + 1] = @intCast(row * 60);
            pixels[base + 2] = @intCast((col * row * 7) % 256);
            pixels[base + 3] = 255;
        }
    }
    inline for (.{ .none, .sub, .up, .average, .paeth }) |filter| {
        const bytes = try png.encodeRgbaOptions(allocator, width, height, &pixels, .{ .filter = filter });
        defer allocator.free(bytes);
        var image = try png.decode(allocator, bytes);
        defer image.deinit(allocator);
        try expectEqualSlices(u8, &pixels, image.rgba);
    }
}

test "encode rejects a mismatched pixel buffer" {
    try std.testing.expectError(error.InvalidSize, png.encodeRgba(std.testing.allocator, 2, 2, pixels_2x2[0..8]));
    try std.testing.expectError(error.InvalidSize, png.encodeRgba(std.testing.allocator, 0, 2, &.{}));
}

test "a larger flat image compresses well below its raw size" {
    const allocator = std.testing.allocator;
    const width: u32 = 320;
    const height: u32 = 200;
    const pixels = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0x40);
    const bytes = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(bytes);
    try expect(bytes.len < pixels.len / 20);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqualSlices(u8, pixels, image.rgba);
}

/// Append one PNG chunk (length, kind, data, CRC over kind+data) to `out`.
fn appendChunk(out: *std.ArrayList(u8), allocator: std.mem.Allocator, kind: *const [4]u8, data: []const u8) !void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(data.len), .big);
    try out.appendSlice(allocator, &header);
    try out.appendSlice(allocator, kind);
    try out.appendSlice(allocator, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, crc.final(), .big);
    try out.appendSlice(allocator, &trailer);
}

/// A structurally valid PNG (signature, IHDR with a real CRC, an empty IDAT and
/// IEND) whose IHDR claims `width` x `height`. Caller frees.
fn pngWithSize(allocator: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &png.signature);
    var ihdr: [13]u8 = @splat(0);
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    try appendChunk(&out, allocator, "IHDR", &ihdr);
    try appendChunk(&out, allocator, "IDAT", "");
    try appendChunk(&out, allocator, "IEND", "");
    return out.toOwnedSlice(allocator);
}

test "a hostile IHDR is refused instead of overflowing the buffer size" {
    const allocator = std.testing.allocator;
    // `(width * 4 + 1) * height` is ~7e19 here: it wraps a 64-bit usize into a
    // small allocation the row loop then walks straight off the end of, and
    // overflows a 32-bit one (wasm32) at the first multiply.
    const huge = try pngWithSize(allocator, 0xFFFFFFFF, 0xFFFFFFFF);
    defer allocator.free(huge);
    try std.testing.expectError(error.TooLarge, png.decode(allocator, huge));

    // No overflow, just more than any real image: refused by the cap rather
    // than attempted as a 40 GB allocation.
    const big = try pngWithSize(allocator, 100_000, 100_000);
    defer allocator.free(big);
    try std.testing.expectError(error.TooLarge, png.decode(allocator, big));

    // A sane size still gets past the guard (and fails later, on the empty
    // pixel stream, which is what this file's other tests already cover).
    const small = try pngWithSize(allocator, 4, 4);
    defer allocator.free(small);
    try std.testing.expect(png.decode(allocator, small) != error.TooLarge);
}

test "an IHDR claiming more pixels than its IDAT could ever inflate to is refused before the buffer" {
    // Found by the fuzz harness (docs/TESTING.md -> "Fuzzing"): an 86-byte
    // file whose IHDR said 2883589 x 3 made the decoder allocate 34 MB.
    // Deflate never inflates past 1032:1, so the IDAT bounds the pixels.
    const rgba = [_]u8{ 1, 2, 3, 4 };
    const honest = try png.encodeRgba(std.testing.allocator, 1, 1, &rgba);
    defer std.testing.allocator.free(honest);
    const lying = try std.testing.allocator.dupe(u8, honest);
    defer std.testing.allocator.free(lying);
    std.mem.writeInt(u32, lying[16..20], 4096, .big); // width
    std.mem.writeInt(u32, lying[20..24], 4096, .big); // height
    var crc = std.hash.Crc32.init();
    crc.update(lying[12..29]);
    std.mem.writeInt(u32, lying[29..33], crc.final(), .big);
    // A megabyte is ten times what a 1 x 1 picture needs, and a sixtieth of
    // what that IHDR asks for.
    var backing: [1 << 20]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&backing);
    try std.testing.expectError(error.TooLarge, png.decode(bounded.allocator(), lying));
}

test "a PNG has one header and it comes first: with a second one it would be of two sizes" {
    const allocator = std.testing.allocator;
    const plain = try png.encodeRgba(allocator, 2, 2, &pixels_2x2);
    defer allocator.free(plain);
    const start = png.signature.len;
    const header = plain[start..][0..25];
    var narrow: [13]u8 = header[8..21].*;
    std.mem.writeInt(u32, narrow[0..4], 1, .big);
    // Found by the fuzz harness: who makes room by a file's first bytes goes by
    // the first header, and `decode` went by the last.
    const Case = struct { at: usize, kind: *const [4]u8 = "IHDR", data: []const u8 };
    for ([_]Case{
        .{ .at = start, .data = &narrow },
        .{ .at = start + header.len, .data = &narrow },
        .{ .at = plain.len - 12, .data = &narrow },
        .{ .at = start, .data = header[8..21] },
        .{ .at = start, .kind = "tEXt", .data = "Title\x00first" },
    }) |case| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, plain[0..case.at]);
        try appendChunk(&bytes, allocator, case.kind, case.data);
        try bytes.appendSlice(allocator, plain[case.at..]);
        errdefer std.debug.print("{s} at byte {d}\n", .{ case.kind, case.at });
        try std.testing.expectError(error.BadChunk, png.decode(allocator, bytes.items));
    }
}

/// PNG 1.2 §6's predictor for one byte, written the plain way the codec's
/// block-at-a-time filters are checked against.
fn referencePredict(filter: u8, left: u8, up: u8, up_left: u8) u8 {
    return switch (filter) {
        0 => 0,
        1 => left,
        2 => up,
        3 => @intCast((@as(u16, left) + @as(u16, up)) / 2),
        else => blk: {
            const estimate = @as(i16, left) + @as(i16, up) - @as(i16, up_left);
            const to_left = @abs(estimate - @as(i16, left));
            const to_up = @abs(estimate - @as(i16, up));
            const to_up_left = @abs(estimate - @as(i16, up_left));
            if (to_left <= to_up and to_left <= to_up_left) break :blk left;
            if (to_up <= to_up_left) break :blk up;
            break :blk up_left;
        },
    };
}

/// The filtered scanlines of `pixels` (`channels` bytes a pixel), each row's
/// filter `filters[row % 5]`, a filter byte ahead of every row. Caller frees.
fn referenceFiltered(allocator: std.mem.Allocator, pixels: []const u8, width: usize, height: usize, channels: usize, filters: [5]u8) ![]u8 {
    const stride = width * channels;
    const out = try allocator.alloc(u8, (stride + 1) * height);
    for (0..height) |row| {
        const filter = filters[row % 5];
        out[row * (stride + 1)] = filter;
        for (0..stride) |index| {
            const at = row * stride + index;
            const left: u8 = if (index >= channels) pixels[at - channels] else 0;
            const up: u8 = if (row > 0) pixels[at - stride] else 0;
            const up_left: u8 = if (row > 0 and index >= channels) pixels[at - stride - channels] else 0;
            out[row * (stride + 1) + 1 + index] = pixels[at] -% referencePredict(filter, left, up, up_left);
        }
    }
    return out;
}

/// Pixels no filter predicts well: every byte a step of a xorshift.
fn noisePixels(allocator: std.mem.Allocator, count: usize, seed: u32) ![]u8 {
    const out = try allocator.alloc(u8, count);
    var state: u32 = seed;
    for (out, 0..) |*byte, index| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        // Every third byte a smooth ramp, so paeth's three answers all come up.
        byte.* = if (index % 3 == 0) @truncate(index / 7) else @truncate(state);
    }
    return out;
}

/// A whole PNG file of `channels` 8-bit channels (gray, gray+alpha, RGB, RGBA)
/// around already filtered scanlines. Caller frees.
fn pngAround(allocator: std.mem.Allocator, filtered: []const u8, width: u32, height: u32, channels: usize) ![]u8 {
    // The compressor writes through its output's buffer, which must hold more than 8 bytes.
    var zlib: std.Io.Writer.Allocating = try .initCapacity(allocator, 64);
    defer zlib.deinit();
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var compress = try std.compress.flate.Compress.init(&zlib.writer, window, .zlib, .default);
    try compress.writer.writeAll(filtered);
    try compress.finish();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &png.signature);
    var ihdr: [13]u8 = @splat(0);
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = switch (channels) {
        1 => 0,
        2 => 4,
        3 => 2,
        else => 6,
    };
    try appendChunk(&out, allocator, "IHDR", &ihdr);
    try appendChunk(&out, allocator, "IDAT", zlib.written());
    try appendChunk(&out, allocator, "IEND", "");
    return out.toOwnedSlice(allocator);
}

test "every filter decodes like the plain per-byte one, for every channel count, a row past a block and its tail" {
    const allocator = std.testing.allocator;
    // 37 pixels: a row of 37 to 148 bytes, so whole blocks and a ragged tail.
    const width: u32 = 37;
    const height: u32 = 11;
    const orders = [_][5]u8{ .{ 0, 1, 2, 3, 4 }, .{ 4, 3, 2, 1, 0 }, .{ 1, 1, 4, 4, 3 }, .{ 2, 4, 2, 3, 2 } };
    for (1..5) |channels| {
        const pixels = try noisePixels(allocator, width * height * channels, @intCast(channels * 7919));
        defer allocator.free(pixels);
        for (orders) |filters| {
            const filtered = try referenceFiltered(allocator, pixels, width, height, channels, filters);
            defer allocator.free(filtered);
            const file = try pngAround(allocator, filtered, width, height, channels);
            defer allocator.free(file);
            var image = try png.decode(allocator, file);
            defer image.deinit(allocator);
            for (0..width * height) |pixel| {
                const source = pixels[pixel * channels ..][0..channels];
                const expected: [4]u8 = switch (channels) {
                    1 => .{ source[0], source[0], source[0], 255 },
                    2 => .{ source[0], source[0], source[0], source[1] },
                    3 => .{ source[0], source[1], source[2], 255 },
                    else => source[0..4].*,
                };
                try expectEqualSlices(u8, &expected, image.rgba[pixel * 4 ..][0..4]);
            }
        }
    }
}

test "every filter encodes the bytes the plain per-byte one makes, a row past a block and its tail" {
    const allocator = std.testing.allocator;
    const width: u32 = 45;
    const height: u32 = 6;
    const pixels = try noisePixels(allocator, width * height * 4, 104729);
    defer allocator.free(pixels);
    for ([_]png.Filter{ .none, .sub, .up, .average, .paeth }) |filter| {
        const code = @backingInt(filter);
        const expected = try referenceFiltered(allocator, pixels, width, height, 4, @splat(code));
        defer allocator.free(expected);
        const file = try png.encodeRgbaOptions(allocator, width, height, pixels, .{ .filter = filter });
        defer allocator.free(file);
        var chunks = try png.ChunkIterator.init(file);
        var idat: []const u8 = "";
        while (try chunks.next()) |chunk| {
            if (std.mem.eql(u8, &chunk.kind, "IDAT")) idat = chunk.data;
        }
        var input = std.Io.Reader.fixed(idat);
        const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(window);
        var inflate = std.compress.flate.Decompress.init(&input, .zlib, window);
        const filtered = try allocator.alloc(u8, expected.len);
        defer allocator.free(filtered);
        try inflate.reader.readSliceAll(filtered);
        try expectEqualSlices(u8, expected, filtered);
    }
}
