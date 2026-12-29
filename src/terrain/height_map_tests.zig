//! The height map's own maths, without a device or a simulation: the two
//! triangles of a quad, the tiles' lowest and highest samples, the levels.
const std = @import("std");
const height_map = @import("height_map.zig");
const landscape = @import("landscape.zig");

const HeightMap = height_map.HeightMap;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn mapOf(side: u32, values: []const u16) !HeightMap {
    return HeightMap.init(allocator, side, try allocator.dupe(u16, values));
}

test "height_map: between four samples the ground is the two triangles a body stands on" {
    // The far corner high, the other three low: along the split the ground
    // climbs, and off it each triangle is flat in one direction.
    var map = try mapOf(2, &.{ 0, 0, 0, 65535 });
    defer map.deinit();
    const scale = height_map.Scale.of(2, 10);
    try expectApproxEqAbs(@as(f32, 0), map.heightAt(scale, -1, -1).?, 1e-5);
    try expectApproxEqAbs(@as(f32, 10), map.heightAt(scale, 1, 1).?, 1e-5);
    try expectApproxEqAbs(@as(f32, 5), map.heightAt(scale, 0, 0).?, 1e-5);
    try expectApproxEqAbs(@as(f32, 2.5), map.heightAt(scale, -0.5, 0.5).?, 1e-5);
    try expectApproxEqAbs(@as(f32, 2.5), map.heightAt(scale, 0.5, -0.5).?, 1e-5);
    try expect(map.heightAt(scale, 1.001, 0) == null);
    try expect(map.heightAt(scale, 0, std.math.nan(f32)) == null);
}

test "height_map: a plane's normal is the plane's, edges included" {
    var samples: [25]u16 = undefined;
    for (0..5) |row| for (0..5) |column| {
        samples[row * 5 + column] = @intCast(column * 10000);
    };
    var map = try mapOf(5, &samples);
    defer map.deinit();
    const scale = height_map.Scale.of(4, 6.5535);
    // A metre up for every metre along: 45 degrees.
    for ([_]f32{ -2, -1.3, 0, 0.7, 2 }) |x| {
        const normal = map.normalAt(scale, x, 0.25).?;
        try expectApproxEqAbs(-@sqrt(0.5), normal[0], 1e-4);
        try expectApproxEqAbs(@sqrt(0.5), normal[1], 1e-4);
        try expectApproxEqAbs(@as(f32, 0), normal[2], 1e-4);
    }
}

/// A bowl: 1 a sample out from the middle, 4 at two, 9 at three.
fn bowl(comptime side: u32, times: u32) [side * side]u16 {
    var samples: [side * side]u16 = undefined;
    for (0..side) |row| for (0..side) |column| {
        const x = @as(i64, @intCast(column)) - side / 2;
        const z = @as(i64, @intCast(row)) - side / 2;
        samples[row * side + column] = @intCast((x * x + z * z) * times);
    };
    return samples;
}

test "height_map: a curved map goes through every sample and is round between them" {
    const side = 17;
    const samples = bowl(side, 100);
    for ([_]u32{ 2, 4 }) |pieces| {
        var map = try HeightMap.initCurved(allocator, side, try allocator.dupe(u16, &samples), pieces);
        defer map.deinit();
        try expectEqual(@as(u32, 16 * pieces + 1), map.side);
        for (0..side) |row| for (0..side) |column| {
            try expectEqual(samples[row * side + column], map.at(@intCast(column * pieces), @intCast(row * pieces)));
        };
        // The curve through the samples of a bowl is the bowl, but by the edges.
        const scale = height_map.Scale.of(16, 65535);
        for (2 * pieces..14 * pieces + 1) |row| for (2 * pieces..14 * pieces + 1) |column| {
            const x = @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(pieces)) - 8;
            const z = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(pieces)) - 8;
            try expectApproxEqAbs((x * x + z * z) * 100, map.exact(@intCast(column), @intCast(row)), 0.01);
            try expectApproxEqAbs((x * x + z * z) * 100, map.heightAt(scale, x, z).?, 0.02);
        };
    }
    // Joined straight, the middle of a quad stands half a step too high.
    var straight = try mapOf(side, &samples);
    defer straight.deinit();
    try expectApproxEqAbs(@as(f32, 100), straight.heightAt(.of(16, 65535), 0.5, 0.5).?, 0.01);
}

test "height_map: a row read at once is the places read one by one, and nothing leaves the range of a sample" {
    // Black and white by turns: the curve would swing past both.
    var samples: [15 * 15]u16 = undefined;
    for (&samples, 0..) |*sample, index| sample.* = if ((index / 2) % 2 == 0) 0 else 65535;
    for ([_]u32{ 1, 2, 4 }) |pieces| {
        var map = try HeightMap.initCurved(allocator, 15, try allocator.dupe(u16, &samples), pieces);
        defer map.deinit();
        const row_of = try allocator.alloc(f32, map.side);
        defer allocator.free(row_of);
        for (0..map.side) |row| {
            map.line(@intCast(row), row_of);
            for (row_of, 0..) |value, column| {
                try expectEqual(map.exact(@intCast(column), @intCast(row)), value);
                try expect(value >= 0 and value <= 65535);
            }
        }
    }
}

test "height_map: the pieces a map is given are 1, 2 or 4, and as many as it has room for" {
    for ([_][3]u32{ .{ 1025, 0, 1 }, .{ 1025, 1, 1 }, .{ 1025, 2, 2 }, .{ 1025, 3, 2 }, .{ 1025, 4, 4 }, .{ 4097, 4, 4 }, .{ 4098, 4, 2 }, .{ 6400, 4, 2 }, .{ 8193, 4, 2 } }) |case| {
        try expectEqual(case[2], height_map.piecesFor(case[0], case[1]));
    }
    try std.testing.expectError(error.BadSize, HeightMap.initCurved(allocator, 3, try allocator.alloc(u16, 9), 3));
}

test "height_map: every tile's range holds every sample of it, at every level" {
    try everyRange(300, 1, 0);
    // A curve's places are measured, not only its samples, to the whole step.
    try everyRange(150, 2, 1);
}

fn everyRange(given: u32, pieces: u32, slack: u16) !void {
    var map = try HeightMap.initCurved(allocator, given, try landscape.samples(allocator, given, .{}), pieces);
    defer map.deinit();
    // 299 quads, or 298: five tiles of 64 at level 0, then three, two and one.
    try expectEqual(@as(u32, 4), map.levels);
    try expectEqual(@as(u32, 5), map.tilesAcross(0));
    try expectEqual(@as(u32, 1), map.tilesAcross(3));
    for (0..map.levels) |level_index| {
        const level: u32 = @intCast(level_index);
        const span = height_map.tile_quads << @intCast(level);
        for (0..map.tilesAcross(level)) |row| for (0..map.tilesAcross(level)) |column| {
            var low: f32 = 65535;
            var high: f32 = 0;
            for (row * span..@min((row + 1) * span, map.quads()) + 1) |z| {
                for (column * span..@min((column + 1) * span, map.quads()) + 1) |x| {
                    low = @min(low, map.exact(@intCast(x), @intCast(z)));
                    high = @max(high, map.exact(@intCast(x), @intCast(z)));
                }
            }
            const range = map.range(level, @intCast(column), @intCast(row));
            try expect(@as(f32, @floatFromInt(range.low)) <= low and low - @as(f32, @floatFromInt(range.low)) <= @as(f32, @floatFromInt(slack)));
            try expect(@as(f32, @floatFromInt(range.high)) >= high and @as(f32, @floatFromInt(range.high)) - high <= @as(f32, @floatFromInt(slack)));
        };
    }
}

test "height_map: the largest map has nine levels, and a size nobody can hold is refused" {
    var levels: u32 = 1;
    while (height_map.tile_quads << @intCast(levels - 1) < height_map.max_places - 1) levels += 1;
    try expectEqual(height_map.max_levels, levels);
    try std.testing.expectError(error.BadSize, HeightMap.init(allocator, 1, try allocator.alloc(u16, 1)));
    try std.testing.expectError(error.BadSize, HeightMap.init(allocator, 4, try allocator.alloc(u16, 15)));
}
