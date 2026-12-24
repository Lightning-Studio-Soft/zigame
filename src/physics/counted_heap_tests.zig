//! A heap several threads share knows how much of it is out.
const std = @import("std");
const CountedHeap = @import("counted_heap.zig").CountedHeap;

const expectEqual = std.testing.expectEqual;

test "counted_heap: what is out is what was asked for and not given back" {
    var heap = CountedHeap{ .under = std.testing.allocator };
    const allocator = heap.allocator();
    try expectEqual(@as(usize, 0), heap.bytes());
    const first = try allocator.alloc(u8, 1000);
    const second = try allocator.alignedAlloc(u8, .@"64", 24);
    try expectEqual(@as(usize, 1024), heap.bytes());
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(allocator);
    for (0..500) |index| try list.append(allocator, @intCast(index));
    try expectEqual(1024 + list.capacity * @sizeOf(u32), heap.bytes());
    list.clearAndFree(allocator);
    allocator.free(first);
    try expectEqual(@as(usize, 24), heap.bytes());
    allocator.free(second);
    try expectEqual(@as(usize, 0), heap.bytes());
}

test "counted_heap: what a thread gives back that another asked for is counted once" {
    var heap = CountedHeap{ .under = std.heap.smp_allocator };
    const allocator = heap.allocator();
    const Turn = struct {
        fn ask(from: std.mem.Allocator, pieces: *[200][]u8) void {
            for (pieces, 1..) |*piece, size| piece.* = from.alloc(u8, size) catch &.{};
        }
        fn giveBack(to: std.mem.Allocator, pieces: *[200][]u8) void {
            for (pieces) |piece| to.free(piece);
        }
    };
    var pieces: [4][200][]u8 = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &pieces) |*thread, *own| thread.* = try std.Thread.spawn(.{}, Turn.ask, .{ allocator, own });
    for (threads) |thread| thread.join();
    try expectEqual(@as(usize, 4 * 200 * 201 / 2), heap.bytes());
    // Each what the next one asked for.
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, Turn.giveBack, .{ allocator, &pieces[(index + 1) % 4] });
    for (threads) |thread| thread.join();
    try expectEqual(@as(usize, 0), heap.bytes());
}
