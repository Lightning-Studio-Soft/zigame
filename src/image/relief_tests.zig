//! `image/relief.zig`: the heights come back from the slopes that were made of
//! them, the right way up, over the edges, and at any size.
const std = @import("std");
const relief = @import("relief.zig");
const Image = @import("picture.zig").Image;

const allocator = std.testing.allocator;

/// Rows of round stones, each a dome over a flat joint; repeats.
fn stones(u: f32, v: f32) f32 {
    const row = @floor(v * 4);
    const x = @mod(u * 4 + @mod(row, 2) * 0.5, 1) - 0.5;
    const y = v * 4 - row - 0.5;
    const away = (x * x + y * y) / 0.2;
    return if (away < 1) @sqrt(1 - away * 0.9) else @sqrt(0.1);
}

/// A slope across alone, highest in the middle.
fn ridge(u: f32, _: f32) f32 {
    return 0.5 - 0.5 * @cos(u * std.math.tau * 3);
}

fn slant(_: f32, v: f32) f32 {
    return 0.5 - 0.5 * @cos(v * std.math.tau * 3);
}

const Shape = *const fn (f32, f32) f32;

/// The normal map of `shape`, `deep` texels from its lowest to its highest.
fn normalsOf(shape: Shape, width: u32, height: u32, deep: f32) !Image {
    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| for (0..width) |x| {
        const step = [2]f32{ 1 / @as(f32, @floatFromInt(width)), 1 / @as(f32, @floatFromInt(height)) };
        const u = (@as(f32, @floatFromInt(x)) + 0.5) * step[0];
        const v = (@as(f32, @floatFromInt(y)) + 0.5) * step[1];
        const across = (shape(u + step[0] / 2, v) - shape(u - step[0] / 2, v)) * deep;
        const down = (shape(u, v + step[1] / 2) - shape(u, v - step[1] / 2)) * deep;
        const inverse = 1 / @sqrt(across * across + down * down + 1);
        // Green is up, and v runs down.
        for (rgba[(y * width + x) * 4 ..][0..4], [4]f32{ -across * inverse, down * inverse, inverse, 1 }) |*out, part| out.* = @intFromFloat(@round((part + 1) * 127.5));
    };
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// How far the picture is from `shape`, both run from 0 to 1, root mean square.
fn apart(image: *const Image, shape: Shape) f32 {
    var low: f32 = std.math.inf(f32);
    var high: f32 = -std.math.inf(f32);
    var total: f64 = 0;
    for (0..2) |round| for (0..image.height) |y| for (0..image.width) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(image.width));
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(image.height));
        const wanted = shape(u, v);
        if (round == 0) {
            low = @min(low, wanted);
            high = @max(high, wanted);
        } else {
            const off = @as(f32, @floatFromInt(image.rgba[(y * image.width + x) * 4])) / 255 - (wanted - low) / (high - low);
            total += off * off;
        }
    };
    return @floatCast(@sqrt(total / @as(f64, @floatFromInt(image.rgba.len / 4))));
}

test "relief: the heights come back from their slopes, across and down, at any size" {
    const Case = struct { shape: Shape, width: u32, height: u32, deep: f32, expected: [2]u32, most: f32 };
    for ([_]Case{
        .{ .shape = ridge, .width = 128, .height = 64, .deep = 20, .expected = .{ 128, 64 }, .most = 0.02 },
        .{ .shape = slant, .width = 64, .height = 128, .deep = 20, .expected = .{ 64, 128 }, .most = 0.02 },
        .{ .shape = stones, .width = 256, .height = 256, .deep = 12, .expected = .{ 256, 256 }, .most = 0.06 },
        // Neither side a power of two, and the picture not square.
        .{ .shape = stones, .width = 300, .height = 200, .deep = 12, .expected = .{ 256, 128 }, .most = 0.06 },
        .{ .shape = stones, .width = 1500, .height = 1100, .deep = 60, .expected = .{ 1024, 1024 }, .most = 0.06 },
    }) |case| {
        var normals = try normalsOf(case.shape, case.width, case.height, case.deep);
        defer normals.deinit(allocator);
        var heights = try relief.fromNormals(allocator, &normals);
        defer heights.deinit(allocator);
        try std.testing.expectEqual(case.expected, .{ heights.width, heights.height });
        const off = apart(&heights, case.shape);
        errdefer std.debug.print("{d}x{d}: {d:.4} apart\n", .{ case.width, case.height, off });
        try std.testing.expect(off <= case.most);
    }
}

test "relief: a picture that leans nowhere is the surface itself, and so is one texel" {
    for ([_][2]u32{ .{ 64, 32 }, .{ 1, 1 }, .{ 1, 7 } }) |size| {
        const rgba = try allocator.alloc(u8, @as(usize, size[0]) * size[1] * 4);
        for (0..rgba.len / 4) |index| rgba[index * 4 ..][0..4].* = .{ 128, 128, 255, 255 };
        var normals = Image{ .width = size[0], .height = size[1], .rgba = rgba };
        defer normals.deinit(allocator);
        var heights = try relief.fromNormals(allocator, &normals);
        defer heights.deinit(allocator);
        for (heights.rgba) |value| try std.testing.expectEqual(@as(u8, 255), value);
    }
}

test "relief: what is no normal map still gives heights, and none are left out" {
    const rgba = try allocator.alloc(u8, 128 * 128 * 4);
    var random = std.Random.DefaultPrng.init(2);
    random.random().bytes(rgba);
    var noise = Image{ .width = 128, .height = 128, .rgba = rgba };
    defer noise.deinit(allocator);
    var heights = try relief.fromNormals(allocator, &noise);
    defer heights.deinit(allocator);
    var seen: [256]bool = @splat(false);
    for (0..heights.rgba.len / 4) |index| seen[heights.rgba[index * 4]] = true;
    try std.testing.expect(seen[0] and seen[255]);
}
