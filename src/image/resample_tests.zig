const std = @import("std");
const resample = @import("resample.zig");

const testing = std.testing;

/// A `width` x `height` RGBA picture, opaque black, with an opaque white
/// one-pixel vertical line at every x where `x % period == phase`.
fn hairlines(allocator: std.mem.Allocator, width: u32, height: u32, period: u32, phase: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |row| {
        for (0..width) |column| {
            const index = (row * width + column) * 4;
            const value: u8 = if (column % period == phase) 255 else 0;
            pixels[index..][0..4].* = .{ value, value, value, 255 };
        }
    }
    return pixels;
}

test "a picture already the size of the slot comes back unchanged" {
    const allocator = testing.allocator;
    const source = try hairlines(allocator, 8, 6, 3, 1);
    defer allocator.free(source);
    const fitted = try resample.fit(allocator, source, 8, 6, 8, 6, .straight);
    defer allocator.free(fitted);
    try testing.expectEqualSlices(u8, source, fitted);
}

test "shrinking keeps every hairline's ink: each one carries its share, none vanishes" {
    // 128 -> 84 columns, the /assets thumbnail at 175 %: 1.52 source pixels
    // to a drawn one, so a point or bilinear sample lands on some lines and
    // between others.
    const allocator = testing.allocator;
    const source = try hairlines(allocator, 128, 4, 4, 1);
    defer allocator.free(source);
    const fitted = try resample.fit(allocator, source, 128, 4, 84, 4, .premultiplied);
    defer allocator.free(fitted);

    const ratio: f32 = 128.0 / 84.0;
    var line: u32 = 0;
    while (line < 32) : (line += 1) {
        // the line covers [4k+1, 4k+2) in the source, [that] / ratio drawn
        const from = (@as(f32, @floatFromInt(4 * line + 1))) / ratio;
        const to = (@as(f32, @floatFromInt(4 * line + 2))) / ratio;
        var ink: f32 = 0;
        var column: usize = @intFromFloat(@floor(from));
        while (column < 84 and @as(f32, @floatFromInt(column)) < to) : (column += 1) {
            ink += @as(f32, @floatFromInt(fitted[(1 * 84 + column) * 4])) / 255.0;
        }
        errdefer std.debug.print("line {d} carries {d} of the {d} it should\n", .{ line, ink, 1 / ratio });
        try testing.expectApproxEqAbs(1 / ratio, ink, 0.01);
    }
}

test "a picture is fitted inside the slot, centred on whole pixels, the rest transparent" {
    const allocator = testing.allocator;
    // 4:1 into 8 x 8: drawn 8 x 2, two rows down... centred: rows 3 and 4
    var source: [16 * 4 * 4]u8 = undefined;
    for (0..source.len / 4) |index| source[index * 4 ..][0..4].* = .{ 200, 100, 50, 255 };
    const fitted = try resample.fit(allocator, &source, 16, 4, 8, 8, .straight);
    defer allocator.free(fitted);
    for (0..8) |row| {
        for (0..8) |column| {
            const pixel = fitted[(row * 8 + column) * 4 ..][0..4];
            if (row == 3 or row == 4) {
                try testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, pixel);
            } else {
                try testing.expectEqual(@as(u8, 0), pixel[3]);
            }
        }
    }
    const size = resample.fittedSize(16, 4, 8, 8);
    try testing.expectEqual(@as(u32, 8), size.width);
    try testing.expectEqual(@as(u32, 2), size.height);
}

test "colour is averaged premultiplied: a transparent neighbour never darkens an edge" {
    // an opaque white pixel beside a fully transparent BLACK one, halved:
    // straight-alpha averaging gives grey at half alpha (a dark fringe); the
    // right answer is white at half alpha
    const allocator = testing.allocator;
    const source = [_]u8{ 255, 255, 255, 255, 0, 0, 0, 0 };
    const straight = try resample.fit(allocator, &source, 2, 1, 1, 1, .straight);
    defer allocator.free(straight);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 128 }, straight);
    const premultiplied = try resample.fit(allocator, &source, 2, 1, 1, 1, .premultiplied);
    defer allocator.free(premultiplied);
    try testing.expectEqualSlices(u8, &.{ 128, 128, 128, 128 }, premultiplied);
}

test "enlarging is bilinear: a step becomes a ramp, the ends keep their colour" {
    const allocator = testing.allocator;
    const source = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255 };
    const fitted = try resample.fit(allocator, &source, 2, 1, 4, 2, .straight);
    defer allocator.free(fitted);
    // 2 x 1 into 4 x 2: drawn 4 x 2 (aspect 2:1 kept)
    const expected = [_]u8{ 0, 64, 191, 255 };
    for (0..2) |row| {
        for (expected, 0..) |value, column| {
            try testing.expectEqual(value, fitted[(row * 4 + column) * 4]);
        }
    }
}

test "an empty picture or slot is refused rather than divided by zero" {
    const allocator = testing.allocator;
    const source = [_]u8{ 1, 2, 3, 4 };
    try testing.expectError(error.EmptyImage, resample.fit(allocator, &source, 0, 1, 4, 4, .straight));
    try testing.expectError(error.EmptyImage, resample.fit(allocator, &source, 1, 1, 0, 4, .straight));
    try testing.expectError(error.EmptyImage, resample.stretch(allocator, &source, 1, 1, 0, 4, .apart));
    try testing.expectError(error.EmptyImage, resample.stretch(allocator, &source, 0, 1, 4, 4, .apart));
    try testing.expectError(error.ShortImage, resample.fit(allocator, &source, 2, 2, 4, 4, .straight));
}
