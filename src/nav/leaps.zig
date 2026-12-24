//! Where a body can leave the ground: gaps it jumps over, edges it drops off
//! and, taken the other way, ledges it gets onto (docs/NAVIGATION.md →
//! "Links").
//!
//! From every edge of the ground this looks along the cells for the first place
//! to land on with nothing in the air between, and past that for each one that
//! is higher: over a street there is a way down into it and one across. What it
//! finds is a property of the level: whether an agent jumps that far is asked
//! when it looks for a way.
const std = @import("std");
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");
const polygons_mod = @import("polygons.zig");
const link_mod = @import("link.zig");
const crossing = @import("crossing.zig");

const Allocator = std.mem.Allocator;
const Settings = settings_mod.Settings;
const SolidField = voxels.SolidField;
const OpenField = open_field.OpenField;
const Link = link_mod.Link;
const none = open_field.none;
const tile_cells = settings_mod.tile_cells;

/// Metres of edge that share one link.
const spacing: f32 = 2;
/// Two links whose ends are both nearer than this are one.
const apart: f32 = 1;
/// Links one tile may have.
const most_links = 64;
/// A gap inside one floor is walked round unless that is at least this far.
const worth_it: f32 = 2;
/// Metres walked that leaving the ground is worth, and for each metre of height.
const effort: f32 = 2;
const effort_of_height: f32 = 0.5;
/// The speed a leap's height is worked out for.
const usual_speed: f32 = 3.5;
const usual_gravity: f32 = 9.81;
const slack: f32 = 0.005;
/// Cells past the first a drop lands on where there is room: a body that comes
/// down right beside a wall scrapes along it.
const clear_of_wall = 2;

const Leap = struct {
    from: u32,
    to: u32,
    /// The row across the direction it is in, and its cell along it.
    row: u32,
    cell: u32,
    gap: f32,
    run: u32 = 0,
};

/// The links that begin in the tile, made with `arena`.
pub fn find(
    arena: Allocator,
    settings: *const Settings,
    solids: *const SolidField,
    field: *const OpenField,
    labels: []const u32,
    polygons: []const polygons_mod.Polygon,
) Allocator.Error![]Link {
    if (settings.leap_cells == 0 or polygons.len == 0) return &.{};
    const finder: Finder = .{ .settings = settings, .solids = solids, .field = field, .labels = labels, .polygons = polygons };
    var links: std.ArrayList(Link) = .empty;
    for (0..4) |side| {
        // Nobody leaps along the depth of a side view.
        if (settings.flat and side & 1 == 1) continue;
        var leaps: std.ArrayList(Leap) = .empty;
        try finder.edges(arena, @intCast(side), &leaps);
        try finder.choose(arena, leaps.items, &links);
    }
    if (settings.flat) for (links.items) |*link| {
        link.from[2] = settings_mod.side_z;
        link.to[2] = settings_mod.side_z;
    };
    return links.items;
}

const Finder = struct {
    settings: *const Settings,
    solids: *const SolidField,
    field: *const OpenField,
    labels: []const u32,
    polygons: []const polygons_mod.Polygon,

    /// Every leap off an edge of the ground towards one side, a row at a time.
    fn edges(self: *const Finder, arena: Allocator, direction: u2, leaps: *std.ArrayList(Leap)) Allocator.Error!void {
        const field = self.field;
        const pad = field.grid.pad;
        const along_x = direction & 1 == 0;
        for (0..tile_cells) |row| for (0..tile_cells) |cell| {
            const x = pad + @as(u32, @intCast(if (along_x) cell else row));
            const z = pad + @as(u32, @intCast(if (along_x) row else cell));
            const column = field.grid.columnAt(x, z);
            for (field.starts[column]..field.starts[column + 1]) |index| {
                const span: u32 = @intCast(index);
                if (!field.open[span] or self.labels[span] == 0 or field.openLink(span, direction) != none) continue;
                try self.landings(arena, span, direction, @intCast(row), @intCast(cell), leaps);
            }
        };
    }

    /// The places to land on straight ahead, each higher than the ones before it.
    fn landings(self: *const Finder, arena: Allocator, start: u32, direction: u2, row: u32, cell: u32, leaps: *std.ArrayList(Leap)) Allocator.Error!void {
        const field = self.field;
        const size = &self.settings.size;
        const step = size.step + slack;
        const from = field.spans[start];
        const floor = from.top.floor;
        const deepest = @max(self.settings.leaps.drop, self.settings.leaps.up) + slack;
        const clear_of_edge = size.radius / self.settings.cell - 0.1;
        // Where its own ground ends, in cells from the middle of its own.
        var edge: f32 = 0.5;
        var level: ?f32 = floor;
        var highest = -std.math.inf(f32);
        for (1..self.settings.leap_cells + 1) |index| {
            const steps: u32 = @intCast(index);
            const column = open_field.columnBeside(&field.grid, from.column, direction, steps) orelse return;
            if (self.isWalled(column, floor + step, floor + size.height - slack)) return;
            if (level) |height| {
                level = null;
                if (self.groundNear(column, height, step)) |top| {
                    level = top.floor;
                    edge = @as(f32, @floatFromInt(steps)) - 0.5 + reachOf(&top.footprint, direction)[1];
                }
            }
            var at = field.starts[column + 1];
            while (at > field.starts[column]) {
                at -= 1;
                if (!field.open[at]) continue;
                const height = field.spans[at].top.floor;
                const fall = floor - height;
                if (fall < -step) continue;
                if (fall > deepest or height <= highest + step) break;
                // Nobody lands under the edge they stand on, or half under it.
                if (fall > step and @as(f32, @floatFromInt(steps)) - edge < clear_of_edge) break;
                const found = self.leapTo(start, at, direction, steps, edge);
                // Over what sticks out below there may be room farther out.
                if (found == null and fall > step) break;
                highest = height;
                var leap = found orelse break;
                leap.row = row;
                leap.cell = cell;
                try leaps.append(arena, leap);
                break;
            }
            // Nothing past level ground is higher than where it stands.
            if (highest >= floor - step) return;
        }
    }

    /// The place a body that drops comes down on: as far from the wall as there
    /// is room, a few cells at most.
    fn clearOf(self: *const Finder, first: u32, direction: u2) u32 {
        var at = first;
        for (0..clear_of_wall) |_| {
            const next = self.field.openLink(at, direction);
            if (next == none) break;
            at = next;
        }
        return at;
    }

    fn leapTo(self: *const Finder, start: u32, end: u32, direction: u2, steps: u32, edge: f32) ?Leap {
        const field = self.field;
        const step = self.settings.size.step + slack;
        const from = &field.spans[start];
        const to = &field.spans[end];
        const fall = from.top.floor - to.top.floor;
        const far = @as(f32, @floatFromInt(steps)) * self.settings.cell;
        if (fall <= step) {
            // The other side of a level gap finds the same leap.
            if (direction == 0 or direction == 3) return null;
            if (self.labels[start] == self.labels[end] and far < worth_it) return null;
        }
        // Where the ground it lands on begins.
        var begin = @as(f32, @floatFromInt(steps)) - 0.5;
        var level = to.top.floor;
        var back = steps;
        while (back > 0) : (back -= 1) {
            const column = open_field.columnBeside(&field.grid, from.column, direction, back) orelse break;
            const top = self.groundNear(column, level, step) orelse break;
            level = top.floor;
            begin = @as(f32, @floatFromInt(back)) - 0.5 + reachOf(&top.footprint, direction)[0];
        }
        // The ground beside a wall that ends inside a cell is only seen from the next one on.
        const apart_by = begin - edge;
        const gap = if (fall > step and apart_by <= 1) 0 else @max(apart_by, 0) * self.settings.cell;
        if (gap > self.settings.leaps.far + slack) return null;
        if (!self.isFree(from, to, direction, steps, far)) return null;
        return .{ .from = start, .to = if (fall > step) self.clearOf(end, direction) else end, .row = 0, .cell = 0, .gap = gap };
    }

    /// True when nothing stands or hangs in the way of the body on its way over.
    fn isFree(self: *const Finder, from: *const open_field.Span, to: *const open_field.Span, direction: u2, steps: u32, far: f32) bool {
        const size = &self.settings.size;
        const fall = from.top.floor - to.top.floor;
        const kind: link_mod.Kind = if (fall > size.step) .drop else .jump;
        const launch = crossing.launchFor(kind, -fall, far, usual_speed, usual_gravity);
        const head = @max(from.top.floor, to.top.floor) + @max(launch * launch / (2 * usual_gravity), crossing.clearance) + size.height - slack;
        const wide: i32 = @intCast(self.settings.reach -| 1);
        const side: u2 = direction +% 1;
        for (1..steps + 1) |index| {
            const share = (@as(f32, @floatFromInt(index)) - 0.5) / @as(f32, @floatFromInt(steps));
            // Falling it follows an arc, and gets over what is a step high at most.
            const feet = from.top.floor - @max(fall, 0) * share * share + size.step + slack;
            const ahead = open_field.columnBeside(&self.field.grid, from.column, direction, @intCast(index)) orelse return false;
            var off = -wide;
            while (off <= wide) : (off += 1) {
                const turn = if (off < 0) open_field.opposite(side) else side;
                const column = open_field.columnBeside(&self.field.grid, ahead, turn, @abs(off)) orelse return false;
                if (self.isWalled(column, feet, head)) return false;
            }
        }
        return true;
    }

    /// True when a column has something solid between two heights.
    fn isWalled(self: *const Finder, column: u32, low: f32, high: f32) bool {
        for (self.solids.column(column)) |*solid| {
            if (solid.max > low and solid.min < high) return true;
        }
        return false;
    }

    /// The top of a column within `step` of a height.
    fn groundNear(self: *const Finder, column: u32, height: f32, step: f32) ?*const voxels.Top {
        for (self.solids.column(column)) |*solid| {
            if (@abs(solid.top.floor - height) <= step) return &solid.top;
        }
        return null;
    }

    // ─── Which of them ───────────────────────────────────────────────────────

    /// One link for every so many metres of an edge, in the middle of its part.
    fn choose(self: *const Finder, arena: Allocator, leaps: []Leap, links: *std.ArrayList(Link)) Allocator.Error!void {
        var lengths: std.ArrayList(u32) = .empty;
        var row_start: usize = 0;
        var row_before: usize = 0;
        for (leaps, 0..) |*leap, index| {
            if (index > 0 and leaps[index - 1].row != leap.row) {
                row_before = row_start;
                row_start = index;
            }
            leap.run = none;
            for (leaps[row_before..row_start]) |*beside| {
                if (beside.row + 1 != leap.row or !self.isSameEdge(beside, leap)) continue;
                leap.run = beside.run;
                break;
            }
            if (leap.run == none) {
                leap.run = @intCast(lengths.items.len);
                try lengths.append(arena, 0);
            }
            lengths.items[leap.run] += 1;
        }
        const seen = try arena.alloc(u32, lengths.items.len);
        @memset(seen, 0);
        for (leaps) |*leap| {
            const length = lengths.items[leap.run];
            const place = seen[leap.run];
            seen[leap.run] += 1;
            const parts: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(length)) * self.settings.cell / spacing))));
            // The middle of each part.
            const part = place * parts / length;
            if (place != (2 * part + 1) * length / (2 * parts)) continue;
            if (links.items.len == most_links) return;
            try self.add(arena, leap, links);
        }
    }

    fn isSameEdge(self: *const Finder, left: *const Leap, right: *const Leap) bool {
        const step = self.settings.size.step + slack;
        const spans = self.field.spans;
        const off = @max(left.cell, right.cell) - @min(left.cell, right.cell);
        return off <= 2 and @abs(spans[left.from].top.floor - spans[right.from].top.floor) <= step and
            @abs(spans[left.to].top.floor - spans[right.to].top.floor) <= step;
    }

    fn add(self: *const Finder, arena: Allocator, leap: *const Leap, links: *std.ArrayList(Link)) Allocator.Error!void {
        const from = self.placeOf(leap.from);
        const to = self.placeOf(leap.to);
        for (links.items) |*other| {
            if (isNear(other.from, from) and isNear(other.to, to)) return;
        }
        const fall = from[1] - to[1];
        const polygon = self.polygonUnder(leap.from) orelse return;
        try links.append(arena, .{
            .from = from,
            .to = to,
            .kind = if (fall > self.settings.size.step + slack) .drop else .jump,
            .both = true,
            .gap = leap.gap,
            .cost = effort + effort_of_height * @abs(fall),
            .polygon = polygon,
        });
    }

    fn isNear(left: [3]f32, right: [3]f32) bool {
        const x = left[0] - right[0];
        const y = left[1] - right[1];
        const z = left[2] - right[2];
        return x * x + y * y + z * z < apart * apart;
    }

    fn placeOf(self: *const Finder, span: u32) [3]f32 {
        const cell = self.field.cellOf(span);
        const half = self.settings.cell * 0.5;
        return .{ self.field.grid.edgeX(cell[0]) + half, self.field.spans[span].top.floor, self.field.grid.edgeZ(cell[1]) + half };
    }

    /// The polygon a span is drawn in, or the nearest of its region: outlines
    /// are drawn straighter than the cells they go round.
    fn polygonUnder(self: *const Finder, span: u32) ?u16 {
        const cell = self.field.cellOf(span);
        const pad: f32 = @floatFromInt(self.field.grid.pad);
        const x = @as(f32, @floatFromInt(cell[0])) - pad + 0.5;
        const z = @as(f32, @floatFromInt(cell[1])) - pad + 0.5;
        var best: ?u16 = null;
        var nearest = std.math.inf(f32);
        for (self.polygons, 0..) |*polygon, index| {
            if (polygon.region != self.labels[span]) continue;
            const distance = distanceTo(polygon, x, z);
            if (distance >= nearest) continue;
            nearest = distance;
            best = @intCast(index);
        }
        return best;
    }
};

/// The squared distance from a point to a polygon, 0 inside it; in cells.
fn distanceTo(polygon: *const polygons_mod.Polygon, x: f32, z: f32) f32 {
    const corners = polygon.corners[0..polygon.count];
    var nearest = std.math.inf(f32);
    var inside = true;
    for (corners, 0..) |*corner, index| {
        const next = &corners[if (index + 1 == corners.len) 0 else index + 1];
        const from = [2]f32{ @floatFromInt(corner.x), @floatFromInt(corner.z) };
        const along = [2]f32{ @as(f32, @floatFromInt(next.x)) - from[0], @as(f32, @floatFromInt(next.z)) - from[1] };
        const off = [2]f32{ x - from[0], z - from[1] };
        if (along[0] * off[1] - along[1] * off[0] < 0) inside = false;
        const length = along[0] * along[0] + along[1] * along[1];
        const share = if (length > 0) @min(@max((off[0] * along[0] + off[1] * along[1]) / length, 0), 1) else 0;
        const gap = [2]f32{ off[0] - along[0] * share, off[1] - along[1] * share };
        nearest = @min(nearest, gap[0] * gap[0] + gap[1] * gap[1]);
    }
    return if (inside) 0 else nearest;
}

/// Where something in a cell begins and ends for whoever comes from the side
/// opposite to `direction`, in cells from the cell's near edge.
fn reachOf(footprint: *const voxels.Footprint, direction: u2) [2]f32 {
    const axis: usize = direction & 1;
    const low = @as(f32, @floatFromInt(footprint.low[axis])) / 255;
    const high = @as(f32, @floatFromInt(footprint.high[axis])) / 255;
    return if (direction == 1 or direction == 2) .{ low, high } else .{ 1 - high, 1 - low };
}

test {
    _ = @import("leaps_tests.zig");
}
