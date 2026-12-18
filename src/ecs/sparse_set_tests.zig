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
    try expect(alloc.freeCount() == 5);
    try std.testing.expectError(error.EntityInUse, alloc.reserve(5));

    // Reserve one of the skipped ids: it leaves the free list.
    try alloc.reserve(2);
    try expect(alloc.freeCount() == 4);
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

/// The free list as a flat list of every free id, as it was before runs: what
/// `EntityAllocator` must hand out exactly, since a world's ids are in every
/// digest and every replay.
const FlatAllocator = struct {
    next: sparse_set.Entity = 0,
    free: std.ArrayList(sparse_set.Entity) = .empty,

    fn create(self: *FlatAllocator) sparse_set.Entity {
        if (self.free.pop()) |recycled| return recycled;
        self.next += 1;
        return self.next - 1;
    }

    fn destroy(self: *FlatAllocator, entity: sparse_set.Entity) !void {
        try self.free.append(std.testing.allocator, entity);
    }

    fn reserve(self: *FlatAllocator, entity: sparse_set.Entity) !void {
        if (entity < self.next) {
            const index = std.mem.indexOfScalar(sparse_set.Entity, self.free.items, entity) orelse return error.EntityInUse;
            _ = self.free.swapRemove(index);
            return;
        }
        var skipped = self.next;
        while (skipped < entity) : (skipped += 1) try self.free.append(std.testing.allocator, skipped);
        self.next = entity + 1;
    }
};

fn expectSameFree(flat: *const FlatAllocator, runs: *const EntityAllocator) !void {
    try std.testing.expectEqual(flat.next, runs.next);
    try std.testing.expectEqual(flat.free.items.len, runs.freeCount());
    var ids = runs.freeIds();
    for (flat.free.items) |entity| try std.testing.expectEqual(@as(?sparse_set.Entity, entity), ids.next());
    try std.testing.expectEqual(@as(?sparse_set.Entity, null), ids.next());
}

test "EntityAllocator hands out the ids a flat free list would, through any mix of creates, destroys, reserves and snapshots" {
    var prng = std.Random.DefaultPrng.init(0x5EED_F1A7);
    const random = prng.random();
    for (0..40) |_| {
        var flat: FlatAllocator = .{};
        defer flat.free.deinit(std.testing.allocator);
        var runs = EntityAllocator.init(std.testing.allocator);
        defer runs.deinit();
        var alive: std.ArrayList(sparse_set.Entity) = .empty;
        defer alive.deinit(std.testing.allocator);

        for (0..400) |_| {
            switch (random.uintLessThan(u8, 20)) {
                0...7 => {
                    const made = flat.create();
                    try std.testing.expectEqual(made, runs.create());
                    try alive.append(std.testing.allocator, made);
                },
                8...13 => if (alive.items.len > 0) {
                    const gone = alive.swapRemove(random.uintLessThan(usize, alive.items.len));
                    try flat.destroy(gone);
                    runs.destroy(gone);
                },
                19 => {
                    // What a snapshot restore does: the same ids, one at a time, bottom first.
                    var copy = EntityAllocator.init(std.testing.allocator);
                    copy.next = runs.next;
                    var builder = copy.freeBuilder();
                    var ids = runs.freeIds();
                    while (ids.next()) |entity| try builder.push(entity);
                    try builder.finish();
                    runs.deinit();
                    runs = copy;
                },
                else => {
                    // Below `next` (free or taken) or past it, by a few ids or by a run of them.
                    const wanted: sparse_set.Entity = switch (random.uintLessThan(u8, 3)) {
                        0 => random.uintLessThan(sparse_set.Entity, flat.next + 1),
                        1 => flat.next + random.uintLessThan(sparse_set.Entity, 2 * EntityAllocator.min_run),
                        else => flat.next + random.uintLessThan(sparse_set.Entity, 300),
                    };
                    const flat_result = flat.reserve(wanted);
                    const runs_result = runs.reserve(wanted);
                    if (flat_result) |_| {
                        try runs_result;
                        try alive.append(std.testing.allocator, wanted);
                    } else |err| try std.testing.expectError(err, runs_result);
                },
            }
            try expectSameFree(&flat, &runs);
            try std.testing.expectEqual(alive.items.len, runs.alive());
        }
    }
}

test "EntityAllocator reserving a far id holds one run, and hands the skipped ids out highest first" {
    var alloc = EntityAllocator.init(std.testing.allocator);
    defer alloc.deinit();
    const far: sparse_set.Entity = (1 << 20) - 1;
    try alloc.reserve(far);
    try expect(alloc.runs.items.len == 1);
    try expect(alloc.freeCount() == far);
    try expect(alloc.alive() == 1);
    try expect(alloc.create() == far - 1);
    // Taking one out of the middle puts the top, far - 2, in its place, as a flat list's
    // swap-remove did: the next out is far - 3.
    try alloc.reserve(10);
    try expect(alloc.freeCount() == far - 2);
    try expect(alloc.create() == far - 3);
    alloc.destroy(far - 1);
    try expect(alloc.create() == far - 1);
    try expect(alloc.create() == far - 4);
    try std.testing.expectError(error.EntityInUse, alloc.reserve(10));
}
