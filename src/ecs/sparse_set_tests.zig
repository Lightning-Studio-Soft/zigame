const std = @import("std");
const sparse_set = @import("sparse_set.zig");
const SparseSet = sparse_set.SparseSet;
const EntityAllocator = sparse_set.EntityAllocator;
const expect = std.testing.expect;

const TestComponent = struct {
    value: u32,
};

test "SparseSet insert and get" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try set.insert(0, .{ .value = 42 });
    const comp = set.get(0).?;
    try expect(comp.value == 42);
}

test "SparseSet get returns null for missing entity" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try expect(set.get(999) == null);
}

test "SparseSet insert updates existing" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try set.insert(0, .{ .value = 1 });
    try set.insert(0, .{ .value = 2 });
    try expect(set.get(0).?.value == 2);
    try expect(set.len() == 1);
}

test "SparseSet remove" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try set.insert(0, .{ .value = 10 });
    try set.insert(1, .{ .value = 20 });
    set.remove(0);

    try expect(!set.has(0));
    try expect(set.has(1));
    try expect(set.len() == 1);
}

test "SparseSet swap-remove preserves other elements" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try set.insert(0, .{ .value = 100 });
    try set.insert(1, .{ .value = 200 });
    try set.insert(2, .{ .value = 300 });

    set.remove(0);

    try expect(set.get(1).?.value == 200);
    try expect(set.get(2).?.value == 300);
    try expect(set.len() == 2);
}

test "SparseSet getMut allows modification" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();

    try set.insert(5, .{ .value = 50 });
    set.getMut(5).?.value = 99;
    try expect(set.get(5).?.value == 99);
}

test "EntityAllocator produces sequential IDs" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();
    try expect(alloc.create() == 0);
    try expect(alloc.create() == 1);
    try expect(alloc.create() == 2);
}

test "EntityAllocator recycles destroyed IDs" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();

    const a = alloc.create(); // 0
    const b = alloc.create(); // 1
    _ = alloc.create(); // 2

    alloc.destroy(a);
    alloc.destroy(b);

    // Recycled IDs come back (LIFO from free list)
    const recycled1 = alloc.create();
    const recycled2 = alloc.create();
    try expect(recycled1 == b); // 1 (last destroyed = first recycled)
    try expect(recycled2 == a); // 0

    // After free list is empty, continues from where it left off
    const fresh = alloc.create();
    try expect(fresh == 3);
}

test "EntityAllocator alive count" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();

    _ = alloc.create();
    _ = alloc.create();
    _ = alloc.create();
    try expect(alloc.alive() == 3);

    alloc.destroy(1);
    try expect(alloc.alive() == 2);

    _ = alloc.create(); // recycles 1
    try expect(alloc.alive() == 3);
}

test "EntityAllocator reserve takes ids out of circulation" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();

    // Reserve ahead: 0..4 go to the free list, next becomes 6.
    try alloc.reserve(5);
    try expect(alloc.next == 6);
    try expect(alloc.free.items.len == 5);
    try std.testing.expectError(error.EntityInUse, alloc.reserve(5));

    // Reserve one of the skipped ids: it leaves the free list.
    try alloc.reserve(2);
    try expect(alloc.free.items.len == 4);
    try std.testing.expectError(error.EntityInUse, alloc.reserve(2));

    // Fresh ids never collide with reserved ones.
    var seen = std.AutoHashMap(sparse_set.Entity, void).init(std.testing.allocator);
    defer seen.deinit();
    for (0..6) |_| {
        const id = alloc.create();
        try expect(id != 2 and id != 5);
        try expect(!seen.contains(id));
        try seen.put(id, {});
    }
}

test "EntityAllocator reset starts over" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();
    _ = alloc.create();
    _ = alloc.create();
    alloc.destroy(0);
    alloc.reset();
    try expect(alloc.create() == 0);
    try expect(alloc.create() == 1);
}

test "SparseSet clear" {
    var set = SparseSet(TestComponent).init(std.testing.allocator);
    defer set.deinit();
    try set.insert(1, .{ .value = 1 });
    set.clear();
    try expect(set.len() == 0);
    try expect(!set.has(1));
}
