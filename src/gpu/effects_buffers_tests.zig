//! The stretches of a buffer that are taken, and the ones that come back.
const std = @import("std");
const buffers = @import("effects_buffers.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "effects: room that is given back is used again, and neighbours become one" {
    var ranges: buffers.Ranges = .{};
    defer ranges.deinit(allocator);
    const first = try ranges.take(allocator, 4);
    const second = try ranges.take(allocator, 2);
    const third = try ranges.take(allocator, 3);
    try testing.expectEqualSlices(u32, &.{ 0, 4, 6 }, &.{ first, second, third });
    ranges.give(first, 4);
    try testing.expectEqual(@as(u32, 0), try ranges.take(allocator, 3));
    // One unit is left there: too few for two, which go to the end.
    try testing.expectEqual(@as(u32, 9), try ranges.take(allocator, 2));
    ranges.give(second, 2);
    try testing.expectEqual(@as(u32, 3), try ranges.take(allocator, 3));
    try testing.expectEqual(@as(u32, 11), ranges.taken);
}

test "effects: taking and giving at random never lends a unit twice, and all of it comes back" {
    var ranges: buffers.Ranges = .{};
    defer ranges.deinit(allocator);
    var random = std.Random.DefaultPrng.init(7);
    const dice = random.random();
    var out: [64]?struct { first: u32, count: u32 } = @splat(null);
    var lent: [4096]bool = @splat(false);
    for (0..5000) |_| {
        const slot = &out[dice.uintLessThan(usize, out.len)];
        if (slot.*) |held| {
            for (lent[held.first..][0..held.count]) |*unit| unit.* = false;
            ranges.give(held.first, held.count);
            slot.* = null;
            continue;
        }
        const count = dice.intRangeAtMost(u32, 1, 40);
        const first = try ranges.take(allocator, count);
        for (lent[first..][0..count]) |*unit| {
            try testing.expect(!unit.*);
            unit.* = true;
        }
        slot.* = .{ .first = first, .count = count };
    }
    for (&out) |*slot| if (slot.*) |held| ranges.give(held.first, held.count);
    try testing.expectEqual(@as(u32, 0), ranges.end);
    try testing.expectEqual(@as(usize, 0), ranges.free.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.taken);
}
