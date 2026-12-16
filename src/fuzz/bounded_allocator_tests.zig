//! The fuzz harness's allocator ceiling: it counts, it refuses past the budget
//! with a remembered request, and it never refuses inside it.
const std = @import("std");
const BoundedAllocator = @import("bounded_allocator.zig").BoundedAllocator;

test "the bounded allocator counts live bytes, the peak and the allocations" {
    var bounded = BoundedAllocator.init(std.testing.allocator, 1024);
    const allocator = bounded.allocator();
    const first = try allocator.alloc(u8, 100);
    const second = try allocator.alloc(u8, 200);
    try std.testing.expectEqual(@as(usize, 300), bounded.live);
    try std.testing.expectEqual(@as(usize, 2), bounded.live_count);
    allocator.free(first);
    try std.testing.expectEqual(@as(usize, 200), bounded.live);
    try std.testing.expectEqual(@as(usize, 300), bounded.peak);
    allocator.free(second);
    try std.testing.expectEqual(@as(usize, 0), bounded.live);
    try std.testing.expectEqual(@as(usize, 0), bounded.live_count);
    try std.testing.expect(bounded.refused == null);
}

test "a request past the budget is refused as OutOfMemory and remembered with the number" {
    var bounded = BoundedAllocator.init(std.testing.allocator, 1024);
    const allocator = bounded.allocator();
    const held = try allocator.alloc(u8, 1000);
    defer allocator.free(held);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 100));
    const refusal = bounded.refused orelse return error.TestExpectedRefusal;
    try std.testing.expectEqual(@as(usize, 100), refusal.requested);
    try std.testing.expectEqual(@as(usize, 1000), refusal.live);
    // Exactly at the budget is inside it.
    const rest = try allocator.alloc(u8, 24);
    allocator.free(rest);
}

test "growing a list past the budget fails at the growth, not later" {
    var bounded = BoundedAllocator.init(std.testing.allocator, 4096);
    const allocator = bounded.allocator();
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    var appended: usize = 0;
    while (appended < 10_000) : (appended += 1) {
        list.append(allocator, 'x') catch break;
    }
    try std.testing.expect(appended < 10_000);
    try std.testing.expect(bounded.refused != null);
    try std.testing.expect(bounded.peak <= 4096);
}

test "an absurd request (a length field of 2^63) is refused without overflowing the count" {
    var bounded = BoundedAllocator.init(std.testing.allocator, 1 << 20);
    const allocator = bounded.allocator();
    const held = try allocator.alloc(u8, 16);
    defer allocator.free(held);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, std.math.maxInt(usize) - 8));
    try std.testing.expectEqual(@as(usize, 16), bounded.live);
}
