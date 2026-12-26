//! Which layer of the kept shadow maps a caster is in (`shadow_casters.zig`):
//! a caster that moves costs the kept maps one place, once, however long it
//! goes on moving, and one place more when it has come to rest.
const std = @import("std");
const culling = @import("culling.zig");
const shadow_casters = @import("shadow_casters.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Casters = shadow_casters.Casters;

/// A table of boxes along x, one metre wide.
const Table = struct {
    at: [8]?f32 = @splat(null),
    batch: [8]u32 = @splat(0),
    cut: bool = false,

    pub fn shadowThrown(self: *const Table, row: u32) ?shadow_casters.Thrown {
        const place = self.at[row] orelse return null;
        var model: [16]f32 = @splat(0);
        model[12] = place;
        return .{ .box = boxAt(place), .batch = self.batch[row], .model = model, .by_material = self.cut };
    }
};

fn boxAt(place: f32) culling.Box {
    return .{ .min = .{ place, 0, 0 }, .max = .{ place + 1, 1, 1 } };
}

fn step(casters: *Casters, table: *const Table, touched: []const u32) !void {
    for (touched) |row| casters.touch(allocator, row);
    try casters.settle(allocator, table);
}

test "a caster that moves leaves the kept maps once, and joins them again once it rests" {
    var casters = Casters{};
    defer casters.deinit(allocator);
    var table = Table{};
    table.at[0] = 0;
    table.at[1] = 10;
    try step(&casters, &table, &.{ 0, 1 });
    try expectEqual(@as(u32, 2), casters.still);
    var mark = casters.changes.count;

    table.at[1] = 11;
    try step(&casters, &table, &.{1});
    try expectEqual(shadow_casters.Layer.restless, casters.layerOf(1));
    try expectEqual(@as(usize, 1), casters.changes.since(mark).count());
    try expectEqual(boxAt(10), casters.changes.since(mark).boxes[0][0]);
    mark = casters.changes.count;
    const members = casters.members;
    // However long it goes on, the kept maps are left alone.
    for (0..200) |frame| {
        table.at[1] = 12 + @as(f32, @floatFromInt(frame));
        try step(&casters, &table, &.{1});
    }
    try expect(casters.changes.since(mark).none());
    try expectEqual(members, casters.members);
    // Whoever remembers frames is told of each of them, but not that it came to rest.
    const stirs = casters.stirs;
    try expect(stirs >= 201);
    // It stands still: taken in, where it is now.
    for (0..shadow_casters.rest_frames * 2) |_| try step(&casters, &table, &.{});
    try expectEqual(stirs, casters.stirs);
    try expectEqual(shadow_casters.Layer.still, casters.layerOf(1));
    try expectEqual(@as(usize, 1), casters.changes.since(mark).count());
    try expectEqual(boxAt(table.at[1].?), casters.changes.since(mark).boxes[0][0]);
    try expectEqual(@as(usize, 0), casters.restless.items.len);
}

test "a caster that goes, comes, or has another mesh or material is told where it is" {
    var casters = Casters{};
    defer casters.deinit(allocator);
    var table = Table{};
    for (0..4) |row| table.at[row] = @floatFromInt(row * 10);
    try step(&casters, &table, &.{ 0, 1, 2, 3 });
    const mark = casters.changes.count;
    // Touched, and as it was: nothing.
    try step(&casters, &table, &.{ 0, 0, 3 });
    try expect(casters.changes.since(mark).none());
    table.at[0] = null;
    table.batch[1] = 7;
    table.at[5] = 50;
    try step(&casters, &table, &.{ 0, 1, 5 });
    const told = casters.changes.since(mark);
    try expectEqual(@as(usize, 3), told.count());
    try expectEqual(boxAt(0), told.boxes[0][0]);
    try expectEqual(boxAt(10), told.boxes[0][1]);
    try expectEqual(boxAt(50), told.boxes[0][2]);
    try expectEqual(@as(u32, 4), casters.still);
    // A moving one that goes is in no map to be told of.
    table.at[2] = 21;
    try step(&casters, &table, &.{2});
    const moving = casters.changes.count;
    table.at[2] = null;
    const stirs = casters.stirs;
    try step(&casters, &table, &.{2});
    try expect(casters.changes.since(moving).none());
    try expectEqual(stirs + 1, casters.stirs);
    try expectEqual(@as(usize, 0), casters.restless.items.len);
    // A cut-out's picture may be another where nothing else is.
    table.cut = true;
    try step(&casters, &table, &.{3});
    try expectEqual(@as(usize, 1), casters.changes.since(moving).count());
    casters.clear();
    try expect(casters.changes.since(moving).all);
}
