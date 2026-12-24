/// Tests for entity_table.zig
const std = @import("std");
const entity_table = @import("entity_table.zig");
const EntityTable = entity_table.EntityTable;
const Entity = entity_table.Entity;

const allocator = std.testing.allocator;
const page_len = entity_table.EntityPages.page_len;

fn expectAlive(table: *const EntityTable, expected: []const Entity) !void {
    var iterator = table.iterator();
    for (expected) |entity| try std.testing.expectEqual(@as(?Entity, entity), iterator.next());
    try std.testing.expectEqual(@as(?Entity, null), iterator.next());
    try std.testing.expectEqual(expected.len, table.count);
}

test "dense ids from 0 stay flat, a flag and a birth per id" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    for (0..10_000) |index| try table.markAlive(allocator, @intCast(index), index + 1);
    try std.testing.expectEqual(@as(usize, 0), table.far.page_count);
    try std.testing.expectEqual(@as(usize, 10_000), table.limit());
    try std.testing.expectEqual(@as(usize, 0), table.births.items.len % page_len);
    try std.testing.expectEqual(@as(u64, 4_322), table.birth(4_321));
    table.markDead(9_999);
    table.markDead(9_998);
    try std.testing.expectEqual(@as(usize, 9_998), table.limit());
}

test "a far id takes a page of its own, and the flat side stays where it was" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    for (0..10) |index| try table.markAlive(allocator, @intCast(index), 1);
    const flat_len = table.births.items.len;
    try table.markAlive(allocator, 1_000_000, 9);
    try std.testing.expectEqual(flat_len, table.births.items.len);
    try std.testing.expectEqual(@as(usize, 1), table.far.page_count);
    try std.testing.expect(table.isAlive(1_000_000) and !table.isAlive(999_999) and !table.isAlive(10));
    try std.testing.expectEqual(@as(u64, 9), table.birth(1_000_000));
    try std.testing.expectEqual(@as(usize, 1_000_001), table.limit());
    try expectAlive(&table, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 1_000_000 });
    try std.testing.expect(table.storageBytes() < 64 * 1024);
    table.markDead(1_000_000);
    try std.testing.expectEqual(@as(usize, 10), table.limit());
    try std.testing.expectEqual(@as(u64, 9), table.birth(1_000_000));
}

test "the flat side grows over far pages once enough ids are alive, keeping their births" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    // Nobody below 5,000: the first of these are far.
    for (5_000..6_000) |index| try table.markAlive(allocator, @intCast(index), index);
    try std.testing.expectEqual(@as(usize, 0), table.far.page_count);
    try std.testing.expectEqual(@as(usize, 0), table.far.count);
    try std.testing.expectEqual(@as(usize, 6_000), table.limit());
    for (5_000..6_000) |index| {
        try std.testing.expect(table.isAlive(@intCast(index)));
        try std.testing.expectEqual(@as(u64, index), table.birth(@intCast(index)));
    }
    try std.testing.expect(!table.isAlive(4_999));
}

test "the flat side covers the slack and a few ids per id alive at most, however the ids are placed" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    // Each id the furthest one still near: the flat side grows every time.
    for (0..1_000) |_| {
        const furthest = EntityTable.near_slack + EntityTable.near_factor * table.count - 1;
        try table.markAlive(allocator, @intCast(furthest), 1);
        try std.testing.expect(table.births.items.len <= EntityTable.near_slack + EntityTable.near_factor * table.count + page_len);
    }
    // Ids far past them cost a page each, not the ids between.
    const before = table.storageBytes();
    var entity: usize = 1 << 19;
    while (entity < (1 << 20)) : (entity += 64 * page_len) try table.markAlive(allocator, @intCast(entity), 1);
    try std.testing.expectEqual(@as(usize, 32), table.far.page_count);
    try std.testing.expect(table.storageBytes() - before < 32 * @sizeOf(entity_table.EntityPages.Page) + 64 * 1024);
}

test "clear kills every id and keeps the births and the flat side's length" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    try table.markAlive(allocator, 3, 7);
    try table.markAlive(allocator, 900_000, 8);
    const flat_len = table.births.items.len;
    table.clear();
    try expectAlive(&table, &.{});
    try std.testing.expectEqual(@as(usize, 0), table.limit());
    try std.testing.expectEqual(flat_len, table.births.items.len);
    try std.testing.expectEqual(@as(u64, 7), table.birth(3));
    try std.testing.expectEqual(@as(u64, 8), table.birth(900_000));
}

test "an id's birth can be moved, near or far, and its neighbours' stay" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    for ([_]Entity{ 3, 4, 900_000, 900_001 }) |entity| try table.markAlive(allocator, entity, 7);
    table.setBirth(4, 21);
    table.setBirth(900_001, 22);
    for ([_]Entity{ 3, 4, 900_000, 900_001 }, [_]u64{ 7, 21, 7, 22 }) |entity, born| {
        try std.testing.expectEqual(born, table.birth(entity));
        try std.testing.expect(table.isAlive(entity));
    }
}

test "the alive bytes are a byte per id below the limit, and put the same ids back" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    for (0..10) |index| try table.markAlive(allocator, @intCast(index), 1);
    table.markDead(4);
    try table.markAlive(allocator, 1_000_000, 1);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try table.appendAliveBytes(allocator, &bytes);
    try std.testing.expectEqual(table.limit(), bytes.items.len);
    for (bytes.items, 0..) |byte, index| {
        try std.testing.expectEqual(@intFromBool(table.isAlive(@intCast(index))), byte);
    }

    // Into a table that never held these ids: the far one stays far.
    var restored: EntityTable = .{};
    defer restored.deinit(allocator);
    try restored.restoreAliveBytes(allocator, bytes.items, table.count);
    try expectAlive(&restored, &.{ 0, 1, 2, 3, 5, 6, 7, 8, 9, 1_000_000 });
    try std.testing.expectEqual(table.limit(), restored.limit());
    try std.testing.expectEqual(@as(usize, 1), restored.far.page_count);

    // Back into the same table, cleared: the births are its own.
    table.clear();
    try table.restoreAliveBytes(allocator, bytes.items, 10);
    try expectAlive(&table, &.{ 0, 1, 2, 3, 5, 6, 7, 8, 9, 1_000_000 });
    var again: std.ArrayList(u8) = .empty;
    defer again.deinit(allocator);
    try table.appendAliveBytes(allocator, &again);
    try std.testing.expectEqualSlices(u8, bytes.items, again.items);
}

test "births put back are the ones the ids alive then had, near and far, whoever had an id in between" {
    var table: EntityTable = .{};
    defer table.deinit(allocator);
    const alive = [_]Entity{ 1, 2, 5_000, 900_000 };
    for (alive, 10..) |entity, born| try table.markAlive(allocator, entity, born);
    try std.testing.expect(table.births.items.len <= 5_000);
    const births = try table.aliveBirths(allocator);
    defer allocator.free(births);
    try std.testing.expectEqualSlices(u64, &.{ 10, 11, 12, 13 }, births);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try table.appendAliveBytes(allocator, &bytes);

    // Two ids pass to others, and so many are made that 5,000 is near now.
    for ([_]Entity{ 2, 900_000 }) |entity| {
        table.markDead(entity);
        try table.markAlive(allocator, entity, 40);
    }
    for (6_000..8_000) |entity| try table.markAlive(allocator, @intCast(entity), 50);
    try std.testing.expect(table.births.items.len > 5_000);

    table.clear();
    try table.restoreAliveBytes(allocator, bytes.items, births.len);
    table.putBirthsBack(births);
    try expectAlive(&table, &alive);
    for (alive, births) |entity, born| try std.testing.expectEqual(born, table.birth(entity));
    // One that was not alive then keeps the latest.
    try std.testing.expectEqual(@as(u64, 50), table.birth(6_000));
}

/// Who is alive and each birth as one flat array per id: what the table
/// must answer the same as, near ids and far.
const Reference = struct {
    const len = 60_000;
    alive: [len]bool = @splat(false),
    births: [len]u64 = @splat(0),
    count: usize = 0,

    fn limit(self: *const Reference) usize {
        var top: usize = len;
        while (top > 0 and !self.alive[top - 1]) top -= 1;
        return top;
    }
};

fn expectSame(reference: *const Reference, table: *const EntityTable) !void {
    try std.testing.expectEqual(reference.count, table.count);
    try std.testing.expectEqual(reference.limit(), table.limit());
    var iterator = table.iterator();
    for (reference.alive, 0..) |alive, index| {
        const entity: Entity = @intCast(index);
        try std.testing.expectEqual(alive, table.isAlive(entity));
        try std.testing.expectEqual(reference.births[index], table.birth(entity));
        if (alive) try std.testing.expectEqual(@as(?Entity, entity), iterator.next());
    }
    try std.testing.expectEqual(@as(?Entity, null), iterator.next());
}

test "the table answers as a flat array would, through creates, deaths, clears and restores near and far" {
    var prng = std.Random.DefaultPrng.init(0x7AB1E);
    const random = prng.random();
    const reference = try allocator.create(Reference);
    defer allocator.destroy(reference);
    for (0..8) |_| {
        reference.* = .{};
        var table: EntityTable = .{};
        defer table.deinit(allocator);
        var born: u64 = 1;
        for (0..1_500) |step| {
            const roll = random.uintLessThan(u8, 100);
            if (roll < 55) {
                // Mostly just above the ids in use; now and then anywhere.
                const entity: usize = if (roll < 45)
                    random.uintLessThan(usize, @min(Reference.len, reference.limit() + 300))
                else
                    random.uintLessThan(usize, Reference.len);
                if (!reference.alive[entity]) {
                    born += 1;
                    try table.markAlive(allocator, @intCast(entity), born);
                    reference.alive[entity] = true;
                    reference.births[entity] = born;
                    reference.count += 1;
                }
            } else if (roll < 95) {
                if (reference.count > 0) {
                    var entity = random.uintLessThan(usize, reference.limit());
                    while (!reference.alive[entity]) entity = (entity + 1) % Reference.len;
                    table.markDead(@intCast(entity));
                    reference.alive[entity] = false;
                    reference.count -= 1;
                }
            } else if (roll < 98) {
                var bytes: std.ArrayList(u8) = .empty;
                defer bytes.deinit(allocator);
                try table.appendAliveBytes(allocator, &bytes);
                table.clear();
                try table.restoreAliveBytes(allocator, bytes.items, reference.count);
            } else {
                table.clear();
                reference.alive = @splat(false);
                reference.count = 0;
            }
            if (step % 100 == 99) try expectSame(reference, &table);
        }
        try expectSame(reference, &table);
    }
}
