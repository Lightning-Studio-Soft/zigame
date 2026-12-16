//! The sprites' draw order (`sprite_order.zig`) is the order a stable sort on
//! `(layer, y)` gives.
const std = @import("std");
const order = @import("sprite_order.zig");

const allocator = std.testing.allocator;

const Sprite = struct {
    layer: i32,
    y: f32,
    id: u32,

    fn lessThan(_: void, left: Sprite, right: Sprite) bool {
        if (left.layer != right.layer) return left.layer < right.layer;
        return left.y < right.y;
    }
};

fn expectSameOrder(sprites: []const Sprite) !void {
    const expected = try allocator.dupe(Sprite, sprites);
    defer allocator.free(expected);
    std.mem.sort(Sprite, expected, {}, Sprite.lessThan);

    const items = try allocator.alloc(order.Keyed, sprites.len);
    defer allocator.free(items);
    const scratch = try allocator.alloc(order.Keyed, sprites.len);
    defer allocator.free(scratch);
    for (sprites, items, 0..) |sprite, *item, index| item.* = .{ .key = order.key(sprite.layer, sprite.y), .index = @intCast(index) };
    const sorted = order.sort(items, scratch);
    for (expected, sorted) |want, got| try std.testing.expectEqual(want.id, sprites[got.index].id);
}

test "keys compare as (layer, y) do, -0 and +0 are one height" {
    try std.testing.expect(order.key(-1, 1000) < order.key(0, -1000));
    try std.testing.expect(order.key(0, -2.5) < order.key(0, -1));
    try std.testing.expect(order.key(0, -1) < order.key(0, 0));
    try std.testing.expect(order.key(0, 0) < order.key(0, 1e-30));
    try std.testing.expect(order.key(0, 3) < order.key(1, -std.math.inf(f32)));
    try std.testing.expectEqual(order.key(2, 0.0), order.key(2, -0.0));
    try std.testing.expect(order.key(std.math.minInt(i32), 0) < order.key(std.math.maxInt(i32), 0));
}

test "one layer of random heights, many of them equal: the stable sort's order" {
    var prng = std.Random.DefaultPrng.init(0xb0b);
    const random = prng.random();
    var sprites: [5000]Sprite = undefined;
    for (&sprites, 0..) |*sprite, index| sprite.* = .{
        .layer = 0,
        // A coarse grid of heights, so equal keys are common.
        .y = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -300, 300))) * 0.5,
        .id = @intCast(index),
    };
    try expectSameOrder(&sprites);
}

test "several layers, negative ones and both zeros: the stable sort's order" {
    var prng = std.Random.DefaultPrng.init(0x1a7e5);
    const random = prng.random();
    var sprites: [3000]Sprite = undefined;
    for (&sprites, 0..) |*sprite, index| sprite.* = .{
        .layer = random.intRangeAtMost(i32, -3, 3),
        .y = switch (random.uintLessThan(u8, 4)) {
            0 => 0.0,
            1 => -0.0,
            else => (random.float(f32) - 0.5) * 2000,
        },
        .id = @intCast(index),
    };
    try expectSameOrder(&sprites);
}

test "a sorted list, one sprite and none stay as they are" {
    var sprites: [64]Sprite = undefined;
    for (&sprites, 0..) |*sprite, index| sprite.* = .{ .layer = 1, .y = @floatFromInt(index), .id = @intCast(index) };
    try expectSameOrder(&sprites);
    try expectSameOrder(sprites[0..1]);
    try expectSameOrder(sprites[0..0]);
}
