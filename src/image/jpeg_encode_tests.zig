//! The JPEG writer, read back by the engine's own reader (`jpeg.zig`, itself
//! held against another library's in `jpeg_stb_tests.zig`): colours come back,
//! sizes that are not whole tiles do too, and quality buys what it says.
const std = @import("std");
const jpeg = @import("jpeg.zig");
const jpeg_encode = @import("jpeg_encode.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A picture with smooth ground, hard edges and fine grain: `width * height * 4`.
fn scene(width: u32, height: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| for (0..width) |x| {
        const pixel = pixels[(y * width + x) * 4 ..][0..4];
        pixel.* = .{ @intCast(x * 255 / width), @intCast(y * 255 / height), 90, 255 };
        if (x > width / 3 and x < width / 2 and y > height / 3 and y < height / 2) pixel.* = .{ 230, 40, 30, 255 };
        if (y > height * 3 / 4) pixel[2] = @intCast((x * 7 + y * 13) % 64 + 100);
    };
    return pixels;
}

fn encoded(width: u32, height: u32, quality: u8, pixels: []const u8) !std.ArrayList(u8) {
    const encoder: jpeg_encode.Encoder = try .init(width, height, quality);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try encoder.encode(allocator, pixels, &out);
    return out;
}

/// Mean absolute difference of the three colours, levels of 255.
fn difference(left: []const u8, right: []const u8) f64 {
    var total: u64 = 0;
    for (left, right, 0..) |one, other, index| {
        if (index % 4 != 3) total += @abs(@as(i32, one) - other);
    }
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(left.len / 4 * 3));
}

test "a picture written as a JPEG comes back as it was" {
    // Whole tiles, and sizes that are not: 1 x 1 is a tile of one pixel.
    for ([_][2]u32{ .{ 64, 48 }, .{ 61, 35 }, .{ 17, 16 }, .{ 7, 9 }, .{ 1, 1 } }) |size| {
        const pixels = try scene(size[0], size[1]);
        defer allocator.free(pixels);
        var file = try encoded(size[0], size[1], 92, pixels);
        defer file.deinit(allocator);
        var image = try jpeg.decode(allocator, file.items);
        defer image.deinit(allocator);
        try expectEqual(size[0], image.width);
        try expectEqual(size[1], image.height);
        const off = difference(pixels, image.rgba);
        // The colour planes are half size, so a tiny picture of edges is off by more.
        const limit: f64 = if (size[0] < 32) 14 else 6;
        if (off > limit) std.debug.print("{d}x{d}: off by {d:.2}\n", .{ size[0], size[1], off });
        try expect(off <= limit);
    }
}

test "flat colours are exact to a level or two" {
    for ([_][3]u8{ .{ 0, 0, 0 }, .{ 255, 255, 255 }, .{ 200, 30, 60 }, .{ 12, 140, 250 }, .{ 128, 128, 128 } }) |colour| {
        var pixels: [32 * 32 * 4]u8 = undefined;
        for (0..32 * 32) |index| pixels[index * 4 ..][0..4].* = .{ colour[0], colour[1], colour[2], 255 };
        var file = try encoded(32, 32, 90, &pixels);
        defer file.deinit(allocator);
        var image = try jpeg.decode(allocator, file.items);
        defer image.deinit(allocator);
        for (colour, image.rgba[0..3]) |wanted, got| try expect(@abs(@as(i32, wanted) - got) <= 2);
    }
}

test "noise at full quality, the most codes a block can take, comes back" {
    var random = std.Random.DefaultPrng.init(7);
    const pixels = try allocator.alloc(u8, 96 * 80 * 4);
    defer allocator.free(pixels);
    // Black or white at random: every coefficient large, every code long.
    for (0..96 * 80) |index| {
        const level: u8 = if (random.random().boolean()) 255 else 0;
        pixels[index * 4 ..][0..4].* = .{ level, level, level, 255 };
    }
    var file = try encoded(96, 80, 100, pixels);
    defer file.deinit(allocator);
    var image = try jpeg.decode(allocator, file.items);
    defer image.deinit(allocator);
    try expect(difference(pixels, image.rgba) < 3);
}

test "a lower quality is a smaller file and a rougher picture" {
    const pixels = try scene(160, 90);
    defer allocator.free(pixels);
    var fine = try encoded(160, 90, 95, pixels);
    defer fine.deinit(allocator);
    var rough = try encoded(160, 90, 30, pixels);
    defer rough.deinit(allocator);
    try expect(rough.items.len * 2 < fine.items.len);
    var fine_image = try jpeg.decode(allocator, fine.items);
    defer fine_image.deinit(allocator);
    var rough_image = try jpeg.decode(allocator, rough.items);
    defer rough_image.deinit(allocator);
    try expect(difference(pixels, fine_image.rgba) < difference(pixels, rough_image.rgba));
}

test "what cannot be a JPEG is refused" {
    try std.testing.expectError(error.InvalidSize, jpeg_encode.Encoder.init(0, 10, 80));
    try std.testing.expectError(error.InvalidSize, jpeg_encode.Encoder.init(70_000, 10, 80));
    const encoder: jpeg_encode.Encoder = try .init(8, 8, 80);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const short: [8 * 7 * 4]u8 = @splat(0);
    try std.testing.expectError(error.ShortImage, encoder.encode(allocator, &short, &out));
}

/// Soft shapes, another in every channel, and an edge.
fn numbers(rgba: []u8, width: usize) void {
    for (0..rgba.len / 4) |index| {
        const across = @as(f32, @floatFromInt(index % width)) / @as(f32, @floatFromInt(width));
        const down = @as(f32, @floatFromInt(index / width)) / @as(f32, @floatFromInt(rgba.len / 4 / width));
        rgba[index * 4 ..][0..4].* = .{
            @intFromFloat(127 + 120 * @sin(across * 9)),
            @intFromFloat(127 + 120 * @cos(down * 7 + across * 3)),
            if (across > 0.5 and down > 0.4) 230 else 0,
            255,
        };
    }
}

/// How far apart one channel of two pictures is, at the most and on average.
fn apart(first: []const u8, second: []const u8, channel: usize) struct { u32, f32 } {
    var worst: u32 = 0;
    var sum: f32 = 0;
    for (0..first.len / 4) |index| {
        const off = @abs(@as(i32, first[index * 4 + channel]) - @as(i32, second[index * 4 + channel]));
        worst = @max(worst, off);
        sum += @floatFromInt(off);
    }
    return .{ worst, sum / @as(f32, @floatFromInt(first.len / 4)) };
}

test "effects: a sheet written as a JPEG reads back, no channel mixed into another" {
    // Sides that are no whole blocks.
    const width = 77;
    const height = 45;
    var rgba: [width * height * 4]u8 = undefined;
    numbers(&rgba, width);
    const file = try jpeg_encode.encodeChannels(allocator, width, height, &rgba, 92);
    defer allocator.free(file);
    try expect(jpeg.isJpeg(file));
    try expect(file.len < rgba.len / 4);
    var back = try jpeg.decode(allocator, file);
    defer back.deinit(allocator);
    try expectEqual(@as(u32, width), back.width);
    try expectEqual(@as(u32, height), back.height);
    // Soft channels come back within a few steps of 255, on average within one.
    for (0..2) |channel| {
        const worst, const mean = apart(&rgba, back.rgba, channel);
        try expect(worst <= 10);
        try expect(mean < 1.2);
    }
    const worst, const mean = apart(&rgba, back.rgba, 2);
    try expect(worst <= 60);
    try expect(mean < 2);
}

test "effects: a flat sheet is a few hundred bytes, a wrong size is refused" {
    var rgba: [64 * 64 * 4]u8 = @splat(255);
    const file = try jpeg_encode.encodeChannels(allocator, 64, 64, &rgba, 85);
    defer allocator.free(file);
    try expect(file.len < 512);
    var back = try jpeg.decode(allocator, file);
    defer back.deinit(allocator);
    for (back.rgba) |byte| try expectEqual(@as(u8, 255), byte);
    try std.testing.expectError(error.InvalidSize, jpeg_encode.encodeChannels(allocator, 0, 64, &rgba, 85));
    try std.testing.expectError(error.ShortImage, jpeg_encode.encodeChannels(allocator, 65, 64, &rgba, 85));
}
