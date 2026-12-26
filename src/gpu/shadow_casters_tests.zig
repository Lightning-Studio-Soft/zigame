//! Which layer of the kept shadow maps a caster is in (`shadow_casters.zig`):
//! a caster that moves costs the kept maps one place, once, however long it
//! goes on moving, and one place more when it has come to rest.
const std = @import("std");
const air_moves = @import("air_moves.zig");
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
    glass: [8]bool = @splat(false),
    /// Whose each row is.
    owner: [8]u32 = .{ 0, 1, 2, 3, 4, 5, 6, 7 },

    pub fn ownerOf(self: *const Table, row: u32) air_moves.Owner {
        return .{ .entity = self.owner[row], .part = 0 };
    }

    pub fn rowOf(self: *const Table, owner: air_moves.Owner) ?u32 {
        for (self.owner, self.at, 0..) |entity, at, row| if (entity == owner.entity and at != null) return @intCast(row);
        return null;
    }

    pub fn shadowThrown(self: *const Table, row: u32) ?shadow_casters.Thrown {
        const place = self.at[row] orelse return null;
        var model: [16]f32 = @splat(0);
        model[12] = place;
        return .{ .box = boxAt(place), .batch = self.batch[row], .model = model, .by_material = self.cut, .lets_light = self.glass[row] };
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
        // A fog that asks what moves knows it by its row, wherever it goes.
        casters.moves.listen();
        try step(&casters, &table, &.{1});
        try expectEqual(@as(usize, 1), casters.moves.places.items.len);
        try expectEqual(@as(u32, 1), casters.moves.places.items[0].row);
    }
    try expect(casters.changes.since(mark).none());
    try expectEqual(members, casters.members);
    // It stands still: taken in, where it is now.
    for (0..shadow_casters.rest_frames * 2) |_| try step(&casters, &table, &.{});
    try expectEqual(shadow_casters.Layer.still, casters.layerOf(1));
    try expectEqual(@as(usize, 1), casters.changes.since(mark).count());
    try expectEqual(boxAt(table.at[1].?), casters.changes.since(mark).boxes[0][0]);
    try expectEqual(@as(usize, 0), casters.restless.items.len);
}

test "a caster in the row of one that went begins with nothing of what that one did" {
    var casters = Casters{};
    defer casters.deinit(allocator);
    var table = Table{};
    table.at[0] = 0;
    try step(&casters, &table, &.{0});
    // One that went on for so long in one place that the fog lets go of it.
    for (0..400) |frame| {
        casters.moves.listen();
        table.at[0] = if (frame % 2 == 0) 0.1 else 0;
        try step(&casters, &table, &.{0});
    }
    try expectEqual(@as(usize, 1), casters.moves.places.items.len);
    try expect(casters.moves.places.items[0].rests());
    // It goes and another comes in one frame, a little farther on, so that the table never saw the row empty.
    table.at[0] = 0.5;
    casters.handOver(allocator, 0);
    try step(&casters, &table, &.{0});
    const places = casters.moves.places.items;
    try expectEqual(@as(usize, 2), places.len);
    for (places) |*place| try expectEqual(place.row != 0, place.rests());
    // In the table of another world all casters come at once, and none of them moves; the next that comes does.
    casters.clear(&table);
    casters.moves.forget();
    for (0..4) |row| table.at[row] = @floatFromInt(row * 10);
    casters.moves.listen();
    try step(&casters, &table, &.{ 0, 1, 2, 3 });
    try expectEqual(@as(usize, 0), casters.moves.places.items.len);
    table.at[4] = 40;
    try step(&casters, &table, &.{4});
    try expectEqual(@as(usize, 1), casters.moves.places.items.len);
}

test "in a table made anew each caster finds the place it had, whatever its row is now" {
    var casters = Casters{};
    defer casters.deinit(allocator);
    var table = Table{};
    for (0..4) |row| table.at[row] = @floatFromInt(row * 10);
    try step(&casters, &table, &.{ 0, 1, 2, 3 });
    // The first goes to and fro for so long that the fog lets go of it, the others have only just begun.
    for (0..200) |frame| {
        casters.moves.listen();
        table.at[0] = if (frame % 2 == 0) 0.1 else 0;
        try step(&casters, &table, &.{0});
    }
    for (1..4) |row| table.at[row].? += 0.5;
    try step(&casters, &table, &.{ 1, 2, 3 });
    // The third goes, the others get other rows, and the fourth is far from where it was.
    casters.clear(&table);
    table.owner = .{ 3, 0, 1, 7, 7, 7, 7, 7 };
    table.at = .{ 70.5, 0, 10.5, null, null, null, null, null };
    // Meanwhile a frame is drawn without a table, and one after a cut of the camera.
    casters.moves.next();
    casters.moves.cut();
    casters.moves.goOn(allocator, &table);
    try step(&casters, &table, &.{ 0, 1, 2 });
    const places = &casters.moves.places;
    // Of the fourth there are two: where it is, and where its light was.
    try expectEqual(@as(usize, 5), places.items.len);
    for (places.items) |*place| switch (place.row) {
        0 => try expectEqual(boxAt(70.5), place.now),
        1 => try expect(place.rests()),
        2 => try expect(!place.rests() and place.now.min[0] == 10),
        else => try expect(!place.rests() and (place.now.min[0] == 20 or place.now.min[0] == 30)),
    };
    for (0..3 * air_moves.held_frames) |_| {
        casters.moves.listen();
        try step(&casters, &table, &.{});
    }
    // What has a caster is known for longer than what has none.
    try expectEqual(@as(usize, 3), places.items.len);
    table.at[2].? += 0.5;
    try step(&casters, &table, &.{2});
    try expectEqual(@as(usize, 3), places.items.len);
    // Its row and all that was in the table went, before the next is there: it is still the same.
    casters.clear(&table);
    for (0..3 * air_moves.held_frames) |_| {
        casters.moves.listen();
        casters.moves.next();
    }
    try expectEqual(@as(usize, 3), places.items.len);
}

test "a pane of glass that moves leaves the light in the fog as it was, until it is of wood" {
    var casters = Casters{};
    defer casters.deinit(allocator);
    var table = Table{};
    table.at[0] = 0;
    table.glass[0] = true;
    casters.moves.listen();
    try step(&casters, &table, &.{0});
    table.at[0] = 0.1;
    try step(&casters, &table, &.{0});
    // The map the rain is kept off by knows of it all the same.
    try expectEqual(shadow_casters.Layer.restless, casters.layerOf(0));
    try expectEqual(@as(usize, 0), casters.moves.places.items.len);
    // It becomes a door, and glass again: the light changes both times.
    for ([_]bool{ false, true }) |glass| {
        table.glass[0] = glass;
        table.batch[0] += 1;
        const last = casters.moves.clock;
        try step(&casters, &table, &.{0});
        try expectEqual(@as(usize, 1), casters.moves.places.items.len);
        try expect(casters.moves.places.items[0].last > last);
    }
    // A pane that comes and goes brings no shadow and takes none.
    table.at[1] = 10;
    table.glass[1] = true;
    try step(&casters, &table, &.{1});
    table.at[1] = null;
    try step(&casters, &table, &.{1});
    try expectEqual(@as(usize, 1), casters.moves.places.items.len);
    // What takes the row of one that was a door begins with nothing of it.
    table.at[0] = null;
    try step(&casters, &table, &.{0});
    try expect(!casters.moves.knows(0));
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
    casters.moves.listen();
    try step(&casters, &table, &.{2});
    try expect(casters.changes.since(moving).none());
    try expectEqual(@as(usize, 1), casters.moves.places.items.len);
    try expectEqual(boxAt(21), casters.moves.places.items[0].now);
    try expectEqual(@as(usize, 0), casters.restless.items.len);
    // A cut-out's picture may be another where nothing else is.
    table.cut = true;
    try step(&casters, &table, &.{3});
    try expectEqual(@as(usize, 1), casters.changes.since(moving).count());
    casters.clear(&table);
    try expect(casters.changes.since(moving).all);
}
