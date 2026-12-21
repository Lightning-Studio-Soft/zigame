//! **Which tiles of a height map are drawn, and how one level becomes the
//! next** (docs/RENDERING.md → "Height maps"). Only arithmetic: the renderer
//! (`gpu/height_terrain.zig`) and the tests ask the same functions, and
//! `shaders/height_terrain.wgsl` repeats `morph` and `vertex` on the GPU.
//!
//! A tile is 64 x 64 quads at every level; a level's quads are twice as wide as
//! the last one's. Level L is drawn within `reach[L]` of the eye, each reach at
//! least twice the last. Towards the end of its reach a tile **morphs**: every
//! second vertex slides along an edge of the mesh onto the vertex before it,
//! until the tile IS the coarser level's mesh, vertex for vertex. So a level
//! gives way to the next with nothing to see.
//!
//! **No cracks, by construction.** How far a vertex has morphed depends only on
//! where it stands, so two tiles of one level agree along their edge. Where
//! level L meets L + 1, the vertices are at or past `reach[L]`, so L's are fully
//! morphed; and they are nearer than `reach[L] + diagonal`, which `settle` keeps
//! at or under where L + 1 starts to morph. Both sides are then the same points,
//! bit for bit: `height_tiles_tests.zig` matches every border edge. `settle`
//! keeps the rule whatever is loaded: a tile that is not there yet shortens the
//! reach of its whole level to short of it, and the coarser level stands in.
//!
//! **Distance is measured over the map**, not through the air: across, and up by
//! one number for the whole frame (`above`), so that a tile's farthest corner is
//! never more than its diagonal past its nearest, however steep the ground.
const std = @import("std");
const height_map = @import("height_map.zig");

const HeightMap = height_map.HeightMap;
const tile_quads = height_map.tile_quads;
const max_levels = height_map.max_levels;

/// Vertices along a tile.
pub const tile_vertices: u32 = tile_quads + 1;
/// A level's reach in quads of its own: past it a quad of 1 m is about five
/// pixels wide on a 1080p screen. The least that leaves room for a tile between
/// one level's end and the next one's morph (see `settle`).
pub const reach_quads: f32 = 192;
/// Where in its reach a tile starts to morph, and where it is done.
pub const morph_start: f32 = 0.75;
pub const morph_end: f32 = 0.98;
/// Tiles are asked for this much past their level's reach, so a moving eye
/// finds them there.
pub const ask_ahead: f32 = 1.15;
/// A level's reach grows back over this many frames after it was cut short.
pub const grow_frames: f32 = 24;
/// How fast a high place stops counting with distance (`Eye.over`).
const above_slope: f32 = 0.5;

/// One tile of one level.
pub const Key = packed struct(u32) {
    level: u8,
    column: u8,
    row: u8,
    unused: u8 = 0,

    pub fn of(level: u32, column: u32, row: u32) Key {
        return .{ .level = @intCast(level), .column = @intCast(column), .row = @intCast(row) };
    }
};

/// Every quadrant of a tile.
pub const whole: u4 = 0b1111;

/// A tile to draw: the quadrants (bit 0: -X -Z, 1: +X -Z, 2: -X +Z, 3: +X +Z)
/// no finer tile stands in.
pub const Pick = struct { key: Key, quadrants: u4 };

/// The eye over the map, in metres of the world: `x` and `z` from the map's
/// -X -Z corner, `above` its height over everything near enough to matter.
pub const Eye = struct {
    x: f32,
    z: f32,
    above: f32,

    /// `local` is the eye in the terrain's own space (before `Transform`),
    /// `stretch` the size of one of its metres in the world, per axis.
    ///
    /// The height is over the ground within reach: a summit counts in full
    /// beside the eye and less the farther it is, and the answer never jumps as
    /// the eye moves (a jump would show in every morphing tile at once).
    pub fn over(map: *const HeightMap, scale: height_map.Scale, stretch: [3]f32, local: [3]f32) Eye {
        var eye = Eye{
            .x = (local[0] + scale.size * 0.5) * stretch[0],
            .z = (local[2] + scale.size * 0.5) * stretch[2],
            .above = 0,
        };
        const grid = Grid.of(map, scale, stretch);
        const unit = scale.unit() * stretch[1];
        var lowest = std.math.inf(f32);
        eye.lowerOver(map, grid, unit, local[1] * stretch[1], map.levels - 1, 0, 0, &lowest);
        eye.above = @max(lowest, 0);
        return eye;
    }

    /// The least of `height over a tile's summit + above_slope * distance`.
    fn lowerOver(self: *const Eye, map: *const HeightMap, grid: Grid, unit: f32, height: f32, level: u32, column: u32, row: u32, lowest: *f32) void {
        const flat = Eye{ .x = self.x, .z = self.z, .above = 0 };
        const summit = @as(f32, @floatFromInt(map.range(level, column, row).high)) * unit;
        const here = height - summit + above_slope * grid.distance(flat, .of(level, column, row));
        // A tile's answer is never under its parent's: nothing in it can win.
        if (!(here < lowest.*)) return;
        if (level == 0) {
            lowest.* = here;
            return;
        }
        const across = map.tilesAcross(level - 1);
        for (0..2) |down| for (0..2) |right| {
            const child_column: u32 = @intCast(column * 2 + right);
            const child_row: u32 = @intCast(row * 2 + down);
            if (child_column < across and child_row < across) self.lowerOver(map, grid, unit, height, level - 1, child_column, child_row, lowest);
        };
    }
};

/// Where the samples stand in the world: metres between them, each way.
pub const Grid = struct {
    step_x: f32,
    step_z: f32,
    /// The last sample's column and row.
    last: u32,

    pub fn of(map: *const HeightMap, scale: height_map.Scale, stretch: [3]f32) Grid {
        const step = scale.step(map);
        return .{ .step_x = step * stretch[0], .step_z = step * stretch[2], .last = map.quads() };
    }

    /// Across a tile of `level`, corner to corner.
    pub fn diagonal(self: Grid, level: u32) f32 {
        const span: f32 = @floatFromInt(tile_quads << @intCast(level));
        return span * @sqrt(self.step_x * self.step_x + self.step_z * self.step_z);
    }

    /// The least distance from the eye to a tile.
    pub fn distance(self: Grid, eye: Eye, key: Key) f32 {
        const box = self.rectangle(key);
        const off_x = @max(@max(box[0] - eye.x, eye.x - box[2]), 0);
        const off_z = @max(@max(box[1] - eye.z, eye.z - box[3]), 0);
        return @sqrt(off_x * off_x + off_z * off_z + eye.above * eye.above);
    }

    /// The greatest.
    pub fn farthest(self: Grid, eye: Eye, key: Key) f32 {
        const box = self.rectangle(key);
        const off_x = @max(@abs(box[0] - eye.x), @abs(eye.x - box[2]));
        const off_z = @max(@abs(box[1] - eye.z), @abs(eye.z - box[3]));
        return @sqrt(off_x * off_x + off_z * off_z + eye.above * eye.above);
    }

    fn rectangle(self: Grid, key: Key) [4]f32 {
        const span = tile_quads << @intCast(key.level);
        return .{
            @as(f32, @floatFromInt(@min(key.column * span, self.last))) * self.step_x,
            @as(f32, @floatFromInt(@min(key.row * span, self.last))) * self.step_z,
            @as(f32, @floatFromInt(@min((key.column + @as(u32, 1)) * span, self.last))) * self.step_x,
            @as(f32, @floatFromInt(@min((key.row + @as(u32, 1)) * span, self.last))) * self.step_z,
        };
    }
};

/// How far each level is drawn this frame. The last level has no end.
pub const Reach = struct {
    levels: u32,
    ends: [max_levels]f32,

    /// Where every level would like to end: `detail` 1 is `reach_quads`.
    pub fn wanted(map: *const HeightMap, grid: Grid, detail: f32) Reach {
        var reach = Reach{ .levels = map.levels, .ends = @splat(0) };
        const step = @max(grid.step_x, grid.step_z);
        for (0..map.levels) |level| {
            reach.ends[level] = reach_quads * @max(detail, 1) * step * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(level)));
        }
        reach.ends[map.levels - 1] = std.math.inf(f32);
        return reach;
    }

    /// **The reach this frame can draw without a crack**: never past a tile that
    /// is not there (`missing`, the nearest per level), never so far that a tile
    /// of one level touches ground the next has begun to morph, and growing back
    /// slowly from `before` (null: at once).
    pub fn settle(want: Reach, grid: Grid, missing: [max_levels]f32, before: ?Reach) Reach {
        var reach = want;
        var level = want.levels - 1;
        while (level > 0) {
            level -= 1;
            var end = @min(want.ends[level], missing[level]);
            if (before) |last| if (last.levels == want.levels) {
                end = @min(end, last.ends[level] + want.ends[level] / grow_frames);
            };
            end = @min(end, morph_start * reach.ends[level + 1] - grid.diagonal(level));
            reach.ends[level] = @max(end, 0);
        }
        return reach;
    }

    /// Where a level's morph starts, and what a metre past it is worth.
    pub fn morph(self: *const Reach, level: u32) [2]f32 {
        const end = self.ends[level];
        if (!std.math.isFinite(end)) return .{ 1.0e30, 0 };
        if (end <= 0) return .{ 0, 1.0e30 };
        return .{ end * morph_start, 1 / (end * (morph_end - morph_start)) };
    }
};

/// Every tile within `reach` grown by `ahead`, nearest level last: what should
/// be loaded. A tile's parent always comes before it.
pub fn within(allocator: std.mem.Allocator, map: *const HeightMap, grid: Grid, eye: Eye, reach: *const Reach, ahead: f32, out: *std.ArrayList(Key)) error{OutOfMemory}!void {
    try out.append(allocator, .of(map.levels - 1, 0, 0));
    var level = map.levels - 1;
    var first: usize = 0;
    while (level > 0) {
        level -= 1;
        const last = out.items.len;
        const end = reach.ends[level] * ahead;
        const across = map.tilesAcross(level);
        for (first..last) |index| {
            const parent = out.items[index];
            for (0..2) |down| for (0..2) |right| {
                const column = parent.column * @as(u32, 2) + @as(u32, @intCast(right));
                const row = parent.row * @as(u32, 2) + @as(u32, @intCast(down));
                if (column >= across or row >= across) continue;
                const child = Key.of(level, column, row);
                if (grid.distance(eye, child) < end) try out.append(allocator, child);
            };
        }
        first = last;
    }
}

/// The tiles to draw: each piece of the map once, at the finest level that
/// reaches it.
pub fn pick(allocator: std.mem.Allocator, map: *const HeightMap, grid: Grid, eye: Eye, reach: *const Reach, out: *std.ArrayList(Pick)) error{OutOfMemory}!void {
    try pickUnder(allocator, map, grid, eye, reach, .of(map.levels - 1, 0, 0), out);
}

fn pickUnder(allocator: std.mem.Allocator, map: *const HeightMap, grid: Grid, eye: Eye, reach: *const Reach, key: Key, out: *std.ArrayList(Pick)) error{OutOfMemory}!void {
    var quadrants: u4 = 0;
    if (key.level == 0) {
        quadrants = whole;
    } else {
        const level = key.level - 1;
        const across = map.tilesAcross(level);
        for (0..4) |index| {
            const column = key.column * @as(u32, 2) + @as(u32, @intCast(index & 1));
            const row = key.row * @as(u32, 2) + @as(u32, @intCast(index >> 1));
            // Past the map's edge a tile has no ground to draw.
            if (column >= across or row >= across) continue;
            const child = Key.of(level, column, row);
            if (grid.distance(eye, child) < reach.ends[level]) {
                try pickUnder(allocator, map, grid, eye, reach, child, out);
            } else {
                quadrants |= @as(u4, 1) << @intCast(index);
            }
        }
    }
    if (quadrants != 0) try out.append(allocator, .{ .key = key, .quadrants = quadrants });
}

/// How much of a tile's morph is left to the GPU this frame.
pub const Blend = enum {
    /// Every vertex in its own place.
    none,
    /// Every vertex in the coarser level's.
    full,
    /// Some between the two: it changes whenever the eye moves.
    some,

    pub fn of(grid: Grid, eye: Eye, reach: *const Reach, key: Key) Blend {
        const start = reach.morph(key.level)[0];
        const end = reach.ends[key.level] * morph_end;
        if (grid.farthest(eye, key) * 1.0001 < start) return .none;
        if (grid.distance(eye, key) * 0.9999 > end) return .full;
        return .some;
    }
};

/// How far the vertex on a sample has slid to the coarser one: 0 to 1.
pub fn morph(grid: Grid, eye: Eye, reach: *const Reach, level: u32, sample: [2]u32) f32 {
    const off_x = @as(f32, @floatFromInt(sample[0])) * grid.step_x - eye.x;
    const off_z = @as(f32, @floatFromInt(sample[1])) * grid.step_z - eye.z;
    const distance = @sqrt(off_x * off_x + off_z * off_z + eye.above * eye.above);
    const from = reach.morph(level);
    return std.math.clamp((distance - from[0]) * from[1], 0, 1);
}

/// The sample under a tile's vertex: past the map's edge, the edge's.
pub fn sampleOf(map: *const HeightMap, key: Key, across: u32, down: u32) [2]u32 {
    const stride = @as(u32, 1) << @intCast(key.level);
    const span = tile_quads << @intCast(key.level);
    return .{ @min(key.column * span + across * stride, map.quads()), @min(key.row * span + down * stride, map.quads()) };
}

/// Where a tile's vertex stands this frame, in the terrain's own space: the
/// shader's answer, for the tests and for anything that asks the CPU.
pub fn vertex(map: *const HeightMap, scale: height_map.Scale, grid: Grid, eye: Eye, reach: *const Reach, key: Key, across: u32, down: u32) [3]f32 {
    const own = sampleOf(map, key, across, down);
    const coarser = sampleOf(map, key, across & ~@as(u32, 1), down & ~@as(u32, 1));
    const part = morph(grid, eye, reach, key.level, own);
    const from = place(map, scale, own);
    const to = place(map, scale, coarser);
    var out: [3]f32 = undefined;
    for (0..3) |axis| out[axis] = from[axis] * (1 - part) + to[axis] * part;
    return out;
}

fn place(map: *const HeightMap, scale: height_map.Scale, sample: [2]u32) [3]f32 {
    const step = scale.step(map);
    return .{
        @as(f32, @floatFromInt(sample[0])) * step - scale.size * 0.5,
        @as(f32, @floatFromInt(map.at(sample[0], sample[1]))) * scale.unit(),
        @as(f32, @floatFromInt(sample[1])) * step - scale.size * 0.5,
    };
}

test {
    _ = @import("height_tiles_tests.zig");
}
