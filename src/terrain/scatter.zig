//! **What grows on a height map** (docs/RENDERING.md → "What grows on the
//! ground"): the places of a `TerrainScatter` rule, one square cell of the map
//! at a time, standing on `HeightMap.heightAt` and leaning by `normalAt` as a
//! crowd stands on it.
//!
//! **A pure function** of the map, the rule, its index and the cell: the
//! candidates lie on one grid over the whole map, `spacing` or more apart (a
//! cell owns the ones whose grid point is in it, so a cell border splits
//! nothing), and every draw is SplitMix64 from the rule's seed, its index and
//! the candidate's place on that grid. No trigonometry but `acos`, written in
//! Zig: the same places on every machine and every thread count
//! (`scatter_tests.zig` pins a digest). The renderer draws the cells near the
//! eye.
const std = @import("std");
const height_map = @import("height_map.zig");
const ground_rules = @import("ground_rules.zig");
const terrain_scatter = @import("../components/terrain_scatter.zig");
const terrain_materials = @import("../components/terrain_materials.zig");

pub const HeightMap = height_map.HeightMap;
pub const Scale = height_map.Scale;
pub const Mask = ground_rules.Mask;
pub const ScatterRule = terrain_scatter.ScatterRule;

/// Metres of the terrain's own space a cell is a side.
pub const cell_size: f32 = 32;
/// The closest a rule's candidates stand: 16 a square metre at most.
pub const finest_pitch: f32 = 0.25;
/// The most places one cell holds.
pub const max_per_cell: usize = 1 << 14;

/// One place: its three axes, already scaled, and the point on the ground it
/// stands on (minus `sink`), in the terrain's own space; `rank` is its draw
/// for being thinned out by distance, and the cell lists places by it.
pub const Placed = extern struct {
    axis_x: [3]f32,
    axis_y: [3]f32,
    axis_z: [3]f32,
    position: [3]f32,
    rank: f32,
};

/// The same scaled axes for an authored model and a primitive lifted off the ground.
pub fn matrixOf(placed: *const Placed, lift: f32) @import("../math/vec.zig").Mat {
    const vectors = @import("../math/vec.zig");
    return .{
        vectors.vec4(placed.axis_x[0], placed.axis_x[1], placed.axis_x[2], 0),
        vectors.vec4(placed.axis_y[0], placed.axis_y[1], placed.axis_y[2], 0),
        vectors.vec4(placed.axis_z[0], placed.axis_z[1], placed.axis_z[2], 0),
        vectors.vec4(placed.position[0] + placed.axis_y[0] * lift, placed.position[1] + placed.axis_y[1] * lift, placed.position[2] + placed.axis_y[2] * lift, 1),
    };
}

/// The ground a rule grows on.
pub const Ground = struct {
    map: *const HeightMap,
    scale: Scale,
    /// The `TerrainMaterials` beside it, or none.
    materials: []const terrain_materials.GroundMaterial = &.{},
    /// Their masks, one a row, as `ground_rules.shares` takes them.
    material_masks: []const ?*const Mask = &.{},
};

/// Cells along each side of the map.
pub fn cellsAcross(scale: Scale) u32 {
    return @intFromFloat(@max(@ceil(scale.size / cell_size), 1));
}

/// Metres between two candidates of `rule`, and the share of them kept where
/// every rule allows it; null when it grows nowhere.
pub fn pitchOf(rule: *const ScatterRule) ?struct { pitch: f32, keep: f32 } {
    if (!(rule.density > 0) or !std.math.isFinite(rule.density)) return null;
    const spacing = if (std.math.isFinite(rule.spacing)) @max(rule.spacing, 0) else 0;
    const pitch = @max(@max(1 / @sqrt(rule.density), spacing), finest_pitch);
    return .{ .pitch = pitch, .keep = @min(rule.density * pitch * pitch, 1) };
}

const SplitMix = struct {
    state: u64,

    fn next(self: *SplitMix) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// A number in [0, 1), from the top 24 bits.
    fn unit(self: *SplitMix) f32 {
        return @as(f32, @floatFromInt(self.next() >> 40)) / 16777216.0;
    }
};

fn streamOf(rule: *const ScatterRule, rule_index: u32, column: u32, row: u32) SplitMix {
    var seed: u64 = 0x5ca77e2d_1a2b3c4d;
    seed ^= @as(u64, rule.seed) *% 0x9e3779b97f4a7c15;
    seed ^= @as(u64, rule_index) << 56;
    seed ^= (@as(u64, column) << 28) ^ row;
    var stream = SplitMix{ .state = seed };
    _ = stream.next();
    return stream;
}

fn normalized(v: [3]f32) [3]f32 {
    const length = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (!(length > 1e-12)) return .{ 0, 1, 0 };
    return .{ v[0] / length, v[1] / length, v[2] / length };
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn scaled(v: [3]f32, by: f32) [3]f32 {
    return .{ v[0] * by, v[1] * by, v[2] * by };
}

/// The grid indices along one side a cell owns: the candidates whose grid
/// point lies in it.
fn ownedRange(cell: u32, pitch: f32) struct { first: u32, last: u32 } {
    const start = @as(f32, @floatFromInt(cell)) * cell_size;
    const end = start + cell_size;
    return .{
        .first = @intFromFloat(@max(@ceil(start / pitch - 0.5), 0)),
        .last = @intFromFloat(@max(@ceil(end / pitch - 0.5), 0)),
    };
}

/// What every place of a rule has in common, worked out once.
const Grower = struct {
    ground: Ground,
    rule: *const ScatterRule,
    mask: ?*const Mask,
    index: u32,
    half: f32,
    pitch: f32,
    keep: f32,
    jitter: f32,
    on: ?usize,
    scale: [3]f32,
    spread: f32,
    tilt: f32,
    sink: f32,

    /// Null for a rule that grows nowhere.
    fn of(ground: Ground, rule: *const ScatterRule, rule_mask: ?*const Mask, rule_index: u32) ?Grower {
        const grid = pitchOf(rule) orelse return null;
        if (rule.mask_len > 0 and rule_mask == null) return null;
        const spacing = if (std.math.isFinite(rule.spacing)) @max(rule.spacing, 0) else 0;
        return .{
            .ground = ground,
            .rule = rule,
            .mask = rule_mask,
            .index = rule_index,
            .half = ground.scale.size * 0.5,
            .pitch = grid.pitch,
            .keep = grid.keep,
            .jitter = @max(grid.pitch - spacing, 0),
            .on = if (rule.on_material >= 0) @intCast(rule.on_material) else null,
            .scale = .{ finiteOr(rule.scale[0], 1), finiteOr(rule.scale[1], 1), finiteOr(rule.scale[2], 1) },
            .spread = std.math.clamp(finiteOr(rule.scale_jitter, 0), 0, 0.9),
            .tilt = std.math.clamp(finiteOr(rule.tilt, 0), 0, 1),
            .sink = finiteOr(rule.sink, 0),
        };
    }

    /// What stands at one point of the rule's grid, or null for nothing. It
    /// follows from the point's number alone, whoever asks and in whatever order.
    fn at(self: *const Grower, column: u32, row: u32) ?Placed {
        const ground = &self.ground;
        const rule = self.rule;
        const half = self.half;
        var stream = streamOf(rule, self.index, column, row);
        const x = -half + (@as(f32, @floatFromInt(column)) + 0.5) * self.pitch + (stream.unit() - 0.5) * self.jitter;
        const z = -half + (@as(f32, @floatFromInt(row)) + 0.5) * self.pitch + (stream.unit() - 0.5) * self.jitter;
        const chance = stream.unit();
        const rank = stream.unit();
        const size = 1 + self.spread * (stream.unit() * 2 - 1);
        const height = ground.map.heightAt(ground.scale, x, z) orelse return null;
        const normal = ground.map.normalAt(ground.scale, x, z) orelse return null;
        const point = ground_rules.Point{
            .slope = ground_rules.slopeOf(normal[1]),
            .height = height,
            .x = x,
            .z = z,
            .u = (x + half) / ground.scale.size,
            .v = (z + half) / ground.scale.size,
        };
        var allowed = self.keep;
        allowed *= ground_rules.within(point.slope, rule.slope_min, rule.slope_max, 0, rule.slope_min <= 0, rule.slope_max >= 90);
        allowed *= ground_rules.within(point.height, rule.height_min, rule.height_max, 0, rule.height_min <= terrain_materials.lowest, rule.height_max >= terrain_materials.highest);
        if (self.mask) |mask| allowed *= mask.value(point.u, point.v, rule.mask_channel);
        if (self.on) |slot| {
            const shares = ground_rules.shares(ground.materials, ground.material_masks, point);
            allowed *= if (slot < shares.len and slot <= ground.materials.len) shares[slot] else 0;
        }
        if (!(chance < allowed)) return null;

        // A heading: a point of the square kept inside the unit circle.
        var heading = [3]f32{ 1, 0, 0 };
        for (0..8) |_| {
            const a = stream.unit() * 2 - 1;
            const b = stream.unit() * 2 - 1;
            const length = a * a + b * b;
            if (length > 0.0001 and length <= 1) {
                heading = normalized(.{ a, 0, b });
                break;
            }
        }
        const tilt = self.tilt;
        const up = normalized(.{ normal[0] * tilt, 1 - tilt + normal[1] * tilt, normal[2] * tilt });
        const along = heading[0] * up[0] + heading[1] * up[1] + heading[2] * up[2];
        const side = normalized(.{ heading[0] - up[0] * along, heading[1] - up[1] * along, heading[2] - up[2] * along });
        const front = cross(side, up);
        return .{
            .axis_x = scaled(side, self.scale[0] * size),
            .axis_y = scaled(up, self.scale[1] * size),
            .axis_z = scaled(front, self.scale[2] * size),
            .position = .{ x, height - self.sink, z },
            .rank = rank,
        };
    }

    /// The columns, or the rows, of the grid whose places can lie between two
    /// lines of the terrain's own space: each is in the square round its point.
    fn between(self: *const Grower, low: f32, high: f32) struct { first: u32, last: u32 } {
        const every: f32 = @floatFromInt(ownedRange(cellsAcross(self.ground.scale) - 1, self.pitch).last);
        // Room for the rounding where one lies right on a line.
        const slack = 0.01 * self.pitch;
        return .{
            .first = @intFromFloat(std.math.clamp(@floor((low - slack + self.half) / self.pitch), 0, every)),
            .last = @intFromFloat(std.math.clamp(@floor((high + slack + self.half) / self.pitch) + 1, 0, every)),
        };
    }
};

/// Append the places of `rule` in cell (`cell_x`, `cell_z`) to `out`, by
/// `rank`. `rule_mask` is the rule's own mask if it names one and it is there
/// (naming one that is not: nothing grows).
pub fn place(allocator: std.mem.Allocator, ground: Ground, rule: *const ScatterRule, rule_mask: ?*const Mask, rule_index: u32, cell_x: u32, cell_z: u32, out: *std.ArrayList(Placed)) error{OutOfMemory}!void {
    const grower = Grower.of(ground, rule, rule_mask, rule_index) orelse return;
    const across = cellsAcross(ground.scale);
    if (cell_x >= across or cell_z >= across) return;
    const columns = ownedRange(cell_x, grower.pitch);
    const rows = ownedRange(cell_z, grower.pitch);
    const start = out.items.len;

    var row = rows.first;
    while (row < rows.last) : (row += 1) {
        var column = columns.first;
        while (column < columns.last) : (column += 1) {
            if (out.items.len - start >= max_per_cell) break;
            try out.append(allocator, grower.at(column, row) orelse continue);
        }
    }
    std.mem.sort(Placed, out.items[start..], {}, byRank);
}

/// Append every place of `rule` between two corners (x, z) of the terrain's own
/// space, and maybe a few right beside, whatever cells they are of: the same
/// places as `place` gives there, row by row. For one who asks about less than a cell.
pub fn placeBetween(allocator: std.mem.Allocator, ground: Ground, rule: *const ScatterRule, rule_mask: ?*const Mask, rule_index: u32, low: [2]f32, high: [2]f32, out: *std.ArrayList(Placed)) error{OutOfMemory}!void {
    const grower = Grower.of(ground, rule, rule_mask, rule_index) orelse return;
    const columns = grower.between(low[0], high[0]);
    const rows = grower.between(low[1], high[1]);
    var row = rows.first;
    while (row < rows.last) : (row += 1) {
        var column = columns.first;
        while (column < columns.last) : (column += 1) try out.append(allocator, grower.at(column, row) orelse continue);
    }
}

fn finiteOr(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

fn byRank(_: void, a: Placed, b: Placed) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    if (a.position[0] != b.position[0]) return a.position[0] < b.position[0];
    return a.position[2] < b.position[2];
}

/// How many of a cell's places, by rank, are drawn at `distance` metres from
/// the eye: all of them out to two thirds of `draw_distance`, then fewer and
/// fewer, none past it.
pub fn keptAt(count: usize, distance: f32, draw_distance: f32) usize {
    if (!(draw_distance > 0)) return 0;
    const fade_from = draw_distance * (2.0 / 3.0);
    if (distance <= fade_from) return count;
    if (distance >= draw_distance) return 0;
    const share = 1 - (distance - fade_from) / (draw_distance - fade_from);
    return @intFromFloat(@round(@as(f32, @floatFromInt(count)) * share));
}

/// What the places of a rule come from, as one number: another when any of it is.
/// `map_id` and `masks_id` are the numbers of the map and the masks (`Handle`,
/// `Masks`). Never 0.
pub fn signatureOf(ground: Ground, map_id: u64, masks_id: u64, rule: *const ScatterRule, rule_index: u32) u64 {
    var hasher = std.hash.Wyhash.init(0x5CA7);
    for ([_]u64{ map_id, masks_id, rule_index }) |part| hasher.update(std.mem.asBytes(&part));
    hasher.update(std.mem.asBytes(&ground.scale.size));
    hasher.update(std.mem.asBytes(&ground.scale.height));
    inline for (@typeInfo(ScatterRule).@"struct".field_names) |name| hasher.update(std.mem.asBytes(&@field(rule.*, name)));
    if (rule.on_material >= 0) for (ground.materials) |*row| {
        inline for (@typeInfo(terrain_materials.GroundMaterial).@"struct".field_names) |name| hasher.update(std.mem.asBytes(&@field(row.*, name)));
    };
    return hasher.final() | 1;
}

/// Hash of places, byte for byte.
pub fn digest(placed: []const Placed) u64 {
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(placed));
}

test {
    _ = @import("scatter_tests.zig");
}
