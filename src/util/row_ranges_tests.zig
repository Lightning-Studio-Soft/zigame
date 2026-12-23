//! `util/row_ranges.zig`: no row is handed out twice, none is lost, and what is
//! free and side by side is one range.
const std = @import("std");
const RowRanges = @import("row_ranges.zig").RowRanges;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the first free rows that are long enough are given, and those given back are joined again" {
    var ranges = RowRanges{};
    defer ranges.deinit(allocator);
    try expectEqual(null, try ranges.take(allocator, 1));
    try ranges.grow(allocator, 100);
    try expectEqual(0, try ranges.take(allocator, 40));
    try expectEqual(40, try ranges.take(allocator, 20));
    try expectEqual(60, try ranges.take(allocator, 40));
    try expectEqual(null, try ranges.take(allocator, 1));
    ranges.give(0, 40);
    ranges.give(60, 40);
    // Forty at either end: no fifty side by side.
    try expectEqual(null, try ranges.take(allocator, 50));
    try expectEqual(0, try ranges.take(allocator, 10));
    ranges.give(40, 20);
    try expectEqual(1, ranges.free.items.len);
    try expectEqual(10, try ranges.take(allocator, 90));
    try expectEqual(100, ranges.used);
}

test "a table that grows keeps what was given, and its new rows join the free ones at its end" {
    var ranges = RowRanges{};
    defer ranges.deinit(allocator);
    try ranges.grow(allocator, 10);
    try expectEqual(0, try ranges.take(allocator, 6));
    try expectEqual(null, try ranges.take(allocator, 8));
    try ranges.grow(allocator, 14);
    try expectEqual(6, try ranges.take(allocator, 8));
    try expectEqual(0, ranges.free.items.len);
    try ranges.grow(allocator, 20);
    try expectEqual(14, try ranges.take(allocator, 6));
    ranges.give(0, 6);
    ranges.give(6, 8);
    ranges.give(14, 6);
    try expectEqual(1, ranges.free.items.len);
    try expectEqual(0, try ranges.take(allocator, 20));
}

test "whatever is taken and given back, no row is anybody's twice and none is lost" {
    var prng = std.Random.DefaultPrng.init(0x20135);
    const random = prng.random();
    var ranges = RowRanges{};
    defer ranges.deinit(allocator);
    const size = 2_000;
    try ranges.grow(allocator, size / 2);
    var owner: [size]u16 = @splat(0);
    const Held = struct { first: u32, count: u32, name: u16 };
    var held: std.ArrayList(Held) = .empty;
    defer held.deinit(allocator);
    var refused: usize = 0;
    for (1..20_000) |step| {
        if (step % 4_000 == 0) try ranges.grow(allocator, @min(ranges.size + size / 8, size));
        if (held.items.len > 0 and random.uintLessThan(u32, 100) < 48) {
            const one = held.swapRemove(random.uintLessThan(usize, held.items.len));
            for (owner[one.first..][0..one.count]) |*row| {
                try expectEqual(one.name, row.*);
                row.* = 0;
            }
            ranges.give(one.first, one.count);
        } else {
            const count = 1 + random.uintLessThan(u32, 60);
            const first = try ranges.take(allocator, count) orelse {
                refused += 1;
                continue;
            };
            const name: u16 = @intCast(step);
            for (owner[first..][0..count]) |*row| {
                try expectEqual(0, row.*);
                row.* = name;
            }
            try held.append(allocator, .{ .first = first, .count = count, .name = name });
        }
        // What the list calls free is what nobody has, and nothing in it touches.
        var free: usize = 0;
        for (ranges.free.items, 0..) |range, index| {
            free += range.count;
            if (index > 0) try expect(ranges.free.items[index - 1].first + ranges.free.items[index - 1].count < range.first);
            if (step % 97 == 0) for (owner[range.first..][0..range.count]) |row| try expectEqual(0, row);
        }
        try expectEqual(ranges.size, free + ranges.used);
        try expectEqual(held.items.len, ranges.ranges);
    }
    try expect(refused > 100);
}
