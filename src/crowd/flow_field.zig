//! **The flow field** (docs/SCALE.md → "Flow fields"): a grid over a crowd's
//! region, a cost per cell, the distance from every cell to the nearest target
//! and the direction each cell sends a unit in.
//!
//! - **Cost** is one byte per cell: `1` for flat ground, more for a slope
//!   (`slopeCost`), `blocked_cost` for an obstacle or a slope too steep to
//!   walk. A blocked cell remembers the obstacle's top (`top`), which is what
//!   a climbing unit compares its height with.
//! - **Distance** is the eikonal equation `|grad T| = cost` solved by **fast
//!   marching** from every target cell over the four neighbours (the
//!   first-order upwind update), so the level sets are circles round a point
//!   and straight lines along a wall's face — never the octagons an
//!   eight-neighbour Dijkstra draws, whose shortest ways run diagonally to the
//!   target's row and then along it (the funnel the part 1 demo showed). The
//!   heap orders equal distances by cell index and every operation is an IEEE
//!   basic one (`@sqrt` included), so the field is a function of its inputs
//!   alone, on every machine.
//! - **A target is an area.** Every target cell is a source at distance 0,
//!   blocked or not: a base with a collider blocks its own cells, and the
//!   open cells round its whole footprint lead into it from every side.
//! - **Direction** per cell is the upwind gradient of the distance, `-grad T`
//!   normalised — a continuous unit vector, not one of eight. A target cell, a
//!   blocked cell and a cell no target reaches send nowhere.
//!
//! Recomputed only when it has to be: `setTargets` and every cost change mark
//! it dirty, `rebuildIfDirty` runs the march once per change, and a tick on an
//! unchanged field costs nothing here.
const std = @import("std");

/// A cell nothing walks through.
pub const blocked_cost: u8 = 255;
/// The distance of a cell no target reaches.
pub const unreachable_distance: f32 = std.math.inf(f32);
/// The four neighbours, `(dx, dz)`: west, east, south (-z), north (+z).
pub const offsets = [4][2]i32{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } };
/// All eight neighbours, the four above first.
const ring = offsets ++ [4][2]i32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } };

/// Cost of a cell from its slope (rise per metre): flat is 1, every 0.1 of
/// rise adds one, and `max_slope` and past is blocked.
pub fn slopeCost(slope: f32, max_slope: f32) u8 {
    if (!(slope >= 0)) return 1;
    if (slope >= max_slope) return blocked_cost;
    const extra = @floor(slope * 10);
    if (extra >= 253) return 254;
    return 1 + @as(u8, @intFromFloat(extra));
}

pub const FlowField = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    cell_size: f32,
    origin_x: f32,
    origin_z: f32,
    /// Per cell: `1..254`, or `blocked_cost`.
    cost: []u8,
    /// The cost the ground alone gives (`setGround`); obstacles are laid over it.
    base_cost: []u8,
    /// Ground height per cell.
    ground: []f32,
    /// Where a unit stands in the cell: the ground, or a blocking obstacle's top.
    top: []f32,
    /// The cost-weighted metres to the nearest target (`unreachable_distance`
    /// where none reaches); 0 on a target cell.
    distance: []f32,
    /// The direction each cell sends a unit in, a unit vector; `(0, 0)` for a
    /// target, a blocked or an unreachable cell.
    flow_x: []f32,
    flow_z: []f32,
    /// The march's accepted distances: a cell's distance once it is accepted,
    /// `unreachable_distance` before (scratch between rebuilds) — one read
    /// answers "accepted?" and "how far?".
    fixed: []f32,
    /// Target cell indices, sorted and unique.
    targets: std.ArrayList(u32) = .empty,
    dirty: bool = true,
    /// How many times the distances were recomputed.
    rebuilds: u32 = 0,
    /// The heap's storage, kept between rebuilds.
    heap: std.ArrayList(u64) = .empty,

    /// Most cells a single flow field allocates (1024 × 1024 = ~26 MiB).
    pub const max_cells: u64 = 1024 * 1024;

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32, cell_size: f32, origin_x: f32, origin_z: f32) !FlowField {
        if (width == 0 or height == 0 or !(cell_size > 0) or @as(u64, width) * @as(u64, height) > max_cells) return error.GridTooLarge;
        const cells: usize = @as(usize, width) * @as(usize, height);
        const cost = try allocator.alloc(u8, cells);
        errdefer allocator.free(cost);
        const base_cost = try allocator.alloc(u8, cells);
        errdefer allocator.free(base_cost);
        const ground = try allocator.alloc(f32, cells);
        errdefer allocator.free(ground);
        const top = try allocator.alloc(f32, cells);
        errdefer allocator.free(top);
        const distance = try allocator.alloc(f32, cells);
        errdefer allocator.free(distance);
        const flow_x = try allocator.alloc(f32, cells);
        errdefer allocator.free(flow_x);
        const flow_z = try allocator.alloc(f32, cells);
        errdefer allocator.free(flow_z);
        const fixed = try allocator.alloc(f32, cells);
        errdefer allocator.free(fixed);
        @memset(cost, 1);
        @memset(base_cost, 1);
        @memset(ground, 0);
        @memset(top, 0);
        @memset(distance, unreachable_distance);
        @memset(flow_x, 0);
        @memset(flow_z, 0);
        @memset(fixed, unreachable_distance);
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .cell_size = cell_size,
            .origin_x = origin_x,
            .origin_z = origin_z,
            .cost = cost,
            .base_cost = base_cost,
            .ground = ground,
            .top = top,
            .distance = distance,
            .flow_x = flow_x,
            .flow_z = flow_z,
            .fixed = fixed,
        };
    }

    pub fn deinit(self: *FlowField) void {
        self.allocator.free(self.cost);
        self.allocator.free(self.base_cost);
        self.allocator.free(self.ground);
        self.allocator.free(self.top);
        self.allocator.free(self.distance);
        self.allocator.free(self.flow_x);
        self.allocator.free(self.flow_z);
        self.allocator.free(self.fixed);
        self.targets.deinit(self.allocator);
        self.heap.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn cellCount(self: *const FlowField) usize {
        return @as(usize, self.width) * @as(usize, self.height);
    }

    /// The cell a point falls in, or null outside the grid.
    pub fn cellOf(self: *const FlowField, px: f32, pz: f32) ?u32 {
        const fx = (px - self.origin_x) / self.cell_size;
        const fz = (pz - self.origin_z) / self.cell_size;
        if (!(fx >= 0) or !(fz >= 0)) return null;
        if (!(fx < @as(f32, @floatFromInt(self.width))) or !(fz < @as(f32, @floatFromInt(self.height)))) return null;
        const cx: u32 = @intFromFloat(fx);
        const cz: u32 = @intFromFloat(fz);
        if (cx >= self.width or cz >= self.height) return null;
        return cz * self.width + cx;
    }

    /// The cell a point falls in, clamped onto the grid (a NaN lands on 0).
    pub fn clampedCellOf(self: *const FlowField, px: f32, pz: f32) u32 {
        const fx = (px - self.origin_x) / self.cell_size;
        const fz = (pz - self.origin_z) / self.cell_size;
        const max_x: f32 = @floatFromInt(self.width - 1);
        const max_z: f32 = @floatFromInt(self.height - 1);
        const cx: u32 = @intFromFloat(@min(@max(if (fx == fx) fx else 0, 0), max_x));
        const cz: u32 = @intFromFloat(@min(@max(if (fz == fz) fz else 0, 0), max_z));
        return cz * self.width + cx;
    }

    pub fn cellX(self: *const FlowField, cell: u32) u32 {
        return cell % self.width;
    }

    pub fn cellZ(self: *const FlowField, cell: u32) u32 {
        return cell / self.width;
    }

    /// The centre of a cell on the ground plane.
    pub fn cellCentre(self: *const FlowField, cell: u32) [2]f32 {
        return .{
            self.origin_x + (@as(f32, @floatFromInt(self.cellX(cell))) + 0.5) * self.cell_size,
            self.origin_z + (@as(f32, @floatFromInt(self.cellZ(cell))) + 0.5) * self.cell_size,
        };
    }

    pub fn isBlocked(self: *const FlowField, cell: u32) bool {
        return self.cost[cell] == blocked_cost;
    }

    /// The direction a unit in `cell` is sent, a unit vector or zero.
    pub fn directionAt(self: *const FlowField, cell: u32) [2]f32 {
        return .{ self.flow_x[cell], self.flow_z[cell] };
    }

    /// Whether any target reaches `cell`.
    pub fn isReachable(self: *const FlowField, cell: u32) bool {
        return self.distance[cell] < unreachable_distance;
    }

    /// Whether `cell` is one of the targets.
    pub fn isTarget(self: *const FlowField, cell: u32) bool {
        return std.sort.binarySearch(u32, self.targets.items, cell, orderU32) != null;
    }

    fn orderU32(context: u32, item: u32) std.math.Order {
        return std.math.order(context, item);
    }

    /// Set the ground height of every cell (`heights.len == cellCount()`):
    /// the base cost follows the slope to the steepest 4-neighbour, and every
    /// obstacle is forgotten (lay them again).
    pub fn setGround(self: *FlowField, heights: []const f32, max_slope: f32) void {
        @memcpy(self.ground, heights);
        for (0..self.cellCount()) |index| {
            const cell: u32 = @intCast(index);
            const here = self.ground[cell];
            var steepest: f32 = 0;
            const cx = self.cellX(cell);
            const cz = self.cellZ(cell);
            if (cx > 0) steepest = @max(steepest, @abs(self.ground[cell - 1] - here));
            if (cx + 1 < self.width) steepest = @max(steepest, @abs(self.ground[cell + 1] - here));
            if (cz > 0) steepest = @max(steepest, @abs(self.ground[cell - self.width] - here));
            if (cz + 1 < self.height) steepest = @max(steepest, @abs(self.ground[cell + self.width] - here));
            self.base_cost[cell] = slopeCost(steepest / self.cell_size, max_slope);
        }
        self.clearObstacles();
    }

    /// Back to the ground's own costs: no obstacle anywhere.
    pub fn clearObstacles(self: *FlowField) void {
        @memcpy(self.cost, self.base_cost);
        @memcpy(self.top, self.ground);
        self.dirty = true;
    }

    /// Block one cell under an obstacle whose top is at `top_height` (the
    /// highest of several wins).
    pub fn block(self: *FlowField, cell: u32, top_height: f32) void {
        if (self.cost[cell] == blocked_cost) {
            self.top[cell] = @max(self.top[cell], top_height);
        } else {
            self.cost[cell] = blocked_cost;
            self.top[cell] = @max(top_height, self.ground[cell]);
        }
        self.dirty = true;
    }

    /// Block every cell whose centre lies in the box `[min_x, max_x) ×
    /// [min_z, max_z)` on the ground plane, under a top at `top_height`.
    pub fn blockBox(self: *FlowField, min_x: f32, min_z: f32, max_x: f32, max_z: f32, top_height: f32) void {
        for (0..self.cellCount()) |index| {
            const cell: u32 = @intCast(index);
            const centre = self.cellCentre(cell);
            if (centre[0] >= min_x and centre[0] < max_x and centre[1] >= min_z and centre[1] < max_z) self.block(cell, top_height);
        }
    }

    /// The target cells (any order, repeats allowed). Marks the field dirty
    /// only when the set changed.
    pub fn setTargets(self: *FlowField, cells: []const u32) !void {
        var sorted: std.ArrayList(u32) = .empty;
        defer sorted.deinit(self.allocator);
        try sorted.ensureTotalCapacity(self.allocator, cells.len);
        for (cells) |cell| {
            if (cell < self.cellCount()) sorted.appendAssumeCapacity(cell);
        }
        std.mem.sort(u32, sorted.items, {}, std.sort.asc(u32));
        var unique: usize = 0;
        for (sorted.items, 0..) |cell, index| {
            if (index > 0 and sorted.items[index - 1] == cell) continue;
            sorted.items[unique] = cell;
            unique += 1;
        }
        sorted.shrinkRetainingCapacity(unique);
        if (std.mem.eql(u32, sorted.items, self.targets.items)) return;
        self.targets.clearRetainingCapacity();
        try self.targets.appendSlice(self.allocator, sorted.items);
        self.dirty = true;
    }

    fn neighbour(self: *const FlowField, cx: i32, cz: i32) ?u32 {
        if (cx < 0 or cz < 0) return null;
        if (cx >= self.width or cz >= self.height) return null;
        return @as(u32, @intCast(cz)) * self.width + @as(u32, @intCast(cx));
    }

    /// One direction's part of the upwind quadratic, `weight * (T - base)^2`:
    /// the accepted neighbour nearer the target on one axis, second order
    /// (`(3T - 4T1 + T2) / 2h`: weight 9/4, base `(4T1 - T2) / 3`) when the next
    /// cell out on that side is accepted and nearer still (never beside a
    /// source, whose cells are all 0), first order otherwise.
    const Term = struct {
        weight: f32,
        base: f32,
        /// The neighbour's own distance: the answer may not be below it.
        nearest: f32,
    };

    /// The axis's term from the two neighbours `step` apart in the flat index
    /// (1 along x, `width` along z) of the cell at `cell`, or null when
    /// neither is accepted. `low_ok` / `high_ok` say whether each neighbour
    /// is on the grid, and `low_far` / `high_far` the next cell out.
    fn axisTerm(self: *const FlowField, cell: u32, stride: u32, low_ok: bool, high_ok: bool, low_far: bool, high_far: bool) ?Term {
        const low = if (low_ok) self.fixed[cell - stride] else unreachable_distance;
        const high = if (high_ok) self.fixed[cell + stride] else unreachable_distance;
        const best = @min(low, high);
        if (!(best < unreachable_distance)) return null;
        const beyond = if (low <= high)
            (if (low_far) self.fixed[cell - 2 * stride] else unreachable_distance)
        else
            (if (high_far) self.fixed[cell + 2 * stride] else unreachable_distance);
        if (beyond < best) return .{ .weight = 2.25, .base = (4 * best - beyond) / 3, .nearest = best };
        return .{ .weight = 1, .base = best, .nearest = best };
    }

    /// The upwind solution from one or two orthogonal terms and the step
    /// `h * cost`: both when the quadratic has a root at or past both
    /// neighbours, else the better of each alone.
    fn solveTerms(along_x: ?Term, along_z: ?Term, step: f32) f32 {
        if (along_x) |x_term| {
            if (along_z) |z_term| {
                const sum = x_term.weight + z_term.weight;
                const middle = x_term.weight * x_term.base + z_term.weight * z_term.base;
                const squares = x_term.weight * x_term.base * x_term.base + z_term.weight * z_term.base * z_term.base;
                const discriminant = middle * middle - sum * (squares - step * step);
                if (discriminant >= 0) {
                    const both = (middle + @sqrt(discriminant)) / sum;
                    if (both >= @max(x_term.nearest, z_term.nearest)) return both;
                }
            }
        }
        var best = unreachable_distance;
        for ([2]?Term{ along_x, along_z }) |maybe| {
            const term = maybe orelse continue;
            // `base + step / sqrt(weight)`: sqrt(9/4) is 3/2.
            const alone = if (term.weight == 1) term.base + step else term.base + step * (2.0 / 3.0);
            best = @min(best, @max(alone, term.nearest));
        }
        return best;
    }

    /// The accepted distance of the diagonal neighbour `cell + dx + dz * width`
    /// (both on the grid), or `unreachable_distance` — also when the step to it
    /// would cut a blocked corner (either cell it passes is blocked and not a
    /// target).
    fn diagonal(self: *const FlowField, cell: u32, dx: i32, dz: i32) f32 {
        const row: i64 = @as(i64, dz) * self.width;
        const next: u32 = @intCast(@as(i64, cell) + dx + row);
        const value = self.fixed[next];
        if (!(value < unreachable_distance)) return value;
        const side_a: u32 = @intCast(@as(i64, cell) + dx);
        const side_b: u32 = @intCast(@as(i64, cell) + row);
        if (!self.passable(side_a) or !self.passable(side_b)) return unreachable_distance;
        return value;
    }

    /// Open ground, or a target (a blocked target is a source, not a wall).
    fn passable(self: *const FlowField, cell: u32) bool {
        return !self.isBlocked(cell) or self.distance[cell] == 0;
    }

    /// The upwind solution of `|grad T| = cost` at `cell` (column `cx`, row
    /// `cz`) from its accepted neighbours, the smaller of two stencils: the
    /// axes (a step of `cell_size * cost`, second order where two cells in a
    /// row are accepted) and the diagonals (√2 times the step, first order).
    /// The diagonal stencil rounds the level sets and the second order takes
    /// the rest of the bias out: the axes alone at first order left a march 8°
    /// off the true direction at 22.5°. Flat indices throughout: a division
    /// per call was a third of the march.
    fn solve(self: *const FlowField, cell: u32, cx: u32, cz: u32) f32 {
        const step = self.cell_size * @as(f32, @floatFromInt(self.cost[cell]));
        const west = cx > 0;
        const east = cx + 1 < self.width;
        const south = cz > 0;
        const north = cz + 1 < self.height;
        const axial = solveTerms(
            self.axisTerm(cell, 1, west, east, cx > 1, cx + 2 < self.width),
            self.axisTerm(cell, self.width, south, north, cz > 1, cz + 2 < self.height),
            step,
        );
        var rising = unreachable_distance;
        var falling = unreachable_distance;
        if (east and north) rising = @min(rising, self.diagonal(cell, 1, 1));
        if (west and south) rising = @min(rising, self.diagonal(cell, -1, -1));
        if (west and north) falling = @min(falling, self.diagonal(cell, -1, 1));
        if (east and south) falling = @min(falling, self.diagonal(cell, 1, -1));
        if (!(@min(rising, falling) < unreachable_distance)) return axial;
        return @min(axial, meet(rising, falling, step * sqrt_two));
    }

    const sqrt_two: f32 = 1.4142135;

    /// The upwind update from two orthogonal directions' distances a step apart.
    fn meet(first: f32, second: f32, step: f32) f32 {
        const low = @min(first, second);
        const high = @max(first, second);
        if (!(high < unreachable_distance) or high - low >= step) return low + step;
        const gap = high - low;
        return (low + high + @sqrt(2 * step * step - gap * gap)) * 0.5;
    }

    /// Recompute the distances and the directions when anything changed.
    /// Answers whether it did.
    pub fn rebuildIfDirty(self: *FlowField) !bool {
        if (!self.dirty) return false;
        self.dirty = false;
        self.rebuilds += 1;
        @memset(self.distance, unreachable_distance);
        @memset(self.fixed, unreachable_distance);
        self.heap.clearRetainingCapacity();
        // Every target cell is a source, blocked or not: a base's footprint
        // is the area its attackers arrive at (docs/SCALE.md).
        for (self.targets.items) |cell| {
            self.distance[cell] = 0;
            try self.push(0, cell);
        }
        // Fast marching: accept the nearest trial cell, then update its open
        // neighbours from what is accepted. The heap may hold stale entries
        // (a cell improved after it was pushed); the accepted flag skips them.
        while (self.pop()) |entry| {
            const cell: u32 = @truncate(entry);
            if (self.fixed[cell] < unreachable_distance) continue;
            self.fixed[cell] = self.distance[cell];
            const cx: i32 = @intCast(self.cellX(cell));
            const cz: i32 = @intCast(self.cellZ(cell));
            // The diagonals too: the accepted cell is in their diagonal stencil.
            for (ring) |offset| {
                const next = self.neighbour(cx + offset[0], cz + offset[1]) orelse continue;
                if (self.fixed[next] < unreachable_distance or self.isBlocked(next)) continue;
                const candidate = self.solve(next, @intCast(cx + offset[0]), @intCast(cz + offset[1]));
                if (candidate < self.distance[next]) {
                    self.distance[next] = candidate;
                    try self.push(candidate, next);
                }
            }
        }
        for (0..self.cellCount()) |index| self.flowOf(@intCast(index));
        return true;
    }

    /// One cell's direction: `-grad T`, normalised. Along each axis a central
    /// difference where both neighbours are reached (second order: a unit
    /// three cells from a point target is sent within a degree of it), and
    /// the one reached neighbour's one-sided difference, when it is nearer the
    /// target, beside a wall or the region's edge.
    fn flowOf(self: *FlowField, cell: u32) void {
        self.flow_x[cell] = 0;
        self.flow_z[cell] = 0;
        const here = self.distance[cell];
        if (!(here < unreachable_distance) or here == 0 or self.isBlocked(cell)) return;
        const cx: i32 = @intCast(self.cellX(cell));
        const cz: i32 = @intCast(self.cellZ(cell));
        const slope_x = self.descent(cx, cz, here, 0, 1);
        const slope_z = self.descent(cx, cz, here, 2, 3);
        const length_sq = slope_x * slope_x + slope_z * slope_z;
        if (!(length_sq > 0)) return;
        const length = @sqrt(length_sq);
        self.flow_x[cell] = slope_x / length;
        self.flow_z[cell] = slope_z / length;
    }

    /// How steeply the distance falls along one axis from a cell at `here`,
    /// signed toward `positive`: half the difference of the two neighbours
    /// when both are reached, else the one reached neighbour's drop when it
    /// is below `here`, else 0.
    fn descent(self: *const FlowField, cx: i32, cz: i32, here: f32, negative: usize, positive: usize) f32 {
        const below = self.distanceAt(cx, cz, negative, 1);
        const above = self.distanceAt(cx, cz, positive, 1);
        const has_below = below < unreachable_distance;
        const has_above = above < unreachable_distance;
        if (has_below and has_above) return (below - above) * 0.5;
        // One side only (a wall or the region's edge): the second-order
        // one-sided difference through the next cell out when it is reached
        // and agrees in sign, the first-order one otherwise.
        if (has_below and below < here) {
            const farther = self.distanceAt(cx, cz, negative, 2);
            if (farther < unreachable_distance) {
                const second = (4 * below - 3 * here - farther) * 0.5;
                if (second < 0) return second;
            }
            return below - here;
        }
        if (has_above and above < here) {
            const farther = self.distanceAt(cx, cz, positive, 2);
            if (farther < unreachable_distance) {
                const second = (3 * here - 4 * above + farther) * 0.5;
                if (second > 0) return second;
            }
            return here - above;
        }
        return 0;
    }

    /// The distance `reach` cells from `(cx, cz)` toward neighbour `which`,
    /// or `unreachable_distance` off the grid.
    fn distanceAt(self: *const FlowField, cx: i32, cz: i32, which: usize, reach: i32) f32 {
        const next = self.neighbour(cx + offsets[which][0] * reach, cz + offsets[which][1] * reach) orelse return unreachable_distance;
        return self.distance[next];
    }

    // ─── A binary min-heap over (distance bits << 32 | cell) ─────────────
    // A distance is never negative, so its bits order as the float does, and
    // equal distances order by cell index.

    fn push(self: *FlowField, distance: f32, cell: u32) !void {
        const key = (@as(u64, @as(u32, @bitCast(distance))) << 32) | cell;
        try self.heap.append(self.allocator, key);
        var index = self.heap.items.len - 1;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (self.heap.items[parent] <= self.heap.items[index]) break;
            std.mem.swap(u64, &self.heap.items[parent], &self.heap.items[index]);
            index = parent;
        }
    }

    fn pop(self: *FlowField) ?u64 {
        const items = self.heap.items;
        if (items.len == 0) return null;
        const top_entry = items[0];
        const last = self.heap.pop().?;
        if (self.heap.items.len == 0) return top_entry;
        self.heap.items[0] = last;
        var index: usize = 0;
        const len = self.heap.items.len;
        while (true) {
            const left = index * 2 + 1;
            const right = left + 1;
            var smallest = index;
            if (left < len and self.heap.items[left] < self.heap.items[smallest]) smallest = left;
            if (right < len and self.heap.items[right] < self.heap.items[smallest]) smallest = right;
            if (smallest == index) break;
            std.mem.swap(u64, &self.heap.items[smallest], &self.heap.items[index]);
            index = smallest;
        }
        return top_entry;
    }
};

test {
    _ = @import("flow_field_tests.zig");
}
