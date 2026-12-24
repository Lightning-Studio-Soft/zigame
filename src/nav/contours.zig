//! The outlines of a tile's regions, drawn along the cells and then pulled
//! straight (docs/NAVIGATION.md → "How the ground is found", step 4).
//!
//! The edge two regions share is walked from both sides. Both have to end up
//! with the same corners, or the polygons on either side would not meet: a
//! stretch ends where the walk of either side turns off, and the corner kept is
//! the farthest one from the line, the same one from either end.
const std = @import("std");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");
const regions_mod = @import("regions.zig");

const Allocator = std.mem.Allocator;
const OpenField = open_field.OpenField;
const Regions = regions_mod.Regions;
const none = open_field.none;

/// What an outline's edge has on its other side: a wall or a drop, another
/// region (its number), or the next tile on one side.
pub const wall: u32 = 0;
/// `first_side + direction`: the tile beside this one.
pub const first_side: u32 = 0xffff_fff0;

pub fn sideOf(beyond: u32) ?u2 {
    return if (beyond >= first_side) @intCast(beyond - first_side) else null;
}

/// How closely an outline follows its cells. A region whose outline would cross
/// itself is drawn again one step closer.
pub const Closeness = enum(u8) {
    straight = 0,
    near = 1,
    exact = 2,

    /// Twice the squared distance, in cells, a corner may be left off a line.
    fn allowed(self: Closeness) i64 {
        return switch (self) {
            .straight => 3,
            .near => 1,
            .exact => 0,
        };
    }
};

pub const Corner = struct {
    /// Cells from the tile's own corner, 0 to `tile_cells`.
    x: i32,
    z: i32,
    y: f32,
    /// What lies past the edge from this corner to the next.
    beyond: u32,
};

/// One closed outline with the region on its left (x to the right, z up).
pub const Loop = struct {
    region: u32,
    corners: []Corner,
};

/// The edges of a region's cells, joined end to end, before they are straightened.
pub const Outlines = struct {
    /// Loops in the order of their region.
    loops: []Loop,
    /// For each corner of each loop: true when it has to stay.
    kept: [][]bool,
    /// The first loop of each region, from 0 to `count + 1`.
    starts: []u32,
};

/// What lies past one side of a span of region `label`.
fn beyondOf(field: *const OpenField, regions: *const Regions, span: u32, direction: u2) u32 {
    const next = field.openLink(span, direction);
    if (next == none) return wall;
    const cell = field.cellOf(next);
    if (!field.grid.isOwn(cell[0], cell[1])) return first_side + @as(u32, direction);
    return regions.labels[next];
}

/// One edge of a cell, as a walk along a region's outline meets it.
const Step = struct {
    span: u32,
    direction: u2,

    fn eql(self: Step, other: Step) bool {
        return self.span == other.span and self.direction == other.direction;
    }
};

/// The next edge of the outline of the span's region, turning right wherever it
/// can: the region stays on the right of the walk.
fn follow(field: *const OpenField, labels: []const u32, from: Step) Step {
    const label = labels[from.span];
    var span = from.span;
    var direction = from.direction +% 1;
    // Round one corner there are at most four cells.
    for (0..4) |_| {
        const next = field.openLink(span, direction);
        if (next == none or labels[next] != label) break;
        span = next;
        direction = direction -% 1;
    }
    return .{ .span = span, .direction = direction };
}

/// True when the walk along the other side passes these two edges one after the
/// other too, so the corner between them is free to go.
fn sharedBeyond(field: *const OpenField, labels: []const u32, first: Step, second: Step) bool {
    const near = field.openLink(first.span, first.direction);
    const far = field.openLink(second.span, second.direction);
    if (near == none or far == none) return false;
    const back = follow(field, labels, .{ .span = far, .direction = open_field.opposite(second.direction) });
    return back.eql(.{ .span = near, .direction = open_field.opposite(first.direction) });
}

/// Where the edge begins on the walk, in cells from the tile's corner, with the
/// height of the ground there.
fn cornerOf(field: *const OpenField, step: Step, beyond: u32) Corner {
    const cell = field.cellOf(step.span);
    const pad: i32 = @intCast(field.grid.pad);
    // Where the edge begins: −x at the cell's near corner, then round it.
    const corner_x: i32 = if (step.direction == 2 or step.direction == 3) 1 else 0;
    const corner_z: i32 = if (step.direction == 1 or step.direction == 2) 1 else 0;
    const top = &field.spans[step.span].top;
    const half = field.grid.cell * 0.5;
    const rise = top.slope_x * (if (corner_x == 1) half else -half) + top.slope_z * (if (corner_z == 1) half else -half);
    return .{
        .x = @as(i32, @intCast(cell[0])) - pad + corner_x,
        .z = @as(i32, @intCast(cell[1])) - pad + corner_z,
        .y = @min(@max(top.floor + rise, top.low), top.high),
        .beyond = beyond,
    };
}

/// Walk round every region.
pub fn trace(arena: Allocator, field: *const OpenField, regions: *const Regions) Allocator.Error!Outlines {
    const labels = regions.labels;
    const walked = try arena.alloc([4]bool, field.spans.len);
    @memset(walked, .{ false, false, false, false });
    var loops: std.ArrayList(Loop) = .empty;
    var kept: std.ArrayList([]bool) = .empty;
    var corners: std.ArrayList(Corner) = .empty;
    var stays: std.ArrayList(bool) = .empty;

    for (labels, 0..) |label, index| {
        if (label == 0) continue;
        for (0..4) |side| {
            const start: Step = .{ .span = @intCast(index), .direction = @intCast(side) };
            if (walked[index][side]) continue;
            if (beyondOf(field, regions, start.span, start.direction) == label) continue;
            corners.clearRetainingCapacity();
            stays.clearRetainingCapacity();
            var at = start;
            var beyond = beyondOf(field, regions, at.span, at.direction);
            while (true) {
                walked[at.span][at.direction] = true;
                const next = follow(field, labels, at);
                const next_beyond = beyondOf(field, regions, next.span, next.direction);
                try corners.append(arena, cornerOf(field, at, beyond));
                // Whether the corner at this edge's END stays: it is the next edge's beginning.
                const is_region = beyond != wall and sideOf(beyond) == null;
                try stays.append(arena, next_beyond != beyond or (is_region and !sharedBeyond(field, labels, at, next)));
                // Every edge has one before it and one after it, so the first edge met twice is the first one.
                if (walked[next.span][next.direction]) break;
                at = next;
                beyond = next_beyond;
            }
            try kept.append(arena, try turnedRound(arena, corners.items, stays.items));
            try loops.append(arena, .{ .region = label, .corners = try arena.dupe(Corner, corners.items) });
        }
    }
    return sortByRegion(arena, loops.items, kept.items, regions.count);
}

/// The walk kept its region on the right; turn it round so that the region is
/// on the left, each corner keeping the edge that now begins there. Returns
/// which corners stay.
fn turnedRound(arena: Allocator, corners: []Corner, ends: []const bool) Allocator.Error![]bool {
    const count = corners.len;
    const kept = try arena.alloc(bool, count);
    const walk = try arena.dupe(Corner, corners);
    for (corners, kept, 0..) |*corner, *stays, index| {
        // Corner `at` begins edge `at` and ends edge `at - 1`, which begins here once turned.
        const at = count - 1 - index;
        const before = if (at == 0) count - 1 else at - 1;
        corner.* = walk[at];
        corner.beyond = walk[before].beyond;
        stays.* = ends[before];
    }
    return kept;
}

fn sortByRegion(arena: Allocator, loops: []Loop, kept: [][]bool, count: u32) Allocator.Error!Outlines {
    const starts = try arena.alloc(u32, count + 2);
    @memset(starts, 0);
    for (loops) |loop| starts[loop.region + 1] += 1;
    for (1..starts.len) |index| starts[index] += starts[index - 1];
    const cursor = try arena.dupe(u32, starts);
    const sorted = try arena.alloc(Loop, loops.len);
    const sorted_kept = try arena.alloc([]bool, loops.len);
    for (loops, kept) |loop, stays| {
        const slot = &cursor[loop.region];
        sorted[slot.*] = loop;
        sorted_kept[slot.*] = stays;
        slot.* += 1;
    }
    return .{ .loops = sorted, .kept = sorted_kept, .starts = starts };
}

/// One loop with the corners it can do without left out. `closeness` holds a
/// step for every region; an edge between two regions is drawn as closely as
/// the closer of the two asks, so both draw it alike.
pub fn straighten(arena: Allocator, loop: *const Loop, kept: []const bool, closeness: []const Closeness) Allocator.Error![]Corner {
    const corners = loop.corners;
    const count = corners.len;
    const stays = try arena.dupe(bool, kept);
    if (std.mem.indexOfScalar(bool, stays, true) == null) {
        // Nothing on the way says where to begin: the two corners farthest
        // apart, which are the same ones for a walk along the other side.
        var lowest: usize = 0;
        var highest: usize = 0;
        for (corners, 0..) |*corner, index| {
            if (isBefore(corner, &corners[lowest])) lowest = index;
            if (isBefore(&corners[highest], corner)) highest = index;
        }
        stays[lowest] = true;
        stays[highest] = true;
    }
    const first = std.mem.indexOfScalar(bool, stays, true).?;
    var ranges: std.ArrayList([2]usize) = .empty;
    var from = first;
    while (true) {
        var to = from + 1;
        while (!stays[to % count]) to += 1;
        const beyond = corners[from % count].beyond;
        const other = if (beyond != wall and sideOf(beyond) == null) closeness[beyond] else .straight;
        const allowed = @min(closeness[loop.region].allowed(), other.allowed());
        try ranges.append(arena, .{ from, to });
        while (ranges.pop()) |range| {
            const split = farthest(corners, range[0], range[1], allowed) orelse continue;
            stays[split % count] = true;
            try ranges.append(arena, .{ range[0], split });
            try ranges.append(arena, .{ split, range[1] });
        }
        from = to;
        if (from % count == first) break;
    }
    var result: std.ArrayList(Corner) = .empty;
    for (corners, stays) |corner, stay| if (stay) try result.append(arena, corner);
    return result.items;
}

fn isBefore(left: *const Corner, right: *const Corner) bool {
    return if (left.x != right.x) left.x < right.x else left.z < right.z;
}

/// The corner between two others that is farthest from the line through them,
/// or null when none is farther than allowed. In whole numbers, and the same
/// corner whichever end the walk began at.
fn farthest(corners: []const Corner, from: usize, to: usize, allowed: i64) ?usize {
    const count = corners.len;
    const start = corners[from % count];
    const end = corners[to % count];
    const along_x: i64 = end.x - start.x;
    const along_z: i64 = end.z - start.z;
    const length = along_x * along_x + along_z * along_z;
    const scale = @max(length, 1);
    var best: ?usize = null;
    var most: i64 = 0;
    var index = from + 1;
    while (index < to) : (index += 1) {
        const corner = &corners[index % count];
        const away_x: i64 = corner.x - start.x;
        const away_z: i64 = corner.z - start.z;
        const share = away_x * along_x + away_z * along_z;
        // Squared distance times `scale`.
        const distance = if (share <= 0)
            (away_x * away_x + away_z * away_z) * scale
        else if (share >= length) beyond: {
            const past_x: i64 = corner.x - end.x;
            const past_z: i64 = corner.z - end.z;
            break :beyond (past_x * past_x + past_z * past_z) * scale;
        } else across: {
            const cross = away_x * along_z - away_z * along_x;
            break :across cross * cross;
        };
        if (distance * 2 <= allowed * scale) continue;
        if (distance > most or (distance == most and isBefore(corner, &corners[best.? % count]))) {
            most = distance;
            best = index;
        }
    }
    return best;
}
