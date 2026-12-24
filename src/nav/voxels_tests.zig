//! The solid voxels of a navigation tile: exact heights, footprints and columns.
const std = @import("std");
const testing = std.testing;
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");

const Settings = settings_mod.Settings;
const Grid = voxels.Grid;
const Rasterizer = voxels.Rasterizer;
const SolidField = voxels.SolidField;

/// The column over a point given in metres.
fn at(field: *const SolidField, x: f32, z: f32) []const voxels.Solid {
    const across = field.grid.spanX(x, x).?;
    const along = field.grid.spanZ(z, z).?;
    return field.column(field.grid.columnAt(across[0], along[0]));
}

/// The eight corners of a box turned by `turn` (its cosine and sine) round y,
/// as the twelve triangles of its skin.
fn turnedBox(rasterizer: *Rasterizer, centre: [3]f32, half: [3]f32, cosine: f32, sine: f32) !void {
    var corners: [8][3]f32 = undefined;
    for (&corners, 0..) |*corner, index| {
        const x = if (index & 1 == 0) -half[0] else half[0];
        const y = if (index & 2 == 0) -half[1] else half[1];
        const z = if (index & 4 == 0) -half[2] else half[2];
        corner.* = .{ centre[0] + x * cosine + z * sine, centre[1] + y, centre[2] - x * sine + z * cosine };
    }
    const faces = [_][4]u8{
        .{ 2, 6, 7, 3 }, .{ 0, 1, 5, 4 }, .{ 0, 2, 3, 1 },
        .{ 4, 5, 7, 6 }, .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 },
    };
    rasterizer.beginSolid();
    for (faces) |face| {
        try rasterizer.triangle(.{ corners[face[0]], corners[face[1]], corners[face[2]] }, 1);
        try rasterizer.triangle(.{ corners[face[0]], corners[face[2]], corners[face[3]] }, 1);
    }
    try rasterizer.endSolid();
}

test "navmesh voxels: a box written straight into the cells is the box cut from its skin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{}, 0);
    const grid = Grid.of(&settings, 0, 0);

    var straight = try Rasterizer.init(arena.allocator(), &settings, grid);
    try straight.box(.{ 1.03, -0.5, 2.21 }, .{ 4.4, 0.75, 5.02 }, 1);
    const left = try straight.finish();
    var skin = try Rasterizer.init(arena.allocator(), &settings, grid);
    try turnedBox(&skin, .{ 2.715, 0.125, 3.615 }, .{ 1.685, 0.625, 1.405 }, 1, 0);
    const right = try skin.finish();

    try testing.expectEqual(left.solids.len, right.solids.len);
    for (left.solids, right.solids) |one, other| {
        try testing.expectApproxEqAbs(one.min, other.min, 1e-4);
        try testing.expectApproxEqAbs(one.max, other.max, 1e-4);
        try testing.expectApproxEqAbs(one.top.floor, other.top.floor, 1e-4);
        try testing.expectEqual(one.top.area, other.top.area);
        for (one.top.footprint.low, other.top.footprint.low) |mine, theirs| {
            try testing.expect(@max(mine, theirs) - @min(mine, theirs) <= 1);
        }
        for (one.top.footprint.high, other.top.footprint.high) |mine, theirs| {
            try testing.expect(@max(mine, theirs) - @min(mine, theirs) <= 1);
        }
    }
}

test "navmesh voxels: a slope keeps its exact height under a cell's centre" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{}, 0);
    const grid = Grid.of(&settings, 0, 0);
    var rasterizer = try Rasterizer.init(arena.allocator(), &settings, grid);
    // Rises half a metre a metre along x, and a tenth along z.
    const height = struct {
        fn of(x: f32, z: f32) f32 {
            return 1 + x * 0.5 + z * 0.1;
        }
    }.of;
    const corners = [4][3]f32{
        .{ -2, height(-2, -2), -2 },
        .{ -2, height(-2, 12), 12 },
        .{ 12, height(12, 12), 12 },
        .{ 12, height(12, -2), -2 },
    };
    try rasterizer.triangle(.{ corners[0], corners[1], corners[2] }, 1);
    try rasterizer.triangle(.{ corners[0], corners[2], corners[3] }, 1);
    const field = try rasterizer.finish();
    var checked: usize = 0;
    for (0..grid.side) |z| for (0..grid.side) |x| {
        const column = field.column(grid.columnAt(@intCast(x), @intCast(z)));
        try testing.expectEqual(@as(usize, 1), column.len);
        const middle_x = grid.edgeX(@intCast(x)) + grid.cell * 0.5;
        const middle_z = grid.edgeZ(@intCast(z)) + grid.cell * 0.5;
        try testing.expectApproxEqAbs(height(middle_x, middle_z), column[0].top.floor, 1e-3);
        try testing.expectEqual(@as(u8, 1), column[0].top.area);
        checked += 1;
    };
    try testing.expectEqual(@as(usize, 76 * 76), checked);
}

test "navmesh voxels: a triangle steeper than the agent climbs is not ground, one at its limit is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{ .max_slope_deg = 45 }, 0);
    const grid = Grid.of(&settings, 0, 0);
    for ([_]struct { rise: f32, area: u8 }{ .{ .rise = 1.0, .area = 1 }, .{ .rise = 1.05, .area = 0 } }) |case| {
        var rasterizer = try Rasterizer.init(arena.allocator(), &settings, grid);
        try rasterizer.triangle(.{ .{ 0, 0, 0 }, .{ 0, 0, 8 }, .{ 8, 8 * case.rise, 0 } }, 1);
        const field = try rasterizer.finish();
        const column = at(&field, 2, 2);
        try testing.expectEqual(@as(usize, 1), column.len);
        try testing.expectEqual(case.area, column[0].top.area);
        // The same triangle seen from below is never ground.
        var below = try Rasterizer.init(arena.allocator(), &settings, grid);
        try below.triangle(.{ .{ 0, 0, 0 }, .{ 8, 8 * case.rise, 0 }, .{ 0, 0, 8 } }, 1);
        try testing.expectEqual(@as(u8, 0), at(&try below.finish(), 2, 2)[0].top.area);
    }
}

test "navmesh voxels: a column does not depend on the order the level is listed in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{}, 0);
    const grid = Grid.of(&settings, 0, 0);
    const boxes = [_][2][3]f32{
        .{ .{ -1, -1, -1 }, .{ 9, 0, 9 } },
        .{ .{ 1, 0, 1 }, .{ 3.3, 0.25, 3.3 } },
        .{ .{ 2, 0.25, 2 }, .{ 2.4, 0.9, 4.1 } },
        .{ .{ 2, 2.5, 2 }, .{ 6, 2.7, 6 } },
    };
    var first: ?SolidField = null;
    for ([_][4]u8{ .{ 0, 1, 2, 3 }, .{ 3, 2, 1, 0 }, .{ 2, 0, 3, 1 } }) |order| {
        var rasterizer = try Rasterizer.init(arena.allocator(), &settings, grid);
        for (order) |index| try rasterizer.box(boxes[index][0], boxes[index][1], 1);
        const field = try rasterizer.finish();
        const one = first orelse {
            first = field;
            continue;
        };
        try testing.expectEqualSlices(u32, one.starts, field.starts);
        for (one.solids, field.solids) |left, right| try testing.expectEqual(left, right);
        for (one.pieces, field.pieces) |left, right| try testing.expectEqual(left, right);
    }
}

test "navmesh voxels: two tiles see the same pieces in the cells they share" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{}, 0);
    var fields: [2]SolidField = undefined;
    for (&fields, 0..) |*field, tile| {
        var rasterizer = try Rasterizer.init(arena.allocator(), &settings, .of(&settings, @intCast(tile), 0));
        try turnedBox(&rasterizer, .{ 8.6, 0.4, 3.1 }, .{ 3.2, 0.4, 1.7 }, 0.8, 0.6);
        try rasterizer.triangle(.{ .{ 3, 0.1, -3 }, .{ 4, 2.2, 9 }, .{ 14, 1.3, 2 } }, 1);
        field.* = try rasterizer.finish();
    }
    const shared = 2 * settings.pad;
    for (0..fields[0].grid.side) |z| for (0..shared) |x| {
        const left = fields[0].column(fields[0].grid.columnAt(@intCast(voxels.tile_cells + x), @intCast(z)));
        const right = fields[1].column(fields[1].grid.columnAt(@intCast(x), @intCast(z)));
        try testing.expectEqual(left.len, right.len);
        for (left, right) |one, other| {
            try testing.expectEqual(one.min, other.min);
            try testing.expectEqual(one.max, other.max);
            try testing.expectEqual(one.top, other.top);
        }
    };
}

test "navmesh voxels: a level of nonsense numbers is no ground and no crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = Settings.of(.{}, 0);
    var rasterizer = try Rasterizer.init(arena.allocator(), &settings, .of(&settings, 0, 0));
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try rasterizer.triangle(.{ .{ nan, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 1 } }, 1);
    try rasterizer.triangle(.{ .{ 0, 0, 0 }, .{ inf, 0, 0 }, .{ 0, 0, 1 } }, 1);
    try rasterizer.triangle(.{ .{ 1, 1, 1 }, .{ 1, 1, 1 }, .{ 1, 1, 1 } }, 1);
    try rasterizer.triangle(.{ .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 3, 3 } }, 1);
    try rasterizer.box(.{ -inf, 0, 0 }, .{ inf, 1, 1 }, 1);
    try rasterizer.box(.{ 5, 1, 5 }, .{ 4, 0, 4 }, 1);
    const field = try rasterizer.finish();
    try testing.expectEqual(@as(usize, 0), field.solids.len);
}

/// A floor of small triangles with its top at `height`, as a model has it.
fn finelyCutFloor(rasterizer: *Rasterizer, height: f32) !void {
    const side: f32 = 0.25;
    for (0..40) |row| for (0..40) |column| {
        const x = -0.7 + @as(f32, @floatFromInt(column)) * side;
        const z = -0.7 + @as(f32, @floatFromInt(row)) * side;
        try rasterizer.triangle(.{ .{ x, height, z }, .{ x, height, z + side }, .{ x + side, height, z } }, 1);
        try rasterizer.triangle(.{ .{ x + side, height, z }, .{ x, height, z + side }, .{ x + side, height, z + side } }, 1);
    };
}

test "navmesh voxels: more than one tile holds is joined where it is as good as one, and the ground stays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fields: [2]SolidField = undefined;
    for (&fields, [_]u32{ settings_mod.most_pieces, 9000 }) |*field, most| {
        var settings = Settings.of(.{}, 0);
        settings.most_pieces = most;
        var rasterizer = try Rasterizer.init(arena.allocator(), &settings, .of(&settings, 0, 0));
        for (0..12) |layer| try finelyCutFloor(&rasterizer, @as(f32, @floatFromInt(layer)) * -0.002);
        try rasterizer.box(.{ 2.03, -0.5, 1 }, .{ 2.31, 3, 7 }, 1);
        for (0..3) |_| try finelyCutFloor(&rasterizer, 0);
        field.* = try rasterizer.finish();
        try testing.expect(!rasterizer.overfull);
        try testing.expect(field.pieces.len <= most);
    }
    try testing.expect(fields[0].pieces.len > 100_000);
    for (0..fields[0].grid.columns()) |column| {
        const whole = fields[0].column(@intCast(column));
        const pressed = fields[1].column(@intCast(column));
        try testing.expectEqual(whole.len, pressed.len);
        for (whole, pressed) |*wanted, *got| {
            try testing.expectEqual(wanted.min, got.min);
            try testing.expectEqual(wanted.max, got.max);
            try testing.expectEqual(wanted.top.floor, got.top.floor);
            try testing.expectEqual(wanted.top.area, got.top.area);
            try testing.expectEqual(wanted.top.footprint, got.top.footprint);
        }
    }
    // The wall is as thick as it was, a hand's breadth off the ground.
    for (at(&fields[1], 2.05, 4)) |*solid| for (fields[1].piecesOf(solid)) |*piece| {
        if (piece.max > 1) try testing.expect(piece.footprint.low[0] > 0 or piece.footprint.high[0] < 255);
    };
}

test "navmesh voxels: with more floors than one tile holds there is no ground, and no more memory for it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var settings = Settings.of(.{}, 0);
    settings.most_pieces = 40_000;
    var rasterizer = try Rasterizer.init(arena.allocator(), &settings, .of(&settings, 0, 0));
    for (0..200) |floor| {
        const height = @as(f32, @floatFromInt(floor)) * 3;
        try rasterizer.box(.{ -9, height - 0.2, -9 }, .{ 19, height, 19 }, 1);
    }
    try testing.expect(rasterizer.overfull);
    try testing.expect(rasterizer.pieces.items.len <= 40_000);
    const field = try rasterizer.finish();
    try testing.expectEqual(0, field.solids.len);
}
