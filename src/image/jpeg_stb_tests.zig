//! Cross-check of the JPEG decoder against a second independent one: dvui's
//! bundled stb_image (reachable only from the engine module, so this runs in
//! `zig build test:all`). stb rounds its transform and its chroma filter a
//! little differently from libjpeg, so the two are held to a few steps of
//! each other; `jpeg_tests.zig` has the exact comparison, with libjpeg-turbo.
const std = @import("std");
const dvui = @import("dvui");
const jpeg = @import("jpeg.zig");
const corpus = @import("fuzz_corpus");

test "stb_image sees the same picture in every JPEG seed" {
    const allocator = std.testing.allocator;
    var compared: usize = 0;
    for (corpus.seedsOf("jpeg")) |seed| {
        var ours = jpeg.decode(allocator, seed.bytes) catch continue;
        defer ours.deinit(allocator);
        var width: c_int = 0;
        var height: c_int = 0;
        var channels: c_int = 0;
        const data = dvui.c.stbi_load_from_memory(seed.bytes.ptr, @intCast(seed.bytes.len), &width, &height, &channels, 4) orelse return error.StbDecodeFailed;
        defer dvui.c.stbi_image_free(data);
        try std.testing.expectEqual(ours.width, @as(u32, @intCast(width)));
        try std.testing.expectEqual(ours.height, @as(u32, @intCast(height)));
        const theirs = @as([*]const u8, @ptrCast(data))[0..ours.rgba.len];
        var worst: u32 = 0;
        var sum: u64 = 0;
        for (ours.rgba, theirs) |a, b| {
            const difference = @abs(@as(i32, a) - b);
            worst = @max(worst, difference);
            sum += difference;
        }
        const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(ours.rgba.len));
        std.testing.expect(worst <= 6 and mean < 0.5) catch |err| {
            std.debug.print("{s}: worst {d}, mean {d:.3}\n", .{ seed.name, worst, mean });
            return err;
        };
        compared += 1;
    }
    try std.testing.expect(compared >= 13);
}
