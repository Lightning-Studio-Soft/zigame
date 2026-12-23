//! `assets/mesh_simplify.zig`: levels with fewer triangles that stray no
//! further than they say, with seams shut, borders kept and small parts gone
//! last or not at all.
const std = @import("std");
const simplify = @import("mesh_simplify.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;

/// A mesh being put together.
const Shape = struct {
    positions: std.ArrayList([3]f32) = .empty,
    normals: std.ArrayList([3]f32) = .empty,
    uvs: std.ArrayList([2]f32) = .empty,
    indices: std.ArrayList(u32) = .empty,

    fn deinit(self: *Shape) void {
        self.positions.deinit(allocator);
        self.normals.deinit(allocator);
        self.uvs.deinit(allocator);
        self.indices.deinit(allocator);
    }

    fn vertex(self: *Shape, p: [3]f32, n: [3]f32, uv: [2]f32) !u32 {
        try self.positions.append(allocator, p);
        try self.normals.append(allocator, .{ n[0] * 0.5, n[1] * 0.5, n[2] * 0.5 });
        try self.uvs.append(allocator, uv);
        return @intCast(self.positions.items.len - 1);
    }

    /// A sheet of `columns` × `rows` quads placed by `at(u, v)`.
    fn sheet(self: *Shape, columns: u32, rows: u32, context: anytype) !void {
        const base: u32 = @intCast(self.positions.items.len);
        for (0..rows + 1) |row| for (0..columns + 1) |column| {
            const u = @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(columns));
            const v = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows));
            const p, const n = context.at(u, v);
            _ = try self.vertex(p, n, .{ u, v });
        };
        for (0..rows) |row| for (0..columns) |column| {
            const a: u32 = base + @as(u32, @intCast(row * (columns + 1) + column));
            try self.indices.appendSlice(allocator, &.{ a, a + columns + 1, a + 1, a + 1, a + columns + 1, a + columns + 2 });
        };
    }

    fn input(self: *const Shape) simplify.Input {
        return .{
            .positions = self.positions.items,
            .indices = self.indices.items,
            .moves = .{ .count = 2, .values = @as([*]const f32, @ptrCast(self.uvs.items.ptr))[0 .. self.uvs.items.len * 2] },
            .shades = .{ .count = 3, .values = @as([*]const f32, @ptrCast(self.normals.items.ptr))[0 .. self.normals.items.len * 3] },
        };
    }

    fn levels(self: *const Shape) ![]simplify.Level {
        return simplify.chain(allocator, allocator, self.input(), .{});
    }
};

fn release(levels: []simplify.Level) void {
    for (levels) |level| allocator.free(level.indices);
    allocator.free(levels);
}

const Ball = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    radius: f32 = 1,

    fn at(self: Ball, u: f32, v: f32) struct { [3]f32, [3]f32 } {
        // The seam's two sides and the poles meet exactly.
        const turn = if (u == 1) 0 else u * std.math.tau;
        const ring = if (v == 0 or v == 1) 0 else @sin(v * std.math.pi);
        const n = [3]f32{ @cos(turn) * ring, @cos(v * std.math.pi), -@sin(turn) * ring };
        return .{ .{ self.center[0] + n[0] * self.radius, self.center[1] + n[1] * self.radius, self.center[2] + n[2] * self.radius }, n };
    }
};

const Flat = struct {
    z: f32 = 0,
    size: f32 = 1,
    fn at(self: Flat, u: f32, v: f32) struct { [3]f32, [3]f32 } {
        return .{ .{ u * self.size, -v * self.size, self.z }, .{ 0, 0, 1 } };
    }
};

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// How far `p` is from a triangle.
pub fn distanceTo(p: [3]f32, a: [3]f32, b: [3]f32, c: [3]f32) f32 {
    const ab = sub(b, a);
    const ac = sub(c, a);
    const n = cross(ab, ac);
    const squared = dot(n, n);
    const ap = sub(p, a);
    if (squared > 0) {
        const w = dot(cross(ab, ap), n) / squared;
        const v = dot(cross(ap, ac), n) / squared;
        if (v >= 0 and w >= 0 and v + w <= 1) return @abs(dot(ap, n)) / @sqrt(squared);
    }
    var best: f32 = std.math.floatMax(f32);
    for ([_][2][3]f32{ .{ a, b }, .{ b, c }, .{ c, a } }) |edge| {
        const along = sub(edge[1], edge[0]);
        const t = std.math.clamp(dot(sub(p, edge[0]), along) / @max(dot(along, along), 1e-20), 0, 1);
        const d = sub(p, .{ edge[0][0] + along[0] * t, edge[0][1] + along[1] * t, edge[0][2] + along[2] * t });
        best = @min(best, dot(d, d));
    }
    return @sqrt(best);
}

/// The furthest any vertex of the full mesh is from the level's surface.
fn strays(shape: *const Shape, level: simplify.Level) f32 {
    var worst: f32 = 0;
    for (shape.positions.items) |p| {
        var best: f32 = std.math.floatMax(f32);
        var at: usize = 0;
        while (at < level.indices.len) : (at += 3) {
            const t = level.indices[at..][0..3];
            best = @min(best, distanceTo(p, shape.positions.items[t[0]], shape.positions.items[t[1]], shape.positions.items[t[2]]));
        }
        worst = @max(worst, best);
    }
    return worst;
}

/// Edges with a triangle on one side only, by place.
fn openEdges(shape: *const Shape, indices: []const u32) !usize {
    var edges: std.AutoHashMapUnmanaged([6]u32, i32) = .empty;
    defer edges.deinit(allocator);
    for (indices, 0..) |index, at| {
        const other = indices[if (at % 3 == 2) at - 2 else at + 1];
        const a: [3]u32 = @bitCast([3]f32{ shape.positions.items[index][0] + 0, shape.positions.items[index][1] + 0, shape.positions.items[index][2] + 0 });
        const b: [3]u32 = @bitCast([3]f32{ shape.positions.items[other][0] + 0, shape.positions.items[other][1] + 0, shape.positions.items[other][2] + 0 });
        if (std.mem.eql(u32, &a, &b)) continue;
        const forward = std.mem.order(u32, &a, &b) == .lt;
        const entry = try edges.getOrPut(allocator, if (forward) a ++ b else b ++ a);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += if (forward) 1 else -1;
    }
    var open: usize = 0;
    var counts = edges.valueIterator();
    while (counts.next()) |count| open += @intFromBool(count.* != 0);
    return open;
}

test "mesh_simplify: a ball halves level by level, strays as far as it says, and its seam stays shut" {
    var shape: Shape = .{};
    defer shape.deinit();
    try shape.sheet(64, 48, Ball{});
    try std.testing.expectEqual(@as(usize, 0), try openEdges(&shape, shape.indices.items));
    const levels = try shape.levels();
    defer release(levels);
    try std.testing.expect(levels.len >= 5);
    var last = shape.indices.items.len;
    var last_err: f32 = 0;
    for (levels) |level| {
        const far = strays(&shape, level);
        try std.testing.expect(level.indices.len * 4 <= last * 3);
        try std.testing.expect(level.err >= last_err);
        // The error is a mean over the surface each corner stands for: the
        // furthest spot is a little further.
        try std.testing.expect(far <= level.err * 2 + 1e-4);
        try std.testing.expectEqual(@as(usize, 0), try openEdges(&shape, level.indices));
        // No triangle reaches from one side of the picture to the other.
        var at: usize = 0;
        while (at < level.indices.len) : (at += 3) {
            var low: f32 = 1;
            var high: f32 = 0;
            for (level.indices[at..][0..3]) |index| {
                const p = shape.positions.items[index];
                if (@abs(p[1]) > 0.999) continue;
                low = @min(low, shape.uvs.items[index][0]);
                high = @max(high, shape.uvs.items[index][0]);
            }
            try std.testing.expect(high - low < 0.75);
        }
        last = level.indices.len;
        last_err = level.err;
    }
}

test "mesh_simplify: a flat sheet loses nearly everything for nothing, and keeps its border" {
    var shape: Shape = .{};
    defer shape.deinit();
    try shape.sheet(40, 40, Flat{ .size = 3 });
    const levels = try shape.levels();
    defer release(levels);
    const last = levels[levels.len - 1];
    try std.testing.expect(last.indices.len / 3 <= 60);
    try std.testing.expect(last.err < 1e-3);
    var area: f32 = 0;
    var at: usize = 0;
    while (at < last.indices.len) : (at += 3) {
        const a = shape.positions.items[last.indices[at]];
        const n = cross(sub(shape.positions.items[last.indices[at + 1]], a), sub(shape.positions.items[last.indices[at + 2]], a));
        // Nothing turned over.
        try std.testing.expect(n[2] > 0);
        area += n[2] / 2;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 9), area, 1e-3);
}

/// A box of six sheets, each with its own normals: three copies at a corner.
fn box(shape: *Shape, cells: u32, half: f32) !void {
    const Side = struct {
        axis: usize,
        up: bool,
        half: f32,
        fn at(self: @This(), u: f32, v: f32) struct { [3]f32, [3]f32 } {
            const s: f32 = if (self.up) 1 else -1;
            const a = (u * 2 - 1) * self.half * s;
            const b = (1 - v * 2) * self.half;
            var p: [3]f32 = undefined;
            p[self.axis] = self.half * s;
            p[(self.axis + 1) % 3] = a;
            p[(self.axis + 2) % 3] = b;
            var n: [3]f32 = .{ 0, 0, 0 };
            n[self.axis] = s;
            return .{ p, n };
        }
    };
    for (0..3) |axis| for ([_]bool{ true, false }) |up| try shape.sheet(cells, cells, Side{ .axis = axis, .up = up, .half = half });
}

test "mesh_simplify: a box cut into small squares comes down to its sides, corners and hard edges in place" {
    var shape: Shape = .{};
    defer shape.deinit();
    try box(&shape, 16, 1);
    try std.testing.expectEqual(@as(usize, 0), try openEdges(&shape, shape.indices.items));
    const levels = try shape.levels();
    defer release(levels);
    for (levels) |level| {
        try std.testing.expectEqual(@as(usize, 0), try openEdges(&shape, level.indices));
    }
    const last = levels[levels.len - 1];
    try std.testing.expect(last.indices.len / 3 <= 48);
    try std.testing.expect(strays(&shape, last) < 1e-3);
    try std.testing.expect(last.err < 1e-3);
}

test "mesh_simplify: a small part goes when it is smaller than the error; a crown of leaves keeps its leaves" {
    var shape: Shape = .{};
    defer shape.deinit();
    try shape.sheet(48, 32, Ball{});
    try shape.sheet(8, 6, Ball{ .center = .{ 1.2, 0, 0 }, .radius = 0.02 });
    const small: u32 = 49 * 33;
    const levels = try shape.levels();
    defer release(levels);
    var gone = false;
    for (levels) |level| {
        var has = false;
        for (level.indices) |index| has = has or index >= small;
        if (level.err < 0.02) try std.testing.expect(has);
        if (level.err > 0.08) try std.testing.expect(!has);
        gone = gone or !has;
    }
    try std.testing.expect(gone);

    var crown: Shape = .{};
    defer crown.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    for (0..600) |_| {
        const p = [3]f32{ prng.random().float(f32) * 4, prng.random().float(f32) * 4, prng.random().float(f32) * 4 };
        var corners: [4]u32 = undefined;
        for (&corners, [_][2]f32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } }) |*slot, uv| slot.* = try crown.vertex(.{ p[0] + uv[0] * 0.1, p[1] - uv[1] * 0.1, p[2] }, .{ 0, 0, 1 }, uv);
        try crown.indices.appendSlice(allocator, &.{ corners[0], corners[1], corners[2], corners[2], corners[1], corners[3] });
    }
    const thin = try crown.levels();
    defer release(thin);
    for (thin) |level| try std.testing.expect(level.indices.len * 100 >= crown.indices.items.len * 90);
}

test "mesh_simplify: the same mesh gives the same levels, and running out of memory gives everything back" {
    var shape: Shape = .{};
    defer shape.deinit();
    try shape.sheet(16, 12, Ball{});
    const first = try shape.levels();
    defer release(first);
    const second = try shape.levels();
    defer release(second);
    try std.testing.expectEqual(first.len, second.len);
    for (first, second) |a, b| {
        try std.testing.expectEqual(a.err, b.err);
        try std.testing.expectEqualSlices(u32, a.indices, b.indices);
    }
    // Not `checkAllAllocationFailures`: `release` gives the levels back past `failing`.
    for (0..10_000) |fail_index| {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        const levels = simplify.chain(failing.allocator(), failing.allocator(), shape.input(), .{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        release(levels);
        if (!failing.has_induced_failure) break;
    } else return error.NeverFinished;
}

test "mesh_simplify: nothing to work on is no levels" {
    const nan = std.math.nan(f32);
    var corners = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } };
    var indices: [240]u32 = undefined;
    for (&indices, 0..) |*slot, index| slot.* = ([_]u32{ 0, 1, 2, 2, 1, 3 })[index % 6];
    for ([_][3]f32{ .{ 1, 1, 0 }, .{ nan, 0, 0 } }) |last| {
        corners[3] = last;
        const levels = try simplify.chain(allocator, allocator, .{ .positions = &corners, .indices = &indices }, .{});
        defer release(levels);
        for (levels) |level| try std.testing.expect(level.indices.len < indices.len);
    }
    const flat: [4][3]f32 = @splat(.{ 2, 2, 2 });
    try std.testing.expectEqual(@as(usize, 0), (try simplify.chain(allocator, allocator, .{ .positions = &flat, .indices = &indices }, .{})).len);
}

test "mesh_simplify: a roof made of separate tiles stays shut, and a fence of thin bars stays up" {
    var roof: Shape = .{};
    defer roof.deinit();
    for (0..20) |row| for (0..20) |column| {
        const base: u32 = @intCast(roof.positions.items.len);
        try box(&roof, 1, 0.25);
        for (roof.positions.items[base..]) |*p| {
            p[0] += @as(f32, @floatFromInt(column)) * 0.5;
            p[1] *= 0.2;
            p[2] += @as(f32, @floatFromInt(row)) * 0.5;
        }
    };
    const levels = try roof.levels();
    defer release(levels);
    // Seen from above: 10 by 10 metres of roof.
    for (levels) |level| {
        var up: f32 = 0;
        var at: usize = 0;
        while (at < level.indices.len) : (at += 3) {
            const a = roof.positions.items[level.indices[at]];
            up += @max(0, cross(sub(roof.positions.items[level.indices[at + 1]], a), sub(roof.positions.items[level.indices[at + 2]], a))[1]) / 2;
        }
        try std.testing.expect(up > 90);
    }
    try std.testing.expect(strays(&roof, .{ .indices = roof.indices.items, .err = 0 }) == 0);

    var fence: Shape = .{};
    defer fence.deinit();
    for (0..40) |bar| {
        const base: u32 = @intCast(fence.positions.items.len);
        try box(&fence, 3, 0.5);
        for (fence.positions.items[base..]) |*p| p.* = .{ p[0] * 0.04 + @as(f32, @floatFromInt(bar)) * 0.2, p[1], p[2] * 0.04 };
    }
    const thin = try fence.levels();
    defer release(thin);
    try std.testing.expect(thin.len > 0);
    for (thin) |level| {
        var standing: usize = 0;
        for (0..40) |bar| {
            var area: f32 = 0;
            var at: usize = 0;
            while (at < level.indices.len) : (at += 3) {
                const a = fence.positions.items[level.indices[at]];
                if (@abs(a[0] - @as(f32, @floatFromInt(bar)) * 0.2) > 0.05) continue;
                const n = cross(sub(fence.positions.items[level.indices[at + 1]], a), sub(fence.positions.items[level.indices[at + 2]], a));
                area += @sqrt(dot(n, n)) / 2;
            }
            standing += @intFromBool(area > 0.5 * 4 * 0.04);
        }
        try std.testing.expect(standing >= 36);
    }
}
