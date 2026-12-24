//! One tile of a navigation mesh: convex polygons, who lies beside whom, and
//! the height of the ground (docs/NAVIGATION.md → "Tiles").
//!
//! A tile is a pure function of the level inside it, the settings and its
//! place, so it can be built on any thread, thrown away, and built again to
//! the same bytes.
const std = @import("std");
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");
const regions_mod = @import("regions.zig");
const contours = @import("contours.zig");
const polygons_mod = @import("polygons.zig");
const heights_mod = @import("heights.zig");
const link_mod = @import("link.zig");
const narrows = @import("narrows.zig");
const leaps = @import("leaps.zig");

const Allocator = std.mem.Allocator;
const Settings = settings_mod.Settings;

pub const max_corners = polygons_mod.max_corners;
pub const no_polygon = polygons_mod.no_polygon;
pub const Layer = heights_mod.Layer;
pub const Link = link_mod.Link;
/// `Polygon.sides` where an edge is not on the tile's border.
pub const inland: u8 = 255;

pub const Polygon = struct {
    /// Corners in cells from the tile's own corner (x, z), with the inside on
    /// the left (x to the right, z up).
    corners: [max_corners][2]u8,
    heights: [max_corners]f32,
    /// The polygon of this tile past the edge from each corner to the next, or `no_polygon`.
    beside: [max_corners]u16,
    /// The side of the tile the edge lies on where the ground goes on in the
    /// next tile, or `inland`.
    sides: [max_corners]u8,
    count: u8,
    /// The kind of ground; never 0.
    area: u8,
    layer: u8,

    pub fn next(self: *const Polygon, corner: usize) usize {
        return if (corner + 1 == self.count) 0 else corner + 1;
    }
};

pub const Tile = struct {
    x: i32,
    z: i32,
    polygons: []Polygon,
    layers: []Layer,
    heights: []u16,
    /// Where few bodies fit side by side, for the layers that have such places.
    narrow: []narrows.Cells = &.{},
    /// For each layer, how far its ground goes on from the sides of the tile.
    sides: []narrows.Sides = &.{},
    /// Links found by rule that begin here.
    links: []Link = &.{},
    /// The lowest and highest ground in it.
    low: f32,
    high: f32,
    /// There is more here than a tile is made of, and so no ground.
    overfull: bool = false,
    /// Parts of its ground that could not be drawn, which is never right.
    lost: u32 = 0,

    pub fn deinit(self: *Tile, allocator: Allocator) void {
        allocator.free(self.polygons);
        allocator.free(self.layers);
        allocator.free(self.heights);
        allocator.free(self.narrow);
        allocator.free(self.sides);
        allocator.free(self.links);
        self.* = undefined;
    }

    /// A copy made with `allocator`: a worker builds a tile in memory of its own,
    /// and the mesh keeps a copy.
    pub fn clone(self: *const Tile, allocator: Allocator) Allocator.Error!Tile {
        var copy = self.*;
        copy.polygons = try allocator.dupe(Polygon, self.polygons);
        errdefer allocator.free(copy.polygons);
        copy.layers = try allocator.dupe(Layer, self.layers);
        errdefer allocator.free(copy.layers);
        copy.heights = try allocator.dupe(u16, self.heights);
        errdefer allocator.free(copy.heights);
        copy.narrow = try allocator.dupe(narrows.Cells, self.narrow);
        errdefer allocator.free(copy.narrow);
        copy.sides = try allocator.dupe(narrows.Sides, self.sides);
        errdefer allocator.free(copy.sides);
        copy.links = try allocator.dupe(Link, self.links);
        return copy;
    }

    /// Bytes it holds.
    pub fn memory(self: *const Tile) usize {
        return self.polygons.len * @sizeOf(Polygon) + self.layers.len * @sizeOf(Layer) +
            self.heights.len * @sizeOf(u16) + self.narrow.len * @sizeOf(narrows.Cells) +
            self.sides.len * @sizeOf(narrows.Sides) + self.links.len * @sizeOf(Link);
    }

    /// How many bodies go side by side at a point of one of its polygons, given
    /// in cells from the tile's corner, as far as this tile knows.
    pub fn roomAt(self: *const Tile, polygon: *const Polygon, x: f32, z: f32) narrows.Room {
        const number = self.layers[polygon.layer].narrow;
        if (number == narrows.none) return .wide;
        const cell = narrows.cellAt(x, z) orelse return .wide;
        return self.narrow[number].at(cell[0], cell[1]);
    }

    /// How far the ground at `height` goes on from a cell of one side, in cells.
    pub fn goesOn(self: *const Tile, side: usize, along: usize, height: f32, rise: f32) u32 {
        const last = @as(f32, settings_mod.tile_cells) - 0.5;
        const beside = @as(f32, @floatFromInt(along)) + 0.5;
        var nearest = std.math.inf(f32);
        var cells: u32 = 0;
        for (self.sides, self.layers) |*sides, *layer| {
            const count = sides[side][along];
            if (count == 0) continue;
            const x = switch (side) {
                0 => 0.5,
                2 => last,
                else => beside,
            };
            const z = switch (side) {
                1 => last,
                3 => 0.5,
                else => beside,
            };
            const off = @abs((layer.heightAt(self.heights, x, z, rise) orelse continue) - height);
            if (off >= nearest) continue;
            nearest = off;
            cells = count;
        }
        return cells;
    }

    /// The ground's height under a point of one of its polygons, given in cells
    /// from the tile's corner.
    pub fn heightAt(self: *const Tile, polygon: *const Polygon, x: f32, z: f32, rise: f32) f32 {
        if (self.layers[polygon.layer].heightAt(self.heights, x, z, rise)) |height| return height;
        // Past the last cell of the ground, by an outline drawn straight: the nearest corner's.
        var best = polygon.heights[0];
        var nearest = std.math.inf(f32);
        for (polygon.corners[0..polygon.count], polygon.heights[0..polygon.count]) |corner, height| {
            const away_x = @as(f32, @floatFromInt(corner[0])) - x;
            const away_z = @as(f32, @floatFromInt(corner[1])) - z;
            const distance = away_x * away_x + away_z * away_z;
            if (distance >= nearest) continue;
            nearest = distance;
            best = height;
        }
        return best;
    }

    /// Every number in it, for a digest or a test that two builds agree.
    /// Every byte of it as one number.
    pub fn digest(self: *const Tile) u64 {
        var hasher = std.hash.Wyhash.init(0);
        self.hash(&hasher);
        return hasher.final();
    }

    pub fn hash(self: *const Tile, hasher: *std.hash.Wyhash) void {
        hasher.update(std.mem.asBytes(&[2]i32{ self.x, self.z }));
        if (self.overfull) hasher.update("overfull");
        for (self.polygons) |*polygon| {
            const count = polygon.count;
            hasher.update(&.{ count, polygon.area, polygon.layer });
            hasher.update(std.mem.sliceAsBytes(polygon.corners[0..count]));
            hasher.update(std.mem.sliceAsBytes(polygon.heights[0..count]));
            hasher.update(std.mem.sliceAsBytes(polygon.beside[0..count]));
            hasher.update(polygon.sides[0..count]);
        }
        for (self.layers) |*layer| {
            hasher.update(std.mem.asBytes(&[2]f32{ layer.base, layer.scale }));
            hasher.update(&.{ layer.x, layer.z, layer.width, layer.depth, layer.narrow });
        }
        hasher.update(std.mem.sliceAsBytes(self.heights));
        hasher.update(std.mem.sliceAsBytes(self.narrow));
        hasher.update(std.mem.sliceAsBytes(self.sides));
        for (self.links) |*link| {
            hasher.update(std.mem.asBytes(&link.from));
            hasher.update(std.mem.asBytes(&link.to));
            hasher.update(&.{ @backingInt(link.kind), @intFromBool(link.both) });
        }
    }
};

/// What a tile's build found on the way, for tests and pictures.
pub const Report = struct {
    spans: usize = 0,
    open: usize = 0,
    /// Cells of the tile's own that are in a region.
    own: usize = 0,
    regions: u32 = 0,
    /// Edges between two regions drawn differently on their two sides; always 0.
    unmatched: u32 = 0,
};

/// The tile over `solids`, made with `arena`.
pub fn build(
    arena: Allocator,
    settings: *const Settings,
    solids: *voxels.SolidField,
    volumes: []const open_field.Volume,
    tile_x: i32,
    tile_z: i32,
    report: ?*Report,
) Allocator.Error!Tile {
    const field = try open_field.build(arena, settings, solids, volumes);
    const regions = try regions_mod.split(arena, &field);
    const outlines = try contours.trace(arena, &field, &regions);
    const drawn = try polygons_mod.build(arena, &outlines);
    const layers = try heights_mod.build(arena, &field, &regions);

    const areas = try arena.alloc(u8, regions.count + 1);
    @memset(areas, 0);
    var low = std.math.inf(f32);
    var high = -std.math.inf(f32);
    for (regions.labels, field.spans) |label, *span| {
        if (label == 0) continue;
        areas[label] = span.top.area;
        low = @min(low, span.top.floor);
        high = @max(high, span.top.floor);
    }
    const polygons = try arena.alloc(Polygon, drawn.items.len);
    for (polygons, drawn.items) |*polygon, *source| {
        polygon.* = .{
            .corners = @splat(.{ 0, 0 }),
            .heights = @splat(0),
            .beside = source.beside,
            .sides = @splat(inland),
            .count = source.count,
            .area = areas[source.region],
            .layer = layers.of_region[source.region],
        };
        for (source.corners[0..source.count], 0..) |corner, index| {
            polygon.corners[index] = .{ @intCast(corner.x), @intCast(corner.z) };
            polygon.heights[index] = corner.y;
            if (contours.sideOf(corner.beyond)) |side| polygon.sides[index] = side;
        }
    }
    const narrow_of = try arena.alloc(u8, layers.items.len);
    const narrow = try narrows.find(arena, settings, &field, &regions, layers.of_region, narrow_of);
    for (layers.items, narrow_of) |*layer, number| layer.narrow = number;
    const sides = try narrows.sidesOf(arena, settings, &field, regions.labels, layers.of_region, layers.items.len);
    const links = try leaps.find(arena, settings, solids, &field, regions.labels, drawn.items);
    if (report) |found| {
        found.* = .{ .spans = field.spans.len, .regions = regions.count, .unmatched = drawn.unmatched };
        for (field.open) |open| found.open += @intFromBool(open);
        for (regions.labels) |label| found.own += @intFromBool(label != 0);
    }
    return .{
        .x = tile_x,
        .z = tile_z,
        .polygons = polygons,
        .layers = layers.items,
        .heights = layers.heights,
        .narrow = narrow,
        .sides = sides,
        .links = links,
        .low = if (low <= high) low else 0,
        .high = if (low <= high) high else 0,
        .lost = drawn.lost,
    };
}
