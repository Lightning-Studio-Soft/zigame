//! The paged entity → dense index map (`sparse_index.zig`).
const std = @import("std");
const SparseIndex = @import("sparse_index.zig").SparseIndex;
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

test "an id is found at the index it was put at, and not after it is removed" {
    var index: SparseIndex = .{};
    defer index.deinit(allocator);
    try expectEqual(@as(?usize, null), index.get(0));
    try expectEqual(@as(?usize, null), index.get(std.math.maxInt(u32)));
    try index.put(allocator, 7, 0);
    try index.put(allocator, 2048, 1);
    try index.put(allocator, 0, 2);
    try expectEqual(@as(?usize, 0), index.get(7));
    try expectEqual(@as(?usize, 1), index.get(2048));
    try expectEqual(@as(?usize, 2), index.get(0));
    try expectEqual(@as(?usize, null), index.get(8));
    try expectEqual(@as(?usize, null), index.get(1024));
    index.set(7, 5);
    try expectEqual(@as(?usize, 5), index.get(7));
    index.remove(7);
    index.remove(99_999);
    try expectEqual(@as(?usize, null), index.get(7));
    // Two pages were made (ids 0..1023 and 2048..3071), not three.
    try expectEqual(@as(usize, 2), index.page_count);
    index.removeAll(&.{ 0, 2048 });
    try expectEqual(@as(?usize, null), index.get(0));
    try expectEqual(@as(?usize, null), index.get(2048));
}

test "a failed allocation leaves the index as it was" {
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = 1 });
    var index: SparseIndex = .{};
    defer index.deinit(failing.allocator());
    // The page list grows, then the page cannot be made.
    try std.testing.expectError(error.OutOfMemory, index.put(failing.allocator(), 5000, 0));
    try expectEqual(@as(?usize, null), index.get(5000));
    try expectEqual(@as(usize, 0), index.page_count);
}

test "it agrees with a hash map through a long random churn" {
    var index: SparseIndex = .{};
    defer index.deinit(allocator);
    var reference = std.AutoHashMap(u32, usize).init(allocator);
    defer reference.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (0..20_000) |step| {
        const entity = random.uintLessThan(u32, 6000);
        if (random.boolean()) {
            try index.put(allocator, entity, step);
            try reference.put(entity, step);
        } else {
            index.remove(entity);
            _ = reference.remove(entity);
        }
    }
    for (0..6000) |entity| try expectEqual(reference.get(@intCast(entity)), index.get(@intCast(entity)));
}
