const std = @import("std");
const jobs = @import("../util/jobs.zig");
const units_mod = @import("units.zig");

const Units = units_mod.Units;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "spawn appends, refuses past capacity, and an id is a slot with a generation" {
    var rows = try Units.init(allocator, 3);
    defer rows.deinit();
    const first = rows.spawnOne(0, 0, 0, 1, 0, 1).?;
    const second = rows.spawnOne(1, 0, 0, 1, 0, 1).?;
    const third = rows.spawnOne(2, 0, 0, 1, 0, 1).?;
    try expectEqual(@as(?u32, null), rows.spawnOne(3, 0, 0, 1, 0, 1));
    try expectEqual(@as(u32, 3), rows.count);
    // Slot 0 first, generation 1, so an id is never 0.
    try expectEqual(@as(u32, 0), units_mod.slotOf(first));
    try expectEqual(@as(u32, 1), units_mod.slotOf(second));
    try expectEqual(@as(u32, 1) << units_mod.slot_bits, first);
    try expectEqual(@as(?u32, 1), rows.indexOfId(second));
    try expectEqual(@as(?u32, 2), rows.indexOfId(third));
    try expectEqual(@as(?u32, null), rows.indexOfId(9));
    try expectEqual(@as(?u32, null), rows.indexOfId(0));
    try std.testing.expectError(error.TooMany, Units.init(allocator, units_mod.max_slots + 1));
}

test "compact removes the dead in order, frees their slots with a new generation, and keeps ids findable" {
    var rows = try Units.init(allocator, 8);
    defer rows.deinit();
    var ids: [6]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = rows.spawnOne(@floatFromInt(index), 0, 0, 1, 0, 1).?;
    rows.state[1] = @backingInt(units_mod.State.dead);
    rows.state[4] = @backingInt(units_mod.State.dead);
    var seen: std.ArrayList(u32) = .empty;
    defer seen.deinit(allocator);
    const Visitor = struct {
        list: *std.ArrayList(u32),
        fn visit(self: *@This(), rows_: *const Units, index: u32) void {
            self.list.append(allocator, rows_.id[index]) catch unreachable;
        }
    };
    var visitor = Visitor{ .list = &seen };
    try expectEqual(@as(u32, 2), rows.compact(&visitor, Visitor.visit));
    try std.testing.expectEqualSlices(u32, &.{ ids[1], ids[4] }, seen.items);
    try expectEqual(@as(u32, 4), rows.count);
    try std.testing.expectEqualSlices(u32, &.{ ids[0], ids[2], ids[3], ids[5] }, rows.id[0..4]);
    try std.testing.expectEqualSlices(f32, &.{ 0, 2, 3, 5 }, rows.x[0..4]);
    try expectEqual(@as(?u32, 2), rows.indexOfId(ids[3]));
    // A dead unit's handle answers null…
    try expectEqual(@as(?u32, null), rows.indexOfId(ids[1]));
    try expectEqual(@as(?u32, null), rows.indexOfId(ids[4]));
    // …even after its slot is reused: the reuse carries the next generation.
    const reused = rows.spawnOne(9, 0, 0, 1, 0, 1).?;
    try expectEqual(units_mod.slotOf(ids[4]), units_mod.slotOf(reused));
    try expect(reused != ids[4]);
    try expectEqual(@as(?u32, 4), rows.indexOfId(reused));
    try expectEqual(@as(?u32, null), rows.indexOfId(ids[4]));
}

test "reorder applies a permutation to every row and every handle still finds its unit" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 3);
    defer pool.deinit();
    var rows = try Units.init(allocator, 10);
    defer rows.deinit();
    var ids: [7]u32 = undefined;
    for (&ids, 0..) |*id, index| {
        const value: f32 = @floatFromInt(index);
        id.* = rows.spawnOne(value, value * 10, value * 100, 1, 0, value + 0.5).?;
        rows.climb[index] = value * 0.1;
    }
    rows.state[6] = 1;
    const perm = [_]u32{ 6, 4, 2, 0, 1, 3, 5 };
    rows.reorder(&perm, &pool);
    try std.testing.expectEqualSlices(f32, &.{ 6, 4, 2, 0, 1, 3, 5 }, rows.x[0..7]);
    try std.testing.expectEqualSlices(f32, &.{ 600, 400, 200, 0, 100, 300, 500 }, rows.z[0..7]);
    try expectEqual(@as(f32, 4.5), rows.health[1]);
    try expectEqual(@as(f32, 0.2), rows.climb[2]);
    try expectEqual(@as(u8, 1), rows.state[0]);
    try expectEqual(@as(u8, 0), rows.state[1]);
    for (ids, 0..) |id, old| {
        const found = rows.indexOfId(id).?;
        try expectEqual(@as(f32, @floatFromInt(old)), rows.x[found]);
    }
    try expectEqual(@as(?u32, 3), rows.indexOfId(ids[0]));
}

test "the digest changes with a position, a health, an id, the count and the free stack — and not with -0" {
    var rows = try Units.init(allocator, 4);
    defer rows.deinit();
    _ = rows.spawnOne(1, 0, 2, 1, 0, 1);
    _ = rows.spawnOne(3, 0, 4, 1, 0, 1);
    const base = rows.digest(1);
    rows.x[0] = 1.5;
    try expect(rows.digest(1) != base);
    rows.x[0] = 1;
    try expectEqual(base, rows.digest(1));
    rows.health[1] = 0.5;
    try expect(rows.digest(1) != base);
    rows.health[1] = 1;
    const kept = rows.id[1];
    rows.id[1] = 9;
    try expect(rows.digest(1) != base);
    rows.id[1] = kept;
    try expectEqual(base, rows.digest(1));
    _ = rows.spawnOne(0, 0, 0, 1, 0, 1);
    try expect(rows.digest(1) != base);
    rows.count = 2;
    // The free stack is state too: a third unit having taken a slot differs.
    try expect(rows.digest(1) != base);
    rows.free_count = 2;
    try expectEqual(base, rows.digest(1));
    rows.y[0] = -0.0;
    try expectEqual(base, rows.digest(1));
    // The write buffers are scratch, never state.
    rows.nx[0] = 99;
    try expectEqual(base, rows.digest(1));
}

test "write and read round-trip every row, the free stack and the generations" {
    var rows = try Units.init(allocator, 5);
    defer rows.deinit();
    _ = rows.spawnOne(1, 2, 3, 0, 1, 0.5);
    const doomed = rows.spawnOne(-4, 0.25, 6, 1, 0, 2).?;
    _ = rows.spawnOne(7, 0, 8, 1, 0, 2);
    rows.state[1] = 1;
    _ = rows.compact({}, null);
    rows.vx[1] = 1.5;
    rows.climb[0] = 0.75;
    rows.phase[1] = 0.3;
    const buffer = try allocator.alloc(u8, rows.serializedSize());
    defer allocator.free(buffer);
    const written = rows.write(buffer);
    try expectEqual(buffer.len, written.len);

    var again = try Units.init(allocator, 5);
    defer again.deinit();
    try expectEqual(written.len, try again.read(written));
    try expectEqual(rows.digest(3), again.digest(3));
    try expectEqual(@as(f32, 1.5), again.vx[1]);
    // The write side follows, so the next tick starts from these positions.
    try expectEqual(@as(f32, 7), again.nx[1]);
    // The freed slot's generation came across: its next spawn is a new id
    // on both sides, and the dead handle still answers null.
    try expectEqual(rows.spawnOne(0, 0, 0, 1, 0, 1), again.spawnOne(0, 0, 0, 1, 0, 1));
    try expectEqual(@as(?u32, null), again.indexOfId(doomed));
    try expectEqual(rows.digest(3), again.digest(3));

    var small = try Units.init(allocator, 1);
    defer small.deinit();
    try std.testing.expectError(error.TooMany, small.read(written));
    try std.testing.expectError(error.Malformed, again.read(written[0 .. written.len - 1]));
}
