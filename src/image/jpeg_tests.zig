//! The JPEG decoder against libjpeg-turbo's pixels, and every way a broken or
//! hostile file is refused before it can allocate, loop or read past its end.
//!
//! The files are the fuzz corpus's own seeds (`tests/fuzz/jpeg/`), one 35 x 27
//! picture with a gradient, a red disc and blue stripes written by `cjpeg`
//! 3.2.0 in every layout; `fixtures/<sampling>.png` is what `djpeg` made of
//! it. 35 x 27 is odd on purpose: every sampling has a partial block at the
//! right and bottom edges.
const std = @import("std");
const jpeg = @import("jpeg.zig");
const png = @import("png.zig");
const steady_memory = @import("../util/steady_memory.zig");
const corpus = @import("fuzz_corpus");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A seed, and the picture libjpeg-turbo decodes it to.
const Case = struct { file: []const u8, want: []const u8 };

const cases = [_]Case{
    .{ .file = "gray-35x27.jpg", .want = @embedFile("fixtures/gray.png") },
    .{ .file = "444-35x27.jpg", .want = @embedFile("fixtures/444.png") },
    .{ .file = "422-35x27.jpg", .want = @embedFile("fixtures/422.png") },
    .{ .file = "440-35x27.jpg", .want = @embedFile("fixtures/440.png") },
    .{ .file = "420-35x27.jpg", .want = @embedFile("fixtures/420.png") },
    .{ .file = "411-35x27.jpg", .want = @embedFile("fixtures/411.png") },
    .{ .file = "rgb-35x27.jpg", .want = @embedFile("fixtures/rgb.png") },
    .{ .file = "one-pixel.jpg", .want = @embedFile("fixtures/one-pixel.png") },
    // The same coefficients in another order are the same picture.
    .{ .file = "progressive-gray-35x27.jpg", .want = @embedFile("fixtures/gray.png") },
    .{ .file = "progressive-420-35x27.jpg", .want = @embedFile("fixtures/420.png") },
    .{ .file = "progressive-restarts-35x27.jpg", .want = @embedFile("fixtures/420.png") },
    .{ .file = "restarts-420-35x27.jpg", .want = @embedFile("fixtures/420.png") },
    .{ .file = "separate-scans-35x27.jpg", .want = @embedFile("fixtures/422.png") },
};

fn seed(name: []const u8) []const u8 {
    for (corpus.seedsOf("jpeg")) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.bytes;
    }
    @panic("no such seed");
}

/// Where the segment of marker `code` starts (at its 0xFF).
fn find(bytes: []const u8, code: u8) usize {
    return std.mem.indexOf(u8, bytes, &.{ 0xFF, code }).?;
}

test "every sampling, progressive, restarts and separate scans decode to libjpeg-turbo's pixels" {
    for (cases) |case| {
        var want = try png.decode(allocator, case.want);
        defer want.deinit(allocator);
        var got = jpeg.decode(allocator, seed(case.file)) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.file, @errorName(err) });
            return err;
        };
        defer got.deinit(allocator);
        try expectEqual(want.width, got.width);
        try expectEqual(want.height, got.height);
        std.testing.expectEqualSlices(u8, want.rgba, got.rgba) catch |err| {
            std.debug.print("{s} differs from libjpeg-turbo\n", .{case.file});
            return err;
        };
    }
}

test "readInfo answers the size and the layout without decoding" {
    const colour = try jpeg.readInfo(seed("progressive-420-35x27.jpg"));
    try expectEqual(jpeg.Info{ .width = 35, .height = 27, .components = 3, .progressive = true }, colour);
    const gray = try jpeg.readInfo(seed("gray-35x27.jpg"));
    try expectEqual(jpeg.Info{ .width = 35, .height = 27, .components = 1, .progressive = false }, gray);
    try expectError(error.NotJpeg, jpeg.readInfo("GIF89a"));
    try expectError(error.Truncated, jpeg.readInfo(seed("gray-35x27.jpg")[0..20]));
}

test "a file cut short anywhere is refused, never half a picture" {
    for ([_][]const u8{ "420-35x27.jpg", "progressive-420-35x27.jpg", "restarts-420-35x27.jpg" }) |name| {
        const whole = seed(name);
        var want = try jpeg.decode(allocator, whole);
        defer want.deinit(allocator);
        for (0..whole.len) |length| {
            var got = jpeg.decode(allocator, whole[0..length]) catch |err| switch (err) {
                error.NotJpeg, error.Truncated, error.BadMarker, error.BadData => continue,
                else => return err,
            };
            defer got.deinit(allocator);
            // Only the end marker is missing, or bits the last code's padding
            // made up for; every sample was there.
            try std.testing.expect(length + 3 >= whole.len);
            try std.testing.expectEqualSlices(u8, want.rgba, got.rgba);
        }
    }
}

test "a header claiming more pixels than the file can hold is refused before it allocates" {
    const bytes = try allocator.dupe(u8, seed("420-35x27.jpg"));
    defer allocator.free(bytes);
    const frame = find(bytes, 0xC0);
    // 16384 x 16384 in 688 bytes: a gigabyte of RGBA.
    @memcpy(bytes[frame + 5 ..][0..4], &[_]u8{ 0x40, 0, 0x40, 0 });
    var room: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&room);
    try expectError(error.Truncated, jpeg.decode(fixed.allocator(), bytes));
    // And one past what any picture may be, whatever the file's length.
    @memcpy(bytes[frame + 5 ..][0..4], &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF });
    try expectError(error.TooLarge, jpeg.decode(fixed.allocator(), bytes));
}

test "a second frame, which would say another size, is refused wherever it is" {
    for ([_]struct { file: []const u8, code: u8 }{ .{ .file = "420-35x27.jpg", .code = 0xC0 }, .{ .file = "progressive-420-35x27.jpg", .code = 0xC2 } }) |case| {
        const whole = seed(case.file);
        const at = find(whole, case.code);
        const length = 2 + @as(usize, std.mem.readInt(u16, whole[at + 2 ..][0..2], .big));
        const narrow = try allocator.dupe(u8, whole[at..][0..length]);
        defer allocator.free(narrow);
        std.mem.writeInt(u16, narrow[7..9], 16, .big);
        // Before the frame, after it, before its first scan, and after the last.
        for ([_]usize{ at, at + length, find(whole, 0xDA), whole.len - 2 }) |place| {
            const twice = try std.mem.concat(allocator, u8, &.{ whole[0..place], narrow, whole[place..] });
            defer allocator.free(twice);
            errdefer std.debug.print("{s}, at byte {d}\n", .{ case.file, place });
            try expectEqual(@as(u32, if (place == at) 16 else 35), (try jpeg.readInfo(twice)).width);
            try expectError(error.BadMarker, jpeg.decode(allocator, twice));
        }
    }
}

test "a print picture, 12 bits, arithmetic coding and a late height each have their own refusal" {
    const Patch = struct { offset: usize, value: u8, want: jpeg.DecodeError };
    for ([_]Patch{
        .{ .offset = 9, .value = 4, .want = error.Cmyk },
        .{ .offset = 4, .value = 12, .want = error.TwelveBit },
        .{ .offset = 1, .value = 0xC9, .want = error.Unsupported },
        .{ .offset = 1, .value = 0xC3, .want = error.Unsupported },
        .{ .offset = 6, .value = 0, .want = error.Unsupported },
        // Five-wide sampling, and a quantisation table that cannot exist.
        .{ .offset = 11, .value = 0x52, .want = error.BadMarker },
        .{ .offset = 12, .value = 4, .want = error.BadMarker },
    }) |patch| {
        const bytes = try allocator.dupe(u8, seed("420-35x27.jpg"));
        defer allocator.free(bytes);
        bytes[find(bytes, 0xC0) + patch.offset] = patch.value;
        try expectError(patch.want, jpeg.decode(allocator, bytes));
    }
}

test "a progressive file that repeats its scans is refused instead of decoded for minutes" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = seed("progressive-420-35x27.jpg");
    // The third scan is all of one component's detail; with the table in
    // front of it, it can be sent any number of times.
    var scan: usize = 0;
    for (0..3) |_| scan = std.mem.indexOfPos(u8, whole, scan + 1, &.{ 0xFF, 0xDA }).?;
    const start = std.mem.lastIndexOf(u8, whole[0..scan], &.{ 0xFF, 0xC4 }).?;
    const stop = std.mem.indexOfPos(u8, whole, scan, &.{ 0xFF, 0xC4 }).?;
    const end = whole.len - 2;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, whole[0..end]);
    try bytes.appendSlice(allocator, whole[start..stop]);
    // Once more is a strange file, and still a picture.
    var image = try jpeg.decode(allocator, try std.mem.concat(arena, u8, &.{ bytes.items, whole[end..] }));
    image.deinit(allocator);
    for (0..20) |_| try bytes.appendSlice(allocator, whole[start..stop]);
    try expectError(error.BadData, jpeg.decode(allocator, try std.mem.concat(arena, u8, &.{ bytes.items, whole[end..] })));
}

test "a lost restart marker is a broken stream, not a shifted picture" {
    const bytes = try allocator.dupe(u8, seed("restarts-420-35x27.jpg"));
    defer allocator.free(bytes);
    // The second marker says it is the third.
    bytes[find(bytes, 0xD1) + 1] = 0xD2;
    try expectError(error.BadData, jpeg.decode(allocator, bytes));
}

test "a Huffman table with more codes than its lengths allow is refused" {
    const bytes = try allocator.dupe(u8, seed("gray-35x27.jpg"));
    defer allocator.free(bytes);
    // Three codes of one bit, taken from wherever the table had them.
    const table = find(bytes, 0xC4) + 5;
    const counts = bytes[table..][0..16];
    var total: u8 = 0;
    for (counts) |count| total += count;
    @memset(counts, 0);
    counts[0] = total;
    try std.testing.expect(total > 2);
    try expectError(error.BadMarker, jpeg.decode(allocator, bytes));
}

test "every allocation that can fail gives back what was taken" {
    for ([_][]const u8{ "420-35x27.jpg", "progressive-420-35x27.jpg" }) |name| {
        try std.testing.checkAllAllocationFailures(steady_memory.allocator, decodeAndDrop, .{seed(name)});
    }
}

fn decodeAndDrop(failing: std.mem.Allocator, bytes: []const u8) !void {
    var image = try jpeg.decode(failing, bytes);
    image.deinit(failing);
}

test "the EXIF orientation is read, in either byte order, and the pixels are left as stored" {
    const whole = seed("420-35x27.jpg");
    try expectEqual(@as(u8, 1), jpeg.orientation(whole));
    const little = "Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
    const big = "Exif\x00\x00MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x08\x00\x00\x00\x00\x00\x00";
    // A directory offset past the end of the segment.
    const wild = "Exif\x00\x00II*\x00\xFF\xFF\xFF\xFF\x01\x00";
    for ([_]struct { []const u8, u8 }{ .{ little, 6 }, .{ big, 8 }, .{ wild, 1 } }) |case| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, whole[0..2]);
        try bytes.appendSlice(allocator, &.{ 0xFF, 0xE1, 0, @intCast(case[0].len + 2) });
        try bytes.appendSlice(allocator, case[0]);
        try bytes.appendSlice(allocator, whole[2..]);
        try expectEqual(case[1], jpeg.orientation(bytes.items));
        var image = try jpeg.decode(allocator, bytes.items);
        defer image.deinit(allocator);
        try expectEqual(@as(u32, 35), image.width);
    }
}
