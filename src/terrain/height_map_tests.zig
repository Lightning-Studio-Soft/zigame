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

test "height_map: every tile's range holds every sample of it, at every level" {
    const side = 300;
    var map = try HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
    defer map.deinit();
    // 299 quads: five tiles of 64 at level 0, then three, two and one.
    try expectEqual(@as(u32, 4), map.levels);
    try expectEqual(@as(u32, 5), map.tilesAcross(0));
    try expectEqual(@as(u32, 1), map.tilesAcross(3));
    for (0..map.levels) |level_index| {
        const level: u32 = @intCast(level_index);
        const span = height_map.tile_quads << @intCast(level);
        for (0..map.tilesAcross(level)) |row| for (0..map.tilesAcross(level)) |column| {
            var low: u16 = std.math.maxInt(u16);
            var high: u16 = 0;
            for (row * span..@min((row + 1) * span, map.quads()) + 1) |z| {
                for (column * span..@min((column + 1) * span, map.quads()) + 1) |x| {
                    low = @min(low, map.at(@intCast(x), @intCast(z)));
                    high = @max(high, map.at(@intCast(x), @intCast(z)));
                }
            }
            const range = map.range(level, @intCast(column), @intCast(row));
            try expectEqual(low, range.low);
            try expectEqual(high, range.high);
        };
    }
}

test "height_map: the largest map has eight levels, and a size nobody can hold is refused" {
    var levels: u32 = 1;
    while (height_map.tile_quads << @intCast(levels - 1) < height_map.max_side - 1) levels += 1;
    try expectEqual(height_map.max_levels, levels);
    try std.testing.expectError(error.BadSize, HeightMap.init(allocator, 1, try allocator.alloc(u16, 1)));
    try std.testing.expectError(error.BadSize, HeightMap.init(allocator, 4, try allocator.alloc(u16, 15)));
}
