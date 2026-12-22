//! Tests of what looks alike in a picture (`color_pairs.zig`), of pictures
//! made here.
const std = @import("std");
const color_pairs = @import("color_pairs.zig");
const color_vision = @import("color_vision.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// A picture filled with one colour, and boxes on it.
const Picture = struct {
    width: usize,
    height: usize,
    pixels: []u8,

    fn init(width: usize, height: usize, color: [3]u8) !Picture {
        const pixels = try allocator.alloc(u8, width * height * 4);
        var self: Picture = .{ .width = width, .height = height, .pixels = pixels };
        self.box(0, 0, width, height, color);
        return self;
    }

    fn deinit(self: *Picture) void {
        allocator.free(self.pixels);
    }

    fn box(self: *Picture, x: usize, y: usize, width: usize, height: usize, color: [3]u8) void {
        for (y..y + height) |row| for (x..x + width) |column| {
            self.pixels[(row * self.width + column) * 4 ..][0..4].* = .{ color[0], color[1], color[2], 255 };
        };
    }

    fn areas(self: *const Picture) !color_pairs.Areas {
        return color_pairs.areasOf(allocator, self.pixels, self.width, self.height);
    }
};

const grass: [3]u8 = .{ 92, 130, 40 };
const berry: [3]u8 = .{ 170, 90, 40 };
const sky: [3]u8 = .{ 120, 170, 230 };

test "colours: a picture is its few large colours, where they are, and shades of one are one" {
    var picture = try Picture.init(200, 100, grass);
    defer picture.deinit();
    picture.box(0, 0, 200, 50, sky);
    // The grass has light and shadow on it, a step at a time.
    for (0..50) |row| {
        const shade: i16 = @divTrunc(@as(i16, @intCast(row)) - 25, 5);
        picture.box(0, 50 + row, 200, 1, .{ @intCast(92 + shade), @intCast(130 + shade), @intCast(40 + shade) });
    }
    picture.box(150, 60, 20, 20, berry);
    // Two pixels of white: nothing anybody has to tell apart.
    picture.box(3, 3, 2, 1, .{ 255, 255, 255 });
    const areas = try picture.areas();
    try expectEqual(@as(usize, 3), areas.count);
    const found = areas.slice();
    try expectApproxEqAbs(@as(f32, 0.5), found[0].share, 0.001);
    try expectEqual(sky, found[0].color);
    try expectApproxEqAbs(@as(f32, 0.5), found[0].at[0], 0.01);
    try expectApproxEqAbs(@as(f32, 0.25), found[0].at[1], 0.01);
    try expect(color_vision.difference(grass, found[1].color) < 2);
    try expectEqual(berry, found[2].color);
    try expectApproxEqAbs(@as(f32, 0.02), found[2].share, 0.001);
    try expectApproxEqAbs(@as(f32, 0.8), found[2].at[0], 0.01);
    try expectApproxEqAbs(@as(f32, 0.7), found[2].at[1], 0.01);
}

test "colours: red berries on grass are one colour to some, and the player's own option parts them again" {
    var picture = try Picture.init(100, 100, grass);
    defer picture.deinit();
    picture.box(0, 0, 100, 40, sky);
    picture.box(40, 60, 10, 10, berry);
    const areas = try picture.areas();
    var room: [4]color_pairs.Pair = undefined;
    var named: usize = 0;
    for ([_]color_vision.Kind{ .protan, .deutan }) |kind| {
        const pairs = color_pairs.pairsOf(areas.slice(), kind, &room);
        errdefer std.debug.print("{t}: {d} pairs\n", .{ kind, pairs.len });
        for (pairs) |*pair| {
            try expectEqual(kind, pair.kind);
            try expect(pair.theirs < color_pairs.alike and pair.others >= color_pairs.apart);
            try expect(pair.helped > pair.theirs);
            // The sky is no part of any.
            try expect(!std.meta.eql(sky, pair.first.color) and !std.meta.eql(sky, pair.second.color));
            named += 1;
        }
    }
    try expect(named >= 1);
    try expectEqual(@as(usize, 0), color_pairs.pairsOf(areas.slice(), .tritan, &room).len);
}

test "colours: with more pairs than there is room for the plainest are named, and an empty picture has none" {
    // Greens and reds of one lightness each.
    var picture = try Picture.init(80, 80, grass);
    defer picture.deinit();
    const reds = [_][3]u8{ .{ 150, 100, 40 }, .{ 170, 90, 40 }, .{ 190, 70, 40 }, .{ 205, 40, 40 } };
    for (reds, 0..) |red, index| picture.box(index * 20, 0, 20, 20, red);
    const areas = try picture.areas();
    var all: [32]color_pairs.Pair = undefined;
    const pairs = color_pairs.pairsOf(areas.slice(), .deutan, &all);
    for (pairs[1..], pairs[0 .. pairs.len - 1]) |*later, *earlier| try expect(later.others <= earlier.others);
    var two: [2]color_pairs.Pair = undefined;
    const kept = color_pairs.pairsOf(areas.slice(), .deutan, &two);
    try expectEqual(@min(pairs.len, 2), kept.len);
    for (kept, pairs[0..kept.len]) |*one, *other| try expectEqual(other.*, one.*);
    try expectEqual(@as(usize, 0), color_pairs.pairsOf(areas.slice(), .deutan, &.{}).len);

    const nothing = try color_pairs.areasOf(allocator, &.{}, 0, 0);
    try expectEqual(@as(usize, 0), nothing.count);
    // Fewer pixels than it says it has.
    const short = try color_pairs.areasOf(allocator, picture.pixels[0..8], 80, 80);
    try expectEqual(@as(usize, 1), short.count);
}
