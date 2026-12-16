//! Deterministic, allocation-free-per-frame 3D counting-sort spatial hash
//! for cloth self-collision and multi-garment layer collision.
//!
//! Uses a power-of-two open-addressed bucket array (`cell_start` + `entries`)
//! populated by a two-pass counting sort in ascending item order, so every
//! bucket's entries are strictly ascending and 100% deterministic across runs
//! and targets (including `wasm32-wasi`).
const std = @import("std");
const math3 = @import("math3.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math3.Vec3;
const Aabb = math3.Aabb;

/// 3D spatial hash storing arbitrary `u32` item IDs across grid cells.
pub const SpatialHash3D = struct {
    allocator: Allocator,
    table_size: u32 = 0,
    mask: u32 = 0,
    cell_size: f32 = 0.02,
    inv_cell: f32 = 50.0,
    /// `cell_start[bucket] .. cell_start[bucket + 1]` slices `entries`.
    cell_start: []u32 = &.{},
    /// Scratch histogram / write cursors (`table_size` long).
    cursors: []u32 = &.{},
    /// Flat bucketed item IDs (ascending within every bucket).
    entries: []u32 = &.{},
    /// Per-item bucket hash cached during point builds (`item_count` long).
    item_buckets: []u32 = &.{},
    /// Active item count stored in `entries`.
    entry_count: u32 = 0,

    /// Release all owned buffers.
    pub fn deinit(self: *SpatialHash3D) void {
        if (self.cell_start.len > 0) self.allocator.free(self.cell_start);
        if (self.cursors.len > 0) self.allocator.free(self.cursors);
        if (self.entries.len > 0) self.allocator.free(self.entries);
        if (self.item_buckets.len > 0) self.allocator.free(self.item_buckets);
        self.* = .{ .allocator = self.allocator };
    }

    /// Hash 3D integer cell coordinates into `0 .. table_size - 1`.
    pub inline fn hashCoords(self: *const SpatialHash3D, cell_x: i32, cell_y: i32, cell_z: i32) u32 {
        const hx: u32 = @bitCast(cell_x *% 92837111);
        const hy: u32 = @bitCast(cell_y *% 689287499);
        const hz: u32 = @bitCast(cell_z *% 283923481);
        return (hx ^ hy ^ hz) & self.mask;
    }

    /// Convert a world coordinate into a grid integer coordinate. The clamp sits
    /// far out (1e9 cells, far inside `i32` with a neighbour step to spare): at
    /// 1e6 cells every particle of a cloth 30 km out shared one edge cell, and
    /// the broadphase examined every pair.
    pub inline fn coordOf(self: *const SpatialHash3D, value: f32) i32 {
        const scaled = value * self.inv_cell;
        const clamped = std.math.clamp(if (std.math.isFinite(scaled)) scaled else 0.0, -1e9, 1e9);
        return @intFromFloat(@floor(clamped));
    }

    /// Build the spatial hash over `positions` (one entry per point index `0..positions.len-1`).
    /// Reuses existing heap capacity after the first call.
    pub fn buildPoints(self: *SpatialHash3D, positions: []const Vec3, cell_size: f32) !void {
        const count: u32 = @intCast(positions.len);
        self.cell_size = @max(cell_size, 1e-4);
        self.inv_cell = 1.0 / self.cell_size;
        if (count == 0) {
            self.entry_count = 0;
            return;
        }
        try self.ensureTable(count * 4, count);
        @memset(self.cursors[0..self.table_size], 0);

        for (positions, 0..) |pos, idx| {
            const bucket = self.hashCoords(self.coordOf(pos[0]), self.coordOf(pos[1]), self.coordOf(pos[2]));
            self.item_buckets[idx] = bucket;
            self.cursors[bucket] += 1;
        }

        var sum: u32 = 0;
        for (0..self.table_size) |bucket| {
            self.cell_start[bucket] = sum;
            const c = self.cursors[bucket];
            self.cursors[bucket] = sum;
            sum += c;
        }
        self.cell_start[self.table_size] = sum;

        for (0..count) |idx| {
            const bucket = self.item_buckets[idx];
            const dst = self.cursors[bucket];
            self.entries[dst] = @intCast(idx);
            self.cursors[bucket] = dst + 1;
        }
        self.entry_count = sum;
    }

    /// Build the spatial hash over AABBs (e.g., cloth triangles or edges), inserting each
    /// item into every grid cell its AABB overlaps (clamped to at most 4x4x4 cells per item
    /// to guarantee bounded time even on large/stretched triangles).
    pub fn buildAabbs(self: *SpatialHash3D, boxes: []const Aabb, cell_size: f32) !void {
        const count: u32 = @intCast(boxes.len);
        self.cell_size = @max(cell_size, 1e-4);
        self.inv_cell = 1.0 / self.cell_size;
        if (count == 0) {
            self.entry_count = 0;
            return;
        }

        // Pass 1: compute total entry count and bucket histogram.
        try self.ensureTable(count * 4, count);
        @memset(self.cursors[0..self.table_size], 0);

        var total_entries: u64 = 0;
        for (boxes) |box| {
            const cmin_x = self.coordOf(box.min[0]);
            const cmin_y = self.coordOf(box.min[1]);
            const cmin_z = self.coordOf(box.min[2]);
            const cmax_x = @min(self.coordOf(box.max[0]), cmin_x + 3);
            const cmax_y = @min(self.coordOf(box.max[1]), cmin_y + 3);
            const cmax_z = @min(self.coordOf(box.max[2]), cmin_z + 3);
            var cz = cmin_z;
            while (cz <= cmax_z) : (cz += 1) {
                var cy = cmin_y;
                while (cy <= cmax_y) : (cy += 1) {
                    var cx = cmin_x;
                    while (cx <= cmax_x) : (cx += 1) {
                        const bucket = self.hashCoords(cx, cy, cz);
                        self.cursors[bucket] += 1;
                        total_entries += 1;
                    }
                }
            }
        }

        const entry_total: u32 = @intCast(@min(total_entries, std.math.maxInt(u32)));
        try self.ensureEntries(entry_total);

        var sum: u32 = 0;
        for (0..self.table_size) |bucket| {
            self.cell_start[bucket] = sum;
            const c = self.cursors[bucket];
            self.cursors[bucket] = sum;
            sum += c;
        }
        self.cell_start[self.table_size] = sum;

        // Pass 2: scatter item IDs in ascending order into buckets.
        for (boxes, 0..) |box, idx| {
            const cmin_x = self.coordOf(box.min[0]);
            const cmin_y = self.coordOf(box.min[1]);
            const cmin_z = self.coordOf(box.min[2]);
            const cmax_x = @min(self.coordOf(box.max[0]), cmin_x + 3);
            const cmax_y = @min(self.coordOf(box.max[1]), cmin_y + 3);
            const cmax_z = @min(self.coordOf(box.max[2]), cmin_z + 3);
            var cz = cmin_z;
            while (cz <= cmax_z) : (cz += 1) {
                var cy = cmin_y;
                while (cy <= cmax_y) : (cy += 1) {
                    var cx = cmin_x;
                    while (cx <= cmax_x) : (cx += 1) {
                        const bucket = self.hashCoords(cx, cy, cz);
                        const dst = self.cursors[bucket];
                        self.entries[dst] = @intCast(idx);
                        self.cursors[bucket] = dst + 1;
                    }
                }
            }
        }
        self.entry_count = sum;
    }

    /// Items in bucket `(cell_x, cell_y, cell_z)`.
    pub inline fn bucketItems(self: *const SpatialHash3D, cell_x: i32, cell_y: i32, cell_z: i32) []const u32 {
        if (self.entry_count == 0 or self.table_size == 0) return &.{};
        const bucket = self.hashCoords(cell_x, cell_y, cell_z);
        return self.entries[self.cell_start[bucket]..self.cell_start[bucket + 1]];
    }

    /// Every buffer is allocated before the old one is freed, so running out of
    /// memory leaves the hash whole (and empty until the next build) instead of
    /// holding a freed buffer that `deinit` would free again.
    fn ensureTable(self: *SpatialHash3D, desired_buckets: u32, desired_items: u32) !void {
        self.entry_count = 0;
        const min_size: u32 = @max(64, std.math.ceilPowerOfTwo(u32, @min(desired_buckets, 1 << 18)) catch (1 << 18));
        if (min_size > self.table_size) {
            const cell_start = try self.allocator.alloc(u32, min_size + 1);
            errdefer self.allocator.free(cell_start);
            const cursors = try self.allocator.alloc(u32, min_size);
            if (self.cell_start.len > 0) self.allocator.free(self.cell_start);
            if (self.cursors.len > 0) self.allocator.free(self.cursors);
            self.cell_start = cell_start;
            self.cursors = cursors;
            self.table_size = min_size;
            self.mask = min_size - 1;
        }
        try self.ensureEntries(desired_items);
        if (desired_items > self.item_buckets.len) {
            const item_buckets = try self.allocator.alloc(u32, desired_items);
            if (self.item_buckets.len > 0) self.allocator.free(self.item_buckets);
            self.item_buckets = item_buckets;
        }
    }

    fn ensureEntries(self: *SpatialHash3D, desired: u32) !void {
        if (desired <= self.entries.len) return;
        const grow = @max(desired, @as(u32, @intCast(self.entries.len)) * 2);
        const entries = try self.allocator.alloc(u32, grow);
        if (self.entries.len > 0) self.allocator.free(self.entries);
        self.entries = entries;
    }
};
