//! **A window in a height map** (docs/PROCGEN.md → "A volume set into a height
//! map"): the square of a landscape that a `TerrainVolume` with `cuts_terrain`
//! is the ground of. The map is left open there (`terrain/opening.zig`), and the
//! volume's ground in its place is the map's own, sample for sample, until
//! something is dug, filled or carved.
//!
//! **One lattice for both.** The finest cells are a sample's step or a half, a
//! quarter … a sixteenth of it, and the chunks are cut so that a whole number of
//! them fills the window. So every sample is a corner of the lattice, a face of
//! the window is a face of chunks, and what crosses it is the line between the
//! map's samples, which `chunk_join.zig` ends the volume's ground on.
//!
//! **Nothing changes at its faces.** What is dug and carved fades out over the
//! last sample before one (`openness`): a hole beside the edge of the window has
//! a wall there, and the map past it keeps its ground.
//!
//! It holds a copy of the samples it covers, so a chunk built on another thread
//! never reads a map that is being read again, and its `digest` is all that is
//! known of it: the same on every machine.
const std = @import("std");
const height_map = @import("../terrain/height_map.zig");
const field_mod = @import("field.zig");
const chunk_world = @import("chunk_world.zig");

const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const ChunkKey = chunk_world.ChunkKey;
pub const Opening = @import("../terrain/opening.zig").Opening;

/// The biome of ground nothing has changed: the landscape's own, drawn as the
/// landscape is. No graph has that many biomes.
pub const map_biome: u8 = 255;
/// Most quads the volume's edge goes on under the map around it, so that no eye
/// finds a gap between two outlines of one line (`chunk_join.zig`).
pub const most_lip: u32 = 16;
/// Samples kept around the window: the lip's, and one more for their light.
const kept_around: u32 = most_lip + 1;
/// The finest a sample's step is cut: sixteen cells.
const most_split: u5 = 4;

/// Where a window is in its map and how fine it is asked for. Lengths are metres
/// of the volume's own space.
pub const Place = struct {
    /// Which map, as its owner numbers them.
    map: u64 = 0,
    opening: Opening,
    /// Where the map's first sample stands, along X and Z.
    corner: [2]f32,
    /// Between two samples.
    step: f32,
    /// One step of a sample's height, and where a sample of 0 stands.
    unit: f32,
    lift: f32,
    /// The box's height: how far below and above the volume's middle it can be
    /// dug and filled.
    height: f32,
    /// The cells along a chunk and the finest cell the volume asks for.
    resolution: u32,
    cell: f32,

    /// Whether a window made for one is good for the other: the same but for what
    /// rounding does to two places that move together, as when a floating origin
    /// takes both along.
    pub fn same(self: Place, other: Place) bool {
        const near = 1e-3;
        return self.map == other.map and std.meta.eql(self.opening, other.opening) and self.resolution == other.resolution and
            self.height == other.height and self.cell == other.cell and
            @abs(self.corner[0] - other.corner[0]) < near and @abs(self.corner[1] - other.corner[1]) < near and @abs(self.lift - other.lift) < near and
            @abs(self.step - other.step) * @as(f32, @floatFromInt(self.opening.quads)) < near and @abs(self.unit - other.unit) * 65535 < near;
    }
};

/// The lowest and the highest ground of a square of it.
pub const Range = struct { low: f32, high: f32 };

pub const Window = struct {
    allocator: Allocator,
    /// What it was made for.
    place: Place,
    opening: Opening,
    /// Quads along the whole map: what its UVs count.
    map_quads: u32,
    step: f32,
    unit: f32,
    lift: f32,
    /// The samples it covers and those `before` and after it, `kept` a row and
    /// rows of them.
    samples: []u16,
    before: [2]u32,
    kept: [2]u32,

    // The lattice.
    /// The octree's low corner: over it, the window's own.
    base: [3]f32,
    /// A sample's step is `1 << split` finest cells.
    split: u5,
    cell: f32,
    resolution: u32,
    /// Octree levels from the finest chunk up to one as wide as the window, and
    /// up to the root, which is wider when the ground is taller than that.
    across: u8,
    detail: u8,
    /// Where the octree ends above.
    top: f32,

    /// The ground under every node as wide as the window or less, a cell around
    /// it included: level 0 first, rows from -Z.
    ranges: []Range,
    starts: [chunk_world.max_levels]u32,
    whole: Range,
    /// All of it as a number.
    digest: u64,
    /// The instances it is the window of: one made anew takes it over from the one before,
    /// which a save of a match may keep.
    holders: u32 = 1,

    pub fn create(allocator: Allocator, map: *const HeightMap, place: Place) error{OutOfMemory}!*Window {
        const opening = place.opening;
        std.debug.assert(opening.quads >= 1 and opening.column + opening.quads <= map.quads() and opening.row + opening.quads <= map.quads());
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);
        const before = [2]u32{ @min(kept_around, opening.column), @min(kept_around, opening.row) };
        const kept = [2]u32{
            before[0] + opening.quads + 1 + @min(kept_around, map.quads() - opening.column - opening.quads),
            before[1] + opening.quads + 1 + @min(kept_around, map.quads() - opening.row - opening.quads),
        };
        const samples = try allocator.alloc(u16, @as(usize, kept[0]) * kept[1]);
        errdefer allocator.free(samples);
        for (0..kept[1]) |row| {
            const from = opening.row - before[1] + @as(u32, @intCast(row));
            for (samples[row * kept[0] ..][0..kept[0]], opening.column - before[0]..) |*sample, column| sample.* = map.at(@intCast(column), from);
        }
        self.* = .{
            .allocator = allocator,
            .place = place,
            .opening = opening,
            .map_quads = map.quads(),
            .step = place.step,
            .unit = place.unit,
            .lift = place.lift,
            .samples = samples,
            .before = before,
            .kept = kept,
            .base = .{ place.corner[0] + @as(f32, @floatFromInt(opening.column)) * place.step, 0, place.corner[1] + @as(f32, @floatFromInt(opening.row)) * place.step },
            .split = 0,
            .cell = place.step,
            .resolution = 16,
            .across = 0,
            .detail = 0,
            .top = 0,
            .ranges = &.{},
            .starts = @splat(0),
            .whole = undefined,
            .digest = 0,
        };
        self.whole = self.rangeBetween(.{ 0, 0 }, .{ opening.quads, opening.quads });
        self.cut();
        try self.measure();
        self.digest = self.hash();
        return self;
    }

    pub fn hold(self: *Window) *Window {
        self.holders += 1;
        return self;
    }

    /// One less has it, and with the last one it goes.
    pub fn destroy(self: *Window) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        const allocator = self.allocator;
        allocator.free(self.samples);
        allocator.free(self.ranges);
        allocator.destroy(self);
    }

    // ─── The lattice ───────────────────────────────────────────────────

    /// Choose the cells and the chunks: as near to what is asked as whole chunks
    /// in the window allow, under an octree tall enough for the ground, the box
    /// and what fades out below and above.
    fn cut(self: *Window) void {
        const request = self.place;
        const asked = if (request.cell > 0) request.cell else request.step;
        // The halvings that come nearest, counted: a logarithm is another in its last
        // bit on another machine.
        var left = std.math.clamp(request.step / asked, 1, 16);
        self.split = 0;
        while (left * left > 2 and self.split < most_split) : (left *= 0.5) self.split += 1;
        const wide = @as(f32, @floatFromInt(self.opening.quads)) * request.step;
        while (true) {
            const cells = self.opening.quads << self.split;
            self.cell = request.step / @as(f32, @floatFromInt(@as(u32, 1) << self.split));
            self.resolution = resolutionFor(cells, request.resolution);
            self.across = @intCast(std.math.log2_int(u32, cells / self.resolution));
            const chunk = self.cell * @as(f32, @floatFromInt(self.resolution));
            const fade = request.step + 2 * self.cell;
            const half = @max(request.height, 0) * 0.5;
            const low = @floor((@min(self.whole.low, -half) - fade) / chunk) * chunk;
            const high = @max(self.whole.high, half) + fade;
            var over: u8 = 0;
            while (wide * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(over))) < high - low and over < field_mod.max_detail) over += 1;
            if (self.across + over > field_mod.max_detail) {
                // Coarser cells before less height.
                if (self.split > 0) {
                    self.split -= 1;
                    continue;
                }
                over = field_mod.max_detail - @min(self.across, field_mod.max_detail);
            }
            self.detail = self.across + over;
            self.base[1] = low;
            self.top = low + wide * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(over)));
            return;
        }
    }

    /// Cells along a chunk: `cells` halved until 8 to 32 of them are left, and of
    /// those the nearest to `asked`.
    fn resolutionFor(cells: u32, asked: u32) u32 {
        var found = cells >> @intCast(@ctz(cells));
        while (found < 8) found *= 2;
        while (found * 2 <= 32 and found * 2 <= cells) {
            const deep = cells / found > @as(u32, 1) << field_mod.max_detail;
            if (!deep and found * found * 2 > asked * asked) break;
            found *= 2;
        }
        return found;
    }

    /// The side of the octree's root.
    pub fn rootSize(self: *const Window) f32 {
        return self.top - self.base[1];
    }

    /// Chunks along the window at `level`; one, when they are wider than it.
    pub fn columns(self: *const Window, level: u8) u32 {
        return if (level >= self.across) 1 else @as(u32, 1) << @intCast(self.across - level);
    }

    /// Whether the node at `key` is beside the window.
    pub fn outside(self: *const Window, key: ChunkKey) bool {
        const last = self.columns(key.level);
        return key.x >= last or key.z >= last;
    }

    /// Whether the node at `key`, in the window, is against a side of it.
    pub fn atFace(self: *const Window, key: ChunkKey) bool {
        const last = self.columns(key.level) - 1;
        return key.x == 0 or key.z == 0 or key.x == last or key.z == last;
    }

    /// The ground under the node at `key`, a cell of its level around it
    /// included.
    pub fn rangeOf(self: *const Window, key: ChunkKey) Range {
        if (key.level >= self.across) return self.whole;
        return self.ranges[self.starts[key.level] + key.z * self.columns(key.level) + key.x];
    }

    fn measure(self: *Window) error{OutOfMemory}!void {
        var total: u32 = 0;
        for (0..self.across) |level| {
            self.starts[level] = total;
            const last = self.columns(@intCast(level));
            total += last * last;
        }
        self.ranges = try self.allocator.alloc(Range, total);
        for (0..self.across) |level| {
            const last = self.columns(@intCast(level));
            for (0..last) |row| for (0..last) |column| {
                const across = self.samplesUnder(@intCast(level), @intCast(column));
                const down = self.samplesUnder(@intCast(level), @intCast(row));
                self.ranges[self.starts[level] + row * last + column] = self.rangeBetween(.{ across[0], down[0] }, .{ across[1], down[1] });
            };
        }
    }

    /// The first and last sample along an axis that say how high the ground of a
    /// node is, a cell around it included.
    fn samplesUnder(self: *const Window, level: u8, place: u32) [2]u32 {
        const cells = self.resolution << @intCast(level);
        const around = @as(u32, 1) << @intCast(level);
        const from = (place * cells -| around) >> self.split;
        const to = ((place + 1) * cells + around + (@as(u32, 1) << self.split) - 1) >> self.split;
        return .{ from, @min(to, self.opening.quads) };
    }

    fn rangeBetween(self: *const Window, from: [2]u32, to: [2]u32) Range {
        var low: u16 = std.math.maxInt(u16);
        var high: u16 = 0;
        for (from[1]..to[1] + 1) |row| {
            const line = self.samples[(self.before[1] + row) * self.kept[0] + self.before[0] + from[0] ..][0 .. to[0] - from[0] + 1];
            for (line) |sample| {
                low = @min(low, sample);
                high = @max(high, sample);
            }
        }
        return .{ .low = self.metres(low), .high = self.metres(high) };
    }

    fn hash(self: *const Window) u64 {
        var hasher: std.hash.Wyhash = .init(0x817D_0817);
        hasher.update(std.mem.asBytes(&[_]u32{ self.opening.column, self.opening.row, self.opening.quads, self.map_quads, self.before[0], self.before[1], self.kept[0], self.kept[1], self.split, self.resolution, self.across, self.detail }));
        hasher.update(std.mem.asBytes(&[_]f32{ self.step, self.unit, self.lift, self.cell, self.base[0], self.base[1], self.base[2], self.top }));
        hasher.update(std.mem.sliceAsBytes(self.samples));
        return hasher.final() | 1;
    }

    // ─── The ground ────────────────────────────────────────────────────

    fn metres(self: *const Window, sample: u16) f32 {
        return @as(f32, @floatFromInt(sample)) * self.unit + self.lift;
    }

    /// The height of a sample, counted from the window's first; those kept around
    /// it are before 0 and past `opening.quads`, and further ones the last kept.
    pub fn sampleHeight(self: *const Window, column: i32, row: i32) f32 {
        return self.metres(self.keptAt(self.held(0, column), self.held(1, row)));
    }

    fn held(self: *const Window, axis: usize, at: i32) u32 {
        return @intCast(std.math.clamp(at + @as(i32, @intCast(self.before[axis])), 0, @as(i32, @intCast(self.kept[axis])) - 1));
    }

    fn keptAt(self: *const Window, column: u32, row: u32) u16 {
        return self.samples[@as(usize, row) * self.kept[0] + column];
    }

    /// How far the map goes on past a face of the window, `most_lip` quads at the
    /// most: along X or Z (0 or 1), past the last sample or before the first.
    pub fn quadsPast(self: *const Window, axis: usize, last: bool) u32 {
        const there = if (last) self.kept[axis] - self.before[axis] - self.opening.quads - 1 else self.before[axis];
        return @min(there, most_lip);
    }

    /// Which quad a point is over, among the kept, and where in it.
    const Spot = struct { column: u32, row: u32, along: f32, down: f32 };

    fn spotOf(self: *const Window, x: f32, z: f32) Spot {
        const across = std.math.clamp((x - self.base[0]) / self.step + @as(f32, @floatFromInt(self.before[0])), 0, @as(f32, @floatFromInt(self.kept[0] - 1)));
        const deep = std.math.clamp((z - self.base[2]) / self.step + @as(f32, @floatFromInt(self.before[1])), 0, @as(f32, @floatFromInt(self.kept[1] - 1)));
        const column = @min(@as(u32, @trunc(across)), self.kept[0] - 2);
        const row = @min(@as(u32, @trunc(deep)), self.kept[1] - 2);
        return .{ .column = column, .row = row, .along = across - @as(f32, @floatFromInt(column)), .down = deep - @as(f32, @floatFromInt(row)) };
    }

    /// The ground's height at a point: on the triangle the map has there
    /// (`HeightMap.heightAt`).
    pub fn heightAt(self: *const Window, x: f32, z: f32) f32 {
        const spot = self.spotOf(x, z);
        const near: f32 = @floatFromInt(self.keptAt(spot.column, spot.row));
        const far: f32 = @floatFromInt(self.keptAt(spot.column + 1, spot.row + 1));
        const value = if (spot.down >= spot.along) blk: {
            const below: f32 = @floatFromInt(self.keptAt(spot.column, spot.row + 1));
            break :blk near + spot.down * (below - near) + spot.along * (far - below);
        } else blk: {
            const right: f32 = @floatFromInt(self.keptAt(spot.column + 1, spot.row));
            break :blk near + spot.along * (right - near) + spot.down * (far - right);
        };
        return value * self.unit + self.lift;
    }

    /// What the map's drawn ground is lit by at a point: the normals at the
    /// corners of its triangle, blended (`height_terrain.wgsl`).
    pub fn normalAt(self: *const Window, x: f32, z: f32) [3]f32 {
        const spot = self.spotOf(x, z);
        const near = self.normalOf(spot.column, spot.row);
        const far = self.normalOf(spot.column + 1, spot.row + 1);
        const upper = spot.down >= spot.along;
        const side = if (upper) self.normalOf(spot.column, spot.row + 1) else self.normalOf(spot.column + 1, spot.row);
        const more = @max(spot.down, spot.along);
        const less = @min(spot.down, spot.along);
        var normal: [3]f32 = undefined;
        for (&normal, near, far, side) |*lane, first, last, between| lane.* = first * (1 - more) + between * (more - less) + last * less;
        return unitOf(normal);
    }

    /// The light of a sample, counted from the window's first.
    pub fn sampleNormal(self: *const Window, column: i32, row: i32) [3]f32 {
        return self.normalOf(self.held(0, column), self.held(1, row));
    }

    fn normalOf(self: *const Window, column: u32, row: u32) [3]f32 {
        const left = column -| 1;
        const right = @min(column + 1, self.kept[0] - 1);
        const back = row -| 1;
        const front = @min(row + 1, self.kept[1] - 1);
        const wide = @as(f32, @floatFromInt(right - left)) * self.step;
        const deep = @as(f32, @floatFromInt(front - back)) * self.step;
        return unitOf(.{
            (self.metres(self.keptAt(left, row)) - self.metres(self.keptAt(right, row))) / wide,
            1,
            (self.metres(self.keptAt(column, back)) - self.metres(self.keptAt(column, front))) / deep,
        });
    }

    fn unitOf(normal: [3]f32) [3]f32 {
        const long = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        return .{ normal[0] / long, normal[1] / long, normal[2] / long };
    }

    /// Where a point is on the map's pictures.
    pub fn uvOf(self: *const Window, x: f32, z: f32) [2]f32 {
        const wide: f32 = @floatFromInt(self.map_quads);
        return .{
            (@as(f32, @floatFromInt(self.opening.column)) + (x - self.base[0]) / self.step) / wide,
            (@as(f32, @floatFromInt(self.opening.row)) + (z - self.base[2]) / self.step) / wide,
        };
    }

    /// The point at a place of the map's pictures: `uvOf` the other way.
    pub fn placeOf(self: *const Window, uv: [2]f32) [2]f32 {
        const wide: f32 = @floatFromInt(self.map_quads);
        return .{
            self.base[0] + (uv[0] * wide - @as(f32, @floatFromInt(self.opening.column))) * self.step,
            self.base[2] + (uv[1] * wide - @as(f32, @floatFromInt(self.opening.row))) * self.step,
        };
    }

    /// Whether a point is over or under the window, its edge included.
    pub fn covers(self: *const Window, x: f32, z: f32) bool {
        const wide = @as(f32, @floatFromInt(self.opening.quads)) * self.step;
        return x >= self.base[0] and x <= self.base[0] + wide and z >= self.base[2] and z <= self.base[2] + wide;
    }

    /// **How much of what is dug, filled and carved counts at a point**: none
    /// from a face of the window to a sample's step in, all of it two finest
    /// cells further. The corners of the lattice on a face, at any level, are the
    /// map's ground and nothing else.
    pub fn openness(self: *const Window, p: [3]f32) f32 {
        const wide = @as(f32, @floatFromInt(self.opening.quads)) * self.step;
        const across = @min(p[0] - self.base[0], self.base[0] + wide - p[0]);
        const down = @min(p[2] - self.base[2], self.base[2] + wide - p[2]);
        const up = @min(p[1] - self.base[1], self.top - p[1]);
        return std.math.clamp((@min(across, @min(down, up)) - self.step) / (2 * self.cell), 0, 1);
    }
};

test {
    _ = @import("terrain_window_tests.zig");
}
