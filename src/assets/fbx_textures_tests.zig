//! The pictures an FBX names: what passes through, what is written again as
//! PNG, and what a hostile one can't do.
const std = @import("std");
const png = @import("../image/png.zig");
const textures = @import("fbx_textures.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A TGA header for `width` x `height`, then `rest`.
fn tga(comptime kind: u8, comptime depth: u8, comptime descriptor: u8, comptime width: u8, comptime height: u8, comptime rest: []const u8) []const u8 {
    return &([_]u8{ 0, 0, kind, 0, 0, 0, 0, 0, 0, 0, 0, 0, width, 0, height, 0, depth, descriptor } ++ rest[0..rest.len].*);
}

fn expectPixels(outcome: textures.Outcome, width: u32, height: u32, rgba: []const u8) !void {
    const picture = switch (outcome) {
        .picture => |picture| picture,
        .refused => |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    };
    defer allocator.free(picture.bytes);
    try testing.expectEqualStrings("image/png", picture.mime);
    var image = try png.decode(allocator, picture.bytes);
    defer image.deinit(allocator);
    try testing.expectEqual(width, image.width);
    try testing.expectEqual(height, image.height);
    try testing.expectEqualSlices(u8, rgba, image.rgba);
}

test "fbx_textures: a TGA is written again as PNG, the right way up" {
    // Two rows, the bottom one first (the usual TGA): blue-green-red bytes.
    const plain = tga(2, 24, 0, 1, 2, &.{ 0, 0, 255, 0, 255, 0 });
    try expectPixels(try textures.prepare(allocator, "wood.TGA", plain), 1, 2, &.{ 0, 255, 0, 255, 255, 0, 0, 255 });
    // Run-length, top row first: three red, one half-transparent blue.
    const runs = tga(10, 32, 0x28, 2, 2, &.{ 0x82, 0, 0, 255, 255, 0x00, 255, 0, 0, 128 });
    try expectPixels(try textures.prepare(allocator, "wood.tga", runs), 2, 2, &.{ 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 128 });
    // An alpha byte nobody filled is not a see-through picture.
    const unused = tga(2, 32, 0x20, 1, 1, &.{ 1, 2, 3, 0 });
    try expectPixels(try textures.prepare(allocator, "wood.tga", unused), 1, 1, &.{ 3, 2, 1, 255 });
}

test "fbx_textures: a BMP is written again as PNG" {
    var bmp: [62]u8 = @splat(0);
    bmp[0..2].* = "BM".*;
    bmp[10] = 54;
    bmp[14] = 40;
    bmp[18] = 1;
    bmp[22] = 2;
    bmp[26] = 1;
    bmp[28] = 24;
    bmp[54..57].* = .{ 0, 0, 255 };
    bmp[58..61].* = .{ 255, 0, 0 };
    try expectPixels(try textures.prepare(allocator, "wood.bmp", &bmp), 1, 2, &.{ 0, 0, 255, 255, 255, 0, 0, 255 });
}

test "fbx_textures: a PNG and a JPEG pass through, and what isn't read is named" {
    const pixel = try png.encodeRgba(allocator, 1, 1, &.{ 1, 2, 3, 4 });
    defer allocator.free(pixel);
    const kept = try textures.prepare(allocator, "a.png", pixel);
    try testing.expectEqual(pixel.ptr, kept.picture.bytes.ptr);
    try testing.expect(try textures.hasAlpha(allocator, kept.picture));
    const jpeg = try textures.prepare(allocator, "a.png", &.{ 0xff, 0xd8, 0xff, 0xe0 });
    try testing.expectEqualStrings("image/jpeg", jpeg.picture.mime);

    const dds = try textures.prepare(allocator, "a.dds", "DDS |\x00\x00\x00");
    try testing.expect(std.mem.indexOf(u8, dds.refused, "DDS") != null);
    const text = try textures.prepare(allocator, "a.png", "hello");
    try testing.expect(std.mem.indexOf(u8, text.refused, "not a picture") != null);
    // The engine's PNG reader has no palettes: said here, not found out later.
    const palette = try allocator.dupe(u8, pixel);
    defer allocator.free(palette);
    palette[25] = 3;
    const refused = try textures.prepare(allocator, "a.png", palette);
    try testing.expect(std.mem.indexOf(u8, refused.refused, "palette") != null);
}

test "fbx_textures: cut short anywhere, a TGA is refused, not read past its end" {
    const whole = tga(10, 32, 0x28, 2, 2, &.{ 0x82, 0, 0, 255, 255, 0x00, 255, 0, 0, 128 });
    for (0..whole.len) |length| {
        // Its own allocation, so one byte past the end is a byte too far.
        const cut = try allocator.dupe(u8, whole[0..length]);
        defer allocator.free(cut);
        const outcome = try textures.prepare(allocator, "wood.tga", cut);
        try testing.expect(outcome == .refused);
    }
    // 65535 x 65535 from 18 bytes: refused before anything is allocated.
    const huge = [_]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 32, 0 };
    try testing.expect((try textures.prepare(allocator, "wood.tga", &huge)) == .refused);
}
