//! The walkable ground as a picture from above, or of a side view from the
//! side, with the ways over it and who walks them (docs/NAVIGATION.md →
//! "Seeing it").
//!
//! Plain pixels and no GPU, so that a test, the command line and an agent's
//! tool draw the same one.
const std = @import("std");
const settings_mod = @import("settings.zig");
const mesh_mod = @import("mesh.zig");
const tile_mod = @import("tile.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;

pub const Color = [4]u8;
/// A place on the picture in metres: x and z, or x and −y from the side.
pub const Place = [2]f32;

pub const background: Color = .{ 22, 24, 29, 255 };
const low_ground = [3]f32{ 46, 74, 98 };
const high_ground = [3]f32{ 168, 208, 196 };
const inner_edge: Color = .{ 255, 255, 255, 34 };
const outer_edge: Color = .{ 236, 240, 244, 230 };

/// The longest side of a picture.
pub const max_side = 4096;

pub const Picture = struct {
    allocator: Allocator,
    width: u32,
    height: u32,
    pixels: []Color,
    /// The place at the upper left corner. x runs to the right and z down.
    low: Place,
    /// Pixels a metre.
    scale: f32,

    /// An empty picture of the ground from `low` to `high`, its longer side `side` pixels.
    pub fn init(allocator: Allocator, low: Place, high: Place, side: u32) Allocator.Error!Picture {
        const wide = @max(high[0] - low[0], 0.01);
        const deep = @max(high[1] - low[1], 0.01);
        const longest: f32 = @floatFromInt(@min(@max(side, 16), max_side));
        const scale = longest / @max(wide, deep);
        const width: u32 = @intFromFloat(@min(@max(@round(wide * scale), 1), longest));
        const height: u32 = @intFromFloat(@min(@max(@round(deep * scale), 1), longest));
        const pixels = try allocator.alloc(Color, @as(usize, width) * height);
        @memset(pixels, background);
        return .{ .allocator = allocator, .width = width, .height = height, .pixels = pixels, .low = low, .scale = scale };
    }

    pub fn deinit(self: *Picture) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    fn across(self: *const Picture, place: Place) Place {
        return .{ (place[0] - self.low[0]) * self.scale, (place[1] - self.low[1]) * self.scale };
    }

    const Window = struct { left: u32, top: u32, right: u32, bottom: u32 };

    /// The pixels between two corners, given in pixels.
    fn window(self: *const Picture, low: Place, high: Place) Window {
        return .{
            .left = held(@floor(low[0]), self.width),
            .top = held(@floor(low[1]), self.height),
            .right = held(@ceil(high[0]) + 1, self.width),
            .bottom = held(@ceil(high[1]) + 1, self.height),
        };
    }

    fn held(value: f32, most: u32) u32 {
        return @intFromFloat(@min(@max(value, 0), @as(f32, @floatFromInt(most))));
    }

    fn blend(self: *Picture, column: u32, row: u32, color: Color, cover: f32) void {
        const pixel = &self.pixels[@as(usize, row) * self.width + column];
        const share = @as(f32, @floatFromInt(color[3])) / 255 * @min(@max(cover, 0), 1);
        for (pixel[0..3], color[0..3]) |*lane, wanted| {
            const under: f32 = @floatFromInt(lane.*);
            lane.* = @intFromFloat(@round(under + (@as(f32, @floatFromInt(wanted)) - under) * share));
        }
    }

    /// A line, `thick` pixels wide.
    pub fn line(self: *Picture, from: Place, to: Place, thick: f32, color: Color) void {
        const start = self.across(from);
        const end = self.across(to);
        const half = thick * 0.5;
        const area = self.window(
            .{ @min(start[0], end[0]) - half - 1, @min(start[1], end[1]) - half - 1 },
            .{ @max(start[0], end[0]) + half + 1, @max(start[1], end[1]) + half + 1 },
        );
        for (area.top..area.bottom) |row| for (area.left..area.right) |column| {
            const at = centre(column, row);
            const away = beside(at, start, end);
            if (away < half + 0.5) self.blend(@intCast(column), @intCast(row), color, half + 0.5 - away);
        };
    }

    /// A round spot, `radius` metres.
    pub fn disc(self: *Picture, place: Place, radius: f32, color: Color) void {
        const middle = self.across(place);
        const reach = radius * self.scale;
        const area = self.window(.{ middle[0] - reach - 1, middle[1] - reach - 1 }, .{ middle[0] + reach + 1, middle[1] + reach + 1 });
        for (area.top..area.bottom) |row| for (area.left..area.right) |column| {
            const at = centre(column, row);
            const away = @sqrt((at[0] - middle[0]) * (at[0] - middle[0]) + (at[1] - middle[1]) * (at[1] - middle[1]));
            if (away < reach + 0.5) self.blend(@intCast(column), @intCast(row), color, reach + 0.5 - away);
        };
    }

    /// Someone standing at a place and looking along `facing`.
    pub fn figure(self: *Picture, place: Place, facing: Place, radius: f32, color: Color) void {
        self.disc(place, radius, color);
        const nose = [2]f32{ place[0] + facing[0] * radius, place[1] + facing[1] * radius };
        self.line(place, nose, @max(radius * self.scale * 0.22, 1), .{ 12, 14, 18, 230 });
    }

    /// Someone seen from the side who stands at a place.
    pub fn standing(self: *Picture, place: Place, radius: f32, height: f32, color: Color) void {
        const head = place[1] - @max(height - radius, radius);
        self.line(.{ place[0], place[1] - radius }, .{ place[0], head }, 2 * radius * self.scale, color);
    }

    /// Every polygon of the mesh whose ground lies between two heights, light
    /// where it is high, the edges drawn where it ends.
    pub fn ground(self: *Picture, mesh: *const Mesh, from: f32, to: f32) Allocator.Error!void {
        const Piece = struct {
            slot: u32,
            polygon: u32,
            middle: f32,

            fn before(_: void, left: @This(), right: @This()) bool {
                if (left.middle != right.middle) return left.middle < right.middle;
                if (left.slot != right.slot) return left.slot < right.slot;
                return left.polygon < right.polygon;
            }
        };
        var pieces: std.ArrayList(Piece) = .empty;
        defer pieces.deinit(self.allocator);
        var low = std.math.inf(f32);
        var high = -std.math.inf(f32);
        for (mesh.slots.items, 0..) |*slot, number| {
            if (!slot.used) continue;
            for (slot.tile.polygons, 0..) |*polygon, item| {
                var sum: f32 = 0;
                for (polygon.heights[0..polygon.count]) |height| sum += height;
                const middle = sum / @as(f32, @floatFromInt(polygon.count));
                if (!(middle >= from and middle <= to)) continue;
                low = @min(low, middle);
                high = @max(high, middle);
                try pieces.append(self.allocator, .{ .slot = @intCast(number), .polygon = @intCast(item), .middle = middle });
            }
        }
        std.mem.sort(Piece, pieces.items, {}, Piece.before);
        for (pieces.items) |piece| {
            const tile = &mesh.slots.items[piece.slot].tile;
            const polygon = &tile.polygons[piece.polygon];
            var corners: [tile_mod.max_corners]Place = undefined;
            for (0..polygon.count) |corner| corners[corner] = self.across(placeOf(mesh, tile, polygon.corners[corner]));
            const share = if (high - low > 0.01) (piece.middle - low) / (high - low) else 0.35;
            self.fill(corners[0..polygon.count], tinted(share, polygon.area));
        }
        for (pieces.items) |piece| {
            const tile = &mesh.slots.items[piece.slot].tile;
            const polygon = &tile.polygons[piece.polygon];
            for (0..polygon.count) |edge| {
                const one = placeOf(mesh, tile, polygon.corners[edge]);
                const other = placeOf(mesh, tile, polygon.corners[polygon.next(edge)]);
                const ends = mesh.endsAt(.{ .item = @intCast(piece.polygon), .slot = @intCast(piece.slot), .salt = mesh.slots.items[piece.slot].salt }, edge);
                if (ends) self.line(one, other, 1.6, outer_edge) else self.line(one, other, 1, inner_edge);
            }
        }
    }

    /// The ground of a side view, as the line it is walked along.
    pub fn profile(self: *Picture, mesh: *const Mesh) void {
        const cell = mesh.settings.cell;
        for (mesh.slots.items, 0..) |*slot, number| {
            if (!slot.used) continue;
            const left = @as(f32, @floatFromInt(slot.tile.x)) * settings_mod.tile_cells;
            for (slot.tile.polygons, 0..) |*polygon, item| {
                const ref: mesh_mod.Ref = .{ .item = @intCast(item), .slot = @intCast(number), .salt = slot.salt };
                var low: u32 = settings_mod.tile_cells;
                var high: u32 = 0;
                for (polygon.corners[0..polygon.count]) |corner| {
                    low = @min(low, corner[0]);
                    high = @max(high, corner[0]);
                }
                var before: ?Place = null;
                for (low..high + 1) |column| {
                    const x = (left + @as(f32, @floatFromInt(column))) * cell;
                    const height = mesh.heightIn(ref, .{ x, 0, settings_mod.side_z }) orelse {
                        before = null;
                        continue;
                    };
                    const place: Place = .{ x, -height };
                    if (before) |from| self.line(from, place, 4, tinted(0.75, polygon.area));
                    before = place;
                }
            }
        }
    }

    /// The inside of convex corners given in pixels.
    fn fill(self: *Picture, corners: []const Place, color: Color) void {
        var low = corners[0];
        var high = corners[0];
        for (corners[1..]) |corner| for (0..2) |lane| {
            low[lane] = @min(low[lane], corner[lane]);
            high[lane] = @max(high[lane], corner[lane]);
        };
        const area = self.window(low, high);
        for (area.top..area.bottom) |row| for (area.left..area.right) |column| {
            const at = centre(column, row);
            var turns: [2]bool = .{ false, false };
            for (corners, 0..) |corner, index| {
                const next = corners[if (index + 1 == corners.len) 0 else index + 1];
                const side = (next[0] - corner[0]) * (at[1] - corner[1]) - (next[1] - corner[1]) * (at[0] - corner[0]);
                if (side > 0) turns[0] = true;
                if (side < 0) turns[1] = true;
            }
            if (turns[0] and turns[1]) continue;
            self.blend(@intCast(column), @intCast(row), color, 1);
        };
    }

    /// The picture as a PNG file's bytes.
    pub fn encode(self: *const Picture) png.EncodeError![]u8 {
        return png.encodeRgba(self.allocator, self.width, self.height, std.mem.sliceAsBytes(self.pixels));
    }
};

/// Where a corner of a polygon is in the world.
fn placeOf(mesh: *const Mesh, tile: *const tile_mod.Tile, corner: [2]u8) Place {
    const cell = mesh.settings.cell;
    const x = @as(f32, @floatFromInt(tile.x)) * settings_mod.tile_cells + @as(f32, @floatFromInt(corner[0]));
    const z = @as(f32, @floatFromInt(tile.z)) * settings_mod.tile_cells + @as(f32, @floatFromInt(corner[1]));
    return .{ x * cell, z * cell };
}

/// The colour of ground: by its height, and another hue for each kind of it.
fn tinted(share: f32, area: u8) Color {
    var color: Color = .{ 0, 0, 0, 255 };
    // The first kind is plain ground; the others go round the wheel.
    const hues = [_][3]f32{ .{ 214, 148, 74 }, .{ 96, 128, 226 }, .{ 206, 92, 96 }, .{ 150, 176, 88 }, .{ 170, 110, 200 }, .{ 90, 180, 190 } };
    for (color[0..3], low_ground, high_ground, 0..) |*lane, low, high, index| {
        const plain = low + (high - low) * share;
        const value = if (area <= 1) plain else plain * 0.35 + hues[(area - 2) % hues.len][index] * 0.65;
        lane.* = @intFromFloat(@round(value));
    }
    return color;
}

fn centre(column: usize, row: usize) Place {
    return .{ @as(f32, @floatFromInt(column)) + 0.5, @as(f32, @floatFromInt(row)) + 0.5 };
}

/// Distance from a point to a stretch of line.
fn beside(at: Place, from: Place, to: Place) f32 {
    const along = [2]f32{ to[0] - from[0], to[1] - from[1] };
    const length = along[0] * along[0] + along[1] * along[1];
    const share = if (length > 0) @min(@max(((at[0] - from[0]) * along[0] + (at[1] - from[1]) * along[1]) / length, 0), 1) else 0;
    const x = at[0] - from[0] - along[0] * share;
    const z = at[1] - from[1] - along[1] * share;
    return @sqrt(x * x + z * z);
}
