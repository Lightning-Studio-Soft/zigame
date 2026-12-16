//! The hull normals (docs/RENDERING.md → "Outlines"): a flat-shaded cube's
//! corners all point along their diagonals, a welded sphere is left as it
//! was, and a cancelling pair keeps its own normal.
const std = @import("std");
const outline_normals = @import("outline_normals.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");

const allocator = std.testing.allocator;
const Vertex = outline_normals.Vertex;

fn near(left: [3]f32, right: [3]f32, tolerance: f32) bool {
    return @abs(left[0] - right[0]) <= tolerance and @abs(left[1] - right[1]) <= tolerance and @abs(left[2] - right[2]) <= tolerance;
}

test "a flat-shaded cube's 24 corners smooth to 8 diagonal normals, every corner's the same" {
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    try std.testing.expectEqual(@as(usize, 24), cube.vertices.len);
    const smoothed = try outline_normals.smooth(allocator, cube.vertices);
    defer allocator.free(smoothed);
    const diagonal: f32 = 1.0 / @sqrt(3.0);
    for (cube.vertices, smoothed) |vertex, normal| {
        // Along the corner's own diagonal: the sign of each lane is the
        // position's, the magnitude 1/sqrt(3).
        const want = [3]f32{ std.math.sign(vertex.px) * diagonal, std.math.sign(vertex.py) * diagonal, std.math.sign(vertex.pz) * diagonal };
        try std.testing.expect(near(normal, want, 1e-5));
        // Never the flat face normal it came with.
        try std.testing.expect(!near(normal, .{ vertex.nx, vertex.ny, vertex.nz }, 1e-3));
    }
}

test "a welded sphere keeps its normals" {
    var sphere = try sphere_mesh.sphere(allocator, 0.5, 16, 8);
    defer sphere.deinit();
    const smoothed = try outline_normals.smooth(allocator, sphere.vertices);
    defer allocator.free(smoothed);
    for (sphere.vertices, smoothed) |vertex, normal| {
        try std.testing.expect(near(normal, .{ vertex.nx, vertex.ny, vertex.nz }, 1e-4));
    }
}

test "two opposite normals at one position cancel, and each vertex keeps its own; -0 welds with 0" {
    const vertices = [_]Vertex{
        .{ .px = 1, .py = 2, .pz = 3, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
        .{ .px = 1, .py = 2, .pz = 3, .nx = 0, .ny = -1, .nz = 0, .u = 0, .v = 0 },
        .{ .px = 0, .py = 0, .pz = 0, .nx = 1, .ny = 0, .nz = 0, .u = 0, .v = 0 },
        .{ .px = -0.0, .py = 0, .pz = 0, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
    };
    const smoothed = try outline_normals.smooth(allocator, &vertices);
    defer allocator.free(smoothed);
    try std.testing.expect(near(smoothed[0], .{ 0, 1, 0 }, 1e-6));
    try std.testing.expect(near(smoothed[1], .{ 0, -1, 0 }, 1e-6));
    const half: f32 = 1.0 / @sqrt(2.0);
    try std.testing.expect(near(smoothed[2], .{ half, half, 0 }, 1e-6));
    try std.testing.expect(near(smoothed[3], .{ half, half, 0 }, 1e-6));
}

test "no vertices, no normals" {
    const smoothed = try outline_normals.smooth(allocator, &.{});
    defer allocator.free(smoothed);
    try std.testing.expectEqual(@as(usize, 0), smoothed.len);
}
