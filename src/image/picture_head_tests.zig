//! What the first bytes of a picture tell (`image/picture_head.zig`): its size
//! from as few of them as there are, whether the engine reads it, and the mean
//! of the rows that are there; and nothing that a broken file says is believed.
const std = @import("std");
const picture_head = @import("picture_head.zig");
const picture = @import("picture.zig");
const png = @import("png.zig");
const corpus = @import("fuzz_corpus");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A picture whose texels are `of(x, y)`.
fn made(width: u32, height: u32, comptime of: fn (x: usize, y: usize) [4]u8, filter: ?png.Filter) ![]u8 {
    const rgba = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(rgba);
    for (0..width * height) |index| rgba[index * 4 ..][0..4].* = of(index % width, index / width);
    return png.encodeRgbaOptions(allocator, width, height, rgba, .{ .filter = filter orelse .sub });
}

const Paint = struct {
    /// No two rows alike.
    fn slope(x: usize, y: usize) [4]u8 {
        return .{ @truncate(x * 3 +% y), @truncate(y * 5), 200, 255 };
    }
    /// Nothing in it that packs, but for its blue.
    fn noise(x: usize, y: usize) [4]u8 {
        const sum = @as(u32, @intCast(x)) *% 0x9e3779b1 +% @as(u32, @intCast(y)) *% 0x85ebca77;
        const bits = (sum ^ (sum >> 15)) *% 0x2c1b3c6d;
        return .{ @truncate(bits >> 8), @truncate(bits >> 16), 200, 255 };
    }
};

test "picture head: a PNG and a JPEG say how large they are in their first bytes" {
    const bytes = try made(37, 20, Paint.slope, null);
    defer allocator.free(bytes);
    const head = picture_head.of(bytes[0..picture_head.png_bytes]).?;
    try expectEqual(@as(u32, 37), head.width);
    try expectEqual(@as(u32, 20), head.height);
    try std.testing.expectEqualStrings("", head.refused);
    // One byte short of it says nothing.
    try expectEqual(null, picture_head.of(bytes[0 .. picture_head.png_bytes - 1]));

    const photo = for (corpus.seedsOf("jpeg")) |entry| {
        if (std.mem.eql(u8, entry.name, "420-35x27.jpg")) break entry.bytes;
    } else unreachable;
    var whole = try picture.decode(allocator, photo);
    defer whole.deinit(allocator);
    const seen = picture_head.of(photo).?;
    try expectEqual(whole.width, seen.width);
    try expectEqual(whole.height, seen.height);
    try expectEqual(null, picture_head.of(photo[0..8]));
    try expectEqual(null, picture_head.of("not a picture at all, just some words"));
    try expectEqual(null, picture_head.of(""));
}

/// `start`, its header changed at `at`, with the checksum of what it says now.
fn changed(start: *const [picture_head.png_bytes]u8, at: usize, to: []const u8) [picture_head.png_bytes]u8 {
    var out = start.*;
    @memcpy(out[at..][0..to.len], to);
    std.mem.writeInt(u32, out[29..33], std.hash.Crc32.hash(out[12..29]), .big);
    return out;
}

test "picture head: a PNG the engine does not read says why, before anything is decoded" {
    const bytes = try made(8, 8, Paint.slope, null);
    defer allocator.free(bytes);
    // Sixteen bits, a palette, and rows out of order.
    for ([_][2]u8{ .{ 24, 16 }, .{ 25, 3 }, .{ 28, 1 } }) |change| {
        const start = changed(bytes[0..picture_head.png_bytes], change[0], change[1..]);
        const head = picture_head.of(&start).?;
        try expectEqual(@as(u32, 8), head.width);
        try expect(std.mem.indexOf(u8, head.refused, "save it as 8-bit RGB or RGBA") != null);
        try expectEqual(null, try picture_head.meanOf(allocator, &start));
    }
    // No sides at all.
    try expectEqual(null, picture_head.of(&changed(bytes[0..picture_head.png_bytes], 16, &.{ 0, 0, 0, 0 })));
}

test "picture head: a header `decode` would not take says nothing" {
    const bytes = try made(8, 8, Paint.slope, null);
    defer allocator.free(bytes);
    // Its checksum is of another size, and it is not as long as a header.
    for ([_]usize{ 19, 11 }) |at| {
        const copy = try allocator.dupe(u8, bytes);
        defer allocator.free(copy);
        copy[at] +%= 1;
        try expect(if (picture.decode(allocator, copy)) |_| false else |_| true);
        try expectEqual(null, picture_head.of(copy));
    }
}

test "picture head: the mean is of the rows that are there, however they are written" {
    for ([_]png.Filter{ .none, .sub, .up, .average, .paeth }) |filter| {
        const bytes = try made(64, 48, Paint.slope, filter);
        defer allocator.free(bytes);
        var totals: [3]f64 = @splat(0);
        for (0..48) |y| for (0..64) |x| for (&totals, Paint.slope(x, y)[0..3]) |*total, value| {
            total.* += @as(f64, @floatFromInt(value)) / (64 * 48);
        };
        const mean = (try picture_head.meanOf(allocator, bytes)).?;
        for (mean, totals) |got, right| try std.testing.expectApproxEqAbs(right, got, 0.01);
    }
}

test "picture head: a file that is cut or lies gives a mean of what is there, or none, and never more" {
    const bytes = try made(64, 256, Paint.noise, null);
    defer allocator.free(bytes);
    var cuts: usize = 0;
    var answers: usize = 0;
    while (cuts * 499 < bytes.len) : (cuts += 1) {
        const mean = try picture_head.meanOf(allocator, bytes[0 .. cuts * 499]) orelse continue;
        answers += 1;
        try expect(mean[2] > 199.9 and mean[2] < 200.1);
    }
    // Wherever it is cut, but for its very start, there are rows before that.
    errdefer std.debug.print("{d} of {d} cuts have rows\n", .{ answers, cuts });
    try expect(cuts > 40 and answers + 4 > cuts);
    // It says it is far larger than what follows could be: its rows are not there.
    const copy = try allocator.dupe(u8, bytes);
    defer allocator.free(copy);
    copy[0..picture_head.png_bytes].* = changed(bytes[0..picture_head.png_bytes], 16, &.{ 0x7f, 0xff, 0xff, 0xff });
    try expectEqual(null, try picture_head.meanOf(allocator, copy));
    copy[0..picture_head.png_bytes].* = changed(bytes[0..picture_head.png_bytes], 16, &.{ 0, 0, 0x75, 0x30 });
    _ = try picture_head.meanOf(allocator, copy);
    // A chunk as long as it can say.
    @memcpy(copy, bytes);
    std.mem.writeInt(u32, copy[33..37], 0xffffffff, .big);
    _ = try picture_head.meanOf(allocator, copy);
}
