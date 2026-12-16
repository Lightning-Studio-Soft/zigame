const std = @import("std");
const formats = @import("icon_formats.zig");
const png = @import("../image/png.zig");
const allocator = std.testing.allocator;

test "project metadata icon ICO entries contain each advertised PNG size" {
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (0..32 * 32) |i| @memcpy(pixels[i * 4 ..][0..4], &[_]u8{ 200, 30, 80, 255 });
    const bytes = try formats.ico(allocator, .{ .width = 32, .height = 32, .rgba = &pixels });
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[2..4], .little));
    try std.testing.expectEqual(@as(u16, 7), std.mem.readInt(u16, bytes[4..6], .little));
    var previous_end: usize = 6 + 7 * 16;
    for ([_]u32{ 16, 24, 32, 48, 64, 128, 256 }, 0..) |size, index| {
        const entry = bytes[6 + index * 16 ..][0..16];
        try std.testing.expectEqual(size, if (entry[0] == 0) @as(u32, 256) else entry[0]);
        try std.testing.expectEqual(entry[0], entry[1]);
        try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, entry[4..6], .little));
        try std.testing.expectEqual(@as(u16, 32), std.mem.readInt(u16, entry[6..8], .little));
        const length = std.mem.readInt(u32, entry[8..12], .little);
        const offset = std.mem.readInt(u32, entry[12..16], .little);
        try std.testing.expectEqual(previous_end, offset);
        var decoded = try png.decode(allocator, bytes[offset..][0..length]);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(size, decoded.width);
        try std.testing.expectEqual(size, decoded.height);
        try std.testing.expectEqualSlices(u8, &.{ 200, 30, 80, 255 }, decoded.rgba[decoded.rgba.len / 2 ..][0..4]);
        previous_end = offset + length;
    }
    try std.testing.expectEqual(bytes.len, previous_end);
}

test "project metadata icon ICNS has bounded big-endian entries and all standard resolutions" {
    var pixels: [16 * 16 * 4]u8 = @splat(255);
    const bytes = try formats.icns(allocator, .{ .width = 16, .height = 16, .rgba = &pixels });
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("icns", bytes[0..4]);
    try std.testing.expectEqual(bytes.len, std.mem.readInt(u32, bytes[4..8], .big));
    var offset: usize = 8;
    for ([_][]const u8{ "icp4", "icp5", "icp6", "ic07", "ic08", "ic09", "ic10" }, [_]u32{ 16, 32, 64, 128, 256, 512, 1024 }) |kind, size| {
        try std.testing.expectEqualStrings(kind, bytes[offset..][0..4]);
        const length = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .big);
        try std.testing.expect(length > 8 and offset + length <= bytes.len);
        var decoded = try png.decode(allocator, bytes[offset + 8 ..][0 .. length - 8]);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(size, decoded.width);
        try std.testing.expectEqual(size, decoded.height);
        offset += length;
    }
    try std.testing.expectEqual(bytes.len, offset);
}

test "project metadata icon resizing preserves coverage without bleeding transparent colors" {
    var pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 0, 255, 0, 0, 255, 0, 255, 0, 0 };
    const source: png.Image = .{ .width = 2, .height = 2, .rgba = &pixels };
    var down = try formats.resize(allocator, source, 1);
    defer down.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128 }, down.rgba);
    var up = try formats.resize(allocator, source, 4);
    defer up.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 191 }, up.rgba[4..8]);
    try std.testing.expectError(error.InvalidImage, formats.resize(allocator, source, 0));
}
