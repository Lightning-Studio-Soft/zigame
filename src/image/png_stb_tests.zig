//! Cross-check of the engine's PNG encoder against an independent decoder:
//! dvui's bundled stb_image (reachable only from the engine module, so this
//! runs in `zig build test:all`).
const std = @import("std");
const dvui = @import("dvui");
const png = @import("png.zig");

test "stb_image decodes what the engine's PNG encoder wrote" {
    const allocator = std.testing.allocator;
    const width: u32 = 5;
    const height: u32 = 3;
    var pixels: [width * height * 4]u8 = undefined;
    for (0..height) |row| {
        for (0..width) |col| {
            const base = (row * width + col) * 4;
            pixels[base] = @intCast(col * 50);
            pixels[base + 1] = @intCast(row * 100);
            pixels[base + 2] = 200;
            pixels[base + 3] = @intCast(255 - col * 10);
        }
    }
    const encoded = try png.encodeRgba(allocator, width, height, &pixels);
    defer allocator.free(encoded);

    var out_w: c_int = 0;
    var out_h: c_int = 0;
    var channels: c_int = 0;
    const data = dvui.c.stbi_load_from_memory(encoded.ptr, @intCast(encoded.len), &out_w, &out_h, &channels, 4) orelse return error.StbDecodeFailed;
    defer dvui.c.stbi_image_free(data);
    try std.testing.expectEqual(@as(c_int, width), out_w);
    try std.testing.expectEqual(@as(c_int, height), out_h);
    const decoded: [*]const u8 = @ptrCast(data);
    try std.testing.expectEqualSlices(u8, &pixels, decoded[0 .. width * height * 4]);
}
