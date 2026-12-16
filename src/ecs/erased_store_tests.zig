//! Tests for erased_store.zig — byte-level sparse-set storage.
const std = @import("std");
const erased_store = @import("erased_store.zig");

const ErasedStore = erased_store.ErasedStore;

const Payload = extern struct {
    value: u32,
    other: u32,
};

fn bytesOf(payload: *const Payload) []const u8 {
    return std.mem.asBytes(payload);
}

test "insert, get and overwrite by bytes" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    try store.insertBytes(3, bytesOf(&.{ .value = 10, .other = 20 }));
    try std.testing.expectEqual(@as(usize, 1), store.len());
    const stored: *const Payload = @ptrCast(@alignCast(store.getPtr(3).?));
    try std.testing.expectEqual(@as(u32, 10), stored.value);

    try store.insertBytes(3, bytesOf(&.{ .value = 11, .other = 21 }));
    try std.testing.expectEqual(@as(usize, 1), store.len());
    try std.testing.expectEqual(@as(u32, 11), @as(*const Payload, @ptrCast(@alignCast(store.getPtr(3).?))).value);
}

test "ensure adds with the given defaults and leaves existing values alone" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    const defaults = Payload{ .value = 5, .other = 6 };
    const first = try store.ensure(9, bytesOf(&defaults));
    try std.testing.expectEqual(@as(u32, 5), @as(*const Payload, @ptrCast(@alignCast(first))).value);

    @as(*Payload, @ptrCast(@alignCast(first))).value = 77;
    const again = try store.ensure(9, bytesOf(&defaults));
    try std.testing.expectEqual(@as(u32, 77), @as(*const Payload, @ptrCast(@alignCast(again))).value);

    const zeroed = try store.ensure(10, null);
    try std.testing.expectEqual(@as(u32, 0), @as(*const Payload, @ptrCast(@alignCast(zeroed))).value);
}

test "swap-remove keeps the other elements addressable" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    try store.insertBytes(0, bytesOf(&.{ .value = 100, .other = 0 }));
    try store.insertBytes(1, bytesOf(&.{ .value = 200, .other = 0 }));
    try store.insertBytes(2, bytesOf(&.{ .value = 300, .other = 0 }));

    store.remove(0);
    try std.testing.expect(!store.has(0));
    try std.testing.expectEqual(@as(usize, 2), store.len());
    try std.testing.expectEqual(@as(u32, 200), @as(*const Payload, @ptrCast(@alignCast(store.getPtr(1).?))).value);
    try std.testing.expectEqual(@as(u32, 300), @as(*const Payload, @ptrCast(@alignCast(store.getPtr(2).?))).value);
    try std.testing.expectEqual(@as(usize, 2), store.entities().len);

    store.remove(5); // absent: no-op
    try std.testing.expectEqual(@as(usize, 2), store.len());
}

test "16-byte aligned elements stay aligned" {
    const Wide = struct { lanes: @Vector(4, f32) = .{ 1, 2, 3, 4 }, tag: u8 = 0 };
    var store = try ErasedStore.init(std.testing.allocator, 2, @sizeOf(Wide), @alignOf(Wide));
    defer store.deinit();

    for (0..5) |index| {
        const entity: u32 = @intCast(index);
        const ptr = try store.ensure(entity, std.mem.asBytes(&Wide{}));
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % 16);
    }
    try std.testing.expectEqual(@Vector(4, f32){ 1, 2, 3, 4 }, @as(*const Wide, @ptrCast(@alignCast(store.getPtr(4).?))).lanes);
}

test "over-aligned components are rejected" {
    try std.testing.expectError(error.AlignmentTooLarge, ErasedStore.init(std.testing.allocator, 3, 64, 32));
}

test "clear keeps the store usable" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();
    try store.insertBytes(0, bytesOf(&.{ .value = 1, .other = 2 }));
    store.clear();
    try std.testing.expectEqual(@as(usize, 0), store.len());
    try std.testing.expect(!store.has(0));
    try store.insertBytes(0, bytesOf(&.{ .value = 3, .other = 4 }));
    try std.testing.expectEqual(@as(u32, 3), @as(*const Payload, @ptrCast(@alignCast(store.getPtr(0).?))).value);
}

// ─── Aliased sources: copying a component out of the store into the store ────

/// Add elements until the byte array is exactly full, so the next insert has to
/// reallocate it and free the page every stored component currently sits on.
fn fillToCapacity(store: *ErasedStore, next: *u32) !void {
    var guard: usize = 0;
    // Not `len < capacity`: the byte array grows in jumps that need not be a
    // multiple of `elem_size`, so "exactly full" may never happen. Stop when one
    // more element no longer fits — the next insert then has to reallocate.
    while (store.dense_data.items.len + store.elem_size <= store.dense_data.capacity) {
        try store.insertBytes(next.*, bytesOf(&.{ .value = next.*, .other = next.* }));
        next.* += 1;
        guard += 1;
        if (guard > 4096) return error.StoreNeverFilled;
    }
}

test "insertBytes copies from the store's own storage across a reallocation" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    try store.insertBytes(1, bytesOf(&.{ .value = 0xABCD, .other = 0x1234 }));
    var next: u32 = 2;
    try fillToCapacity(&store, &next);
    try std.testing.expect(store.dense_data.items.len + store.elem_size > store.dense_data.capacity);

    // The source is a pointer INTO the store; the insert grows the store and
    // frees the page under it. Before the fix this read `0x55` bytes.
    const source = store.getPtr(1).?;
    try store.insertBytes(next, source[0..@sizeOf(Payload)]);

    const copy: *const Payload = @ptrCast(@alignCast(store.getPtr(next).?));
    try std.testing.expectEqual(@as(u32, 0xABCD), copy.value);
    try std.testing.expectEqual(@as(u32, 0x1234), copy.other);
    // And the original is where it was, unchanged.
    const original: *const Payload = @ptrCast(@alignCast(store.getPtr(1).?));
    try std.testing.expectEqual(@as(u32, 0xABCD), original.value);
}

test "ensure takes its defaults from the store's own storage across a reallocation" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    try store.insertBytes(1, bytesOf(&.{ .value = 7, .other = 8 }));
    var next: u32 = 2;
    try fillToCapacity(&store, &next);

    const source = store.getPtr(1).?;
    const added = try store.ensure(next, source[0..@sizeOf(Payload)]);
    try std.testing.expectEqual(@as(u32, 7), @as(*const Payload, @ptrCast(@alignCast(added))).value);
    try std.testing.expectEqual(@as(u32, 8), @as(*const Payload, @ptrCast(@alignCast(added))).other);
}

test "insertBytes with an entity's own bytes is a no-op, not an aliased memcpy" {
    var store = try ErasedStore.init(std.testing.allocator, 1, @sizeOf(Payload), @alignOf(Payload));
    defer store.deinit();

    try store.insertBytes(4, bytesOf(&.{ .value = 42, .other = 43 }));
    const own = store.getPtr(4).?;
    try store.insertBytes(4, own[0..@sizeOf(Payload)]);
    try std.testing.expectEqual(@as(usize, 1), store.len());
    const stored: *const Payload = @ptrCast(@alignCast(store.getPtr(4).?));
    try std.testing.expectEqual(@as(u32, 42), stored.value);
    try std.testing.expectEqual(@as(u32, 43), stored.other);
}
