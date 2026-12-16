const std = @import("std");
const png = @import("png.zig");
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
