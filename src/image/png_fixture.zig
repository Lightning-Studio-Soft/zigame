//! **A picture's file, for tests that write many**: its texels are stored, not
//! compressed. A Debug build takes half a second to compress 512x512 texels of
//! noise and a sixth of one to unpack them, which was most of what such a test
//! did. Only tests import this; its own is in `png_tests.zig`.
const std = @import("std");
const png = @import("png.zig");
const flate = std.compress.flate;

/// The picture `png.encodeRgba` makes, in a larger file made at once.
pub fn encodeStored(allocator: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) error{ OutOfMemory, WriteFailed }![]u8 {
    const stride = @as(usize, width) * 4;
    std.debug.assert(rgba.len == stride * height);
    var texels: std.Io.Writer.Allocating = try .initCapacity(allocator, rgba.len + rgba.len / 64 + 1024);
    defer texels.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var stored = try flate.Compress.Raw.init(&texels.writer, &window, .zlib);
    for (0..height) |row| {
        try stored.writer.writeByte(0); // this row has no filter
        try stored.writer.writeAll(rgba[row * stride ..][0..stride]);
    }
    try stored.finish();

    var file: std.Io.Writer.Allocating = try .initCapacity(allocator, texels.written().len + 128);
    errdefer file.deinit();
    try file.writer.writeAll(&png.signature);
    var header = [13]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0 };
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    try png.writeChunk(&file.writer, "IHDR", &header);
    try png.writeChunk(&file.writer, "IDAT", texels.written());
    try png.writeChunk(&file.writer, "IEND", &.{});
    return file.toOwnedSlice();
}
