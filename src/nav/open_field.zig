//! Where one body fits: the open space above the solids of a tile, joined into
//! floors, and what is left of them once the body's radius is taken off
//! (docs/NAVIGATION.md → "How the ground is found", step 2).
//!
//! A cell stays when its **centre** is a place the body may stand: a whole
//! radius from everything it can't step over and can't walk under, and half a
//! radius from the edge of a drop. The distances go to the footprint of the
//! wall inside its cell, not to the cell, so a doorway passes the body or does
//! not whatever its place on the grid.
const std = @import("std");
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");

const Allocator = std.mem.Allocator;
const Settings = settings_mod.Settings;
const Grid = voxels.Grid;
const Footprint = voxels.Footprint;
const Solid = voxels.Solid;
const SolidField = voxels.SolidField;
const Top = voxels.Top;

/// "No span": beyond an edge, or nothing there.
pub const none: u32 = std.math.maxInt(u32);

/// Slack, in metres, on every height and distance asked of the body: ground
/// built to exactly the body's size is ground.
const slack: f32 = 0.002;

/// The four sides of a cell: −x, +z, +x, −z. `turn` right is one further.
pub const step_x = [4]i32{ -1, 0, 1, 0 };
pub const step_z = [4]i32{ 0, 1, 0, -1 };

pub fn opposite(direction: u2) u2 {
    return direction +% 2;
}

/// One floor in one column: what is walked on and how high the room over it is.
pub const Span = struct {
    column: u32,
    top: Top,
    ceiling: f32,
};

/// A box in the level that changes the kind of ground inside it, or closes it.
pub const Volume = struct {
    centre: [3]f32,
    /// The box's own axes, each of length one.
    axes: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    half: [3]f32,
    /// The kind of ground inside; 0 closes it to everybody.
    area: u8,

    /// True when a body standing at `feet` is in the box.
    fn holds(self: *const Volume, feet: [3]f32, height: f32) bool {
        return self.holdsPoint(.{ feet[0], feet[1] + 0.05, feet[2] }) or
            self.holdsPoint(.{ feet[0], feet[1] + height * 0.5, feet[2] });
    }

    fn holdsPoint(self: *const Volume, point: [3]f32) bool {
        const offset: [3]f32 = .{ point[0] - self.centre[0], point[1] - self.centre[1], point[2] - self.centre[2] };
        for (self.axes, self.half) |axis, half| {
            const along = offset[0] * axis[0] + offset[1] * axis[1] + offset[2] * axis[2];
            if (!(@abs(along) <= half)) return false;
        }
        return true;
    }

    /// The box's bounds on the ground: x0, z0, x1, z1.
    pub fn bounds(self: *const Volume) [4]f32 {
        var reach_x: f32 = 0;
        var reach_z: f32 = 0;
        for (self.axes, self.half) |axis, half| {
            reach_x += @abs(axis[0]) * half;
            reach_z += @abs(axis[2]) * half;
        }
        return .{ self.centre[0] - reach_x, self.centre[2] - reach_z, self.centre[0] + reach_x, self.centre[2] + reach_z };
    }
};

/// The floors of a tile.
pub const OpenField = struct {
    grid: Grid,
    /// `starts[column] .. starts[column + 1]` are the column's floors, lowest first.
    starts: []u32,
    spans: []Span,
    /// The span a step away on each side, or `none`.
    links: [][4]u32,
    /// True where the body's centre may be.
    open: []bool,

    pub fn columnSpans(self: *const OpenField, column: u32) []const Span {
        return self.spans[self.starts[column]..self.starts[column + 1]];
    }

    /// The span one step to `direction` that a body can stand on too, or `none`.
    pub fn openLink(self: *const OpenField, span: u32, direction: u2) u32 {
        const next = self.links[span][direction];
        return if (next != none and self.open[next]) next else none;
    }

    pub fn cellOf(self: *const OpenField, span: u32) [2]u32 {
        const column = self.spans[span].column;
        return .{ column % self.grid.side, column / self.grid.side };
    }
};

/// The column one step to `direction`, or null past the grid's edge.
pub fn columnBeside(grid: *const Grid, column: u32, direction: u2, steps: u32) ?u32 {
    const x: i32 = @intCast(column % grid.side);
    const z: i32 = @intCast(column / grid.side);
    const far: i32 = @intCast(steps);
    const next_x = x + step_x[direction] * far;
    const next_z = z + step_z[direction] * far;
    const side: i32 = @intCast(grid.side);
    if (next_x < 0 or next_z < 0 or next_x >= side or next_z >= side) return null;
    return @intCast(next_z * side + next_x);
}

/// The floors a body can use, from the solids of a tile. Everything is made
/// with `arena` and lives as long as it.
pub fn build(arena: Allocator, settings: *const Settings, solids: *SolidField, volumes: []const Volume) Allocator.Error!OpenField {
    liftLips(settings, solids);
    var field = try openSpaces(arena, settings, solids);
    layVolumes(settings, &field, volumes);
    link(settings, &field);
    try narrow(arena, settings, solids, &field);
    if (settings.flat) keepSideView(settings, &field);
    return field;
}

/// Of a side view only the plane everybody walks on is ground.
fn keepSideView(settings: *const Settings, field: *OpenField) void {
    const rows = settings.sideRows();
    for (0..field.grid.side) |z| {
        const row = field.grid.first_z + @as(i32, @intCast(z));
        if (row >= rows[0] and row <= rows[1]) continue;
        const first = field.starts[field.grid.columnAt(0, @intCast(z))];
        const last = field.starts[field.grid.columnAt(field.grid.side - 1, @intCast(z)) + 1];
        @memset(field.open[first..last], false);
    }
}

/// The room over solid `index` of a column.
fn headroom(column: []const Solid, index: usize) f32 {
    if (index + 1 >= column.len) return std.math.inf(f32);
    return column[index + 1].min - column[index].top.floor;
}

/// Mark as walkable the steep strips that are only the face of a low step: a
/// bevelled kerb, the lip of a sill, a stone in the road. Ground on both sides
/// of the strip, all of it within one step, is what makes it one.
fn liftLips(settings: *const Settings, solids: *SolidField) void {
    const step = settings.size.step + slack;
    const wide = settings.size.step / @max(settings.slope_tan, 0.05) / settings.cell;
    const reach: u32 = @intFromFloat(@min(@ceil(wide) + 1, 8));
    for (0..solids.grid.columns()) |index| {
        const column: u32 = @intCast(index);
        const range = solids.solids[solids.starts[column]..solids.starts[column + 1]];
        for (range, 0..) |*solid, level| {
            if (solid.top.area != 0 or solid.top.high - solid.top.low > step) continue;
            if (headroom(range, level) < settings.size.height - slack) continue;
            for ([2]u2{ 1, 2 }) |axis| {
                const ahead = groundWithin(solids, column, axis, reach, solid.top.floor, step) orelse continue;
                const behind = groundWithin(solids, column, opposite(axis), reach, solid.top.floor, step) orelse continue;
                if (@abs(ahead.floor - behind.floor) > step) continue;
                // `lifted` marks it for this pass only: a lip never lifts the next one.
                solid.top.area = if (ahead.floor <= behind.floor) ahead.area else behind.area;
                solid.top.slope_x = std.math.inf(f32);
                break;
            }
        }
    }
    for (solids.solids) |*solid| {
        if (!std.math.isInf(solid.top.slope_x)) continue;
        solid.top.slope_x = 0;
        solid.top.slope_z = 0;
    }
}

/// The first walkable top within `reach` cells to one side whose height is
/// within `step` of `level`.
fn groundWithin(solids: *const SolidField, column: u32, direction: u2, reach: u32, level: f32, step: f32) ?Top {
    var steps: u32 = 1;
    while (steps <= reach) : (steps += 1) {
        const beside = columnBeside(&solids.grid, column, direction, steps) orelse return null;
        for (solids.column(beside)) |*solid| {
            if (solid.top.area == 0 or std.math.isInf(solid.top.slope_x)) continue;
            if (@abs(solid.top.floor - level) <= step) return solid.top;
        }
    }
    return null;
}

fn openSpaces(arena: Allocator, settings: *const Settings, solids: *const SolidField) Allocator.Error!OpenField {
    const columns = solids.grid.columns();
    const starts = try arena.alloc(u32, columns + 1);
    var spans: std.ArrayList(Span) = .empty;
    try spans.ensureTotalCapacity(arena, solids.solids.len);
    for (0..columns) |index| {
        const column: u32 = @intCast(index);
        starts[column] = @intCast(spans.items.len);
        const range = solids.column(column);
        for (range, 0..) |*solid, level| {
            if (solid.top.area == 0) continue;
            const room = headroom(range, level);
            if (room < settings.size.height - slack) continue;
            spans.appendAssumeCapacity(.{ .column = column, .top = solid.top, .ceiling = solid.top.floor + room });
        }
    }
    starts[columns] = @intCast(spans.items.len);
    const links = try arena.alloc([4]u32, spans.items.len);
    @memset(links, .{ none, none, none, none });
    const open = try arena.alloc(bool, spans.items.len);
    @memset(open, true);
    return .{ .grid = solids.grid, .starts = starts, .spans = spans.items, .links = links, .open = open };
}

/// Give the floors inside each volume its kind of ground. Where volumes meet,
/// one that closes the ground wins, then the one listed last.
fn layVolumes(settings: *const Settings, field: *OpenField, volumes: []const Volume) void {
    const grid = &field.grid;
    for ([2]bool{ false, true }) |closing| {
        for (volumes) |*volume| {
            if ((volume.area == 0) != closing) continue;
            const limits = volume.bounds();
            const across = grid.spanX(limits[0], limits[2]) orelse continue;
            const along = grid.spanZ(limits[1], limits[3]) orelse continue;
            var z = along[0];
            while (z <= along[1]) : (z += 1) {
                var x = across[0];
                while (x <= across[1]) : (x += 1) {
                    const column = grid.columnAt(x, z);
                    for (field.spans[field.starts[column]..field.starts[column + 1]]) |*span| {
                        const feet: [3]f32 = .{
                            grid.edgeX(x) + grid.cell * 0.5,
                            span.top.floor,
                            grid.edgeZ(z) + grid.cell * 0.5,
                        };
                        if (volume.holds(feet, settings.size.height)) span.top.area = volume.area;
                    }
                }
            }
        }
    }
}

/// Join each floor to the one a step away on every side: the ground at their
/// shared edge no more than a step apart, and room for the body between.
fn link(settings: *const Settings, field: *OpenField) void {
    const step = settings.size.step + slack;
    const height = settings.size.height - slack;
    const grid = &field.grid;
    for (field.spans, 0..) |*span, index| {
        if (span.top.area == 0) continue;
        for ([2]u2{ 1, 2 }) |direction| {
            const beside = columnBeside(grid, span.column, direction, 1) orelse continue;
            const level = span.top.edge(direction, grid.cell);
            var other = field.starts[beside];
            while (other < field.starts[beside + 1]) : (other += 1) {
                const next = &field.spans[other];
                if (next.top.area == 0) continue;
                const across = next.top.edge(opposite(direction), grid.cell);
                if (@abs(across - level) > step) continue;
                if (@min(span.ceiling, next.ceiling) - @max(level, across) < height) continue;
                field.links[index][direction] = other;
                field.links[other][opposite(direction)] = @intCast(index);
                break;
            }
        }
    }
}

/// Something a body has to keep away from, in one column.
const Site = struct {
    column: u32,
    footprint: Footprint,
    min: f32,
    max: f32,

    fn before(_: void, left: Site, right: Site) bool {
        if (left.column != right.column) return left.column < right.column;
        if (left.min != right.min) return left.min < right.min;
        if (left.max != right.max) return left.max < right.max;
        return std.mem.order(u8, std.mem.asBytes(&left.footprint), std.mem.asBytes(&right.footprint)) == .lt;
    }

    fn eql(self: *const Site, other: *const Site) bool {
        return self.column == other.column and self.min == other.min and self.max == other.max and
            std.mem.eql(u8, std.mem.asBytes(&self.footprint), std.mem.asBytes(&other.footprint));
    }
};

/// What part of a column stands in the way of a body whose feet are at `level`.
fn wallIn(settings: *const Settings, solids: *const SolidField, column: u32, level: f32) ?Site {
    const over = level + settings.size.step + slack;
    const under = level + settings.size.height - slack;
    var site: Site = .{ .column = column, .footprint = .{}, .min = std.math.inf(f32), .max = -std.math.inf(f32) };
    for (solids.column(column)) |*solid| {
        if (solid.max <= over or solid.min >= under) continue;
        for (solids.piecesOf(solid)) |*piece| {
            if (piece.max <= over or piece.min >= under) continue;
            site.footprint = site.footprint.join(piece.footprint);
            site.min = @min(site.min, piece.min);
            site.max = @max(site.max, piece.max);
        }
    }
    return if (site.footprint.isEmpty()) null else site;
}

/// Take the body's radius off the floors: close every cell whose centre is too
/// near a wall or a drop.
fn narrow(arena: Allocator, settings: *const Settings, solids: *const SolidField, field: *OpenField) Allocator.Error!void {
    var walls: std.ArrayList(Site) = .empty;
    var drops: std.ArrayList(Site) = .empty;
    try findSites(arena, settings, solids, field, &walls, &drops);
    walls.items = distinct(walls.items);
    drops.items = distinct(drops.items);

    const radius = (settings.size.radius - slack) / settings.cell;
    const step = settings.size.step + slack;
    for (walls.items) |*site| {
        var near: Near = .of(field, site, settings.reach);
        while (near.next()) |found| {
            if (!field.open[found.span]) continue;
            if (site.footprint.distanceSquared(found.x, found.z) >= radius * radius) continue;
            if (isWallFor(settings, field, site, found.span)) field.open[found.span] = false;
        }
    }
    // The edge of a drop: the feet have to be over the ground, not the shoulders.
    const edge = radius * 0.5;
    for (drops.items) |*site| {
        var near: Near = .of(field, site, @intFromFloat(@ceil(edge)));
        while (near.next()) |found| {
            const away = site.footprint.distanceSquared(found.x, found.z);
            if (away >= edge * edge) continue;
            const rise = step + @sqrt(away) * settings.cell * settings.slope_tan;
            if (@abs(field.spans[found.span].top.floor - site.min) <= rise) field.open[found.span] = false;
        }
    }
    try openCorners(arena, settings, field, walls.items, drops.items);
}

/// Whether what stands in a column is in the way of a body on a floor a few
/// cells away. A slope or a stair is a wall for those on the floor beside it
/// and under it, and none for those who are on it, however steep it is.
fn isWallFor(settings: *const Settings, field: *const OpenField, site: *const Site, span: u32) bool {
    const step = settings.size.step + slack;
    const floor = field.spans[span].top.floor;
    if (site.max <= floor + step or site.min >= floor + settings.size.height - slack) return false;
    return !leadsUpTo(field, span, site, step);
}

/// True when what stands in a column is the ground itself, as it goes on from
/// a floor a few cells away: it can be walked to on both ways round the corner.
/// Whoever stands beside a stair can get to its second step on one of them.
fn leadsUpTo(field: *const OpenField, start: u32, site: *const Site, step: f32) bool {
    const cell = field.cellOf(start);
    const across = @as(i32, @intCast(site.column % field.grid.side)) - @as(i32, @intCast(cell[0]));
    const along = @as(i32, @intCast(site.column / field.grid.side)) - @as(i32, @intCast(cell[1]));
    const Leg = struct { direction: u2, steps: u32 };
    const legs = [2]Leg{
        .{ .direction = if (across < 0) 0 else 2, .steps = @abs(across) },
        .{ .direction = if (along < 0) 3 else 1, .steps = @abs(along) },
    };
    for ([2][2]u1{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        var at = start;
        for (order) |number| for (0..legs[number].steps) |_| {
            if (at != none) at = field.links[at][legs[number].direction];
        };
        if (at == none or site.max > field.spans[at].top.high + step) return false;
    }
    return true;
}

fn distinct(sites: []Site) []Site {
    if (sites.len == 0) return sites;
    std.sort.pdq(Site, sites, {}, Site.before);
    var kept: usize = 1;
    for (sites[1..]) |site| {
        if (site.eql(&sites[kept - 1])) continue;
        sites[kept] = site;
        kept += 1;
    }
    return sites[0..kept];
}

/// The walls and drops at the edges of the floors.
fn findSites(
    arena: Allocator,
    settings: *const Settings,
    solids: *const SolidField,
    field: *const OpenField,
    walls: *std.ArrayList(Site),
    drops: *std.ArrayList(Site),
) Allocator.Error!void {
    const grid = &field.grid;
    for (field.spans, 0..) |*span, index| {
        if (span.top.area == 0) {
            field.open[index] = false;
            continue;
        }
        for (0..4) |side| {
            const direction: u2 = @intCast(side);
            if (field.links[index][direction] != none) continue;
            const level = span.top.edge(direction, grid.cell);
            // Past a drop the first wall within the radius still counts: a body
            // on the edge of a ditch may touch the far side of it.
            var steps: u32 = 1;
            while (steps <= settings.reach) : (steps += 1) {
                const beside = columnBeside(grid, span.column, direction, steps) orelse break;
                if (wallIn(settings, solids, beside, level)) |site| {
                    try walls.append(arena, site);
                    break;
                }
                if (steps == 1) try drops.append(arena, dropBeside(span, direction));
            }
        }
    }
}

/// The strip of a floor's own cell that is past the floor's edge on one side.
fn dropBeside(span: *const Span, direction: u2) Site {
    const footprint = span.top.footprint;
    var strip: Footprint = .full;
    switch (direction) {
        0 => strip.high[0] = footprint.low[0],
        1 => strip.low[1] = footprint.high[1],
        2 => strip.low[0] = footprint.high[0],
        3 => strip.high[1] = footprint.low[1],
    }
    return .{ .column = span.column, .footprint = strip, .min = span.top.floor, .max = span.top.floor };
}

/// The spans in the columns round a site, with their cell's centre in cells
/// from the site's own corner.
const Near = struct {
    field: *const OpenField,
    low_x: i32,
    low_z: i32,
    high_x: i32,
    high_z: i32,
    site_x: i32,
    site_z: i32,
    x: i32,
    z: i32,
    span: u32,
    end: u32,

    const Found = struct { span: u32, x: f32, z: f32 };

    fn of(field: *const OpenField, site: *const Site, reach: u32) Near {
        const side: i32 = @intCast(field.grid.side);
        const x: i32 = @intCast(site.column % field.grid.side);
        const z: i32 = @intCast(site.column / field.grid.side);
        const far: i32 = @intCast(reach);
        var near: Near = .{
            .field = field,
            .low_x = @max(x - far, 0),
            .low_z = @max(z - far, 0),
            .high_x = @min(x + far, side - 1),
            .high_z = @min(z + far, side - 1),
            .site_x = x,
            .site_z = z,
            .x = undefined,
            .z = undefined,
            .span = 0,
            .end = 0,
        };
        near.x = near.low_x - 1;
        near.z = near.low_z;
        return near;
    }

    fn next(self: *Near) ?Found {
        while (self.span == self.end) {
            self.x += 1;
            if (self.x > self.high_x) {
                self.x = self.low_x;
                self.z += 1;
                if (self.z > self.high_z) return null;
            }
            const column = self.field.grid.columnAt(@intCast(self.x), @intCast(self.z));
            self.span = self.field.starts[column];
            self.end = self.field.starts[column + 1];
        }
        const span = self.span;
        self.span += 1;
        return .{
            .span = span,
            .x = @as(f32, @floatFromInt(self.x - self.site_x)) + 0.5,
            .z = @as(f32, @floatFromInt(self.z - self.site_z)) + 0.5,
        };
    }
};

/// A way that runs askew to the grid may be left with cells that touch only at
/// their corners. Where the body fits at the corner itself, one of the two
/// cells beside it is opened again, so the way stays one.
fn openCorners(arena: Allocator, settings: *const Settings, field: *OpenField, walls: []const Site, drops: []const Site) Allocator.Error!void {
    var opened: std.ArrayList(u32) = .empty;
    for (field.spans, 0..) |_, index| {
        const span: u32 = @intCast(index);
        if (!field.open[span]) continue;
        for ([2][2]u2{ .{ 2, 1 }, .{ 0, 1 } }) |sides| {
            const first = field.links[span][sides[0]];
            const second = field.links[span][sides[1]];
            if (first == none or second == none or field.open[first] or field.open[second]) continue;
            const across = field.links[first][sides[1]];
            if (across == none or across != field.links[second][sides[0]] or !field.open[across]) continue;
            const cell = field.cellOf(span);
            const x: f32 = @as(f32, @floatFromInt(cell[0])) + @as(f32, if (sides[0] == 2) 1 else 0);
            const z: f32 = @as(f32, @floatFromInt(cell[1])) + 1;
            const floor = (field.spans[span].top.floor + field.spans[across].top.floor) * 0.5;
            if (!fitsAt(settings, field, walls, drops, span, x, z, floor)) continue;
            const first_cell = field.cellOf(first);
            const second_cell = field.cellOf(second);
            const first_room = wallDistance(settings, field, walls, first, @as(f32, @floatFromInt(first_cell[0])) + 0.5, @as(f32, @floatFromInt(first_cell[1])) + 0.5);
            const second_room = wallDistance(settings, field, walls, second, @as(f32, @floatFromInt(second_cell[0])) + 0.5, @as(f32, @floatFromInt(second_cell[1])) + 0.5);
            try opened.append(arena, if (second_room > first_room) second else first);
        }
    }
    for (opened.items) |span| field.open[span] = true;
}

/// True when a body may stand at a point given in cells of the grid, on the
/// ground of `span` or of a cell beside it.
fn fitsAt(settings: *const Settings, field: *const OpenField, walls: []const Site, drops: []const Site, span: u32, x: f32, z: f32, floor: f32) bool {
    const radius = (settings.size.radius - slack) / settings.cell;
    if (wallDistance(settings, field, walls, span, x, z) < radius * radius) return false;
    const edge = radius * 0.5;
    var near = sitesNear(field, drops, x, z, settings.reach);
    while (near.next()) |site| {
        if (@abs(site.min - floor) > settings.size.step + settings.cell * settings.slope_tan * edge) continue;
        if (near.distanceSquared(site) < edge * edge) return false;
    }
    return true;
}

/// Squared distance in cells to the nearest wall within reach of a body at a
/// point on the ground of `span`.
fn wallDistance(settings: *const Settings, field: *const OpenField, walls: []const Site, span: u32, x: f32, z: f32) f32 {
    var nearest: f32 = std.math.floatMax(f32);
    var near = sitesNear(field, walls, x, z, settings.reach + 1);
    while (near.next()) |site| {
        const away = near.distanceSquared(site);
        if (away < nearest and isWallFor(settings, field, site, span)) nearest = away;
    }
    return nearest;
}

/// The sites in the columns round a point.
const SitesNear = struct {
    grid: *const Grid,
    sites: []const Site,
    x: f32,
    z: f32,
    low_x: u32,
    high_x: u32,
    row: u32,
    high_z: u32,
    at: usize,

    fn next(self: *SitesNear) ?*const Site {
        while (self.row <= self.high_z) {
            if (self.at < self.sites.len) {
                const site = &self.sites[self.at];
                if (site.column <= self.grid.columnAt(self.high_x, self.row)) {
                    self.at += 1;
                    return site;
                }
            }
            self.row += 1;
            if (self.row <= self.high_z) self.at = firstSite(self.sites, self.grid.columnAt(self.low_x, self.row));
        }
        return null;
    }

    fn distanceSquared(self: *const SitesNear, site: *const Site) f32 {
        const corner_x: f32 = @floatFromInt(site.column % self.grid.side);
        const corner_z: f32 = @floatFromInt(site.column / self.grid.side);
        return site.footprint.distanceSquared(self.x - corner_x, self.z - corner_z);
    }
};

fn sitesNear(field: *const OpenField, sites: []const Site, x: f32, z: f32, reach: u32) SitesNear {
    const side: i32 = @intCast(field.grid.side);
    const far: i32 = @intCast(reach + 1);
    const cell_x: i32 = @intFromFloat(@floor(x));
    const cell_z: i32 = @intFromFloat(@floor(z));
    const low_x: u32 = @intCast(std.math.clamp(cell_x - far, 0, side - 1));
    const low_z: u32 = @intCast(std.math.clamp(cell_z - far, 0, side - 1));
    return .{
        .grid = &field.grid,
        .sites = sites,
        .x = x,
        .z = z,
        .low_x = low_x,
        .high_x = @intCast(std.math.clamp(cell_x + far, 0, side - 1)),
        .row = low_z,
        .high_z = @intCast(std.math.clamp(cell_z + far, 0, side - 1)),
        .at = firstSite(sites, field.grid.columnAt(low_x, low_z)),
    };
}

/// The first site at or after `column`.
fn firstSite(sites: []const Site, column: u32) usize {
    return std.sort.lowerBound(Site, sites, column, struct {
        fn order(wanted: u32, site: Site) std.math.Order {
            return std.math.order(wanted, site.column);
        }
    }.order);
}
