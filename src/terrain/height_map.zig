//! **A height map in memory** (docs/RENDERING.md → "Height maps"): the square
//! of 16-bit samples a `Terrain` stands on, and the lowest and highest sample
//! of every tile of it. Read-only once made, so the renderer, the physics, a
//! script and a worker thread all read the same one.
//!
//! The samples are kept whole, two bytes each (134 MB for the largest map,
//! 8193 x 8193): the ground under a body and `zigame.terrain.height` are
//! answered from them, at full detail and anywhere, whatever is drawn.
//!
//! **One surface.** Between four samples the ground is two triangles, split
//! from the corner nearest -X -Z to the one nearest +X +Z: Jolt's height field
//! splits its quads the same way, and so do the drawn tiles, so what is seen,
//! what is stood on and what a script is told are the same triangles.
//!
//! **Or a curve between the samples** (`Terrain.curve`): a coarse map, a sample
//! every few metres, stands in flat facets, and what was planted on a rounder
//! ground floats over them or is buried. With `pieces` 2 or 4 the map has that
//! many quads from one sample to the next, their corners on the curve through
//! the samples (Catmull-Rom, the one most terrain tools round by). They are
//! worked out from the samples whenever they are asked for and never kept, so
//! the map takes no more memory, and `side`, `at` and everything above them
//! count places on the finer grid.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Most samples a side: 8 km at a metre.
pub const max_side: u32 = 8193;
/// Most places a side, with those between the samples.
pub const max_places: u32 = (max_side - 1) * 2 + 1;
/// Most pieces from one sample to the next.
pub const most_pieces: u32 = 4;
/// Quads along a tile at its own detail.
pub const tile_quads: u32 = 64;
/// Most detail levels a map has: level 0 is every sample, each next one every
/// second sample of the last, up to the one tile that covers the map.
pub const max_levels: u32 = 9;

/// The lowest and highest sample of a tile.
pub const Range = struct {
    low: u16 = std.math.maxInt(u16),
    high: u16 = 0,

    pub fn with(self: Range, other: Range) Range {
        return .{ .low = @min(self.low, other.low), .high = @max(self.high, other.high) };
    }
};

/// The shape a `Terrain` gives its map: metres a side, and metres from a black
/// sample to a white one.
pub const Scale = struct {
    size: f32,
    height: f32,

    /// The numbers of a component, held to what the renderer and the physics
    /// can use (a script can write anything).
    pub fn of(size: f32, height: f32) Scale {
        return .{
            .size = if (std.math.isFinite(size)) std.math.clamp(size, 0.1, 1.0e6) else 64,
            .height = if (std.math.isFinite(height)) std.math.clamp(height, 0, 1.0e5) else 0,
        };
    }

    /// Metres between two neighbouring samples.
    pub fn step(self: Scale, map: *const HeightMap) f32 {
        return self.stepOf(map.quads());
    }

    /// The same of any map `quads` quads a side.
    pub fn stepOf(self: Scale, quads: u32) f32 {
        return self.size / @as(f32, @floatFromInt(quads));
    }

    /// Metres of one step of a sample.
    pub fn unit(self: Scale) f32 {
        return self.height / 65535.0;
    }
};

/// How many times its own size a terrain's transform makes it along x, y and z, held
/// to what the physics can use: what its ground and what grows on it are scaled by.
pub fn stretchOf(scale: [3]f32) [3]f32 {
    var stretch: [3]f32 = undefined;
    for (&stretch, scale) |*axis, lane| {
        const given = @abs(lane);
        axis.* = if (std.math.isFinite(given)) std.math.clamp(given, 1.0e-3, 1.0e4) else 1;
    }
    return stretch;
}

/// The pieces a map `side` samples across is given when `asked` for so many:
/// 1, 2 or 4, and no more than keep it within `max_places`.
pub fn piecesFor(side: u32, asked: u32) u32 {
    var pieces: u32 = if (asked >= 4) 4 else if (asked >= 2) 2 else 1;
    while (pieces > 1 and (side - 1) * pieces + 1 > max_places) pieces /= 2;
    return pieces;
}

/// What the samples before, at, after and two after weigh in the place `part`
/// of `pieces` on from a sample: the curve goes through every sample, and
/// leaves it the way its two neighbours lie.
fn weightsOf(part: u32, pieces: u32) [4]f32 {
    const t = @as(f32, @floatFromInt(part)) / @as(f32, @floatFromInt(pieces));
    return .{
        ((-0.5 * t + 1) * t - 0.5) * t,
        (1.5 * t - 2.5) * t * t + 1,
        ((-1.5 * t + 2) * t + 0.5) * t,
        (0.5 * t - 0.5) * t * t,
    };
}

fn blend(weights: [4]f32, values: [4]f32) f32 {
    return weights[0] * values[0] + weights[1] * values[1] + weights[2] * values[2] + weights[3] * values[3];
}

/// The hidden component the renderer finds a terrain's map by. The Session's
/// side table (`ops/height_terrain_ops.zig`) owns the map and keeps this right;
/// `id` is never the same for two maps of one Session.
pub const Handle = struct {
    map: *const HeightMap,
    id: u64,
};

pub const HeightMap = struct {
    allocator: Allocator,
    /// Places along each side: its samples, and the `pieces - 1` between two.
    side: u32,
    /// Quads from one sample to the next: 1, or 2 or 4 along the curve.
    pieces: u32 = 1,
    /// Samples along each side, 2 to `max_side`.
    given: u32,
    /// `given * given` heights, rows from -Z to +Z, each from -X to +X.
    samples: []u16,
    /// Detail levels, level 0 the finest.
    levels: u32,
    /// Every level's tiles, level 0 first, rows from -Z.
    ranges: []Range,
    /// Where each level's tiles start in `ranges`.
    starts: [max_levels]u32,

    /// Take `samples` (`side * side` of them, owned by the map from here on,
    /// freed with `allocator` even when this fails) and measure its tiles.
    pub fn init(allocator: Allocator, side: u32, samples: []u16) error{ OutOfMemory, BadSize }!HeightMap {
        return initCurved(allocator, side, samples, 1);
    }

    /// The same with the ground curving between the samples, in `pieces` quads
    /// from one to the next (`piecesFor`).
    pub fn initCurved(allocator: Allocator, side: u32, samples: []u16, pieces: u32) error{ OutOfMemory, BadSize }!HeightMap {
        errdefer allocator.free(samples);
        if (side < 2 or side > max_side) return error.BadSize;
        if (samples.len != @as(usize, side) * side) return error.BadSize;
        if (pieces != piecesFor(side, pieces)) return error.BadSize;
        var self = HeightMap{
            .allocator = allocator,
            .side = (side - 1) * pieces + 1,
            .pieces = pieces,
            .given = side,
            .samples = samples,
            .levels = 1,
            .ranges = &.{},
            .starts = @splat(0),
        };
        while (tile_quads << @intCast(self.levels - 1) < self.quads()) self.levels += 1;
        std.debug.assert(self.levels <= max_levels);
        var total: u32 = 0;
        for (0..self.levels) |level| {
            self.starts[level] = total;
            const across = self.tilesAcross(@intCast(level));
            total += across * across;
        }
        self.ranges = try allocator.alloc(Range, total);
        errdefer allocator.free(self.ranges);
        try self.measure();
        return self;
    }

    pub fn deinit(self: *HeightMap) void {
        self.allocator.free(self.samples);
        self.allocator.free(self.ranges);
        self.* = undefined;
    }

    /// Quads along each side.
    pub fn quads(self: *const HeightMap) u32 {
        return self.side - 1;
    }

    /// Bytes it holds.
    pub fn byteCount(self: *const HeightMap) u64 {
        return std.mem.sliceAsBytes(self.samples).len + std.mem.sliceAsBytes(self.ranges).len;
    }

    /// The ground at a column (from -X) and a row (from -Z), to a whole step
    /// of a sample.
    pub fn at(self: *const HeightMap, column: u32, row: u32) u16 {
        if (self.pieces == 1) return self.samples[@as(usize, row) * self.given + column];
        return @round(self.exact(column, row));
    }

    /// The same as the curve has it, in steps of a sample: between two samples
    /// it is no whole number of them.
    pub fn exact(self: *const HeightMap, column: u32, row: u32) f32 {
        if (self.pieces == 1) return @floatFromInt(self.samples[@as(usize, row) * self.given + column]);
        const down = weightsOf(row % self.pieces, self.pieces);
        const rows = self.rowsAround(row);
        var values: [4]f32 = undefined;
        for (&values, 0..) |*value, index| value.* = blendDown(down, rows, self.held(column / self.pieces, index));
        return std.math.clamp(blend(weightsOf(column % self.pieces, self.pieces), values), 0, 65535);
    }

    /// A whole row of `exact`, for whoever reads every place of the map. `out`
    /// is `side` long.
    pub fn line(self: *const HeightMap, row: u32, out: []f32) void {
        std.debug.assert(out.len == self.side);
        if (self.pieces == 1) {
            for (out, self.samples[@as(usize, row) * self.given ..][0..self.given]) |*value, sample| value.* = @floatFromInt(sample);
            return;
        }
        const down = weightsOf(row % self.pieces, self.pieces);
        const rows = self.rowsAround(row);
        var along: [most_pieces][4]f32 = undefined;
        for (along[0..self.pieces], 0..) |*weights, part| weights.* = weightsOf(@intCast(part), self.pieces);
        var values: [4]f32 = undefined;
        for (&values, 0..) |*value, index| value.* = blendDown(down, rows, self.held(0, index));
        for (0..self.given - 1) |sample| {
            for (along[0..self.pieces], out[sample * self.pieces ..][0..self.pieces]) |weights, *value| value.* = std.math.clamp(blend(weights, values), 0, 65535);
            values = .{ values[1], values[2], values[3], blendDown(down, rows, self.held(@intCast(sample + 1), 3)) };
        }
        out[self.side - 1] = std.math.clamp(blend(along[0], values), 0, 65535);
    }

    /// The four rows of samples a row of places lies between, held to the map.
    fn rowsAround(self: *const HeightMap, row: u32) [4][*]const u16 {
        var rows: [4][*]const u16 = undefined;
        for (&rows, 0..) |*samples, index| samples.* = self.samples[@as(usize, self.held(row / self.pieces, index)) * self.given ..].ptr;
        return rows;
    }

    /// The sample `index - 1` after one, held to the map.
    fn held(self: *const HeightMap, sample: u32, index: usize) u32 {
        return @min(@max(sample + @as(u32, @intCast(index)), 1) - 1, self.given - 1);
    }

    fn blendDown(down: [4]f32, rows: [4][*]const u16, column: u32) f32 {
        return blend(down, .{ @floatFromInt(rows[0][column]), @floatFromInt(rows[1][column]), @floatFromInt(rows[2][column]), @floatFromInt(rows[3][column]) });
    }

    /// Tiles along each side at `level`.
    pub fn tilesAcross(self: *const HeightMap, level: u32) u32 {
        const span = tile_quads << @intCast(level);
        return (self.quads() + span - 1) / span;
    }

    /// The lowest and highest sample of a tile, its border included.
    pub fn range(self: *const HeightMap, level: u32, column: u32, row: u32) Range {
        return self.ranges[self.starts[level] + row * self.tilesAcross(level) + column];
    }

    fn measure(self: *HeightMap) error{OutOfMemory}!void {
        const heights = try self.allocator.alloc(f32, self.side);
        defer self.allocator.free(heights);
        const wide_tiles = self.tilesAcross(0);
        @memset(self.ranges[0 .. wide_tiles * wide_tiles], .{});
        for (0..self.side) |z| {
            self.line(@intCast(z), heights);
            // A row on the line between two tiles is both's.
            const first_row = if (z > 0 and z % tile_quads == 0) z / tile_quads - 1 else z / tile_quads;
            for (0..wide_tiles) |column| {
                const first_x = column * tile_quads;
                var low = heights[first_x];
                var high = low;
                for (heights[first_x .. @min(first_x + tile_quads, self.quads()) + 1]) |value| {
                    low = @min(low, value);
                    high = @max(high, value);
                }
                const found = Range{ .low = @floor(low), .high = @ceil(high) };
                for (first_row..@min(z / tile_quads, wide_tiles - 1) + 1) |row| {
                    const range_of = &self.ranges[row * wide_tiles + column];
                    range_of.* = range_of.with(found);
                }
            }
        }
        for (1..self.levels) |level| {
            const wide = self.tilesAcross(@intCast(level));
            const finer = self.tilesAcross(@intCast(level - 1));
            for (0..wide) |row| for (0..wide) |column| {
                var found: Range = .{};
                for (0..2) |down| for (0..2) |right| {
                    const x: u32 = @intCast(column * 2 + right);
                    const z: u32 = @intCast(row * 2 + down);
                    if (x < finer and z < finer) found = found.with(self.range(@intCast(level - 1), x, z));
                };
                self.ranges[self.starts[level] + row * wide + column] = found;
            };
        }
    }

    /// The ground's height at a point of the terrain's own space (metres from
    /// its centre, before `Transform`), or null off its square: on the triangle
    /// a body stands on.
    pub fn heightAt(self: *const HeightMap, scale: Scale, x: f32, z: f32) ?f32 {
        const half = scale.size * 0.5;
        if (!(x >= -half and x <= half and z >= -half and z <= half)) return null;
        const last: f32 = @floatFromInt(self.quads());
        const along_x = std.math.clamp((x + half) / scale.size * last, 0, last);
        const along_z = std.math.clamp((z + half) / scale.size * last, 0, last);
        const column: u32 = @min(@as(u32, @trunc(along_x)), self.quads() - 1);
        const row: u32 = @min(@as(u32, @trunc(along_z)), self.quads() - 1);
        const part_x = along_x - @as(f32, @floatFromInt(column));
        const part_z = along_z - @as(f32, @floatFromInt(row));
        const near = self.exact(column, row);
        const far = self.exact(column + 1, row + 1);
        const value = if (part_z >= part_x) blk: {
            const below = self.exact(column, row + 1);
            break :blk near + part_z * (below - near) + part_x * (far - below);
        } else blk: {
            const right = self.exact(column + 1, row);
            break :blk near + part_x * (right - near) + part_z * (far - right);
        };
        return value * scale.unit();
    }

    /// The ground's unit normal there, from its slope over a sample each way
    /// (what it is lit by up close), or null off the square.
    pub fn normalAt(self: *const HeightMap, scale: Scale, x: f32, z: f32) ?[3]f32 {
        const half = scale.size * 0.5;
        if (!(x >= -half and x <= half and z >= -half and z <= half)) return null;
        const reach = scale.step(self);
        const left = @max(x - reach, -half);
        const right = @min(x + reach, half);
        const back = @max(z - reach, -half);
        const front = @min(z + reach, half);
        const slope_x = ((self.heightAt(scale, right, z) orelse return null) - (self.heightAt(scale, left, z) orelse return null)) / (right - left);
        const slope_z = ((self.heightAt(scale, x, front) orelse return null) - (self.heightAt(scale, x, back) orelse return null)) / (front - back);
        const length = @sqrt(slope_x * slope_x + slope_z * slope_z + 1);
        return .{ -slope_x / length, 1 / length, -slope_z / length };
    }
};

test {
    _ = @import("height_map_tests.zig");
}
