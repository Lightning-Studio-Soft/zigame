const std = @import("std");
const places = @import("places.zig");

fn sample() [132]u8 {
    var bytes: [132]u8 = @splat(0);
    @memcpy(bytes[0..12], "ZPLC\x01\x00\x00\x00\x03\x00\x00\x00");
    for ([_]f32{ 65, -1, -64 }, 0..) |x, index| {
        for ([_]f32{ x, x, 4, 0, 0, 0, 1, 1, 2, 3 }, 0..) |value, field| {
            std.mem.writeInt(u32, bytes[12 + index * 40 + field * 4 ..][0..4], @bitCast(value), .little);
        }
    }
    return bytes;
}

test "ZPLC transforms keep file order within signed cells and honour cell edges" {
    const bytes = sample();
    var grid = try places.parse(std.testing.allocator, &bytes);
    defer grid.deinit(std.testing.allocator);
    try std.testing.expectEqual(2, grid.cells.len);
    const west = grid.columns(-64, -1);
    try std.testing.expectEqual(1, west.len);
    try std.testing.expectEqual(2, west[0].count);
    try std.testing.expectEqual(-64, west[0].low);
    try std.testing.expectEqual(-1, grid.inCell(west[0])[0].position[0]);
    try std.testing.expectEqual(3, grid.places[0].axis_z[2]);
    try std.testing.expectEqual(0, grid.columns(0, 63).len);
    try std.testing.expectEqual(1, grid.columns(64, 65).len);
}

test "what is written is read as it was, each square under its numbers" {
    const allocator = std.testing.allocator;
    const Transform = @import("../math/transform.zig").Transform;
    const transforms = [_]Transform{
        .{ .position = .{ 70, 2, -1, 0 } },
        .{ .position = .{ -3, 5, 200, 0 }, .rotation = .{ 0, 0.6, 0, 0.8 }, .scale = .{ 2, 3, 4, 0 } },
        .{ .position = .{ 71, 4, -2, 0 } },
    };
    const bytes = try places.encode(allocator, &transforms);
    defer allocator.free(bytes);
    var grid = try places.parse(allocator, bytes);
    defer grid.deinit(allocator);
    const east = grid.at(1, -1).?;
    try std.testing.expectEqual(2, east.count);
    try std.testing.expectEqual(70, grid.inCell(east)[0].position[0]);
    try std.testing.expectEqual(4, east.high);
    const north = grid.inCell(grid.at(-1, 3).?);
    try std.testing.expectEqual(1, north.len);
    const turned = transforms[1].toMat4();
    try std.testing.expectEqual([3]f32{ turned[0][0], turned[0][1], turned[0][2] }, north[0].axis_x);
    for ([_][2]i32{ .{ 1, 0 }, .{ 0, -1 }, .{ -1, 2 }, .{ 2, -1 } }) |square| try std.testing.expect(grid.at(square[0], square[1]) == null);
}

test "ZPLC rejects truncated, trailing, absurd and nonfinite records before use" {
    var bytes = sample();
    for (0..bytes.len) |size| {
        if (places.validate(bytes[0..size])) return error.AcceptedTruncatedFile else |_| {}
    }
    bytes[0] = '!';
    try std.testing.expectError(error.BadMagic, places.parse(std.testing.allocator, &bytes));
    bytes = sample();
    bytes[4] = 2;
    try std.testing.expectError(error.BadVersion, places.parse(std.testing.allocator, &bytes));
    bytes = sample();
    @memset(bytes[24..40], 0);
    try std.testing.expectError(error.BadRotation, places.parse(std.testing.allocator, &bytes));
    bytes = sample();
    bytes[8] = 1;
    try std.testing.expectError(error.BadLength, places.parse(std.testing.allocator, &bytes));
    @memset(bytes[8..12], 0xff);
    try std.testing.expectError(error.TooManyPlaces, places.parse(std.testing.allocator, &bytes));
    bytes = sample();
    @memset(bytes[12..16], 0xff);
    try std.testing.expectError(error.BadTransform, places.parse(std.testing.allocator, &bytes));
}
