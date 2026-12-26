//! The solid voxels of one navigation tile: every surface and solid of the
//! level cut into the cells of a grid seen from above, and stacked in columns
//! (docs/NAVIGATION.md → "How the ground is found", step 1).
//!
//! The method is the published one of voxel navigation meshes (a height field
//! of solid spans). Two things are kept that a plain height field rounds away,
//! because a doorway and a stair are decided by centimetres: the **exact
//! height** of the ground under a cell's centre, from the triangle itself, and
//! the **footprint** of each part inside its cell. So a cell of 13 cm decides a
//! 30 cm step and a 1 m door as if it were a millimetre wide.
//!
//! A cell's edges come from its number on one lattice shared by every tile, and
//! a triangle is always cut from its own corners, so two tiles that both look
//! at a cell see the same pieces in it.
const std = @import("std");
const settings_mod = @import("settings.zig");

const Allocator = std.mem.Allocator;
pub const Settings = settings_mod.Settings;
pub const tile_cells = settings_mod.tile_cells;

/// Height difference two parts of a column may leave between them and still be
/// one solid: a crate set down on a floor.
const join_gap: f32 = 0.01;

/// The cells a tile is built on: its own, and a border of `pad` cells round
/// them that is thrown away once it has had its say.
pub const Grid = struct {
    /// The first cell's place on the lattice every tile shares.
    first_x: i32,
    first_z: i32,
    /// Cells along each side, the border included.
    side: u32,
    pad: u32,
    cell: f32,

    pub fn of(settings: *const Settings, tile_x: i32, tile_z: i32) Grid {
        const cells: i32 = @intCast(tile_cells);
        const pad: i32 = @intCast(settings.pad);
        return .{
            .first_x = tile_x * cells - pad,
            .first_z = tile_z * cells - pad,
            .side = tile_cells + 2 * settings.pad,
            .pad = settings.pad,
            .cell = settings.cell,
        };
    }

    pub fn columns(self: *const Grid) usize {
        return @as(usize, self.side) * self.side;
    }

    pub fn columnAt(self: *const Grid, x: u32, z: u32) u32 {
        return z * self.side + x;
    }

    /// Where the column's cell begins, in metres.
    pub fn edgeX(self: *const Grid, x: u32) f32 {
        return @as(f32, @floatFromInt(self.first_x + @as(i32, @intCast(x)))) * self.cell;
    }

    pub fn edgeZ(self: *const Grid, z: u32) f32 {
        return @as(f32, @floatFromInt(self.first_z + @as(i32, @intCast(z)))) * self.cell;
    }

    /// The bounds of the whole grid on the ground: x0, z0, x1, z1.
    pub fn bounds(self: *const Grid) [4]f32 {
        return .{ self.edgeX(0), self.edgeZ(0), self.edgeX(self.side), self.edgeZ(self.side) };
    }

    /// True for the cells the tile keeps.
    pub fn isOwn(self: *const Grid, x: u32, z: u32) bool {
        return x >= self.pad and x < self.pad + tile_cells and z >= self.pad and z < self.pad + tile_cells;
    }

    /// The cells `lo..hi` metres touch along one axis, or null when they touch none.
    fn span(self: *const Grid, lo: f32, hi: f32, first: i32) ?[2]u32 {
        const start = settings_mod.floorCell(lo, self.cell) - first;
        const end = settings_mod.floorCell(hi, self.cell) - first;
        const last: i32 = @as(i32, @intCast(self.side)) - 1;
        if (end < 0 or start > last) return null;
        return .{ @intCast(@max(start, 0)), @intCast(@min(end, last)) };
    }

    pub fn spanX(self: *const Grid, lo: f32, hi: f32) ?[2]u32 {
        return self.span(lo, hi, self.first_x);
    }

    pub fn spanZ(self: *const Grid, lo: f32, hi: f32) ?[2]u32 {
        return self.span(lo, hi, self.first_z);
    }
};

/// The part of a cell something covers, seen from above: its bounds along the
/// two axes and along the two diagonals (`u = (x + z) / 2`, `v = (x − z + 1) / 2`),
/// in 255ths of the cell and rounded outwards. Eight sides are close enough to
/// a wall at any angle: at worst a fifth of a cell too big.
pub const Footprint = struct {
    low: [4]u8 = .{ 255, 255, 255, 255 },
    high: [4]u8 = .{ 0, 0, 0, 0 },

    pub const full: Footprint = .{ .low = .{ 0, 0, 0, 0 }, .high = .{ 255, 255, 255, 255 } };

    pub fn isEmpty(self: Footprint) bool {
        return self.low[0] > self.high[0];
    }

    /// True for a part no wider than a line: what a face standing on the edge
    /// between two cells leaves in the one it does not belong to.
    fn isLine(self: Footprint) bool {
        return @as(u16, self.high[0]) <= @as(u16, self.low[0]) + 1 or @as(u16, self.high[1]) <= @as(u16, self.low[1]) + 1;
    }

    fn covers(self: Footprint, other: Footprint) bool {
        return std.meta.eql(self.join(other), self);
    }

    pub fn join(self: Footprint, other: Footprint) Footprint {
        const low: @Vector(4, u8) = @min(@as(@Vector(4, u8), self.low), @as(@Vector(4, u8), other.low));
        const high: @Vector(4, u8) = @max(@as(@Vector(4, u8), self.high), @as(@Vector(4, u8), other.high));
        return .{ .low = low, .high = high };
    }

    /// The footprint of a rectangle given in fractions of the cell.
    fn ofRectangle(x0: f32, z0: f32, x1: f32, z1: f32) Footprint {
        return ofLimits(
            .{ x0, z0, (x0 + z0) * 0.5, (x0 - z1 + 1) * 0.5 },
            .{ x1, z1, (x1 + z1) * 0.5, (x1 - z0 + 1) * 0.5 },
        );
    }

    fn ofLimits(low: @Vector(4, f32), high: @Vector(4, f32)) Footprint {
        const zero: @Vector(4, f32) = @splat(0);
        const top: @Vector(4, f32) = @splat(255);
        // A hair is taken off before rounding outwards, so that a wall standing
        // exactly on a cell's edge is not moved in by a rounding error.
        const hair: @Vector(4, f32) = @splat(0.01);
        const lows = @min(@max(@floor(low * top + hair), zero), top);
        const highs = @min(@max(@ceil(high * top - hair), zero), top);
        var result: Footprint = undefined;
        inline for (0..4) |index| {
            result.low[index] = @intFromFloat(lows[index]);
            result.high[index] = @intFromFloat(highs[index]);
        }
        return result;
    }

    /// Squared distance, in cells, from a point given in cells from this cell's
    /// corner to the nearest part covered.
    pub fn distanceSquared(self: Footprint, x: f32, z: f32) f32 {
        const point: @Vector(4, f32) = .{ x, z, (x + z) * 0.5, (x - z + 1) * 0.5 };
        const scale: @Vector(4, f32) = @splat(1.0 / 255.0);
        const low = @as(@Vector(4, f32), @floatFromInt(@as(@Vector(4, u8), self.low))) * scale;
        const high = @as(@Vector(4, f32), @floatFromInt(@as(@Vector(4, u8), self.high))) * scale;
        const zero: @Vector(4, f32) = @splat(0);
        const outside = @max(@max(low - point, point - high), zero);
        const square = outside * outside;
        // Half a unit along a diagonal is the square root of a half: twice the square.
        return @max(square[0] + square[1], 2 * (square[2] + square[3]));
    }
};

/// What stands on top of a part: the surface an agent's feet would be on.
pub const Top = struct {
    /// Height under the cell's centre, held to the part of the surface in the cell.
    floor: f32,
    /// The lowest and highest the surface gets inside the cell.
    low: f32,
    high: f32,
    /// Rise per metre along x and z; 0 on ground too steep to walk on.
    slope_x: f32 = 0,
    slope_z: f32 = 0,
    footprint: Footprint = .full,
    /// The kind of ground, 0 when it can't be walked on.
    area: u8 = 0,
    /// True when the surface is under the cell's centre.
    centre: bool = true,

    /// The surface's height at the middle of the cell's edge on side `direction`.
    pub fn edge(self: *const Top, direction: u2, cell: f32) f32 {
        const half = cell * 0.5;
        const rise = switch (direction) {
            0 => -self.slope_x * half,
            1 => self.slope_z * half,
            2 => self.slope_x * half,
            3 => -self.slope_z * half,
        };
        return @min(@max(self.floor + rise, self.low), self.high);
    }
};

/// The surface to walk on where two parts of one solid share a cell: the upper
/// one when it is more than a step higher (the foot of a wall is not ground),
/// else the one that can be walked on, else the one under the cell's centre.
fn joinTops(left: Top, right: Top, step: f32) Top {
    const upper = if (right.high > left.high) right else left;
    const lower = if (right.high > left.high) left else right;
    if (upper.high - lower.high > step) return upper;
    if ((upper.area != 0) != (lower.area != 0)) return if (upper.area != 0) upper else lower;
    var chosen = upper;
    if (upper.centre != lower.centre) {
        if (lower.centre) chosen = lower;
    } else if (lower.floor > upper.floor) {
        chosen = lower;
    }
    chosen.footprint = upper.footprint.join(lower.footprint);
    return chosen;
}

/// One part of the level inside one cell.
pub const Piece = struct {
    column: u32,
    min: f32,
    max: f32,
    footprint: Footprint,
    top: Top,

    /// Take in a piece of the same column that begins no lower, when both keep
    /// a body away from the same places at the same heights, to within a cell.
    fn takes(self: *Piece, other: *const Piece, cell: f32, step: f32) bool {
        if (other.min > self.max + join_gap) return false;
        const high = @max(self.max, other.max);
        const alike = std.meta.eql(self.footprint, other.footprint);
        if (!alike and high - self.min > cell and !(other.max <= self.max and self.footprint.covers(other.footprint))) return false;
        self.max = high;
        self.footprint = self.footprint.join(other.footprint);
        self.top = joinTops(self.top, other.top, step);
        return true;
    }

    /// An order over everything a piece holds, so that a column does not depend
    /// on the order its pieces came in.
    fn before(self: *const Piece, other: *const Piece) bool {
        const mine = self.key();
        const theirs = other.key();
        for (mine, theirs) |left, right| if (left != right) return left < right;
        const bytes = std.mem.asBytes(&self.footprint);
        const others = std.mem.asBytes(&other.footprint);
        return std.mem.order(u8, bytes, others) == .lt;
    }

    fn key(self: *const Piece) [9]f32 {
        return .{
            self.min,         self.max,                     self.top.floor,
            self.top.low,     self.top.high,                self.top.slope_x,
            self.top.slope_z, @floatFromInt(self.top.area), if (self.top.centre) 0 else 1,
        };
    }
};

/// A run of a column that is solid from `min` to `max`, with what is on top of it.
pub const Solid = struct {
    min: f32,
    max: f32,
    top: Top,
    /// The pieces it is made of, for tests finer than the solid itself.
    first_piece: u32,
    piece_count: u32,
};

/// Every solid of a tile, by column from the bottom up.
pub const SolidField = struct {
    grid: Grid,
    /// `starts[column] .. starts[column + 1]` are the column's solids.
    starts: []u32,
    solids: []Solid,
    pieces: []Piece,

    pub fn column(self: *const SolidField, index: u32) []const Solid {
        return self.solids[self.starts[index]..self.starts[index + 1]];
    }

    pub fn piecesOf(self: *const SolidField, solid: *const Solid) []const Piece {
        return self.pieces[solid.first_piece..][0..solid.piece_count];
    }
};

/// A convex polygon while it is cut: a triangle cut by four planes has seven corners at most.
const Cut = struct {
    points: [8][3]f32 = undefined,
    count: u32 = 0,

    fn push(self: *Cut, point: [3]f32) void {
        if (self.count == self.points.len) return;
        self.points[self.count] = point;
        self.count += 1;
    }

    fn limits(self: *const Cut, comptime axis: usize) [2]f32 {
        var lo = self.points[0][axis];
        var hi = lo;
        for (self.points[1..self.count]) |point| {
            lo = @min(lo, point[axis]);
            hi = @max(hi, point[axis]);
        }
        return .{ lo, hi };
    }
};

/// Keep the side of `source` above (or below) `limit` along `axis`.
fn cut(source: *const Cut, target: *Cut, comptime axis: usize, limit: f32, comptime above: bool) void {
    target.count = 0;
    if (source.count == 0) return;
    var previous = source.points[source.count - 1];
    var previous_in = if (above) previous[axis] >= limit else previous[axis] <= limit;
    for (source.points[0..source.count]) |point| {
        const point_in = if (above) point[axis] >= limit else point[axis] <= limit;
        if (point_in != previous_in) target.push(crossing(previous, point, axis, limit));
        if (point_in) target.push(point);
        previous = point;
        previous_in = point_in;
    }
}

/// Where an edge crosses `limit`, always worked out from its lower end: the
/// triangle on the other side of the edge, which walks it the other way, gets
/// the same point.
fn crossing(from: [3]f32, to: [3]f32, comptime axis: usize, limit: f32) [3]f32 {
    const lo = if (from[axis] < to[axis]) from else to;
    const hi = if (from[axis] < to[axis]) to else from;
    const share = (limit - lo[axis]) / (hi[axis] - lo[axis]);
    var point: [3]f32 = undefined;
    for (&point, lo, hi) |*lane, low, high| lane.* = low + (high - low) * share;
    point[axis] = limit;
    return point;
}

/// Cuts surfaces and solids into the cells of one grid.
pub const Rasterizer = struct {
    allocator: Allocator,
    grid: Grid,
    settings: *const Settings,
    pieces: std.ArrayList(Piece) = .empty,
    /// Whether there are more than there may be. Then the tile has no ground:
    /// with half of its walls it would have ways through the others.
    overfull: bool = false,
    /// The pieces this build has room for, and whether there are more. Then it
    /// has come to nothing: it is begun again where there is more room.
    within: u32 = std.math.maxInt(u32),
    outgrown: bool = false,
    /// Where each column's pieces begin once they are in order, and the next
    /// free place of each on the way there.
    starts: []u32,
    next: []u32,
    /// The convex solid being cut: one piece a cell, grown as its faces come in.
    held: []Piece,
    /// The columns the solid being cut has touched.
    touched: std.ArrayList(u32) = .empty,
    in_solid: bool = false,
    /// The solid's bounds on the ground: x0, z0, x1, z1.
    solid_bounds: [4]f32 = undefined,

    /// No piece in a column of `held`.
    const nothing: u32 = std.math.maxInt(u32);

    pub fn init(allocator: Allocator, settings: *const Settings, grid: Grid) Allocator.Error!Rasterizer {
        const columns = grid.columns();
        const held = try allocator.alloc(Piece, columns);
        for (held) |*piece| piece.column = nothing;
        return .{
            .allocator = allocator,
            .grid = grid,
            .settings = settings,
            .held = held,
            .starts = try allocator.alloc(u32, columns + 1),
            .next = try allocator.alloc(u32, columns),
        };
    }

    /// Whether `more` pieces go in, once those that are as good as one are one.
    fn hasRoom(self: *Rasterizer, more: usize) Allocator.Error!bool {
        if (self.overfull or self.outgrown) return false;
        const most = self.settings.most_pieces;
        if (self.within < most and self.pieces.items.len + more > self.within) {
            self.outgrown = true;
            return false;
        }
        if (self.pieces.items.len + more > most) {
            self.press();
            // Pressed out, and as good as full all the same.
            self.overfull = self.pieces.items.len + more > most - most / 4;
            if (self.overfull) return false;
        }
        try self.pieces.ensureUnusedCapacity(self.allocator, more);
        return true;
    }

    fn press(self: *Rasterizer) void {
        self.order();
        const pieces = self.pieces.items;
        var kept: usize = 0;
        for (0..self.next.len) |column| {
            const first = kept;
            for (pieces[self.starts[column]..self.starts[column + 1]]) |*piece| {
                if (kept > first and pieces[kept - 1].takes(piece, self.grid.cell, self.settings.size.step)) continue;
                pieces[kept] = piece.*;
                kept += 1;
            }
        }
        self.pieces.items.len = kept;
    }

    /// Put the pieces in order where they are: by column, and in each from the
    /// bottom up.
    fn order(self: *Rasterizer) void {
        const pieces = self.pieces.items;
        const starts = self.starts;
        @memset(starts, 0);
        for (pieces) |*piece| starts[piece.column + 1] += 1;
        for (1..starts.len) |index| starts[index] += starts[index - 1];
        @memcpy(self.next, starts[0..self.next.len]);
        for (0..self.next.len) |column| {
            const last = starts[column + 1];
            while (self.next[column] < last) {
                const piece = pieces[self.next[column]];
                const home = &self.next[piece.column];
                pieces[self.next[column]] = pieces[home.*];
                pieces[home.*] = piece;
                home.* += 1;
            }
            sortPieces(pieces[starts[column]..last]);
        }
    }

    /// Everything until `endSolid` is the skin of one convex solid: it fills
    /// each cell from its lowest point there to its highest.
    pub fn beginSolid(self: *Rasterizer) void {
        const inf = std.math.inf(f32);
        self.in_solid = true;
        self.solid_bounds = .{ inf, inf, -inf, -inf };
        self.touched.clearRetainingCapacity();
    }

    pub fn endSolid(self: *Rasterizer) Allocator.Error!void {
        self.in_solid = false;
        const fits = try self.hasRoom(self.touched.items.len);
        const limits = self.solid_bounds;
        const thin = isThin(self.grid.cell, limits[0], limits[2]) or isThin(self.grid.cell, limits[1], limits[3]);
        for (self.touched.items) |column| {
            const held = &self.held[column];
            if (fits and (thin or !held.footprint.isLine())) self.pieces.appendAssumeCapacity(held.*);
            held.column = nothing;
        }
    }

    fn emit(self: *Rasterizer, piece: Piece, upright: bool) Allocator.Error!void {
        if (!self.in_solid) {
            if (!upright and piece.footprint.isLine()) return;
            if (try self.hasRoom(1)) self.pieces.appendAssumeCapacity(piece);
            return;
        }
        const held = &self.held[piece.column];
        if (held.column == nothing) {
            try self.touched.append(self.allocator, piece.column);
            held.* = piece;
            return;
        }
        held.min = @min(held.min, piece.min);
        held.max = @max(held.max, piece.max);
        held.footprint = held.footprint.join(piece.footprint);
        held.top = joinTops(held.top, piece.top, self.settings.size.step);
    }

    /// A box that stands square to the axes: the shape most levels are made of,
    /// so it is written straight into the cells.
    pub fn box(self: *Rasterizer, min: [3]f32, max: [3]f32, area: u8) Allocator.Error!void {
        for (min, max) |low, high| if (!usable(low) or !usable(high) or low > high) return;
        const across = self.grid.spanX(min[0], max[0]) orelse return;
        const along = self.grid.spanZ(min[2], max[2]) orelse return;
        if (!try self.hasRoom(@as(usize, across[1] - across[0] + 1) * (along[1] - along[0] + 1))) return;
        const scale = 1 / self.grid.cell;
        const thin = isThin(self.grid.cell, min[0], max[0]) or isThin(self.grid.cell, min[2], max[2]);
        var z = along[0];
        while (z <= along[1]) : (z += 1) {
            const edge_z = self.grid.edgeZ(z);
            const low_z = @max(0, (min[2] - edge_z) * scale);
            const high_z = @min(1, (max[2] - edge_z) * scale);
            if (low_z > high_z) continue;
            var x = across[0];
            while (x <= across[1]) : (x += 1) {
                const edge_x = self.grid.edgeX(x);
                const low_x = @max(0, (min[0] - edge_x) * scale);
                const high_x = @min(1, (max[0] - edge_x) * scale);
                if (low_x > high_x) continue;
                const whole = low_x == 0 and low_z == 0 and high_x == 1 and high_z == 1;
                const footprint: Footprint = if (whole) .full else .ofRectangle(low_x, low_z, high_x, high_z);
                if (!thin and footprint.isLine()) continue;
                self.pieces.appendAssumeCapacity(.{
                    .column = self.grid.columnAt(x, z),
                    .min = min[1],
                    .max = max[1],
                    .footprint = footprint,
                    .top = .{
                        .floor = max[1],
                        .low = max[1],
                        .high = max[1],
                        .footprint = footprint,
                        .area = area,
                        .centre = low_x <= 0.5 and high_x >= 0.5 and low_z <= 0.5 and high_z >= 0.5,
                    },
                });
            }
        }
    }

    /// One triangle. `area` is the kind of ground it is where it faces up and is
    /// flat enough; 0 is never ground.
    pub fn triangle(self: *Rasterizer, corners: [3][3]f32, area: u8) Allocator.Error!void {
        if (self.overfull or self.outgrown) return;
        for (corners) |corner| for (corner) |lane| if (!usable(lane)) return;
        const whole: Cut = .{ .points = .{ corners[0], corners[1], corners[2], undefined, undefined, undefined, undefined, undefined }, .count = 3 };
        const range_x = whole.limits(0);
        const range_z = whole.limits(2);
        if (self.in_solid) {
            const limits = &self.solid_bounds;
            limits.* = .{
                @min(limits[0], range_x[0]), @min(limits[1], range_z[0]),
                @max(limits[2], range_x[1]), @max(limits[3], range_z[1]),
            };
        }
        const along = self.grid.spanZ(range_z[0], range_z[1]) orelse return;
        if (self.grid.spanX(range_x[0], range_x[1]) == null) return;
        const plane = Plane.of(corners, self.settings.slope_cos) orelse return;
        const surface: Surface = .{ .plane = plane, .range = whole.limits(1), .area = if (plane.walkable) area else 0 };

        var z = along[0];
        while (z <= along[1]) : (z += 1) {
            const near = self.grid.edgeZ(z);
            const far = self.grid.edgeZ(z + 1);
            var half: Cut = .{};
            var row: Cut = .{};
            cut(&whole, &half, 2, near, true);
            cut(&half, &row, 2, far, false);
            if (row.count == 0) continue;
            try self.cutRow(&row, z, near, far, &surface);
        }
    }

    /// The cells of one row of a triangle: those it covers whole are filled from
    /// its plane, the others are cut.
    fn cutRow(self: *Rasterizer, row: *const Cut, z: u32, near: f32, far: f32, surface: *const Surface) Allocator.Error!void {
        const range = row.limits(0);
        const across = self.grid.spanX(range[0], range[1]) orelse return;
        const inside = insideRow(row, near, far);
        var x = across[0];
        while (x <= across[1]) : (x += 1) {
            const left = self.grid.edgeX(x);
            const right = self.grid.edgeX(x + 1);
            const column = self.grid.columnAt(x, z);
            const centre: [2]f32 = .{ (left + right) * 0.5, (near + far) * 0.5 };
            if (left >= inside[0] and right <= inside[1]) {
                try self.emit(surface.wholeCell(column, centre, self.grid.cell), false);
                continue;
            }
            var half: Cut = .{};
            var part: Cut = .{};
            cut(row, &half, 0, left, true);
            cut(&half, &part, 0, right, false);
            if (part.count == 0) continue;
            try self.emit(surface.partOfCell(column, centre, self.grid.cell, &part, left, near), surface.plane.upright);
        }
    }

    /// The solids of every column: its pieces in order from the bottom, those
    /// that touch joined into one.
    pub fn finish(self: *Rasterizer) Allocator.Error!SolidField {
        if (self.overfull) self.pieces.items.len = 0;
        self.order();
        const starts = self.starts;
        const columns = self.next.len;
        var solids: std.ArrayList(Solid) = .empty;
        try solids.ensureTotalCapacityPrecise(self.allocator, self.countSolids());
        var first: u32 = 0;
        for (0..columns) |column| {
            const last = starts[column + 1];
            starts[column] = @intCast(solids.items.len);
            for (self.pieces.items[first..last], first..) |*piece, index| {
                if (solids.items.len > starts[column]) {
                    const under = &solids.items[solids.items.len - 1];
                    if (piece.min <= under.max + join_gap) {
                        under.max = @max(under.max, piece.max);
                        under.top = joinTops(under.top, piece.top, self.settings.size.step);
                        under.piece_count += 1;
                        continue;
                    }
                }
                solids.appendAssumeCapacity(.{
                    .min = piece.min,
                    .max = piece.max,
                    .top = piece.top,
                    .first_piece = @intCast(index),
                    .piece_count = 1,
                });
            }
            first = last;
        }
        starts[columns] = @intCast(solids.items.len);
        return .{ .grid = self.grid, .starts = starts, .solids = solids.items, .pieces = self.pieces.items };
    }

    /// How many solids the pieces join into, once they are in order.
    fn countSolids(self: *const Rasterizer) usize {
        var count: usize = 0;
        var column: u32 = nothing;
        var top: f32 = 0;
        for (self.pieces.items) |*piece| {
            const joins = piece.column == column and piece.min <= top + join_gap;
            count += @intFromBool(!joins);
            top = if (joins) @max(top, piece.max) else piece.max;
            column = piece.column;
        }
        return count;
    }
};

/// True for a solid so thin along one axis that every cell it crosses holds no
/// more than a line of it: those are the solid itself, not its edge.
fn isThin(cell: f32, low: f32, high: f32) bool {
    return high - low <= cell * 0.02;
}

fn usable(value: f32) bool {
    return @abs(value) <= settings_mod.max_coordinate;
}

/// The part of a row between `near` and `far` whose cells the triangle covers
/// from edge to edge: between the points where it crosses the two lines.
/// Empty (`1, 0`) when it does not reach both.
fn insideRow(row: *const Cut, near: f32, far: f32) [2]f32 {
    const none: [2]f32 = .{ 1, 0 };
    var limits: [2][2]f32 = .{ .{ std.math.inf(f32), -std.math.inf(f32) }, .{ std.math.inf(f32), -std.math.inf(f32) } };
    for (row.points[0..row.count]) |point| {
        for (&limits, [2]f32{ near, far }) |*limit, line| {
            if (point[2] != line) continue;
            limit[0] = @min(limit[0], point[0]);
            limit[1] = @max(limit[1], point[0]);
        }
    }
    const low = @max(limits[0][0], limits[1][0]);
    const high = @min(limits[0][1], limits[1][1]);
    return if (low < high) .{ low, high } else none;
}

fn sortPieces(pieces: []Piece) void {
    if (pieces.len < 2) return;
    if (pieces.len > 24) {
        std.sort.pdq(Piece, pieces, {}, struct {
            fn before(_: void, left: Piece, right: Piece) bool {
                return left.before(&right);
            }
        }.before);
        return;
    }
    for (1..pieces.len) |index| {
        var at = index;
        while (at > 0 and pieces[at].before(&pieces[at - 1])) : (at -= 1) {
            std.mem.swap(Piece, &pieces[at], &pieces[at - 1]);
        }
    }
}

/// A triangle's plane as height over the ground.
const Plane = struct {
    origin: [3]f32,
    slope_x: f32,
    slope_z: f32,
    /// True for a plane that stands on edge: it has no height over a point.
    upright: bool,
    walkable: bool,

    /// Null for a triangle with no area.
    fn of(corners: [3][3]f32, slope_cos: f32) ?Plane {
        var first: [3]f32 = undefined;
        var second: [3]f32 = undefined;
        for (0..3) |axis| {
            first[axis] = corners[1][axis] - corners[0][axis];
            second[axis] = corners[2][axis] - corners[0][axis];
        }
        const normal: [3]f32 = .{
            first[1] * second[2] - first[2] * second[1],
            first[2] * second[0] - first[0] * second[2],
            first[0] * second[1] - first[1] * second[0],
        };
        const square = normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2];
        if (!(square > 0)) return null;
        const upright = normal[1] * normal[1] <= square * 1e-6;
        // A hair of slack: ground at exactly the steepest slope is walkable.
        const walkable = normal[1] > 0 and normal[1] * normal[1] >= slope_cos * slope_cos * square * 0.9995;
        return .{
            .origin = corners[0],
            .slope_x = if (upright) 0 else -normal[0] / normal[1],
            .slope_z = if (upright) 0 else -normal[2] / normal[1],
            .upright = upright,
            .walkable = walkable,
        };
    }

    fn heightAt(self: *const Plane, x: f32, z: f32) f32 {
        return self.origin[1] + self.slope_x * (x - self.origin[0]) + self.slope_z * (z - self.origin[2]);
    }
};

/// A triangle as the cells it crosses need it.
const Surface = struct {
    plane: Plane,
    /// The triangle's lowest and highest corner.
    range: [2]f32,
    area: u8,

    /// The piece of a cell the triangle covers from edge to edge.
    fn wholeCell(self: *const Surface, column: u32, centre: [2]f32, cell: f32) Piece {
        const middle = self.plane.heightAt(centre[0], centre[1]);
        const reach = (@abs(self.plane.slope_x) + @abs(self.plane.slope_z)) * cell * 0.5;
        const low = @min(@max(middle - reach, self.range[0]), self.range[1]);
        const high = @min(@max(middle + reach, self.range[0]), self.range[1]);
        return self.piece(column, .{ low, high }, middle, .full, true);
    }

    /// The piece of a cell the triangle covers in part: `part` is what is left
    /// of the triangle inside it.
    fn partOfCell(self: *const Surface, column: u32, centre: [2]f32, cell: f32, part: *const Cut, left: f32, near: f32) Piece {
        const scale = 1 / cell;
        var low: @Vector(4, f32) = @splat(std.math.inf(f32));
        var high: @Vector(4, f32) = @splat(-std.math.inf(f32));
        for (part.points[0..part.count]) |point| {
            const across = (point[0] - left) * scale;
            const along = (point[2] - near) * scale;
            const lanes: @Vector(4, f32) = .{ across, along, (across + along) * 0.5, (across - along + 1) * 0.5 };
            low = @min(low, lanes);
            high = @max(high, lanes);
        }
        const range = part.limits(1);
        const middle = if (self.plane.upright) range[1] else self.plane.heightAt(centre[0], centre[1]);
        return self.piece(column, range, middle, .ofLimits(low, high), covers(part, centre, cell));
    }

    fn piece(self: *const Surface, column: u32, range: [2]f32, middle: f32, footprint: Footprint, centre: bool) Piece {
        const flat_enough = self.area != 0;
        return .{
            .column = column,
            .min = range[0],
            .max = range[1],
            .footprint = footprint,
            .top = .{
                .floor = @min(@max(middle, range[0]), range[1]),
                .low = range[0],
                .high = range[1],
                .slope_x = if (flat_enough) self.plane.slope_x else 0,
                .slope_z = if (flat_enough) self.plane.slope_z else 0,
                .footprint = footprint,
                .area = self.area,
                .centre = centre,
            },
        };
    }
};

/// True when `point` (x, z) is inside the polygon seen from above, whichever way
/// it winds. A point on the seam of two triangles is in both of them.
fn covers(polygon: *const Cut, point: [2]f32, cell: f32) bool {
    const seam = cell * cell * 1e-3;
    var left = false;
    var right = false;
    var previous = polygon.points[polygon.count - 1];
    for (polygon.points[0..polygon.count]) |corner| {
        const side = (corner[0] - previous[0]) * (point[1] - previous[2]) - (corner[2] - previous[2]) * (point[0] - previous[0]);
        if (side > seam) left = true;
        if (side < -seam) right = true;
        previous = corner;
    }
    return !(left and right);
}

test {
    _ = @import("voxels_tests.zig");
}
