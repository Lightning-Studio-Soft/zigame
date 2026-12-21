//! **Where each of a terrain's materials lies** (docs/RENDERING.md → "Ground
//! materials"): the arithmetic of a `TerrainMaterials` row, its slope, its
//! height and its mask, and how the rows cover one another. The GPU says the
//! same in `shaders/height_ground.wgsl` for every pixel; the scatter asks it
//! here for a rule that grows on one material (`TerrainScatter.on_material`).
//! Pure and core-tier: the same numbers give the same answer on every machine.
const std = @import("std");
const terrain_materials = @import("../components/terrain_materials.zig");
const terrain_scatter = @import("../components/terrain_scatter.zig");

pub const GroundMaterial = terrain_materials.GroundMaterial;
pub const MaskChannel = terrain_materials.MaskChannel;
pub const max_materials = terrain_materials.max_materials;
/// The terrain's own material and every row.
pub const max_shares = 1 + max_materials;

/// Metres of the terrain's own space between the knots of the wavering a
/// height edge is given, so a snow line is not a contour line.
pub const waver_cell: f32 = 16;

/// A mask picture in memory, laid over the whole map: its left edge at the
/// map's -X, its top row at -Z.
pub const Mask = struct {
    width: u32,
    height: u32,
    /// RGBA8, rows from the top.
    rgba: []const u8,

    /// The channel's value at `u`, `v` (0…1 across the map), 0…1, blended
    /// between the four nearest pixels as a GPU's sampler does, the edge
    /// pixels held past the edge.
    pub fn value(self: *const Mask, u: f32, v: f32, channel: MaskChannel) f32 {
        if (self.width == 0 or self.height == 0) return 0;
        const at_x = std.math.clamp(u * @as(f32, @floatFromInt(self.width)) - 0.5, 0, @as(f32, @floatFromInt(self.width - 1)));
        const at_y = std.math.clamp(v * @as(f32, @floatFromInt(self.height)) - 0.5, 0, @as(f32, @floatFromInt(self.height - 1)));
        const column: u32 = @intFromFloat(@floor(at_x));
        const row: u32 = @intFromFloat(@floor(at_y));
        const next_column = @min(column + 1, self.width - 1);
        const next_row = @min(row + 1, self.height - 1);
        const part_x = at_x - @as(f32, @floatFromInt(column));
        const part_y = at_y - @as(f32, @floatFromInt(row));
        const lane: usize = @backingInt(channel);
        const top = mix(self.texel(column, row, lane), self.texel(next_column, row, lane), part_x);
        const bottom = mix(self.texel(column, next_row, lane), self.texel(next_column, next_row, lane), part_x);
        return mix(top, bottom, part_y);
    }

    fn texel(self: *const Mask, column: u32, row: u32, lane: usize) f32 {
        const index = (@as(usize, row) * self.width + column) * 4 + lane;
        return @as(f32, @floatFromInt(self.rgba[index])) / 255;
    }
};

/// The hidden component a terrain's masks are found by, one a row that names
/// one and has it: `[i]` of `materials` is `TerrainMaterials` row `i`'s, of
/// `rules` the `TerrainScatter` rule `i`'s. The Session's side table
/// (`ops/terrain_ground_ops.zig`) owns the pictures and keeps this right; `id`
/// changes whenever one of them is read again.
pub const Masks = struct {
    materials: [max_materials]?*const Mask = @splat(null),
    rules: [terrain_scatter.max_rules]?*const Mask = @splat(null),
    id: u64 = 0,

    /// No row has a mask.
    pub fn empty(self: *const Masks) bool {
        for (self.materials) |mask| if (mask != null) return false;
        for (self.rules) |mask| if (mask != null) return false;
        return true;
    }
};

/// What the rules are asked about one place of the ground.
pub const Point = struct {
    /// Degrees from flat.
    slope: f32,
    /// Metres over the terrain's black.
    height: f32,
    /// Metres of the terrain's own space from its centre.
    x: f32,
    z: f32,
    /// 0…1 across the map, as a mask is laid.
    u: f32,
    v: f32,
};

fn mix(a: f32, b: f32, share: f32) f32 {
    return a + (b - a) * share;
}

/// 0 below `low`, 1 above `high`, smoothly between; a step at `low` when
/// they meet.
fn smooth(low: f32, high: f32, x: f32) f32 {
    if (!(high > low)) return if (x >= low) 1 else 0;
    const t = std.math.clamp((x - low) / (high - low), 0, 1);
    return t * t * (3 - 2 * t);
}

/// How far into `[low, high]` a value lies: 1 inside, fading to 0 across
/// `blend` centred on each end. An end that is no limit (`open_low`,
/// `open_high`) does not fade.
pub fn within(value: f32, low: f32, high: f32, blend: f32, open_low: bool, open_high: bool) f32 {
    const half = @max(blend, 0) * 0.5;
    const rise: f32 = if (open_low) 1 else smooth(low - half, low + half, value);
    const fall: f32 = if (open_high) 1 else 1 - smooth(high - half, high + half, value);
    return rise * fall;
}

/// The slope of a unit normal, in degrees from flat.
pub fn slopeOf(normal_y: f32) f32 {
    return std.math.acos(std.math.clamp(normal_y, -1, 1)) * (180.0 / std.math.pi);
}

fn hashOf(column: i32, row: i32) u32 {
    var hash = @as(u32, @bitCast(column)) *% 0x8da6b343 ^ @as(u32, @bitCast(row)) *% 0xd8163841;
    hash = (hash ^ (hash >> 16)) *% 0x7feb352d;
    hash = (hash ^ (hash >> 15)) *% 0x846ca68b;
    return hash ^ (hash >> 16);
}

fn knot(column: i32, row: i32) f32 {
    return @as(f32, @floatFromInt(hashOf(column, row) >> 8)) / 16777216.0;
}

/// A smooth wavering 0…1 over the ground, one knot every `waver_cell` metres.
pub fn waver(x: f32, z: f32) f32 {
    const at_x = x / waver_cell;
    const at_z = z / waver_cell;
    const floor_x = @floor(at_x);
    const floor_z = @floor(at_z);
    const column: i32 = @intFromFloat(std.math.clamp(floor_x, -1.0e9, 1.0e9));
    const row: i32 = @intFromFloat(std.math.clamp(floor_z, -1.0e9, 1.0e9));
    const part_x = smooth(0, 1, at_x - floor_x);
    const part_z = smooth(0, 1, at_z - floor_z);
    const top = mix(knot(column, row), knot(column +% 1, row), part_x);
    const bottom = mix(knot(column, row +% 1), knot(column +% 1, row +% 1), part_x);
    return mix(top, bottom, part_z);
}

/// How much one row lies at a point, before the rows over it. A row naming a
/// mask that is not there (yet) lies nowhere.
pub fn rowWeight(row: *const GroundMaterial, mask: ?*const Mask, point: Point) f32 {
    const slope = within(point.slope, row.slope_min, row.slope_max, row.slope_blend, row.slope_min <= 0, row.slope_max >= 90);
    const height = point.height + (waver(point.x, point.z) - 0.5) * row.height_blend;
    const level = within(height, row.height_min, row.height_max, row.height_blend, row.height_min <= terrain_materials.lowest, row.height_max >= terrain_materials.highest);
    const masked: f32 = if (row.mask_len == 0) 1 else if (mask) |picture| picture.value(point.u, point.v, row.mask_channel) else 0;
    return std.math.clamp(slope * level * masked, 0, 1);
}

/// The share of each material at a point: `[0]` the terrain's own, `[1 + i]`
/// row `i`; they add up to 1. Each row covers the ones before it by its weight.
/// `masks[i]` is row `i`'s mask, if it names one and it is there.
pub fn shares(rows: []const GroundMaterial, masks: []const ?*const Mask, point: Point) [max_shares]f32 {
    var out: [max_shares]f32 = @splat(0);
    var left: f32 = 1;
    var index = @min(rows.len, max_materials);
    while (index > 0) {
        index -= 1;
        const weight = rowWeight(&rows[index], if (index < masks.len) masks[index] else null, point);
        out[1 + index] = left * weight;
        left *= 1 - weight;
    }
    out[0] = left;
    return out;
}

test {
    _ = @import("ground_rules_tests.zig");
}
