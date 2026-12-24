//! Pictures the agent saw (`chat_images.zig`): decoded with the engine's own
//! PNG decoder, and shrunk to a thumbnail by a box filter, never grown.
const std = @import("std");
const chat_images = @import("chat_images.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a thumbnail keeps the aspect ratio and is never larger than the picture" {
    const wide = chat_images.fittedSize(1280, 720, 640);
    try expectEqual(@as(u32, 640), wide.width);
    try expectEqual(@as(u32, 360), wide.height);
    const tall = chat_images.fittedSize(300, 1200, 640);
    try expectEqual(@as(u32, 160), tall.width);
    try expectEqual(@as(u32, 640), tall.height);
    const small = chat_images.fittedSize(200, 100, 640);
    try expectEqual(@as(u32, 200), small.width);
    try expectEqual(@as(u32, 100), small.height);
    const sliver = chat_images.fittedSize(4000, 1, 640);
    try expectEqual(@as(u32, 1), sliver.height);
}

test "a box filter averages what each thumbnail pixel covers" {
    // Black and white columns, two pixels wide each: halved, every pixel is
    // the mean of one black and one white pair — grey, not stripes.
    const width = 8;
    const height = 2;
    var rgba: [width * height * 4]u8 = undefined;
    for (0..height) |row| for (0..width) |column| {
        const value: u8 = if (column % 2 == 0) 0 else 255;
        const at = (row * width + column) * 4;
        rgba[at..][0..4].* = .{ value, value, value, 255 };
    };
    var thumb = try chat_images.thumbnail(allocator, .{ .width = width, .height = height, .rgba = &rgba }, 4);
    defer thumb.deinit(allocator);
    try expectEqual(@as(u32, 4), thumb.width);
    try expectEqual(@as(u32, 1), thumb.height);
    for (0..4) |column| {
        const grey = thumb.rgba[column * 4];
        try expect(grey >= 127 and grey <= 128);
        try expectEqual(@as(u8, 255), thumb.rgba[column * 4 + 3]);
    }
}

test "a transparent pixel does not darken its neighbour's colour" {
    var rgba = [_]u8{ 255, 0, 0, 255, 0, 0, 0, 0 };
    var thumb = try chat_images.thumbnail(allocator, .{ .width = 2, .height = 1, .rgba = &rgba }, 1);
    defer thumb.deinit(allocator);
    try expectEqual(@as(u8, 255), thumb.rgba[0]);
    try expect(thumb.rgba[3] >= 127 and thumb.rgba[3] <= 128);
}

test "a picture longer than a texture may be comes back halved until it is one" {
    const rgba = try allocator.alloc(u8, 16_384 * 2 * 4);
    defer allocator.free(rgba);
    @memset(rgba, 200);
    const file = try png.encodeRgba(allocator, 16_384, 2, rgba);
    defer allocator.free(file);
    var picture = try chat_images.decode(allocator, file);
    defer picture.deinit(allocator);
    try expectEqual([2]u32{ 8192, 1 }, [2]u32{ picture.width, picture.height });
    try expectEqual(@as(usize, 8192 * 4), picture.rgba.len);
    try std.testing.expectEqualSlices(u8, &.{ 200, 200, 200, 200 }, picture.rgba[0..4]);
}

test "a PNG decodes with the engine's decoder and anything else is refused" {
    var rgba: [3 * 2 * 4]u8 = @splat(200);
    const file = try png.encodeRgba(allocator, 3, 2, &rgba);
    defer allocator.free(file);
    var picture = try chat_images.decode(allocator, file);
    defer picture.deinit(allocator);
    try expectEqual(@as(u32, 3), picture.width);
    try expectEqual(@as(u32, 2), picture.height);
    try std.testing.expectError(error.UnknownFormat, chat_images.decode(allocator, "GIF89a"));
}
