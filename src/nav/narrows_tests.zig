//! Where two bodies can't pass each other.
const std = @import("std");
const testing = std.testing;
const settings_mod = @import("settings.zig");
const builder = @import("builder.zig");
const test_level = @import("test_level.zig");

const Level = test_level.Level;

const Strip = struct {
    settings: settings_mod.Settings,
    tile: builder.Tile,

    fn of(level: *Level) !Strip {
        const settings = settings_mod.Settings.of(.{}, 0);
        return .{ .settings = settings, .tile = try level.tile(&settings, 0, 0, null) };
    }

    fn isNarrow(self: *const Strip, x: f32, z: f32) !bool {
        const number = test_level.polygonAt(&self.tile, &self.settings, x, 0, z) orelse return error.NoGround;
        return self.tile.roomAt(&self.tile.polygons[number], x / self.settings.cell, z / self.settings.cell) == .narrow;
    }

    /// Narrow cells of the ground at height 0.
    fn count(self: *const Strip) usize {
        var total: usize = 0;
        for (0..settings_mod.tile_cells) |row| for (0..settings_mod.tile_cells) |column| {
            const x = (@as(f32, @floatFromInt(column)) + 0.5) * self.settings.cell;
            const z = (@as(f32, @floatFromInt(row)) + 0.5) * self.settings.cell;
            total += @intFromBool(self.isNarrow(x, z) catch false);
        };
        return total;
    }
};

/// Ground under the whole tile and beyond, with a wall along x at z = 4 that has
/// a gap of `wide` metres round x = 4.
fn walled(wide: f32, thick: f32) !Level {
    var level = Level.init(testing.allocator);
    errdefer level.deinit();
    try level.box(.{ -14, -1, -14 }, .{ 24, 0, 24 });
    try level.box(.{ -14, 0, 4 - thick / 2 }, .{ 4 - wide / 2, 3, 4 + thick / 2 });
    try level.box(.{ 4 + wide / 2, 0, 4 - thick / 2 }, .{ 24, 3, 4 + thick / 2 });
    return level;
}

test "navmesh narrow: a door for one is, a door for two is not, and the room round it never" {
    for ([_]struct { f32, f32, bool }{
        .{ 1.0, 0.2, true },
        .{ 1.4, 0.2, true },
        .{ 1.0, 4, true },
        .{ 1.9, 0.2, false },
        .{ 2.4, 4, false },
    }) |case| {
        var level = try walled(case[0], case[1]);
        defer level.deinit();
        const strip = try Strip.of(&level);
        errdefer std.debug.print("a gap of {d} m in a wall {d} m thick\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], try strip.isNarrow(4, 4));
        if (!case[2]) try testing.expectEqual(0, strip.count());
        try testing.expect(!try strip.isNarrow(4, 0.8));
        try testing.expect(!try strip.isNarrow(7, 7.2));
        // Along the wall and in front of the door there is room.
        try testing.expect(!try strip.isNarrow(1.5, 4 + case[1] / 2 + 0.45));
        try testing.expect(!try strip.isNarrow(4, 4 + case[1] / 2 + 1.1));
    }
}

test "navmesh narrow: on the very edge of a door it is as narrow as in its middle" {
    for ([_]f32{ 0.2, 0.5, 2 }) |thick| for ([_]f32{ 1.0, 1.2, 1.3 }) |wide| {
        var level = try walled(wide, thick);
        defer level.deinit();
        const strip = try Strip.of(&level);
        // Across the opening at its narrowest, as far as the mesh goes.
        var places: usize = 0;
        var wrong: usize = 0;
        for (0..200) |step| {
            const x = 3 + @as(f32, @floatFromInt(step)) * 0.01;
            const narrow = strip.isNarrow(x, 4) catch continue;
            places += 1;
            wrong += @intFromBool(!narrow);
        }
        errdefer std.debug.print("a door of {d} m in a wall {d} m thick: {d} of {d} places are not\n", .{ wide, thick, wrong, places });
        try testing.expect(places > 10);
        try testing.expectEqual(0, wrong);
    };
}

test "navmesh narrow: open ground, a strip of mud, the corners of a room and a pillar are not" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -14, -1, -14 }, .{ 24, 0, 24 });
    try testing.expectEqual(0, (try Strip.of(&level)).count());
    try level.volumes.append(level.arena.allocator(), .{ .centre = .{ 4, 0, 4 }, .axes = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .half = .{ 0.3, 1, 14 }, .area = 2 });
    try testing.expectEqual(0, (try Strip.of(&level)).count());
    // Four walls, not along the cells, and a pillar in the middle.
    try level.turned(.{ 4, 1.5, 1 }, .{ 4, 1.5, 0.1 }, test_level.aboutY(7));
    try level.turned(.{ 4, 1.5, 7.5 }, .{ 4, 1.5, 0.1 }, test_level.aboutY(7));
    try level.turned(.{ 0.7, 1.5, 4 }, .{ 0.1, 1.5, 5 }, test_level.aboutY(7));
    try level.turned(.{ 7.6, 1.5, 4 }, .{ 0.1, 1.5, 5 }, test_level.aboutY(7));
    try level.box(.{ 3.8, 0, 3.8 }, .{ 4.2, 3, 4.2 });
    const strip = try Strip.of(&level);
    for ([_][2]f32{ .{ 2, 6 }, .{ 2.5, 4 }, .{ 4, 2.5 }, .{ 4.7, 4.7 }, .{ 6, 5.5 }, .{ 1.6, 4.4 } }) |at| {
        errdefer std.debug.print("at {any}\n", .{at});
        try testing.expect(!try strip.isNarrow(at[0], at[1]));
    }
    // In the tip of a corner two don't fit either, but nobody passes there.
    try testing.expectEqual(0, strip.count());
}

test "navmesh narrow: a plank is, from one end to the other" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -14, -1, -14 }, .{ 1.5, 0, 24 });
    try level.box(.{ 6.5, -1, -14 }, .{ 24, 0, 24 });
    try level.box(.{ 1.5, -1, 3.5 }, .{ 6.5, 0, 4.5 });
    const strip = try Strip.of(&level);
    for ([_]f32{ 2, 3, 4, 5, 6 }) |x| try testing.expect(try strip.isNarrow(x, 4));
    try testing.expect(!try strip.isNarrow(0.6, 4));
    try testing.expect(!try strip.isNarrow(7.4, 4));
}

test "navmesh narrow: a tile says nothing of what lies past its edge" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -14, -1, -14 }, .{ 1.5, 0, 24 });
    // A plank that goes on into the next tile.
    try level.box(.{ 1.5, -1, 3.5 }, .{ 20, 0, 4.5 });
    const strip = try Strip.of(&level);
    try testing.expect(try strip.isNarrow(8, 4));
    const plank = &strip.tile.polygons[test_level.polygonAt(&strip.tile, &strip.settings, 8, 0, 4).?];
    const edge: f32 = settings_mod.tile_cells;
    const middle = 4 / strip.settings.cell;
    try testing.expect(strip.tile.roomAt(plank, edge + 0.5, middle) == .narrow);
    try testing.expect(strip.tile.roomAt(plank, edge + 8, middle) == .wide);
    try testing.expect(strip.tile.roomAt(plank, edge - 1, middle - edge) == .wide);
}
