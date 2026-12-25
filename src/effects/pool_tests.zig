//! Tests for `pool.zig`.
const std = @import("std");
const Pool = @import("pool.zig").Pool;

const testing = std.testing;

test "effects: a block given back is the next one taken" {
    var pool = Pool.init(testing.allocator);
    defer pool.deinit();
    const first = try pool.take(f32, 100);
    const place = first.ptr;
    pool.give(f32, first);
    const held = pool.held;
    // Another type and another count of the same size class.
    const second = try pool.take(u64, 40);
    defer pool.give(u64, second);
    try testing.expectEqual(@intFromPtr(place), @intFromPtr(second.ptr));
    try testing.expectEqual(held, pool.held);
}

test "effects: a pool holds what was used at once, not what was used in all" {
    var pool = Pool.init(testing.allocator);
    defer pool.deinit();
    for (0..1000) |_| {
        var blocks: [4][]u32 = undefined;
        for (&blocks) |*block| block.* = try pool.take(u32, 1000);
        for (blocks) |block| pool.give(u32, block);
    }
    try testing.expectEqual(@as(usize, 4 * 4096), pool.held);
    pool.trim();
    try testing.expectEqual(@as(usize, 0), pool.held);
    try testing.expectEqual(@as(usize, 0), (try pool.take(u8, 0)).len);
}

test "effects: what is kept to give blocks back grows with the blocks, not by half with every one" {
    var pool = Pool.init(testing.allocator);
    defer pool.deinit();
    var blocks: [24][]u8 = undefined;
    for (&blocks) |*block| block.* = try pool.take(u8, 200);
    errdefer std.debug.print("{d} places for {d} blocks\n", .{ pool.idle[0].capacity, blocks.len });
    // By half with every block it was 1.5 to the 24th: a hundred effects at
    // once asked for more memory than there is.
    try testing.expect(pool.idle[0].capacity <= 4 * blocks.len);
    for (blocks) |block| pool.give(u8, block);
    try testing.expectEqual(blocks.len, pool.idle[0].items.len);
    try testing.expectEqual(@as(usize, 24 * 256), pool.held);
    pool.trim();
    try testing.expectEqual(@as(usize, 0), pool.held);
}

test "effects: a pool gives no more than its limit, and lets go of what is idle first" {
    var pool = Pool.init(testing.allocator);
    defer pool.deinit();
    pool.most = 4096;
    const small = try pool.take(u8, 1024);
    pool.give(u8, small);
    // The kilobyte nobody uses makes room for all four.
    const large = try pool.take(u8, 4096);
    try testing.expectEqual(@as(usize, 4096), pool.held);
    try testing.expectError(error.OutOfMemory, pool.take(u8, 1));
    pool.give(u8, large);
    pool.give(u8, try pool.take(u8, 3000));
}
