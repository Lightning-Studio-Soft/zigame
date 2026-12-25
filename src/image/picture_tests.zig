const std = @import("std");
const picture = @import("picture.zig");
const corpus = @import("fuzz_corpus");

const allocator = std.testing.allocator;

fn seed(folder: []const u8, name: []const u8) []const u8 {
    for (corpus.seedsOf(folder)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.bytes;
    }
    @panic("no such seed");
}

test "a picture is decoded by what it is, whatever it is called" {
    var from_png = try picture.decode(allocator, seed("png", "rgb-2x2.png"));
    defer from_png.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), from_png.width);
    var from_jpeg = try picture.decode(allocator, seed("jpeg", "420-35x27.jpg"));
    defer from_jpeg.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 35), from_jpeg.width);
    try std.testing.expectError(error.UnknownFormat, picture.decode(allocator, "RIFF....WEBP"));
    try std.testing.expectError(error.UnknownFormat, picture.decode(allocator, ""));
}

test "how large a picture is stands in its head, and nothing past it is read" {
    try std.testing.expectEqual([2]u32{ 2, 2 }, try picture.sizeOf(seed("png", "rgb-2x2.png")));
    try std.testing.expectEqual([2]u32{ 35, 27 }, try picture.sizeOf(seed("jpeg", "420-35x27.jpg")));
    // One cut off after its head still says it, and cannot be opened.
    const head = seed("png", "rgb-2x2.png")[0..33];
    try std.testing.expectEqual([2]u32{ 2, 2 }, try picture.sizeOf(head));
    try std.testing.expectError(error.BadChunk, picture.decode(allocator, head));
    try std.testing.expectError(error.BadChunk, picture.sizeOf(head[0..20]));
    try std.testing.expectError(error.BadChunk, picture.sizeOf(head[0..8]));
    try std.testing.expectError(error.UnknownFormat, picture.sizeOf("GIF89a"));
}

test "isPicturePath knows the three extensions in any case" {
    for ([_][]const u8{ "a.png", "a.JPG", "assets/textures/a.jpeg" }) |path| try std.testing.expect(picture.isPicturePath(path));
    for ([_][]const u8{ "a.webp", "a.jpg.txt", "jpg", "" }) |path| try std.testing.expect(!picture.isPicturePath(path));
}

test "a refusal names what the file is and what to save it as" {
    const bytes = try allocator.dupe(u8, seed("jpeg", "420-35x27.jpg"));
    defer allocator.free(bytes);
    const frame = std.mem.indexOf(u8, bytes, &.{ 0xFF, 0xC0 }).?;
    bytes[frame + 9] = 4;
    if (picture.decode(allocator, bytes)) |_| return error.TestUnexpectedResult else |err| {
        try std.testing.expectEqualStrings("a CMYK JPEG, made for print; save it as RGB", picture.explain(bytes, err));
    }
    try std.testing.expectEqualStrings("not a PNG or JPEG file", picture.explain("GIF89a", error.UnknownFormat));
    try std.testing.expectEqualStrings("a damaged PNG", picture.explain(seed("png", "rgb-2x2.png"), error.BadCrc));
}
