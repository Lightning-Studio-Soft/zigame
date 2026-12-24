//! Where bodies can't pass each other, or only just: doorways, gates, planks,
//! corridors (docs/NAVIGATION.md → "Doorways").
//!
//! The mesh is drawn for a body's middle, so ground takes two abreast when
//! their middles fit a whole body apart. A cell is narrow when the ground ends
//! on both sides of it, along either axis or a diagonal, with less than that
//! between the two ends, and tight when four don't fit. It is kept as a bit a
//! cell for each: a polygon may run from a doorway far into the room behind it.
const std = @import("std");
const settings_mod = @import("settings.zig");
const open_field = @import("open_field.zig");
const regions_mod = @import("regions.zig");

const Allocator = std.mem.Allocator;
const OpenField = open_field.OpenField;
const Regions = regions_mod.Regions;
const tile_cells = settings_mod.tile_cells;

/// How many go side by side.
pub const Room = enum(u8) {
    /// Four or more.
    wide = 0,
    /// Two or three.
    tight = 1,
    /// One.
    narrow = 2,
};

/// The cells of one layer without room for four, a bit each, row by row, and
/// those of them without room for two.
pub const Cells = struct {
    tight: [tile_cells]u64 = @splat(0),
    narrow: [tile_cells]u64 = @splat(0),

    pub fn at(self: *const Cells, column: u6, row: usize) Room {
        if (self.narrow[row] >> column & 1 != 0) return .narrow;
        return if (self.tight[row] >> column & 1 != 0) .tight else .wide;
    }
};

/// How far the ground of a layer goes on inward from each cell along the sides
/// of its tile (−x, +z, +x, −z), in cells; 0 where there is none, and any number
/// over `Limits.tight` is far enough. An opening across the border of two tiles
/// is as wide as both parts together.
pub const Sides = [4][tile_cells]u8;

/// How many cells of ground side by side are room for less than two, and for
/// less than four.
pub const Limits = struct {
    narrow: u32,
    tight: u32,

    pub fn of(settings: *const settings_mod.Settings) Limits {
        // Two who just fit scrape past each other: that is narrow too.
        const bodies = settings.size.radius / settings.cell;
        return .{
            .narrow = @intFromFloat(@min(@ceil(2 * bodies - 0.05), 250)),
            .tight = @intFromFloat(@min(@ceil(6 * bodies - 0.05), 250)),
        };
    }

    pub fn room(self: Limits, width: u32) Room {
        return if (width <= self.narrow) .narrow else if (width <= self.tight) .tight else .wide;
    }
};

/// The cell a point is in, given in cells from the tile's corner. One on the
/// edge may be a hair past it; one farther off is another tile's.
pub fn cellAt(x: f32, z: f32) ?[2]u6 {
    const past: f32 = tile_cells + 1;
    if (!(x >= -1 and x <= past and z >= -1 and z <= past)) return null;
    const last: f32 = tile_cells - 1;
    return .{ @intFromFloat(@min(@max(x, 0), last)), @intFromFloat(@min(@max(z, 0), last)) };
}

comptime {
    std.debug.assert(tile_cells == @bitSizeOf(u64));
}

/// "This layer has no such cells."
pub const none: u8 = 255;

/// The narrow and tight cells of every layer that has any. `first` gets each
/// layer's place in the list, or `none`.
pub fn find(arena: Allocator, settings: *const settings_mod.Settings, field: *const OpenField, regions: *const Regions, layer_of: []const u8, first: []u8) Allocator.Error![]Cells {
    @memset(first, none);
    const limits: Limits = .of(settings);
    const most = limits.tight;
    const far = if (regions.mixed) try regions_mod.distances(arena, field, .any) else regions.far;
    var cells: std.ArrayList(Cells) = .empty;
    for (far, regions.labels, 0..) |distance, label, index| {
        // The middle of an opening is no farther from its sides than half of it.
        if (label == 0 or distance > most / 2 + 1) continue;
        const span: u32 = @intCast(index);
        var width = most + 1;
        var across: *const Axis = undefined;
        for (&axes) |*axis| {
            const found = runOf(field, span, axis, most);
            if (found >= width) continue;
            width = found;
            across = axis;
        }
        if (width > most) continue;
        // In the tip of a corner it is narrow, and there is no way on.
        const onward = &axes[across.square];
        const depth = (width * 500 + onward.step - 1) / onward.step;
        if (!goesOn(field, span, onward.one, depth) or !goesOn(field, span, onward.other, depth)) continue;
        const layer = layer_of[label];
        if (first[layer] == none) {
            if (cells.items.len == none) continue;
            first[layer] = @intCast(cells.items.len);
            try cells.append(arena, .{});
        }
        const cell = field.cellOf(span);
        const own = &cells.items[first[layer]];
        const row = cell[1] - field.grid.pad;
        const bit = @as(u64, 1) << @intCast(cell[0] - field.grid.pad);
        own.tight[row] |= bit;
        if (width <= limits.narrow) own.narrow[row] |= bit;
    }
    // The mesh reaches a little past the ground's cells, and a way round a
    // corner runs along its very edge: there it is as narrow as beside it.
    const ground = try arena.alloc(Rows, cells.items.len);
    @memset(ground, @splat(0));
    for (regions.labels, 0..) |label, index| {
        if (label == 0 or first[layer_of[label]] == none) continue;
        const cell = field.cellOf(@intCast(index));
        ground[first[layer_of[label]]][cell[1] - field.grid.pad] |= @as(u64, 1) << @intCast(cell[0] - field.grid.pad);
    }
    for (cells.items, ground) |*own, *known| {
        own.tight = spread(&own.tight, known);
        own.narrow = spread(&own.narrow, known);
    }
    return cells.items;
}

const Rows = [tile_cells]u64;

/// `cells`, and those past the edge of the `ground` whose neighbours on it all
/// are among them: the tip of a corner makes nothing round it narrow.
fn spread(cells: *const Rows, ground: *const Rows) Rows {
    var others: Rows = undefined;
    for (&others, ground, cells) |*row, own, chosen| row.* = own & ~chosen;
    var wider = cells.*;
    for (&wider, ground, 0..) |*row, own, number| {
        const across = beside(cells, number, false) & ~beside(&others, number, false);
        const corner = beside(cells, number, true) & ~beside(&others, number, true) & ~beside(ground, number, false);
        row.* |= (across | corner) & ~own;
    }
    return wider;
}

/// The cells of a row that have one of `cells` next to them, across the corner
/// too or only side by side.
fn beside(cells: *const Rows, number: usize, corners: bool) u64 {
    const above = if (number > 0) cells[number - 1] else 0;
    const below = if (number + 1 < tile_cells) cells[number + 1] else 0;
    const middle = if (corners) cells[number] | above | below else cells[number];
    return middle << 1 | middle >> 1 | above | below;
}

/// How far the ground of each layer goes on from the sides of the tile.
pub fn sidesOf(arena: Allocator, settings: *const settings_mod.Settings, field: *const OpenField, labels: []const u32, layer_of: []const u8, layers: usize) Allocator.Error![]Sides {
    const sides = try arena.alloc(Sides, layers);
    for (sides) |*side| side.* = @splat(@splat(0));
    const most = Limits.of(settings).tight;
    for (labels, 0..) |label, index| {
        if (label == 0) continue;
        const cell = field.cellOf(@intCast(index));
        const column = cell[0] - field.grid.pad;
        const row = cell[1] - field.grid.pad;
        const last = tile_cells - 1;
        for ([4]u32{ column, last - row, last - column, row }, 0..) |off, side| {
            if (off != 0) continue;
            const inward: u2 = @intCast((side + 2) % 4);
            var at: u32 = @intCast(index);
            var count: u8 = 1;
            while (count <= most) : (count += 1) {
                at = field.openLink(at, inward);
                if (at == open_field.none) break;
            }
            sides[layer_of[label]][side][if (side % 2 == 0) row else column] = count;
        }
    }
    return sides;
}

/// A line across the cells: a way is one direction twice, or two for a step
/// across the corner; `step` is how long that is, in thousandths of a cell, and
/// `square` the axis at a right angle to it.
const Axis = struct { one: [2]u2, other: [2]u2, step: u32, square: u2 };

const axes = [4]Axis{
    .{ .one = .{ 2, 2 }, .other = .{ 0, 0 }, .step = 1000, .square = 1 },
    .{ .one = .{ 1, 1 }, .other = .{ 3, 3 }, .step = 1000, .square = 0 },
    .{ .one = .{ 2, 1 }, .other = .{ 0, 3 }, .step = 1415, .square = 3 },
    .{ .one = .{ 2, 3 }, .other = .{ 0, 1 }, .step = 1415, .square = 2 },
};

/// How long the open ground through `span` is along an axis, in cells, or more
/// than `most`.
fn runOf(field: *const OpenField, span: u32, axis: *const Axis, most: u32) u32 {
    const enough = most * 1000 / axis.step;
    var count: u32 = 1;
    for ([2][2]u2{ axis.one, axis.other }) |way| {
        var at = span;
        while (step(field, at, way)) |next| {
            at = next;
            count += 1;
            // Where the tile does not know the ground it may go on for ever.
            if (count > enough or !knows(field, at)) return most + 1;
        }
    }
    return (count * axis.step + 999) / 1000;
}

/// Whether the ground goes on that way for so many steps, or as far as the tile knows.
fn goesOn(field: *const OpenField, span: u32, way: [2]u2, steps: u32) bool {
    var at = span;
    for (0..steps) |_| {
        at = step(field, at, way) orelse return false;
        if (!knows(field, at)) break;
    }
    return true;
}

/// Whether a tile is right about where the ground ends there. Farther out, what
/// takes ground away may stand past the border it was built with.
fn knows(field: *const OpenField, span: u32) bool {
    const first = field.grid.pad - settings_mod.known_border;
    const cell = field.cellOf(span);
    return @min(cell[0], cell[1]) >= first and @max(cell[0], cell[1]) < field.grid.side - first;
}

fn step(field: *const OpenField, span: u32, way: [2]u2) ?u32 {
    const first = field.openLink(span, way[0]);
    if (way[0] == way[1]) return if (first == open_field.none) null else first;
    if (first != open_field.none) {
        const corner = field.openLink(first, way[1]);
        if (corner != open_field.none) return corner;
    }
    const second = field.openLink(span, way[1]);
    if (second == open_field.none) return null;
    const corner = field.openLink(second, way[0]);
    return if (corner == open_field.none) null else corner;
}

test {
    _ = @import("narrows_tests.zig");
}
