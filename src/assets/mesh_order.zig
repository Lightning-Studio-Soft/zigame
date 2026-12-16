//! **The order a mesh is drawn in** (docs/ASSETS.md → "Made ready for the
//! GPU"): the same triangles and the same vertices, arranged so the GPU does
//! less work for the same picture.
//!
//! - `cacheOrder`: triangles that share corners follow each other, so a corner
//!   the GPU has just transformed is used again instead of being shaded twice.
//! - `fetchOrder`: the vertices in the order the triangles first ask for them.
//!
//! A triangle keeps its three corners and the corner it starts at: every one
//! of them rasterises exactly as before. The algorithms are meshoptimizer's
//! (Arseny Kapoulkine, MIT: THIRD_PARTY_NOTICES.md), written again in Zig.
//!
//! meshoptimizer's third order, whole runs of triangles sorted outward-facing
//! first against overdraw, was measured and left out: on the dense scene and
//! Lamplighter it saved 0.2 to 0.5 % of the pixels shaded and cost 3.4 % more
//! vertices.
//!
//! Core tier: no GPU. Deterministic: the same mesh is the same order.
const std = @import("std");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Allocator = std.mem.Allocator;

/// Transformed corners a GPU is taken to keep: small enough to hold for all
/// of them (they keep 16 to 32 or more).
pub const cache_size = 16;

/// How well an order reuses corners, on a cache that forgets the oldest first.
pub const Reuse = struct {
    triangles: usize = 0,
    /// Vertices shaded, a corner shaded twice counted twice.
    shaded: usize = 0,
    /// Distinct vertices the triangles use.
    used: usize = 0,

    /// Vertices shaded per triangle: 3 at worst, near 0.5 at best.
    pub fn perTriangle(self: Reuse) f64 {
        return if (self.triangles == 0) 0 else @as(f64, @floatFromInt(self.shaded)) / @as(f64, @floatFromInt(self.triangles));
    }
};

/// Walk `indices` through a `cache_size` cache and count.
pub fn measure(allocator: Allocator, indices: []const u32, vertex_count: usize) error{OutOfMemory}!Reuse {
    var cache = try Fifo.init(allocator, vertex_count);
    defer cache.deinit(allocator);
    var reuse: Reuse = .{ .triangles = indices.len / 3 };
    for (indices) |index| {
        if (cache.stamps[index] == 0) reuse.used += 1;
        reuse.shaded += cache.touch(index);
    }
    return reuse;
}

/// A cache of the last `cache_size` distinct vertices, as time stamps.
const Fifo = struct {
    stamps: []u32,
    now: u32 = cache_size + 1,

    fn init(allocator: Allocator, vertex_count: usize) error{OutOfMemory}!Fifo {
        const stamps = try allocator.alloc(u32, vertex_count);
        @memset(stamps, 0);
        return .{ .stamps = stamps };
    }

    fn deinit(self: *Fifo, allocator: Allocator) void {
        allocator.free(self.stamps);
    }

    /// 1 when `index` was not in the cache (it is now), else 0.
    fn touch(self: *Fifo, index: u32) u32 {
        if (self.now - self.stamps[index] <= cache_size) return 0;
        self.stamps[index] = self.now;
        self.now += 1;
        return 1;
    }
};

// ─── Cache order ───────────────────────────────────────────────────────────

/// What a vertex is worth by how long ago it was used (0: not in the cache).
const recent_score = [cache_size + 1]f32{ 0, 0.779, 0.791, 0.789, 0.981, 0.843, 0.726, 0.847, 0.882, 0.867, 0.799, 0.642, 0.613, 0.600, 0.568, 0.372, 0.234 };
/// And by how many triangles still want it: few is best, so none is left behind.
const wanted_score = [9]f32{ 0, 0.995, 0.713, 0.450, 0.404, 0.059, 0.005, 0.147, 0.006 };

fn scoreOf(position: ?usize, wanted: u32) f32 {
    const recent = if (position) |at| (if (at < cache_size) recent_score[at + 1] else 0) else 0;
    return recent + wanted_score[@min(wanted, wanted_score.len - 1)];
}

const none = std.math.maxInt(u32);

/// Reorder the triangles of `indices` so that corners are reused.
pub fn cacheOrder(allocator: Allocator, indices: []u32, vertex_count: usize) error{OutOfMemory}!void {
    const triangles = indices.len / 3;
    if (triangles < 2) return;
    const source = try allocator.dupe(u32, indices);
    defer allocator.free(source);

    // The triangles around each vertex.
    const wanted = try allocator.alloc(u32, vertex_count);
    defer allocator.free(wanted);
    @memset(wanted, 0);
    for (source) |index| wanted[index] += 1;
    const first = try allocator.alloc(u32, vertex_count);
    defer allocator.free(first);
    var total: u32 = 0;
    for (first, wanted) |*slot, count| {
        slot.* = total;
        total += count;
    }
    const around = try allocator.alloc(u32, source.len);
    defer allocator.free(around);
    @memset(wanted, 0);
    for (source, 0..) |index, corner| {
        around[first[index] + wanted[index]] = @intCast(corner / 3);
        wanted[index] += 1;
    }

    const vertex_scores = try allocator.alloc(f32, vertex_count);
    defer allocator.free(vertex_scores);
    for (vertex_scores, wanted) |*score, count| score.* = scoreOf(null, count);
    const triangle_scores = try allocator.alloc(f32, triangles);
    defer allocator.free(triangle_scores);
    for (triangle_scores, 0..) |*score, index| {
        score.* = vertex_scores[source[index * 3]] + vertex_scores[source[index * 3 + 1]] + vertex_scores[source[index * 3 + 2]];
    }
    const emitted = try allocator.alloc(bool, triangles);
    defer allocator.free(emitted);
    @memset(emitted, false);

    var cache: [cache_size + 3]u32 = undefined;
    var cached: usize = 0;
    var current: u32 = 0;
    var cursor: u32 = 1;
    var written: usize = 0;
    while (current != none) {
        const corners = source[current * 3 ..][0..3].*;
        @memcpy(indices[written * 3 ..][0..3], &corners);
        written += 1;
        emitted[current] = true;

        // The triangle's corners are the newest; the rest move back.
        var moved: [cache_size + 3]u32 = undefined;
        moved[0..3].* = corners;
        var count: usize = 3;
        for (cache[0..cached]) |index| {
            moved[count] = index;
            count += @intFromBool(index != corners[0] and index != corners[1] and index != corners[2]);
            if (count == moved.len) break;
        }
        cache = moved;
        cached = @min(count, cache_size);

        for (corners) |index| {
            const list = around[first[index]..][0..wanted[index]];
            for (list) |*slot| {
                if (slot.* != current) continue;
                slot.* = list[list.len - 1];
                wanted[index] -= 1;
                break;
            }
        }

        var best: u32 = none;
        var best_score: f32 = 0;
        for (cache[0..count], 0..) |index, position| {
            if (wanted[index] == 0) continue;
            const score = scoreOf(position, wanted[index]);
            const change = score - vertex_scores[index];
            vertex_scores[index] = score;
            for (around[first[index]..][0..wanted[index]]) |triangle| {
                const sum = triangle_scores[triangle] + change;
                triangle_scores[triangle] = sum;
                if (sum > best_score) {
                    best = triangle;
                    best_score = sum;
                }
            }
        }
        if (best == none) {
            // Nothing near: the next one the file has.
            while (cursor < triangles and emitted[cursor]) cursor += 1;
            if (cursor < triangles) best = cursor;
        }
        current = best;
    }
    std.debug.assert(written == triangles);
}

// ─── Fetch order ───────────────────────────────────────────────────────────

/// Renumber the vertices in the order `indices` first uses them, unused ones
/// last, and answer where each went: `new = answer[old]`. Caller frees.
pub fn fetchOrder(allocator: Allocator, indices: []u32, vertex_count: usize) error{OutOfMemory}![]u32 {
    const moved = try allocator.alloc(u32, vertex_count);
    @memset(moved, none);
    var next: u32 = 0;
    for (indices) |*index| {
        if (moved[index.*] == none) {
            moved[index.*] = next;
            next += 1;
        }
        index.* = moved[index.*];
    }
    for (moved) |*slot| {
        if (slot.* != none) continue;
        slot.* = next;
        next += 1;
    }
    return moved;
}

// ─── The same vertex twice ─────────────────────────────────────────────────

/// One thing every vertex has: `stride` bytes each, `vertex_count` of them.
pub const Stream = struct {
    bytes: []const u8,
    stride: usize,

    pub fn of(comptime T: type, items: []const T) Stream {
        return .{ .bytes = std.mem.sliceAsBytes(items), .stride = @sizeOf(T) };
    }

    fn at(self: Stream, index: u32) []const u8 {
        return self.bytes[index * self.stride ..][0..self.stride];
    }
};

/// Vertices equal in every stream, byte for byte, become one: the first of
/// them. Renumbers `indices`, writes into `kept` the old number of each vertex
/// that stays (in order) and answers how many do.
pub fn weld(allocator: Allocator, indices: []u32, streams: []const Stream, kept: []u32) error{OutOfMemory}!usize {
    const vertex_count = kept.len;
    const Context = struct {
        streams: []const Stream,

        pub fn hash(self: @This(), index: u32) u64 {
            var hasher = std.hash.Wyhash.init(0);
            for (self.streams) |stream| hasher.update(stream.at(index));
            return hasher.final();
        }
        pub fn eql(self: @This(), left: u32, right: u32) bool {
            for (self.streams) |stream| if (!std.mem.eql(u8, stream.at(left), stream.at(right))) return false;
            return true;
        }
    };
    const context = Context{ .streams = streams };
    var seen: std.HashMapUnmanaged(u32, u32, Context, 70) = .empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacityContext(allocator, @intCast(vertex_count), context);
    const moved = try allocator.alloc(u32, vertex_count);
    defer allocator.free(moved);
    var count: u32 = 0;
    for (moved, 0..) |*slot, old| {
        const entry = seen.getOrPutAssumeCapacityContext(@intCast(old), context);
        if (!entry.found_existing) {
            entry.value_ptr.* = count;
            kept[count] = @intCast(old);
            count += 1;
        }
        slot.* = entry.value_ptr.*;
    }
    for (indices) |*index| index.* = moved[index.*];
    return count;
}

/// Whether two triangles of the mesh lie on the same three points: which of
/// them is seen is then decided by the order they are drawn in.
pub fn hasCoincidentTriangles(allocator: Allocator, indices: []const u32, vertices: []const Vertex) error{OutOfMemory}!bool {
    var points: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    defer points.deinit(allocator);
    const point_of = try allocator.alloc(u32, vertices.len);
    defer allocator.free(point_of);
    for (point_of, vertices) |*slot, vertex| {
        // Adding zero makes -0 the same point as 0.
        const entry = try points.getOrPut(allocator, .{ @bitCast(vertex.px + 0), @bitCast(vertex.py + 0), @bitCast(vertex.pz + 0) });
        if (!entry.found_existing) entry.value_ptr.* = points.count() - 1;
        slot.* = entry.value_ptr.*;
    }
    var triangles: std.AutoHashMapUnmanaged([3]u32, void) = .empty;
    defer triangles.deinit(allocator);
    try triangles.ensureTotalCapacity(allocator, @intCast(indices.len / 3));
    var corner: usize = 0;
    while (corner + 2 < indices.len) : (corner += 3) {
        var key = [3]u32{ point_of[indices[corner]], point_of[indices[corner + 1]], point_of[indices[corner + 2]] };
        std.mem.sort(u32, &key, {}, std.sort.asc(u32));
        if (key[0] == key[1] or key[1] == key[2]) continue;
        if (triangles.getOrPutAssumeCapacity(key).found_existing) return true;
    }
    return false;
}

test {
    _ = @import("mesh_order_tests.zig");
}
