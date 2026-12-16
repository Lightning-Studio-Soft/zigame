const std = @import("std");
const jobs = @import("../util/jobs.zig");
const units_mod = @import("units.zig");
const spatial_hash = @import("spatial_hash.zig");

const SpatialHash = spatial_hash.SpatialHash;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "rows land in their cells, ascending, and the density is the cell's count" {
    var rows = try units_mod.Units.init(allocator, 16);
    defer rows.deinit();
    // Three in the first cell (out of index order on purpose), one far away,
    // one outside the grid (clamped onto the edge).
    _ = rows.spawnOne(0.5, 0, 0.5, 1, 0, 1);
    _ = rows.spawnOne(5.5, 0, 5.5, 1, 0, 1);
    _ = rows.spawnOne(0.2, 0, 0.8, 1, 0, 1);
    _ = rows.spawnOne(0.9, 0, 0.1, 1, 0, 1);
    _ = rows.spawnOne(50, 0, -50, 1, 0, 1);

    var hash = try SpatialHash.init(allocator, 0, 0, 8, 8, 1, 16);
    defer hash.deinit();
    try expectEqual(@as(usize, 64), hash.cellCount());
    var pool = try jobs.Pool.init(allocator, std.testing.io, 2);
    defer pool.deinit();
    hash.build(&rows, &pool);

    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3 }, hash.rows(0));
    try expectEqual(@as(u32, 3), hash.density(0));
    try std.testing.expectEqualSlices(u32, &.{1}, hash.rows(hash.cellOf(5.5, 5.5)));
    // Clamped: x past the edge lands in the last column of the first row.
    try std.testing.expectEqualSlices(u32, &.{4}, hash.rows(7));
    try expectEqual(@as(u32, 0), hash.density(9));
    var total: u32 = 0;
    for (0..hash.cellCount()) |cell| total += hash.density(@intCast(cell));
    try expectEqual(@as(u32, 5), total);
}

test "the sort is the same with one thread and with four" {
    var rows = try units_mod.Units.init(allocator, 5000);
    defer rows.deinit();
    var rng = std.Random.DefaultPrng.init(4);
    for (0..5000) |_| _ = rows.spawnOne(rng.random().float(f32) * 40 - 20, 0, rng.random().float(f32) * 40 - 20, 1, 0, 1);

    var one = try SpatialHash.init(allocator, -20, -20, 40, 40, 0.75, 5000);
    defer one.deinit();
    var four = try SpatialHash.init(allocator, -20, -20, 40, 40, 0.75, 5000);
    defer four.deinit();
    var pool_one = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool_one.deinit();
    var pool_four = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool_four.deinit();
    one.build(&rows, &pool_one);
    four.build(&rows, &pool_four);
    try std.testing.expectEqualSlices(u32, one.cell_start, four.cell_start);
    try std.testing.expectEqualSlices(u32, one.sorted[0..5000], four.sorted[0..5000]);
    for (0..one.cellCount()) |cell| {
        const listed = one.rows(@intCast(cell));
        for (listed, 0..) |row, index| {
            if (index > 0) try expect(listed[index - 1] < row);
        }
    }
}
