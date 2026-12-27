//! How far one RGBA8 picture is from another, for the tests that compare a
//! way of drawing a scene with many samples a pixel. Not a test file itself.
const std = @import("std");
const png = @import("../image/png.zig");

/// How far `picture` is from `truth` in the pixels `mask` has, as `rms`.
pub fn rmsWhere(mask: []const bool, truth: []const u8, picture: []const u8) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    for (mask, 0..) |counts, pixel| if (counts) for (truth[pixel * 4 ..][0..3], picture[pixel * 4 ..][0..3]) |left, right| {
        const away = @as(f64, @floatFromInt(left)) - @as(f64, @floatFromInt(right));
        sum += away * away;
        count += 1;
    };
    return if (count == 0) 0 else @sqrt(sum / count);
}

/// `ZIGAME_SCALE_DUMP=<folder>`: `picture` there as `<name>.png`, to look at.
pub fn dump(name: []const u8, picture: []const u8, width: u32, height: u32) !void {
    const folder = std.mem.span(std.c.getenv("ZIGAME_SCALE_DUMP") orelse return);
    const allocator = std.testing.allocator;
    const bytes = try png.encodeRgba(allocator, width, height, picture);
    defer allocator.free(bytes);
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ folder, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

/// The root of the mean squared difference of the colours, 0 to 255.
pub fn rms(truth: []const u8, picture: []const u8) f64 {
    var sum: f64 = 0;
    for (truth, picture, 0..) |expected, seen, index| {
        if (index % 4 == 3) continue;
        const away = @as(f64, @floatFromInt(expected)) - @as(f64, @floatFromInt(seen));
        sum += away * away;
    }
    return @sqrt(sum / @as(f64, @floatFromInt(truth.len / 4 * 3)));
}

/// Resolve a square grid of samples per pixel in linear light. The source
/// is an opaque RGBA8 frame of size (width * side) by (height * side).
pub fn resolve(samples: []const u8, width: u32, height: u32, side: u32) ![]u8 {
    const allocator = std.testing.allocator;
    std.debug.assert(side > 0 and samples.len == @as(usize, width) * height * side * side * 4);
    var light: [256]f32 = undefined;
    for (&light, 0..) |*value, code| value.* = std.math.pow(f32, @as(f32, @floatFromInt(code)) / 255.0, 2.2);
    const picture = try allocator.alloc(u8, @as(usize, width) * height * 4);
    const share = 1.0 / @as(f32, @floatFromInt(side * side));
    for (0..height) |row| for (0..width) |column| for (0..4) |channel| {
        var sum: f32 = 0;
        for (0..side) |down| for (0..side) |along| {
            sum += light[samples[((row * side + down) * width * side + column * side + along) * 4 + channel]];
        };
        picture[(row * width + column) * 4 + channel] = @round(std.math.pow(f32, sum * share, 1.0 / 2.2) * 255.0);
    };
    return picture;
}
