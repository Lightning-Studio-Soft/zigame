//! How large a picture of an effect may be, and that one past it is refused
//! by its head, before anything of it is unpacked.
const std = @import("std");
const picture_files = @import("picture_files.zig");
const six_file = @import("six_file.zig");
const bake = @import("bake.zig");
const png = @import("../image/png.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A PNG whose head says it is `width` by `height`, and what follows is no
/// picture. Caller frees.
pub fn claimed(width: u32, height: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(&png.signature);
    var head: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0 };
    std.mem.writeInt(u32, head[0..4], width, .big);
    std.mem.writeInt(u32, head[4..8], height, .big);
    try png.writeChunk(&out.writer, "IHDR", &head);
    // Long enough for a row of the widest there may be, squeezed as far as can be.
    try png.writeChunk(&out.writer, "IDAT", &@as([64]u8, @splat('x')));
    try png.writeChunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

test "effects: a picture opens up to the most pixels a side, and one past it by its head is not unpacked" {
    var small = try png.encodeRgba(allocator, 3, 2, &@as([24]u8, @splat(200)));
    defer allocator.free(small);
    var image = try picture_files.open(allocator, small);
    defer image.deinit(allocator);
    try testing.expectEqual([2]u32{ 3, 2 }, [2]u32{ image.width, image.height });
    try testing.expectEqual(@as(u32, 3), try picture_files.sideOf(small, false));

    for ([_][2]u32{ .{ 16_000, 16_000 }, .{ 8193, 1 }, .{ 1, 8193 } }) |size| {
        const file = try claimed(size[0], size[1]);
        defer allocator.free(file);
        try testing.expectError(error.PictureTooLarge, picture_files.open(allocator, file));
        try testing.expectEqualStrings("more than 8192 pixels a side", picture_files.explain(file, error.PictureTooLarge));
    }
    // The most there may be is opened, and found to be torn.
    const most = try claimed(picture_files.most_side, 1);
    defer allocator.free(most);
    if (picture_files.open(allocator, most)) |_| return error.TestUnexpectedResult else |err| {
        try testing.expect(err != error.PictureTooLarge);
        try testing.expectEqualStrings("a damaged PNG", picture_files.explain(most, err));
    }
    small[0] = 'x';
    try testing.expectEqualStrings("not a PNG or JPEG file", picture_files.explain(small, error.UnknownFormat));
}

test "effects: a baked sheet is as large as one of the pictures it is made of" {
    const side = 16;
    var rgba: [side * side * 2 * 4]u8 = @splat(120);
    const sheet: bake.Sheet = .{ .width = side, .height = side * 2, .rgba = &rgba, .burning = &.{}, .hot = false, .filled = 1 };
    for ([_][]const u8{ "a.six.jpg", "a.six.png" }) |path| {
        const file = try six_file.encode(allocator, path, &sheet);
        defer allocator.free(file);
        try testing.expectEqual(@as(u32, side), try picture_files.sideOf(file, true));
        var layers = try picture_files.openSheet(allocator, file);
        defer layers.deinit(allocator);
        try testing.expectEqual([2]u32{ side, side }, [2]u32{ layers.width, layers.height });
    }
    // The largest a bake writes, and one that is too large by one of them.
    const largest = try claimed(4096, 2 * 4096);
    defer allocator.free(largest);
    try testing.expectEqual(@as(u32, 4096), try picture_files.sideOf(largest, true));
    const over = try claimed(4096, 2 * 8193);
    defer allocator.free(over);
    try testing.expectError(error.PictureTooLarge, picture_files.openSheet(allocator, over));
}
