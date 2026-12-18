//! Tests for the updater window's pixels (`raster.zig`).
const std = @import("std");
const raster = @import("raster.zig");

const Canvas = raster.Canvas;
const Rgba = raster.Rgba;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const black: Rgba = .{ .r = 0, .g = 0, .b = 0 };
const white: Rgba = .{ .r = 255, .g = 255, .b = 255 };

fn canvas(width: u32, height: u32) !Canvas {
    var picture = try Canvas.init(std.testing.allocator, width, height);
    picture.clear(black);
    return picture;
}

test "a rectangle covers its pixels, leaves the rest, and its round corner is cut" {
    var picture = try canvas(20, 20);
    defer picture.deinit(std.testing.allocator);
    picture.roundRect(.{ .x = 2, .y = 2, .w = 16, .h = 16 }, 6, white);
    try expectEqual(white, picture.at(10, 10));
    try expectEqual(black, picture.at(0, 0));
    try expectEqual(black, picture.at(19, 19));
    // The corner pixel is outside the round.
    try expectEqual(black, picture.at(2, 2));
    // An edge that falls between pixels is drawn half.
    picture.clear(black);
    picture.roundRect(.{ .x = 2.5, .y = 2, .w = 4, .h = 4 }, 0, white);
    const half = picture.at(2, 3).r;
    try expect(half > 100 and half < 155);
}

test "a ring is its outline only, and a disc is filled" {
    var picture = try canvas(21, 21);
    defer picture.deinit(std.testing.allocator);
    picture.ring(10.5, 10.5, 8, 2, white);
    try expectEqual(black, picture.at(10, 10));
    try expectEqual(white, picture.at(10, 3));
    picture.disc(10.5, 10.5, 8, white);
    try expectEqual(white, picture.at(10, 10));
}

test "a faded colour is laid over what is under it, and off the canvas is nothing" {
    var picture = try canvas(4, 4);
    defer picture.deinit(std.testing.allocator);
    picture.blend(1, 1, white.fade(0.5), 1);
    const mixed = picture.at(1, 1);
    try expect(mixed.r > 120 and mixed.r < 135);
    try expectEqual(@as(u8, 255), mixed.a);
    picture.blend(-1, 2, white, 1);
    picture.blend(4, 0, white, 1);
    picture.line(-5, -5, 20, 20, 2, white);
    try expectEqual(white, picture.at(2, 2));
}

test "a glyph's coverage is laid down at its place" {
    var picture = try canvas(6, 6);
    defer picture.deinit(std.testing.allocator);
    const cells = [_]u8{ 255, 0, 0, 255 };
    picture.coverage(2, 3, &cells, 2, 2, 2, white);
    try expectEqual(white, picture.at(2, 3));
    try expectEqual(black, picture.at(3, 3));
    try expectEqual(white, picture.at(3, 4));
}
