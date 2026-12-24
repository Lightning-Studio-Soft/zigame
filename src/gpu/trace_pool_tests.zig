//! Handing out stretches of one buffer (`gpu/trace_pool.zig`), without a
//! device: nothing is handed out twice, and what comes back joins up again.
const std = @import("std");
const trace_pool = @import("trace_pool.zig");

const Ranges = trace_pool.Ranges;
const testing = std.testing;

test "stretches never overlap, and all of them given back make one again" {
    const allocator = testing.allocator;
    var ranges: Ranges = .{};
    defer ranges.deinit(allocator);
    try testing.expectEqual(@as(?u32, null), ranges.take(1));
    try ranges.grow(allocator, 100);
    try testing.expectEqual(@as(?u32, 0), ranges.take(40));
    try testing.expectEqual(@as(?u32, 40), ranges.take(40));
    try testing.expectEqual(@as(?u32, null), ranges.take(40));
    // Grown while part of it is in use: the new end joins the free one.
    try ranges.grow(allocator, 200);
    try testing.expectEqual(@as(?u32, 80), ranges.take(120));
    try testing.expectEqual(@as(u32, 200), ranges.used);

    var generator: std.Random.DefaultPrng = .init(11);
    const random = generator.random();
    var held: std.ArrayList(Ranges.Range) = .empty;
    defer held.deinit(allocator);
    try held.appendSlice(allocator, &.{ .{ .at = 0, .len = 40 }, .{ .at = 40, .len = 40 }, .{ .at = 80, .len = 120 } });
    for (0..2000) |_| {
        if (random.boolean() and held.items.len > 0) {
            try ranges.release(allocator, held.swapRemove(random.uintLessThan(usize, held.items.len)));
            continue;
        }
        const len = 1 + random.uintLessThan(u32, 24);
        const at = ranges.take(len) orelse continue;
        for (held.items) |other| try testing.expect(at + len <= other.at or other.at + other.len <= at);
        try testing.expect(at + len <= ranges.size);
        try held.append(allocator, .{ .at = at, .len = len });
    }
    for (held.items) |range| try ranges.release(allocator, range);
    try testing.expectEqual(@as(u32, 0), ranges.used);
    try testing.expectEqualSlices(Ranges.Range, &.{.{ .at = 0, .len = 200 }}, ranges.free.items);
}

test "the end is kept from those who may not have it" {
    const allocator = testing.allocator;
    var ranges: Ranges = .{};
    defer ranges.deinit(allocator);
    try ranges.grow(allocator, 100);
    try testing.expectEqual(@as(?u32, 0), ranges.takeBefore(90, 80));
    try testing.expectEqual(@as(?u32, null), ranges.takeBefore(90, 12));
    try testing.expectEqual(@as(?u32, 80), ranges.takeBefore(90, 10));
    try testing.expectEqual(@as(?u32, null), ranges.takeBefore(90, 1));
    try testing.expectEqual(@as(?u32, 90), ranges.take(10));
    try testing.expectEqual(@as(?u32, null), ranges.take(1));
}
