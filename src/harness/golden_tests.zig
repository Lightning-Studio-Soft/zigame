//! Pixel statistics and golden comparison — the "verify by numbers" half.
const std = @import("std");
const golden = @import("golden.zig");
const png = @import("../image/png.zig");

/// A `width` x `height` RGBA8 image where every pixel is `color`.
fn solid(allocator: std.mem.Allocator, width: u32, height: u32, color: [4]u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) @memcpy(pixels[index .. index + 4], &color);
    return pixels;
}

test "a solid frame reports its colour exactly" {
    const pixels = try solid(std.testing.allocator, 8, 4, .{ 255, 0, 0, 255 });
    defer std.testing.allocator.free(pixels);
    const stats = try golden.stats(pixels, 8, 4, .{});
    try std.testing.expectEqual(@as(u32, 32), stats.pixels);
    try std.testing.expectApproxEqAbs(@as(f64, 1), stats.red_mean, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), stats.blue_mean, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2126), stats.luma_mean, 1e-4);
    try std.testing.expectApproxEqAbs(stats.luma_min, stats.luma_max, 1e-9);
    try std.testing.expect(!stats.isBlack(0.01));
}

test "a black frame is called black, which is the check that catches a dead render" {
    const pixels = try solid(std.testing.allocator, 4, 4, .{ 0, 0, 0, 255 });
    defer std.testing.allocator.free(pixels);
    const stats = try golden.stats(pixels, 4, 4, .{});
    try std.testing.expect(stats.isBlack(0.01));
    try std.testing.expectApproxEqAbs(@as(f64, 0), stats.luma_max, 1e-9);
}

test "a rectangle measures only what is inside it" {
    // Left half white, right half black.
    const pixels = try std.testing.allocator.alloc(u8, 8 * 2 * 4);
    defer std.testing.allocator.free(pixels);
    for (0..2) |row| {
        for (0..8) |column| {
            const offset = (row * 8 + column) * 4;
            const value: u8 = if (column < 4) 255 else 0;
            pixels[offset] = value;
            pixels[offset + 1] = value;
            pixels[offset + 2] = value;
            pixels[offset + 3] = 255;
        }
    }
    const left = try golden.stats(pixels, 8, 2, .{ .x = 0, .y = 0, .width = 4, .height = 2 });
    try std.testing.expectApproxEqAbs(@as(f64, 1), left.luma_mean, 1e-6);
    const right = try golden.stats(pixels, 8, 2, .{ .x = 4, .y = 0, .width = 4, .height = 2 });
    try std.testing.expectApproxEqAbs(@as(f64, 0), right.luma_mean, 1e-6);
    // The whole frame is the average of the two.
    const whole = try golden.stats(pixels, 8, 2, .{});
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), whole.luma_mean, 1e-6);
}

test "a rectangle past the edge is clipped, and an empty one is an error" {
    const pixels = try solid(std.testing.allocator, 4, 4, .{ 10, 10, 10, 255 });
    defer std.testing.allocator.free(pixels);
    const clipped = try golden.stats(pixels, 4, 4, .{ .x = 2, .y = 2, .width = 100, .height = 100 });
    try std.testing.expectEqual(@as(u32, 2), clipped.rect.width);
    try std.testing.expectEqual(@as(u32, 4), clipped.pixels);
    try std.testing.expectError(error.EmptyRect, golden.stats(pixels, 4, 4, .{ .x = 4, .y = 4 }));
    try std.testing.expectError(error.SizeMismatch, golden.stats(pixels, 8, 8, .{}));
}

test "identical frames compare equal and one changed pixel is found" {
    const expected = try solid(std.testing.allocator, 4, 4, .{ 100, 100, 100, 255 });
    defer std.testing.allocator.free(expected);
    const actual = try std.testing.allocator.dupe(u8, expected);
    defer std.testing.allocator.free(actual);

    const same = try golden.compare(expected, actual, 4, 4, 0);
    try std.testing.expect(same.ok);
    try std.testing.expectEqual(@as(f64, 0), same.max_delta);
    try std.testing.expectEqual(@as(f64, 0), same.differing_ratio);

    // Pixel (2, 1) goes bright.
    const offset = (1 * 4 + 2) * 4;
    actual[offset] = 255;
    const different = try golden.compare(expected, actual, 4, 4, golden.default_tolerance);
    try std.testing.expect(!different.ok);
    try std.testing.expectEqual(@as(u32, 2), different.worst_x);
    try std.testing.expectEqual(@as(u32, 1), different.worst_y);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 16.0), different.differing_ratio, 1e-9);
}

test "a difference inside the tolerance passes, which is what GPU dithering needs" {
    const expected = try solid(std.testing.allocator, 4, 4, .{ 100, 100, 100, 255 });
    defer std.testing.allocator.free(expected);
    const actual = try solid(std.testing.allocator, 4, 4, .{ 102, 100, 99, 255 });
    defer std.testing.allocator.free(actual);
    const difference = try golden.compare(expected, actual, 4, 4, golden.default_tolerance);
    try std.testing.expect(difference.ok);
    try std.testing.expect(difference.differing_ratio > 0);
}

test "a golden from another GPU holds: its edges land a little to one side, and a missing row still fails" {
    // A white bar on grey, its lower edge covering 40 % of a row or 60 % of it.
    const size = 64;
    const expected = try solid(std.testing.allocator, size, size, .{ 60, 60, 60, 255 });
    defer std.testing.allocator.free(expected);
    for (0..10 * size) |index| expected[index * 4 ..][0..4].* = .{ 240, 240, 240, 255 };
    const actual = try std.testing.allocator.dupe(u8, expected);
    defer std.testing.allocator.free(actual);
    for (10 * size..11 * size) |index| {
        expected[index * 4 ..][0..4].* = .{ 132, 132, 132, 255 };
        actual[index * 4 ..][0..4].* = .{ 168, 168, 168, 255 };
    }
    const another_gpu = try golden.compare(expected, actual, size, size, golden.default_tolerance);
    try std.testing.expect(another_gpu.ok);
    try std.testing.expect(another_gpu.max_delta > 0.14);

    // …but not when the author asked for every byte, and not with a row gone.
    try std.testing.expect(!(try golden.compare(expected, actual, size, size, 0)).ok);
    for (9 * size..10 * size) |index| actual[index * 4 ..][0..4].* = .{ 60, 60, 60, 255 };
    try std.testing.expect(!(try golden.compare(expected, actual, size, size, golden.default_tolerance)).ok);
}

test "a golden PNG of the wrong size fails without pretending to compare" {
    const small = try solid(std.testing.allocator, 2, 2, .{ 1, 2, 3, 255 });
    defer std.testing.allocator.free(small);
    const encoded = try png.encodeRgba(std.testing.allocator, 2, 2, small);
    defer std.testing.allocator.free(encoded);
    const actual = try solid(std.testing.allocator, 4, 4, .{ 1, 2, 3, 255 });
    defer std.testing.allocator.free(actual);

    const difference = try golden.compareGoldenPng(std.testing.allocator, encoded, actual, 4, 4, 0.5);
    try std.testing.expect(!difference.ok);
    try std.testing.expect(difference.size_mismatch);
}

test "a golden PNG that matches compares equal through the decoder" {
    const pixels = try solid(std.testing.allocator, 3, 3, .{ 20, 200, 40, 255 });
    defer std.testing.allocator.free(pixels);
    const encoded = try png.encodeRgba(std.testing.allocator, 3, 3, pixels);
    defer std.testing.allocator.free(encoded);
    const difference = try golden.compareGoldenPng(std.testing.allocator, encoded, pixels, 3, 3, 0);
    try std.testing.expect(difference.ok);
    try std.testing.expectEqual(@as(f64, 0), difference.max_delta);
}

test "luma weights green the most, as the eye does" {
    try std.testing.expect(golden.luma(0, 255, 0) > golden.luma(255, 0, 0));
    try std.testing.expect(golden.luma(255, 0, 0) > golden.luma(0, 0, 255));
    try std.testing.expectApproxEqAbs(@as(f64, 1), golden.luma(255, 255, 255), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), golden.luma(0, 0, 0));
}
