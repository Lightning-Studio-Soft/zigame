//! Small levels for the navigation tests: boxes, ramps, turned walls, with the
//! tiles over them.
const std = @import("std");
const settings_mod = @import("settings.zig");
const shapes_mod = @import("shapes.zig");
const builder = @import("builder.zig");
const tile_mod = @import("tile.zig");
const mesh_mod = @import("mesh.zig");
const height_map_mod = @import("../terrain/height_map.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Shape = shapes_mod.Shape;

pub const Level = struct {
    arena: std.heap.ArenaAllocator,
    shapes: std.ArrayList(Shape) = .empty,
    volumes: std.ArrayList(builder.Volume) = .empty,

    pub fn init(allocator: Allocator) Level {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Level) void {
        self.arena.deinit();
    }

    pub fn box(self: *Level, min: [3]f32, max: [3]f32) !void {
        try self.shapes.append(self.arena.allocator(), .ofBox(min, max));
    }

    /// A box of half size `half` turned by a quaternion.
    pub fn turned(self: *Level, middle: [3]f32, half: [3]f32, rotation: [4]f32) !void {
        const allocator = self.arena.allocator();
        const placement = shapes_mod.Placement.of(middle, rotation, .{ 1, 1, 1 });
        const points = try allocator.create([8][3]f32);
        points.* = shapes_mod.boxPoints(&placement, .{ 0, 0, 0 }, half);
        try self.shapes.append(allocator, .ofHull(.{ .points = points, .faces = &shapes_mod.box_faces }));
    }

    pub fn tile(self: *Level, settings: *const settings_mod.Settings, x: i32, z: i32, report: ?*builder.Report) !builder.Tile {
        const allocator = self.arena.allocator();
        const all = try allocator.alloc(*const Shape, self.shapes.items.len);
        for (all, self.shapes.items) |*slot, *shape| slot.* = shape;
        return builder.build(allocator, settings, all, self.volumes.items, x, z, report);
    }
};

/// A height map of soft hills, the same every time.
pub fn hills(allocator: Allocator, side: u32) !height_map_mod.HeightMap {
    const samples = try allocator.alloc(u16, side * side);
    for (samples, 0..) |*sample, index| {
        const column: f32 = @floatFromInt(index % side);
        const row: f32 = @floatFromInt(index / side);
        const height = 0.5 + 0.2 * @sin(column * 0.11) + 0.2 * @cos(row * 0.17);
        sample.* = @intFromFloat(height * 65535);
    }
    return .init(allocator, side, samples);
}

/// A turn round y by an angle given by its half's sine and cosine.
pub fn aboutY(degrees: f32) [4]f32 {
    const half = degrees * std.math.pi / 360.0;
    return .{ 0, @sin(half), 0, @cos(half) };
}

/// The polygon of a tile whose ground is under a point in metres, nearest to `y`.
pub fn polygonAt(tile: *const builder.Tile, settings: *const settings_mod.Settings, x: f32, y: f32, z: f32) ?usize {
    const local_x = x / settings.cell - @as(f32, @floatFromInt(tile.x * @as(i32, settings_mod.tile_cells)));
    const local_z = z / settings.cell - @as(f32, @floatFromInt(tile.z * @as(i32, settings_mod.tile_cells)));
    var best: ?usize = null;
    var nearest = std.math.inf(f32);
    for (tile.polygons, 0..) |*polygon, index| {
        if (!contains(polygon, local_x, local_z)) continue;
        const height = tile.heightAt(polygon, local_x, local_z, 0.5);
        if (@abs(height - y) >= nearest) continue;
        nearest = @abs(height - y);
        best = index;
    }
    return if (nearest <= settings.size.height * 0.5) best else null;
}

pub fn contains(polygon: *const tile_mod.Polygon, x: f32, z: f32) bool {
    for (0..polygon.count) |index| {
        const from = polygon.corners[index];
        const to = polygon.corners[polygon.next(index)];
        const from_x: f32 = @floatFromInt(from[0]);
        const from_z: f32 = @floatFromInt(from[1]);
        const across = (@as(f32, @floatFromInt(to[0])) - from_x) * (z - from_z) - (@as(f32, @floatFromInt(to[1])) - from_z) * (x - from_x);
        if (across < -1e-3) return false;
    }
    return true;
}

/// True when one polygon can be walked to from another inside the tile.
pub fn joined(allocator: Allocator, tile: *const builder.Tile, from: usize, to: usize) !bool {
    const seen = try allocator.alloc(bool, tile.polygons.len);
    defer allocator.free(seen);
    @memset(seen, false);
    var open: std.ArrayList(usize) = .empty;
    defer open.deinit(allocator);
    try open.append(allocator, from);
    seen[from] = true;
    while (open.pop()) |index| {
        if (index == to) return true;
        const polygon = &tile.polygons[index];
        for (polygon.beside[0..polygon.count]) |next| {
            if (next == tile_mod.no_polygon or seen[next]) continue;
            seen[next] = true;
            try open.append(allocator, next);
        }
    }
    return false;
}

/// Draw one tile seen from above to a PNG: its polygons, their edges, walls
/// thick. For looking at while working; no test reads it.
pub fn draw(allocator: Allocator, tile: *const builder.Tile, path: []const u8) !void {
    const scale = 12;
    const side = settings_mod.tile_cells * scale;
    const pixels = try allocator.alloc([4]u8, side * side);
    defer allocator.free(pixels);
    @memset(pixels, .{ 24, 26, 32, 255 });
    for (tile.polygons, 0..) |*polygon, index| {
        const tint: u8 = @intCast(60 + (index * 37) % 120);
        const lift: u8 = @intFromFloat(@min(@max((polygon.heights[0] - tile.low) * 40, 0), 120));
        for (0..side) |row| for (0..side) |column| {
            const x = (@as(f32, @floatFromInt(column)) + 0.5) / scale;
            const z = (@as(f32, @floatFromInt(row)) + 0.5) / scale;
            if (!contains(polygon, x, z)) continue;
            pixels[row * side + column] = .{ 40 + lift, tint, 200 - lift, 255 };
        };
    }
    for (tile.polygons) |*polygon| for (0..polygon.count) |edge| {
        const from = polygon.corners[edge];
        const to = polygon.corners[polygon.next(edge)];
        const wall = polygon.beside[edge] == tile_mod.no_polygon and polygon.sides[edge] == tile_mod.inland;
        const color: [4]u8 = if (wall) .{ 255, 90, 60, 255 } else if (polygon.sides[edge] != tile_mod.inland) .{ 250, 230, 80, 255 } else .{ 235, 240, 250, 255 };
        const steps = 64 * scale;
        for (0..steps + 1) |step| {
            const share = @as(f32, @floatFromInt(step)) / steps;
            const x = (@as(f32, @floatFromInt(from[0])) * (1 - share) + @as(f32, @floatFromInt(to[0])) * share) * scale;
            const z = (@as(f32, @floatFromInt(from[1])) * (1 - share) + @as(f32, @floatFromInt(to[1])) * share) * scale;
            const thick: i32 = if (wall) 1 else 0;
            var down = -thick;
            while (down <= thick) : (down += 1) {
                var right = -thick;
                while (right <= thick) : (right += 1) {
                    const column = @as(i32, @intFromFloat(x)) + right;
                    const row = @as(i32, @intFromFloat(z)) + down;
                    if (column < 0 or row < 0 or column >= side or row >= side) continue;
                    pixels[@as(usize, @intCast(row)) * side + @as(usize, @intCast(column))] = color;
                }
            }
        }
    };
    const bytes = try png.encodeRgba(allocator, side, side, std.mem.sliceAsBytes(pixels));
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
}

/// Every tile from `low` to `high` (tile x, z) of a level, joined.
pub fn meshOf(allocator: Allocator, level: *Level, settings: *const settings_mod.Settings, low: [2]i32, high: [2]i32) !mesh_mod.Mesh {
    var mesh = mesh_mod.Mesh.init(allocator, settings.*);
    errdefer mesh.deinit();
    var z = low[1];
    while (z <= high[1]) : (z += 1) {
        var x = low[0];
        while (x <= high[0]) : (x += 1) {
            const built = try level.tile(settings, x, z, null);
            try mesh.place(try built.clone(allocator), 0);
        }
    }
    try mesh.settle();
    return mesh;
}
