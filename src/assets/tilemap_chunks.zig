//! **Streaming a big tile map**: which chunks of it a camera can see, and which
//! built chunks to keep (docs/RENDERING.md → "Streaming big tile maps").
//!
//! A tile map up to `tilemap.max_dimension` cells a side is sixteen million
//! quads, far past what one frame can place or upload. So a map bigger than
//! `Options.stream_above_cells` is cut into square chunks of `chunk_cells` a
//! side; every frame the renderer asks `visibleChunks` which of them the
//! camera's frustum touches, builds the ones it has not kept, draws exactly
//! those, and `Resident.evict` drops the least recently seen beyond
//! `Options.max_resident_chunks`. What is built and what is uploaded is bounded
//! by what the camera sees, never by the size of the map.
//!
//! **Exact, not approximate.** A chunk is culled only when its whole box is
//! outside one frustum plane, grown by half a cell, so every tile that could
//! put a pixel on screen is drawn — and drawn with the same instance bytes, in
//! the same order among equals, as the whole map built at once. That is what
//! makes a streamed frame pixel-equal to a fully built one
//! (`tilemap_stream_render_tests.zig`).
//!
//! Core tier: plain arithmetic over a view-projection matrix and a placement,
//! no GPU. The renderer (`gpu/world_renderer.zig`) owns the entries.
const std = @import("std");
const math = @import("../math/vec.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;

/// Side of one chunk, in cells: 1,024 tiles, one small build.
pub const chunk_cells: u32 = 32;

/// When a map streams, and how much of it may be built at once.
pub const Options = struct {
    /// Maps with more cells than this stream; a smaller one is built whole,
    /// once, and reused until it changes (the path every map took before).
    stream_above_cells: u64 = 256 * 256,
    /// Most chunks kept built at a time: 256 x 1,024 tiles. A view that shows
    /// more than this draws the nearest ones and says so once.
    max_resident_chunks: u32 = 256,
};

/// Whether a `width` x `height` map streams under `options`.
pub fn streams(width: u32, height: u32, options: Options) bool {
    return @as(u64, width) * height > options.stream_above_cells;
}

/// An axis-aligned box in world space.
pub const Box = struct {
    min: [3]f32,
    max: [3]f32,

    pub fn center(self: Box) [3]f32 {
        return .{ (self.min[0] + self.max[0]) * 0.5, (self.min[1] + self.max[1]) * 0.5, (self.min[2] + self.max[2]) * 0.5 };
    }
};

/// Where a map's cells are in the world: cell `(col, row)` (row 0 the file's
/// top line) covers local `[col, col + 1] x [height - 1 - row, height - row]`
/// in cell units, mapped to the world by `origin + x * axis_x + y * axis_y`
/// — the same construction the renderer places every tile with
/// (`world_renderer.spriteWorldBasis`), scale and rotation included.
pub const Placement = struct {
    origin: [3]f32,
    /// One CELL along the map's x, in world units (right · scale · cell size).
    axis_x: [3]f32,
    /// One cell along the map's y.
    axis_y: [3]f32,
    grid_width: u32,
    grid_height: u32,

    /// How many chunks the map is cut into on each axis.
    pub fn chunksX(self: Placement) u32 {
        return std.math.divCeil(u32, self.grid_width, chunk_cells) catch unreachable;
    }

    pub fn chunksY(self: Placement) u32 {
        return std.math.divCeil(u32, self.grid_height, chunk_cells) catch unreachable;
    }

    /// The world box of the cells in columns `[col0, col1)`, rows `[row0, row1)`.
    pub fn boxOf(self: Placement, col0: u32, col1: u32, row0: u32, row1: u32) Box {
        const x0: f32 = @floatFromInt(col0);
        const x1: f32 = @floatFromInt(col1);
        // Row 0 is the TOP of the map: local y runs the other way.
        const y0: f32 = @floatFromInt(self.grid_height - row1);
        const y1: f32 = @floatFromInt(self.grid_height - row0);
        var box = Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
        for ([_][2]f32{ .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 }, .{ x1, y1 } }) |corner| {
            for (0..3) |axis| {
                const value = self.origin[axis] + corner[0] * self.axis_x[axis] + corner[1] * self.axis_y[axis];
                box.min[axis] = @min(box.min[axis], value);
                box.max[axis] = @max(box.max[axis], value);
            }
        }
        // Half a cell of slack on every side: over-including a chunk costs a
        // build, under-including one costs a missing tile.
        for (0..3) |axis| {
            const slack = 0.5 * (@abs(self.axis_x[axis]) + @abs(self.axis_y[axis]));
            box.min[axis] -= slack;
            box.max[axis] += slack;
        }
        return box;
    }
};

/// The cells chunk `id` covers.
pub const Range = struct {
    col0: u32,
    col1: u32,
    row0: u32,
    row1: u32,

    pub fn cellCount(self: Range) usize {
        return @as(usize, self.col1 - self.col0) * (self.row1 - self.row0);
    }
};

/// Chunk ids run row-major from the map's top-left: `cy * chunksX + cx`. So
/// ascending ids walk the chunks top to bottom, left to right — the order
/// that keeps a streamed frame's tiles in the order a whole build has them.
pub fn chunkRange(placement: Placement, id: u32) Range {
    const chunks_x = placement.chunksX();
    const cx = id % chunks_x;
    const cy = id / chunks_x;
    return .{
        .col0 = cx * chunk_cells,
        .col1 = @min((cx + 1) * chunk_cells, placement.grid_width),
        .row0 = cy * chunk_cells,
        .row1 = @min((cy + 1) * chunk_cells, placement.grid_height),
    };
}

/// A camera's view volume as six planes `a·x + b·y + c·z + d >= 0` inside.
pub const Frustum = struct {
    planes: [6][4]f32,

    /// The frustum of a row-vector view-projection (`clip = [x y z 1] · M`,
    /// the engine's convention). The near plane is taken at `z >= -w`, which
    /// holds for both depth conventions — slightly generous for WebGPU's
    /// `[0, 1]`, never short.
    pub fn fromViewProj(matrix: Mat) Frustum {
        var columns: [4][4]f32 = undefined;
        inline for (0..4) |column| {
            inline for (0..4) |row| columns[column][row] = matrix[row][column];
        }
        var frustum: Frustum = undefined;
        const signs = [_]struct { axis: usize, sign: f32 }{
            .{ .axis = 0, .sign = 1 }, .{ .axis = 0, .sign = -1 },
            .{ .axis = 1, .sign = 1 }, .{ .axis = 1, .sign = -1 },
            .{ .axis = 2, .sign = 1 }, .{ .axis = 2, .sign = -1 },
        };
        for (signs, 0..) |plane, index| {
            for (0..4) |component| frustum.planes[index][component] = columns[3][component] + plane.sign * columns[plane.axis][component];
        }
        return frustum;
    }

    /// False only when `box` is entirely outside one plane.
    pub fn intersects(self: Frustum, box: Box) bool {
        for (self.planes) |plane| {
            // The corner farthest along the plane's normal.
            var distance = plane[3];
            for (0..3) |axis| distance += plane[axis] * (if (plane[axis] >= 0) box.max[axis] else box.min[axis]);
            if (distance < 0) return false;
        }
        return true;
    }
};

/// Append the id of every chunk of the map the frustum may see to `out`,
/// ascending. A quadtree walk over chunk rectangles: a rectangle wholly
/// outside is skipped at once, so the cost follows what is visible, not the
/// size of the map.
pub fn visibleChunks(allocator: Allocator, frustum: Frustum, placement: Placement, out: *std.ArrayList(u32)) error{OutOfMemory}!void {
    const start = out.items.len;
    if (placement.grid_width == 0 or placement.grid_height == 0) return;
    try visit(allocator, frustum, placement, out, 0, placement.chunksX(), 0, placement.chunksY());
    std.mem.sort(u32, out.items[start..], {}, std.sort.asc(u32));
}

fn visit(allocator: Allocator, frustum: Frustum, placement: Placement, out: *std.ArrayList(u32), cx0: u32, cx1: u32, cy0: u32, cy1: u32) error{OutOfMemory}!void {
    const box = placement.boxOf(
        cx0 * chunk_cells,
        @min(cx1 * chunk_cells, placement.grid_width),
        cy0 * chunk_cells,
        @min(cy1 * chunk_cells, placement.grid_height),
    );
    if (!frustum.intersects(box)) return;
    const wide = cx1 - cx0;
    const tall = cy1 - cy0;
    if (wide == 1 and tall == 1) {
        try out.append(allocator, cy0 * placement.chunksX() + cx0);
        return;
    }
    // Split the longer side in two.
    if (wide >= tall) {
        const middle = cx0 + wide / 2;
        try visit(allocator, frustum, placement, out, cx0, middle, cy0, cy1);
        try visit(allocator, frustum, placement, out, middle, cx1, cy0, cy1);
    } else {
        const middle = cy0 + tall / 2;
        try visit(allocator, frustum, placement, out, cx0, cx1, cy0, middle);
        try visit(allocator, frustum, placement, out, cx0, cx1, middle, cy1);
    }
}

/// Keep at most `budget` of `ids` (ascending), the ones nearest `eye`,
/// preserving ascending order. Answers how many were dropped.
pub fn keepNearest(allocator: Allocator, placement: Placement, ids: *std.ArrayList(u32), eye: [3]f32, budget: u32) error{OutOfMemory}!usize {
    if (ids.items.len <= budget) return 0;
    const Ranked = struct {
        id: u32,
        distance: f32,
        fn nearer(_: void, left: @This(), right: @This()) bool {
            if (left.distance != right.distance) return left.distance < right.distance;
            return left.id < right.id;
        }
    };
    const ranked = try allocator.alloc(Ranked, ids.items.len);
    defer allocator.free(ranked);
    for (ids.items, ranked) |id, *slot| {
        const range = chunkRange(placement, id);
        const middle = placement.boxOf(range.col0, range.col1, range.row0, range.row1).center();
        var squared: f32 = 0;
        for (0..3) |axis| squared += (middle[axis] - eye[axis]) * (middle[axis] - eye[axis]);
        slot.* = .{ .id = id, .distance = squared };
    }
    std.mem.sort(Ranked, ranked, {}, Ranked.nearer);
    const dropped = ids.items.len - budget;
    for (ranked[0..budget], 0..) |kept, index| ids.items[index] = kept.id;
    ids.shrinkRetainingCapacity(budget);
    std.mem.sort(u32, ids.items, {}, std.sort.asc(u32));
    return dropped;
}

/// The built chunks of one map, kept across frames: each chunk's entries
/// (owned) and the last frame it was drawn.
pub fn Resident(comptime Entry: type) type {
    return struct {
        const Self = @This();

        chunks: std.AutoHashMapUnmanaged(u32, Chunk) = .empty,
        /// Chunks built from scratch, ever — what a test counts to prove a
        /// still camera builds nothing and a pan builds only the new edge.
        builds: u64 = 0,

        pub const Chunk = struct {
            entries: []Entry,
            used: u64,
        };

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.clear(allocator);
            self.chunks.deinit(allocator);
        }

        /// Drop every chunk (the map, its sheet or its placement changed).
        pub fn clear(self: *Self, allocator: Allocator) void {
            var iter = self.chunks.valueIterator();
            while (iter.next()) |chunk| allocator.free(chunk.entries);
            self.chunks.clearRetainingCapacity();
        }

        /// Chunk `id`'s entries, marked drawn on `frame`, or null when it
        /// has not been built (or was evicted).
        pub fn get(self: *Self, id: u32, frame: u64) ?[]const Entry {
            const chunk = self.chunks.getPtr(id) orelse return null;
            chunk.used = frame;
            return chunk.entries;
        }

        /// Keep `entries` (taking ownership) as chunk `id`, drawn on `frame`.
        pub fn put(self: *Self, allocator: Allocator, id: u32, entries: []Entry, frame: u64) error{OutOfMemory}!void {
            const slot = self.chunks.getOrPut(allocator, id) catch |err| {
                allocator.free(entries);
                return err;
            };
            if (slot.found_existing) allocator.free(slot.value_ptr.entries);
            slot.value_ptr.* = .{ .entries = entries, .used = frame };
            self.builds += 1;
        }

        /// Drop the least recently drawn chunks until at most `budget` remain.
        /// A chunk drawn on `frame` itself is never dropped.
        pub fn evict(self: *Self, allocator: Allocator, budget: u32, frame: u64) void {
            while (self.chunks.count() > budget) {
                var oldest: ?u32 = null;
                var oldest_used: u64 = std.math.maxInt(u64);
                var iter = self.chunks.iterator();
                while (iter.next()) |entry| {
                    if (entry.value_ptr.used == frame) continue;
                    const older = if (oldest) |current| entry.value_ptr.used < oldest_used or (entry.value_ptr.used == oldest_used and entry.key_ptr.* < current) else true;
                    if (older) {
                        oldest = entry.key_ptr.*;
                        oldest_used = entry.value_ptr.used;
                    }
                }
                const victim = oldest orelse return;
                const removed = self.chunks.fetchRemove(victim).?;
                allocator.free(removed.value.entries);
            }
        }

        /// Entries held across every kept chunk (the memory bound).
        pub fn entryCount(self: *const Self) usize {
            var total: usize = 0;
            var iter = self.chunks.valueIterator();
            while (iter.next()) |chunk| total += chunk.entries.len;
            return total;
        }
    };
}

test {
    _ = @import("tilemap_chunks_tests.zig");
}
