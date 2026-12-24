//! A tile of navigation mesh from end to end: what is ground, what is not, and
//! what can be walked to from where.
const std = @import("std");
const testing = std.testing;
const settings_mod = @import("settings.zig");
const builder = @import("builder.zig");
const tile_mod = @import("tile.zig");
const test_level = @import("test_level.zig");

const Settings = settings_mod.Settings;
const Level = test_level.Level;

/// True when a body can walk from one point to another without leaving the tile.
fn walks(level: *Level, tile: *const builder.Tile, settings: *const Settings, from: [3]f32, to: [3]f32) !bool {
    const start = test_level.polygonAt(tile, settings, from[0], from[1], from[2]) orelse return error.NoGroundAtStart;
    const end = test_level.polygonAt(tile, settings, to[0], to[1], to[2]) orelse return error.NoGroundAtEnd;
    return test_level.joined(level.arena.allocator(), tile, start, end);
}

test "navmesh tile: an open floor is one square of ground, joined to the tiles round it" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -40, -1, -40 }, .{ 40, 0, 40 });
    const settings = Settings.of(.{}, 0);
    var report: builder.Report = .{};
    const tile = try level.tile(&settings, 0, 0, &report);
    try testing.expectEqual(@as(usize, 1), tile.polygons.len);
    try testing.expectEqual(@as(u32, 0), report.unmatched);
    const polygon = &tile.polygons[0];
    try testing.expectEqual(@as(u8, 4), polygon.count);
    var sides: [4]bool = @splat(false);
    for (polygon.sides[0..4]) |side| sides[side] = true;
    try testing.expectEqual([4]bool{ true, true, true, true }, sides);
    try testing.expectApproxEqAbs(@as(f32, 0), tile.heightAt(polygon, 12.3, 40.1, 0.5), 1e-4);
    // Flat ground costs no table of heights.
    try testing.expectEqual(@as(usize, 0), tile.heights.len);
}

test "navmesh tile: an empty level is an empty tile" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    const settings = Settings.of(.{}, 0);
    const tile = try level.tile(&settings, 3, -7, null);
    try testing.expectEqual(@as(usize, 0), tile.polygons.len);
}

/// A wall across a floor with a gap `wide` metres wide in it, turned by
/// `degrees` round the point `middle`. Can a body of radius 0.4 get through?
fn passesGap(wide: f32, degrees: f32, middle: [2]f32) !bool {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -40, -1, -40 }, .{ 40, 0, 40 });
    const turn = test_level.aboutY(degrees);
    const placement = @import("shapes.zig").Placement.of(.{ middle[0], 0, middle[1] }, turn, .{ 1, 1, 1 });
    const long: f32 = 20;
    for ([2]f32{ -1, 1 }) |side| {
        const centre = placement.apply(.{ side * (wide * 0.5 + long), 1.5, 0 });
        try level.turned(centre, .{ long, 1.5, 0.1 }, turn);
    }
    const settings = Settings.of(.{}, 0);
    var report: builder.Report = .{};
    const tile = try level.tile(&settings, 0, 0, &report);
    try testing.expectEqual(@as(u32, 0), report.unmatched);
    const near = placement.apply(.{ 0, 0, -1.6 });
    const far = placement.apply(.{ 0, 0, 1.6 });
    return walks(&level, &tile, &settings, near, far);
}

test "navmesh tile: a doorway passes the body or it does not, wherever it stands and however it is turned" {
    var shift: f32 = 0;
    while (shift < 0.14) : (shift += 0.019) {
        for ([_]f32{ 0, 7, 22.5, 33, 45, 60, 90 }) |degrees| {
            const middle = [2]f32{ 4.1 + shift, 4.2 + shift * 0.6 };
            if (!try passesGap(1.0, degrees, middle)) {
                std.debug.print("a 1.0 m gap turned {d} degrees at {d:.3}, {d:.3} is shut\n", .{ degrees, middle[0], middle[1] });
                return error.DoorShut;
            }
            if (try passesGap(0.78, degrees, middle)) {
                std.debug.print("a 0.78 m gap turned {d} degrees at {d:.3}, {d:.3} is open\n", .{ degrees, middle[0], middle[1] });
                return error.DoorOpen;
            }
        }
    }
}

test "navmesh tile: stairs are walked up, a ledge higher than a step is not" {
    for ([_]struct { rise: f32, up: bool }{ .{ .rise = 0.3, .up = true }, .{ .rise = 0.33, .up = false } }) |case| {
        var shift: f32 = 0;
        while (shift < 0.14) : (shift += 0.033) {
            var level = Level.init(testing.allocator);
            defer level.deinit();
            try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
            for (0..8) |index| {
                const start = 2 + shift + @as(f32, @floatFromInt(index)) * 0.35;
                try level.box(.{ start, 0, 2 }, .{ 7.5, case.rise * @as(f32, @floatFromInt(index + 1)), 5 });
            }
            const settings = Settings.of(.{}, 0);
            const tile = try level.tile(&settings, 0, 0, null);
            const top = case.rise * 8;
            try testing.expectEqual(case.up, try walks(&level, &tile, &settings, .{ 1, 0, 3.5 }, .{ 6.5, top, 3.5 }));
            // The height under a point on the stair is the stair's, to the riser.
            if (case.up) {
                const index = test_level.polygonAt(&tile, &settings, 3.6, case.rise * 4.5, 3.5).?;
                const height = tile.heightAt(&tile.polygons[index], 3.6 / settings.cell, 3.5 / settings.cell, 0.5);
                const step = @floor((3.6 - 2 - shift) / 0.35) + 1;
                try testing.expect(@abs(height - step * case.rise) <= case.rise);
            }
        }
    }
}

test "navmesh tile: an open stair is walked up over a floor people walk on" {
    for ([_]bool{ false, true }) |floored| {
        var level = Level.init(testing.allocator);
        defer level.deinit();
        try level.box(.{ -10, -1, -10 }, .{ if (floored) 20 else 1.2, 0, 20 });
        for (0..18) |index| {
            const start = 1 + @as(f32, @floatFromInt(index)) * 0.29;
            const top = 0.18 * @as(f32, @floatFromInt(index + 1));
            try level.box(.{ start, top - 0.05, 2 }, .{ start + 0.31, top, 5 });
        }
        try level.box(.{ 6.2, 3, 2 }, .{ 8, 3.24, 5 });
        const settings: Settings = .of(.{}, 0);
        const tile = try level.tile(&settings, 0, 0, null);
        errdefer std.debug.print("over a floor: {any}\n", .{floored});
        try testing.expect(try walks(&level, &tile, &settings, .{ 0.5, 0, 3.5 }, .{ 7, 3.24, 3.5 }));
        // As wide as it is, but for half a body's radius at each side.
        for ([_]f32{ 2.35, 3.5, 4.65 }) |z| for (2..16) |index| {
            const x = 1.15 + @as(f32, @floatFromInt(index)) * 0.29;
            const polygon = test_level.polygonAt(&tile, &settings, x, 0.18 * @as(f32, @floatFromInt(index + 1)), z);
            errdefer std.debug.print("at x {d:.2} z {d:.2}\n", .{ x, z });
            try testing.expect(polygon != null);
        };
    }
}

/// A turn about z: x goes up towards y.
fn aboutZ(degrees: f32) [4]f32 {
    const half = degrees * std.math.pi / 360.0;
    return .{ 0, 0, @sin(half), @cos(half) };
}

test "navmesh tile: a steep slope is as wide over a floor as over nothing, and as wide at its foot as higher up" {
    const settings: Settings = .of(.{}, 0);
    var open: [2]u32 = @splat(0);
    for (&open, [2]bool{ false, true }) |*count, floored| {
        var level = Level.init(testing.allocator);
        defer level.deinit();
        if (floored) try level.box(.{ -1, -1, -1 }, .{ 9, 0, 9 });
        // A slab at 38 degrees, its lower end a metre over the floor.
        try level.turned(.{ 4, 2.6, 4 }, .{ 2, 0.2, 2 }, aboutZ(38));
        const tile = try level.tile(&settings, 0, 0, null);
        for (0..60) |column| for (0..60) |row| {
            const x = 0.2 + @as(f32, @floatFromInt(column)) * 0.13;
            const z = 0.2 + @as(f32, @floatFromInt(row)) * 0.13;
            const polygon = test_level.polygonAt(&tile, &settings, x, 2.85 + (x - 4) * @tan(38 * std.math.pi / 180.0), z) orelse continue;
            if (tile.heightAt(&tile.polygons[polygon], x / settings.cell, z / settings.cell, 0.5) > 1) count.* += 1;
        };
    }
    try testing.expect(open[0] > 400);
    try testing.expectEqual(open[0], open[1]);

    // A ramp from the floor up, 3 m wide: half a radius is all it loses at a side.
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -1, -1, -1 }, .{ 9, 0, 9 });
    try level.turned(.{ 4, 1.2, 4 }, .{ 2.6, 0.2, 1.5 }, aboutZ(38));
    const tile = try level.tile(&settings, 0, 0, null);
    for ([_]f32{ 0.3, 0.6, 0.9, 1.2, 1.5, 1.8 }) |height| {
        const x = 4 + (height - 1.2 - 0.2 / @cos(38 * std.math.pi / 180.0)) / @tan(38 * std.math.pi / 180.0);
        errdefer std.debug.print("at a height of {d}\n", .{height});
        for ([_]f32{ 2.5 + 0.35, 4, 5.5 - 0.35 }) |z| try testing.expect(test_level.polygonAt(&tile, &settings, x, height, z) != null);
    }
}

test "navmesh tile: a room above a room is ground of its own, reached by the stair between them" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    // Two floors 2.7 m apart with a hole for the stair along one side.
    try level.box(.{ -1, -0.3, -1 }, .{ 9.5, 0, 9.5 });
    try level.box(.{ -1, 2.4, -1 }, .{ 9.5, 2.7, 5.5 });
    try level.box(.{ 4.9, 2.4, 5.5 }, .{ 9.5, 2.7, 9.5 });
    for (0..9) |index| {
        const start = 0.5 + @as(f32, @floatFromInt(index)) * 0.5;
        try level.box(.{ start, 0, 6 }, .{ 5.0, 0.3 * @as(f32, @floatFromInt(index + 1)), 7.4 });
    }
    const settings = Settings.of(.{}, 0);
    var report: builder.Report = .{};
    const tile = try level.tile(&settings, 0, 0, &report);
    try testing.expectEqual(@as(u32, 0), report.unmatched);
    const below = test_level.polygonAt(&tile, &settings, 3, 0, 3).?;
    const above = test_level.polygonAt(&tile, &settings, 3, 2.7, 3).?;
    try testing.expect(below != above);
    try testing.expect(tile.polygons[below].layer != tile.polygons[above].layer);
    try testing.expect(try walks(&level, &tile, &settings, .{ 3, 0, 3 }, .{ 3, 2.7, 3 }));

    // Without the stair the two floors are two islands.
    var apart = Level.init(testing.allocator);
    defer apart.deinit();
    for (level.shapes.items[0..3]) |shape| try apart.shapes.append(apart.arena.allocator(), shape);
    const split = try apart.tile(&settings, 0, 0, null);
    try testing.expect(!try walks(&apart, &split, &settings, .{ 3, 0, 3 }, .{ 3, 2.7, 3 }));
}

test "navmesh tile: a crawl space lower than the body is no way through, one as high as it is" {
    for ([_]struct { height: f32, through: bool }{ .{ .height = 1.81, .through = true }, .{ .height = 1.75, .through = false } }) |case| {
        var level = Level.init(testing.allocator);
        defer level.deinit();
        try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
        try level.box(.{ 3, case.height, -10 }, .{ 5, case.height + 1, 20 });
        const settings = Settings.of(.{}, 0);
        const tile = try level.tile(&settings, 0, 0, null);
        try testing.expectEqual(case.through, try walks(&level, &tile, &settings, .{ 1.5, 0, 4 }, .{ 7, 0, 4 }));
    }
}

test "navmesh tile: a plank as wide as the body's radius is a bridge, a rail is not" {
    for ([_]struct { wide: f32, across: bool }{ .{ .wide = 0.6, .across = true }, .{ .wide = 0.3, .across = false } }) |case| {
        for ([_]f32{ 0, 0.03, 0.07, 0.11 }) |shift| {
            var level = Level.init(testing.allocator);
            defer level.deinit();
            try level.box(.{ -10, -1, -10 }, .{ 3, 0, 20 });
            try level.box(.{ 6, -1, -10 }, .{ 20, 0, 20 });
            try level.box(.{ 2.5, -0.1, 4 + shift }, .{ 6.5, 0, 4 + shift + case.wide });
            const settings = Settings.of(.{}, 0);
            const tile = try level.tile(&settings, 0, 0, null);
            try testing.expectEqual(case.across, try walks(&level, &tile, &settings, .{ 1.5, 0, 4 }, .{ 7, 0, 4 }));
        }
    }
}

test "navmesh tile: a plank that lies askew is as good a bridge as one that lies straight" {
    // Half a radius from both its edges there is a strip little wider than a
    // cell. Turned, it leaves cells that touch at their corners only.
    for ([_]f32{ 0, 11, 30, 45, -37, -45, -58 }) |degrees| {
        for ([_]f32{ 0, 0.03, 0.07, 0.11 }) |shift| {
            var level = Level.init(testing.allocator);
            defer level.deinit();
            try level.box(.{ -10, -1, -10 }, .{ 3, 0, 20 });
            try level.box(.{ 6, -1, -10 }, .{ 20, 0, 20 });
            const long = 1.5 / @cos(degrees * std.math.pi / 180.0) + 0.8;
            try level.turned(.{ 4.5, -0.05, 4.2 + shift }, .{ long, 0.05, 0.275 }, test_level.aboutY(degrees));
            const settings = Settings.of(.{}, 0);
            const tile = try level.tile(&settings, 0, 0, null);
            if (!try walks(&level, &tile, &settings, .{ 1.5, 0, 4 }, .{ 7, 0, 4 })) {
                std.debug.print("a plank turned by {d}, {d:.2} m aside: no way over\n", .{ degrees, shift });
                return error.NoWayOver;
            }
        }
    }
}

test "navmesh tile: a bevelled kerb is stepped over" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 4, 0, 20 });
    try level.box(.{ 4.12, -1, -10 }, .{ 20, 0.24, 20 });
    // The kerb's face leans at more than sixty degrees.
    const allocator = level.arena.allocator();
    const points = try allocator.dupe([3]f32, &.{
        .{ 4, 0, -10 },       .{ 4, 0, 20 },       .{ 4.12, 0.24, 20 },
        .{ 4.12, 0.24, -10 }, .{ 4.12, -0.5, 20 }, .{ 4.12, -0.5, -10 },
    });
    try level.shapes.append(allocator, .ofHull(.{ .points = points, .faces = &.{
        .{ 0, 1, 2 }, .{ 0, 2, 3 }, .{ 0, 5, 4 }, .{ 0, 4, 1 }, .{ 1, 4, 2 }, .{ 0, 3, 5 }, .{ 2, 4, 5 }, .{ 2, 5, 3 },
    } }));
    const settings = Settings.of(.{}, 0);
    const tile = try level.tile(&settings, 0, 0, null);
    try testing.expect(try walks(&level, &tile, &settings, .{ 2, 0, 4 }, .{ 6, 0.24, 4 }));
}

test "navmesh tile: a volume makes its ground another kind, or closes it" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.volumes.append(level.arena.allocator(), .{ .centre = .{ 4, 0, 4 }, .half = .{ 1, 1, 30 }, .area = 5 });
    const settings = Settings.of(.{}, 0);
    const mud = try level.tile(&settings, 0, 0, null);
    try testing.expectEqual(@as(u8, 5), mud.polygons[test_level.polygonAt(&mud, &settings, 4, 0, 4).?].area);
    try testing.expectEqual(@as(u8, 1), mud.polygons[test_level.polygonAt(&mud, &settings, 1.5, 0, 4).?].area);
    try testing.expect(try walks(&level, &mud, &settings, .{ 1.5, 0, 4 }, .{ 7, 0, 4 }));
    level.volumes.items[0].area = 0;
    const closed = try level.tile(&settings, 0, 0, null);
    try testing.expectEqual(@as(?usize, null), test_level.polygonAt(&closed, &settings, 4, 0, 4));
    try testing.expect(!try walks(&level, &closed, &settings, .{ 1.5, 0, 4 }, .{ 7, 0, 4 }));
}

/// The turn that comes of one after another.
fn turnedBy(first: [4]f32, second: [4]f32) [4]f32 {
    return .{
        second[3] * first[0] + second[0] * first[3] + second[1] * first[2] - second[2] * first[1],
        second[3] * first[1] - second[0] * first[2] + second[1] * first[3] + second[2] * first[0],
        second[3] * first[2] + second[0] * first[1] - second[1] * first[0] + second[2] * first[3],
        second[3] * first[3] - second[0] * first[0] - second[1] * first[1] - second[2] * first[2],
    };
}

test "navmesh tile: polygons cover the ground they were drawn from, are convex and know each other" {
    var random = std.Random.DefaultPrng.init(0x7a19);
    const source = random.random();
    for (0..120) |round| {
        var level = Level.init(testing.allocator);
        defer level.deinit();
        try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
        // Lying anyhow; with ramps and slabs over the floor too, as steep as they
        // come and a storey above each other; and as levels are built, on a grid.
        const square = round % 3 == 2;
        for (0..if (square) 6 else 14) |_| {
            var middle = [3]f32{ source.float(f32) * 9, source.float(f32) * 1.2, source.float(f32) * 9 };
            var half = [3]f32{ 0.1 + source.float(f32) * 1.4, 0.1 + source.float(f32), 0.1 + source.float(f32) * 0.9 };
            const turn = source.float(f32) * 180;
            if (square) for (0..3) |lane| {
                middle[lane] = @round(middle[lane] * 2) / 2;
                half[lane] = @max(@round(half[lane] * 4) / 4, 0.25);
            };
            try level.turned(middle, half, test_level.aboutY(if (square) 0 else turn));
        }
        if (round % 3 != 0) for (0..if (square) 2 else 5) |_| {
            var middle = [3]f32{ source.float(f32) * 9, 0.5 + source.float(f32) * 4, source.float(f32) * 9 };
            const half = [3]f32{ 0.8 + source.float(f32) * 3, 0.1, 0.8 + source.float(f32) * 2 };
            const tilt = (source.float(f32) - 0.5) * 80;
            const quarter: f32 = @floatFromInt(90 * source.uintLessThan(u32, 4));
            const turn = source.float(f32) * 360;
            // A ramp that begins on the floor.
            if (square) middle[1] = half[0] * @sin(@abs(tilt) * std.math.pi / 180.0);
            try level.turned(middle, half, turnedBy(aboutZ(tilt), test_level.aboutY(if (square) quarter else turn)));
        };
        const settings = Settings.of(.{}, 0);
        var report: builder.Report = .{};
        const tile = try level.tile(&settings, 0, 0, &report);
        try testing.expectEqual(@as(u32, 0), report.unmatched);
        try testing.expectEqual(@as(u32, 0), tile.lost);
        var area: i64 = 0;
        for (tile.polygons, 0..) |*polygon, index| {
            try testing.expect(polygon.count >= 3 and polygon.count <= tile_mod.max_corners);
            for (0..polygon.count) |corner| {
                const here = polygon.corners[corner];
                const next = polygon.corners[polygon.next(corner)];
                const after = polygon.corners[polygon.next(polygon.next(corner))];
                const left = @as(i64, @as(i32, next[0]) - here[0]) * (@as(i32, after[1]) - here[1]) -
                    @as(i64, @as(i32, next[1]) - here[1]) * (@as(i32, after[0]) - here[0]);
                try testing.expect(left >= 0);
                area += @as(i64, here[0]) * next[1] - @as(i64, here[1]) * next[0];
                const beside = polygon.beside[corner];
                if (beside == tile_mod.no_polygon) continue;
                // Whoever is beside it has it beside itself, over the same edge the other way.
                const other = &tile.polygons[beside];
                const back = for (0..other.count) |edge| {
                    if (other.beside[edge] == index and std.meta.eql(other.corners[edge], next)) break edge;
                } else return error.NotMutual;
                try testing.expectEqual(here, other.corners[other.next(back)]);
            }
        }
        // Outlines pulled straight gain and lose little.
        const drawn: f64 = @as(f64, @floatFromInt(area)) / 2;
        const own: f64 = @floatFromInt(report.own);
        errdefer std.debug.print("round {d}: {d} cells of ground, {d:.0} under polygons\n", .{ round, report.own, drawn });
        try testing.expect(own > 500);
        try testing.expect(@abs(drawn - own) < 0.03 * own + 25);
    }
}

test "navmesh tile: two neighbours agree on the ground along their shared side" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.turned(.{ 8.6, 0.6, 3 }, .{ 1.2, 0.6, 0.7 }, test_level.aboutY(28));
    try level.turned(.{ 8.2, 0.05, 6.5 }, .{ 2.5, 0.06, 0.8 }, test_level.aboutY(-15));
    const settings = Settings.of(.{}, 0);
    const left = try level.tile(&settings, 0, 0, null);
    const right = try level.tile(&settings, 1, 0, null);
    // Every cell's edge along the side is a way out on both sides or on neither.
    var ways: [2][settings_mod.tile_cells]bool = .{ @splat(false), @splat(false) };
    for ([2]*const builder.Tile{ &left, &right }, [2]u8{ 2, 0 }, &ways) |tile, side, *found| {
        for (tile.polygons) |*polygon| for (0..polygon.count) |edge| {
            if (polygon.sides[edge] != side) continue;
            const from = polygon.corners[edge][1];
            const to = polygon.corners[polygon.next(edge)][1];
            for (@min(from, to)..@max(from, to)) |cell| found[cell] = true;
        };
    }
    try testing.expectEqual(ways[0], ways[1]);
    try testing.expect(std.mem.indexOfScalar(bool, &ways[0], true) != null);
    try testing.expect(std.mem.indexOfScalar(bool, &ways[0], false) != null);
}
