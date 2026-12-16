//! `assets/mesh_order.zig`: the same triangles, starting at the same corners,
//! shaded with fewer vertices; the same vertices, renumbered.
const std = @import("std");
const mesh_order = @import("mesh_order.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const allocator = std.testing.allocator;

/// A ball of `columns` × `rows` quads, its triangles shuffled when asked.
const Ball = struct {
    vertices: []Vertex,
    indices: []u32,

    fn init(columns: u32, rows: u32, shuffled: bool) !Ball {
        const vertices = try allocator.alloc(Vertex, (columns + 1) * (rows + 1));
        const indices = try allocator.alloc(u32, columns * rows * 6);
        for (0..rows + 1) |row| for (0..columns + 1) |column| {
            const u = @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(columns));
            const v = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows));
            const ring = @sin(v * std.math.pi);
            const p = [3]f32{ @cos(u * std.math.tau) * ring, @cos(v * std.math.pi), -@sin(u * std.math.tau) * ring };
            vertices[row * (columns + 1) + column] = .{ .px = p[0], .py = p[1], .pz = p[2], .nx = p[0], .ny = p[1], .nz = p[2], .u = u, .v = v };
        };
        for (0..rows) |row| for (0..columns) |column| {
            const a: u32 = @intCast(row * (columns + 1) + column);
            indices[(row * columns + column) * 6 ..][0..6].* = .{ a, a + columns + 1, a + 1, a + 1, a + columns + 1, a + columns + 2 };
        };
        if (shuffled) {
            var prng = std.Random.DefaultPrng.init(7);
            const triangles = std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(indices));
            prng.random().shuffle([3]u32, @alignCast(triangles));
        }
        return .{ .vertices = vertices, .indices = indices };
    }

    fn deinit(self: *Ball) void {
        allocator.free(self.vertices);
        allocator.free(self.indices);
    }
};

/// The triangles as a sorted list: equal lists are the same set.
fn sortedTriangles(indices: []const u32) ![][3]u32 {
    const list = try allocator.alloc([3]u32, indices.len / 3);
    for (list, 0..) |*slot, index| slot.* = indices[index * 3 ..][0..3].*;
    std.mem.sort([3]u32, list, {}, struct {
        fn before(_: void, a: [3]u32, b: [3]u32) bool {
            for (a, b) |left, right| if (left != right) return left < right;
            return false;
        }
    }.before);
    return list;
}

test "mesh_order: shuffled triangles shade four times fewer vertices in cache order, and are the same triangles" {
    var ball = try Ball.init(64, 48, true);
    defer ball.deinit();
    const before = try sortedTriangles(ball.indices);
    defer allocator.free(before);
    const shuffled = try mesh_order.measure(allocator, ball.indices, ball.vertices.len);
    try mesh_order.cacheOrder(allocator, ball.indices, ball.vertices.len);
    const ordered = try mesh_order.measure(allocator, ball.indices, ball.vertices.len);
    try std.testing.expect(shuffled.perTriangle() > 2.5);
    try std.testing.expect(ordered.perTriangle() < 0.72);
    // Every triangle still there, starting at the corner it started at.
    const after = try sortedTriangles(ball.indices);
    defer allocator.free(after);
    try std.testing.expectEqualSlices([3]u32, before, after);
}

test "mesh_order: vertices go in the order they are first used, the unused ones last" {
    var indices = [_]u32{ 5, 2, 4, 4, 2, 0 };
    const moved = try mesh_order.fetchOrder(allocator, &indices, 6);
    defer allocator.free(moved);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 2, 1, 3 }, &indices);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 1, 5, 2, 0 }, moved);
}

test "mesh_order: the same vertex twice is one, and one that differs in any stream stays" {
    const positions = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    const colors = [_][4]u8{ .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 9, 1, 1, 1 } };
    var indices = [_]u32{ 0, 1, 3, 2, 1, 3 };
    var kept: [4]u32 = undefined;
    const count = try mesh_order.weld(allocator, &indices, &.{ .of([3]f32, &positions), .of([4]u8, &colors) }, &kept);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3 }, kept[0..count]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 0, 1, 2 }, &indices);
}

test "mesh_order: two triangles on the same three points are found, whichever way they face" {
    var ball = try Ball.init(8, 6, false);
    defer ball.deinit();
    try std.testing.expect(!try mesh_order.hasCoincidentTriangles(allocator, ball.indices, ball.vertices));
    const doubled = try allocator.alloc(u32, ball.indices.len + 3);
    defer allocator.free(doubled);
    @memcpy(doubled[0..ball.indices.len], ball.indices);
    const corners = ball.indices[60..63];
    doubled[ball.indices.len..][0..3].* = .{ corners[1], corners[0], corners[2] };
    try std.testing.expect(try mesh_order.hasCoincidentTriangles(allocator, doubled, ball.vertices));
}
