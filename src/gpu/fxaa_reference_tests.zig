//! The CPU transliteration of FXAA 3.11 checked against numbers worked out by
//! hand from the published shader, so it can stand as the reference the GPU
//! pass is compared with (`post_fxaa_render_tests.zig`).
const std = @import("std");
const fxaa = @import("fxaa_reference.zig");

const allocator = std.testing.allocator;

fn image(comptime width: u32, comptime height: u32, value: fn (x: u32, y: u32) u8) [width * height * 4]u8 {
    var pixels: [width * height * 4]u8 = undefined;
    for (0..height) |row| {
        for (0..width) |column| {
            const grey = value(@intCast(column), @intCast(row));
            const index = (row * width + column) * 4;
            pixels[index] = grey;
            pixels[index + 1] = grey;
            pixels[index + 2] = grey;
            pixels[index + 3] = 255;
        }
    }
    return pixels;
}

fn stepAtEight(x: u32, _: u32) u8 {
    return if (x < 8) 0 else 255;
}

fn flatGrey(_: u32, _: u32) u8 {
    return 140;
}

fn faint(x: u32, _: u32) u8 {
    // 12/255 of contrast: under the 0.0833 floor.
    return if (x < 8) 120 else 132;
}

fn staircase(x: u32, y: u32) u8 {
    // A one-pixel staircase: the classic aliased diagonal.
    return if (x > y) 255 else 0;
}

test "a flat image and a faint edge come back untouched" {
    inline for (.{ flatGrey, faint }) |pattern| {
        const pixels = image(16, 16, pattern);
        const out = try fxaa.apply(allocator, .{ .pixels = &pixels, .width = 16, .height = 16 }, .{});
        defer allocator.free(out);
        try std.testing.expectEqualSlices(u8, &pixels, out);
    }
}

test "a straight edge moves by exactly FXAA's sub-pixel term, worked by hand" {
    // Left of a vertical black|white edge: subpixA = 2*1 + 2 = 4, subpixB =
    // 4/12 - 0 = 1/3, subpixC = 1/3, subpixD = 3 - 2/3, subpixE = 1/9,
    // subpixF = 7/27, subpixG = 49/729, subpixH = 0.75 * 49/729 = 0.0504;
    // the span search runs off both ends (20.5 texels each), so the span
    // offset is 0 and the fetch moves 0.0504 of a texel toward the white:
    // 0.0504 * 255 = 12.85 -> 13. Right of it, mirrored: 255 - 12.85 -> 242.
    const pixels = image(16, 16, stepAtEight);
    const out = try fxaa.apply(allocator, .{ .pixels = &pixels, .width = 16, .height = 16 }, .{});
    defer allocator.free(out);
    const row = 8;
    try std.testing.expectEqual(@as(u8, 13), out[(row * 16 + 7) * 4]);
    try std.testing.expectEqual(@as(u8, 242), out[(row * 16 + 8) * 4]);
    // Two pixels away from the edge nothing is touched.
    try std.testing.expectEqual(@as(u8, 0), out[(row * 16 + 5) * 4]);
    try std.testing.expectEqual(@as(u8, 255), out[(row * 16 + 10) * 4]);
}

test "a one-pixel staircase is smoothed into in-between values, and only along it" {
    const pixels = image(32, 32, staircase);
    const out = try fxaa.apply(allocator, .{ .pixels = &pixels, .width = 32, .height = 32 }, .{});
    defer allocator.free(out);
    var softened: usize = 0;
    var far_touched: usize = 0;
    for (0..32) |row| {
        for (0..32) |column| {
            const value = out[(row * 32 + column) * 4];
            const distance = @abs(@as(i32, @intCast(column)) - @as(i32, @intCast(row)));
            if (value != 0 and value != 255) {
                softened += 1;
                if (distance > 2) far_touched += 1;
            }
        }
    }
    try std.testing.expect(softened > 40);
    try std.testing.expectEqual(@as(usize, 0), far_touched);
}
