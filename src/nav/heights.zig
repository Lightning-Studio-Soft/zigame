//! The exact height of the ground anywhere in a tile (docs/NAVIGATION.md →
//! "How the ground is found", step 6).
//!
//! A polygon says where the ground is seen from above; its corners alone would
//! float over a dip and cut through a stair. The height is kept beside it, one
//! number a cell, and read between the four nearest ones. Regions that do not
//! lie over each other share a layer, and a layer that is one flat floor is a
//! single number.
const std = @import("std");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");
const regions_mod = @import("regions.zig");

const Allocator = std.mem.Allocator;
const OpenField = open_field.OpenField;
const Regions = regions_mod.Regions;
const none = open_field.none;

/// Cells along a side of a layer: the tile's own and one of each neighbour, so
/// that heights run on across the edge.
pub const layer_side: u32 = voxels.tile_cells + 2;
const missing: u16 = std.math.maxInt(u16);
/// Flatter than this, in metres, a layer is one number.
const flat: f32 = 0.001;

pub const Layer = struct {
    base: f32,
    /// Metres a unit.
    scale: f32 = 0,
    /// The rectangle of cells it holds, counted from the neighbour's cell; no
    /// width when the whole layer is at `base`.
    x: u8 = 0,
    z: u8 = 0,
    width: u8 = 0,
    depth: u8 = 0,
    /// Its first number in the tile's list.
    first: u32 = 0,
    /// Its place among the tile's narrow cells, or `narrows.none`.
    narrow: u8 = 255,

    /// The height of a cell, or null where the layer has no ground.
    fn cellHeight(self: *const Layer, heights: []const u16, x: i32, z: i32) ?f32 {
        const column = x - self.x;
        const row = z - self.z;
        if (column < 0 or row < 0 or column >= self.width or row >= self.depth) return null;
        const value = heights[self.first + @as(u32, @intCast(row)) * self.width + @as(u32, @intCast(column))];
        return if (value == missing) null else self.base + @as(f32, @floatFromInt(value)) * self.scale;
    }

    /// The ground's height at a point given in cells from the tile's corner.
    /// `rise` is the most two cells side by side differ by and still be one
    /// floor. Null where the layer has no ground within a cell.
    pub fn heightAt(self: *const Layer, heights: []const u16, x: f32, z: f32, rise: f32) ?f32 {
        if (self.width == 0) return self.base;
        // Cell 0 of the tile is cell 1 of the layer, and a cell's height is at its middle.
        const across = x + 0.5;
        const along = z + 0.5;
        const column: i32 = @intFromFloat(@floor(@min(@max(across, -4), 1000)));
        const row: i32 = @intFromFloat(@floor(@min(@max(along, -4), 1000)));
        const share_x = across - @as(f32, @floatFromInt(column));
        const share_z = along - @as(f32, @floatFromInt(row));
        const weights = [4]f32{
            (1 - share_x) * (1 - share_z), share_x * (1 - share_z),
            (1 - share_x) * share_z,       share_x * share_z,
        };
        const found = [4]?f32{
            self.cellHeight(heights, column, row),     self.cellHeight(heights, column + 1, row),
            self.cellHeight(heights, column, row + 1), self.cellHeight(heights, column + 1, row + 1),
        };
        // The nearest cell says which floor this is; one much higher or lower is another's.
        var nearest: ?f32 = null;
        var most: f32 = -1;
        for (weights, found) |weight, height| {
            if (height == null or weight <= most) continue;
            most = weight;
            nearest = height;
        }
        const level = nearest orelse return null;
        var sum: f32 = 0;
        var total: f32 = 0;
        for (weights, found) |weight, height| {
            const value = height orelse continue;
            if (@abs(value - level) > rise) continue;
            sum += value * weight;
            total += weight;
        }
        return if (total > 1e-6) sum / total else level;
    }
};

pub const Layers = struct {
    items: []Layer,
    heights: []u16,
    /// The layer of each region, by its number.
    of_region: []u8,
};

const Columns = std.StaticBitSet(voxels.tile_cells * voxels.tile_cells);

pub fn build(arena: Allocator, field: *const OpenField, regions: *const Regions) Allocator.Error!Layers {
    const of_region = try arena.alloc(u8, regions.count + 1);
    @memset(of_region, 0);
    const covers = try arena.alloc(Columns, regions.count + 1);
    @memset(covers, .empty);
    for (regions.labels, 0..) |label, span| {
        if (label != 0) covers[label].set(ownColumn(field, @intCast(span)));
    }
    var taken: std.ArrayList(Columns) = .empty;
    for (1..regions.count + 1) |region| {
        const layer = for (taken.items, 0..) |*columns, index| {
            if (columns.intersectWith(covers[region]).findFirstSet() == null) break index;
        } else added: {
            // Two hundred floors above each other in one tile is no building;
            // what does not fit shares the last layer.
            if (taken.items.len == 255) break :added 254;
            try taken.append(arena, .empty);
            break :added taken.items.len - 1;
        };
        taken.items[layer].setUnion(covers[region]);
        of_region[region] = @intCast(layer);
    }

    const cells = layer_side * layer_side;
    const grid = try arena.alloc(f32, cells);
    var layers: std.ArrayList(Layer) = .empty;
    var heights: std.ArrayList(u16) = .empty;
    for (0..taken.items.len) |layer| {
        @memset(grid, std.math.inf(f32));
        for (regions.labels, 0..) |label, index| {
            if (label == 0 or of_region[label] != layer) continue;
            const span: u32 = @intCast(index);
            grid[layerCell(field, span)] = field.spans[span].top.floor;
            for (0..4) |side| {
                const next = field.openLink(span, @intCast(side));
                if (next == none or regions.labels[next] != 0) continue;
                const cell = field.cellOf(next);
                if (!field.grid.isOwn(cell[0], cell[1])) grid[layerCell(field, next)] = field.spans[next].top.floor;
            }
        }
        try layers.append(arena, try pack(arena, grid, &heights));
    }
    return .{ .items = layers.items, .heights = heights.items, .of_region = of_region };
}

fn ownColumn(field: *const OpenField, span: u32) usize {
    const cell = field.cellOf(span);
    return @as(usize, cell[1] - field.grid.pad) * voxels.tile_cells + (cell[0] - field.grid.pad);
}

fn layerCell(field: *const OpenField, span: u32) usize {
    const cell = field.cellOf(span);
    return @as(usize, cell[1] + 1 - field.grid.pad) * layer_side + (cell[0] + 1 - field.grid.pad);
}

/// One layer's numbers, in as small a rectangle as holds them.
fn pack(arena: Allocator, grid: []const f32, heights: *std.ArrayList(u16)) Allocator.Error!Layer {
    var low = std.math.inf(f32);
    var high = -std.math.inf(f32);
    var limits = [4]usize{ layer_side, layer_side, 0, 0 };
    for (grid, 0..) |height, index| {
        if (std.math.isInf(height)) continue;
        low = @min(low, height);
        high = @max(high, height);
        const x = index % layer_side;
        const z = index / layer_side;
        limits = .{ @min(limits[0], x), @min(limits[1], z), @max(limits[2], x), @max(limits[3], z) };
    }
    if (high < low) return .{ .base = 0 };
    if (high - low < flat) return .{ .base = low };
    const scale = (high - low) / 65000.0;
    const width = limits[2] - limits[0] + 1;
    const depth = limits[3] - limits[1] + 1;
    const first: u32 = @intCast(heights.items.len);
    try heights.ensureUnusedCapacity(arena, width * depth);
    for (limits[1]..limits[3] + 1) |z| for (limits[0]..limits[2] + 1) |x| {
        const height = grid[z * layer_side + x];
        const value: u16 = if (std.math.isInf(height)) missing else @intFromFloat(@min(@round((height - low) / scale), 65000));
        heights.appendAssumeCapacity(value);
    };
    return .{
        .base = low,
        .scale = scale,
        .x = @intCast(limits[0]),
        .z = @intCast(limits[1]),
        .width = @intCast(width),
        .depth = @intCast(depth),
        .first = first,
    };
}
