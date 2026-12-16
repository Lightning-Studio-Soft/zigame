//! **The spatial hash** (docs/SCALE.md → "Local motion"): a uniform grid over
//! the crowd's region, rebuilt every tick by a counting sort, so "who is near
//! me" is a walk over nine cells and "how crowded is it here" is a subtraction.
//!
//! Two phases. The cell of every unit is computed in parallel (each row writes
//! its own slot); the counting sort — histogram, prefix sum, scatter — runs on
//! the calling thread in index order, so the units of one cell are listed in
//! ascending index whatever ran the first phase. Deterministic by construction,
//! and about a millisecond for a quarter of a million rows.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const units_mod = @import("units.zig");

const Units = units_mod.Units;

pub const SpatialHash = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    cell_size: f32,
    /// `1 / cell_size`: a multiply per row rather than a divide.
    inv_cell: f32,
    origin_x: f32,
    origin_z: f32,
    /// `cell_start[c] .. cell_start[c + 1]` indexes `sorted` for cell `c`.
    cell_start: []u32,
    /// Unit indices grouped by cell, ascending within a cell — also the
    /// permutation `Units.reorder` takes, after which it is the identity.
    sorted: []u32,
    /// Each unit's cell (the parallel phase's output).
    cell_of: []u32,
    /// Scratch for `markReordered`, one per row.
    scratch: []u32,
    /// Scratch: the histogram, then the scatter cursors.
    fill: []u32,
    /// Rows the last `build` sorted.
    count: u32 = 0,

    pub const max_cells: u64 = 1024 * 1024;

    /// A grid of `cell_size` metres over `size_x × size_z` from the origin,
    /// for at most `capacity` rows.
    pub fn init(allocator: std.mem.Allocator, origin_x: f32, origin_z: f32, size_x: f32, size_z: f32, cell_size: f32, capacity: u32) !SpatialHash {
        if (!(size_x >= 0) or !(size_z >= 0) or !(cell_size > 0)) return error.GridTooLarge;
        const grid_cols = @ceil(size_x / cell_size);
        const grid_rows = @ceil(size_z / cell_size);
        if (!(grid_cols <= 65_536) or !(grid_rows <= 65_536)) return error.GridTooLarge;
        const width: u32 = @max(1, @as(u32, @intFromFloat(grid_cols)));
        const height: u32 = @max(1, @as(u32, @intFromFloat(grid_rows)));
        if (@as(u64, width) * @as(u64, height) > max_cells) return error.GridTooLarge;
        const cells: usize = @as(usize, width) * @as(usize, height);
        const cell_start = try allocator.alloc(u32, cells + 1);
        errdefer allocator.free(cell_start);
        const sorted = try allocator.alloc(u32, capacity);
        errdefer allocator.free(sorted);
        const cell_of = try allocator.alloc(u32, capacity);
        errdefer allocator.free(cell_of);
        const scratch = try allocator.alloc(u32, capacity);
        errdefer allocator.free(scratch);
        const fill = try allocator.alloc(u32, cells);
        @memset(cell_start, 0);
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .cell_size = cell_size,
            .inv_cell = 1.0 / cell_size,
            .origin_x = origin_x,
            .origin_z = origin_z,
            .cell_start = cell_start,
            .sorted = sorted,
            .cell_of = cell_of,
            .scratch = scratch,
            .fill = fill,
        };
    }

    pub fn deinit(self: *SpatialHash) void {
        self.allocator.free(self.cell_start);
        self.allocator.free(self.sorted);
        self.allocator.free(self.cell_of);
        self.allocator.free(self.scratch);
        self.allocator.free(self.fill);
        self.* = undefined;
    }

    /// After the rows were put in `sorted`'s order (`Units.reorder`), the
    /// sort is the identity and each row's cell moves with it.
    pub fn markReordered(self: *SpatialHash) void {
        const count = self.count;
        for (self.sorted[0..count], 0..) |old, new| self.scratch[new] = self.cell_of[old];
        @memcpy(self.cell_of[0..count], self.scratch[0..count]);
        for (self.sorted[0..count], 0..) |*slot, index| slot.* = @intCast(index);
    }

    pub fn cellCount(self: *const SpatialHash) usize {
        return @as(usize, self.width) * @as(usize, self.height);
    }

    /// The cell a point falls in, clamped onto the grid.
    pub fn cellOf(self: *const SpatialHash, px: f32, pz: f32) u32 {
        const fx = (px - self.origin_x) * self.inv_cell;
        const fz = (pz - self.origin_z) * self.inv_cell;
        const max_x: f32 = @floatFromInt(self.width - 1);
        const max_z: f32 = @floatFromInt(self.height - 1);
        const cx: u32 = @intFromFloat(@min(@max(if (fx == fx) fx else 0, 0), max_x));
        const cz: u32 = @intFromFloat(@min(@max(if (fz == fz) fz else 0, 0), max_z));
        return cz * self.width + cx;
    }

    pub fn cellX(self: *const SpatialHash, cell: u32) u32 {
        return cell % self.width;
    }

    pub fn cellZ(self: *const SpatialHash, cell: u32) u32 {
        return cell / self.width;
    }

    /// The rows in `cell`, ascending.
    pub fn rows(self: *const SpatialHash, cell: u32) []const u32 {
        return self.sorted[self.cell_start[cell]..self.cell_start[cell + 1]];
    }

    /// How many rows are in `cell`.
    pub fn density(self: *const SpatialHash, cell: u32) u32 {
        return self.cell_start[cell + 1] - self.cell_start[cell];
    }

    const Assign = struct {
        hash: *SpatialHash,
        units: *const Units,

        fn run(self: *Assign, partition: u32, start: usize, end: usize) void {
            _ = partition;
            for (start..end) |index| self.hash.cell_of[index] = self.hash.cellOf(self.units.x[index], self.units.z[index]);
        }
    };

    /// Sort the live rows into cells.
    pub fn build(self: *SpatialHash, units: *const Units, pool: *jobs.Pool) void {
        const count = units.count;
        self.count = count;
        var assign = Assign{ .hash = self, .units = units };
        pool.run(count, jobs.partitionsFor(count, 8192), &assign, Assign.run);

        const cells = self.cellCount();
        @memset(self.fill, 0);
        for (self.cell_of[0..count]) |cell| self.fill[cell] += 1;
        var running: u32 = 0;
        for (0..cells) |cell| {
            self.cell_start[cell] = running;
            running += self.fill[cell];
            self.fill[cell] = self.cell_start[cell];
        }
        self.cell_start[cells] = running;
        for (self.cell_of[0..count], 0..) |cell, index| {
            self.sorted[self.fill[cell]] = @intCast(index);
            self.fill[cell] += 1;
        }
    }
};

test {
    _ = @import("spatial_hash_tests.zig");
}
