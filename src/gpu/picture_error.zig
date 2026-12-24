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
