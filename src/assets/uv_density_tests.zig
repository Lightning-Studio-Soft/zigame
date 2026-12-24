//! `assets/uv_density.zig`: the least a mesh shows of its picture a metre, on
//! meshes whose answer is known.
const std = @import("std");
const uv_density = @import("uv_density.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

/// A square `side` metres wide that shows `repeats` pictures along each side.
fn square(side: f32, repeats: f32, x: f32) [4]Vertex {
    var out: [4]Vertex = undefined;
    for (&out, [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |*vertex, at| {
        vertex.* = .{ .px = x + at[0] * side, .py = 0, .pz = at[1] * side, .nx = 0, .ny = 1, .nz = 0, .u = at[0] * repeats, .v = at[1] * repeats };
    }
    return out;
}

const corners = [6]u32{ 0, 1, 2, 0, 2, 3 };

/// At most `density`, and no more than a quarter of a level under it.
fn expectJustUnder(density: f32, found: f32) !void {
    if (found > density * 1.0001 or found < density / 1.19) {
        std.debug.print("{d} is not just under {d}\n", .{ found, density });
        return error.NotJustUnder;
    }
}

test "uv_density: a picture spread over ten metres is a tenth of one a metre, whatever way it lies" {
    try expectJustUnder(0.1, uv_density.of(@as([]const Vertex, &square(10, 1, 0)), &corners));
    try expectJustUnder(3, uv_density.of(@as([]const Vertex, &square(2, 6, 0)), &corners));
    var turned = square(10, 1, 0);
    for (&turned) |*vertex| vertex.u = -vertex.u;
    try expectJustUnder(0.1, uv_density.of(@as([]const Vertex, &turned), &corners));
    // Without indices each three vertices are a triangle.
    const plain = square(10, 1, 0);
    try expectJustUnder(0.1, uv_density.of(@as([]const Vertex, plain[0..3]), &.{}));
}

test "uv_density: the stretched part decides, unless it is a sliver of the whole" {
    // Ten square metres at 1 a metre, beside one square metre at 0.1.
    var vertices = square(@sqrt(10.0), @sqrt(10.0), 0) ++ square(1, 0.1, 20);
    const both = corners ++ [6]u32{ 4, 5, 6, 4, 6, 7 };
    try expectJustUnder(0.1, uv_density.of(@as([]const Vertex, &vertices), &both));
    // A hundredth of it may be stretched.
    vertices = square(10, 10, 0) ++ square(1, 0.1, 20);
    try expectJustUnder(1, uv_density.of(@as([]const Vertex, &vertices), &both));
}

test "uv_density: a mesh painted from single points of a picture needs all of it" {
    try std.testing.expectEqual(@as(f32, 0), uv_density.of(@as([]const Vertex, &square(1, 0, 0)), &corners));
    // Even a tenth of it.
    const vertices = square(3, 3, 0) ++ square(1, 0, 20);
    const both = corners ++ [6]u32{ 4, 5, 6, 4, 6, 7 };
    try std.testing.expectEqual(@as(f32, 0), uv_density.of(@as([]const Vertex, &vertices), &both));
}

test "uv_density: a mesh of nothing, of no number or with indices past its end is no trouble" {
    try std.testing.expectEqual(@as(f32, 0), uv_density.of(@as([]const Vertex, &.{}), &.{}));
    var broken = square(1, 1, 0);
    broken[1].px = std.math.nan(f32);
    broken[2].u = std.math.inf(f32);
    try std.testing.expectEqual(@as(f32, 0), uv_density.of(@as([]const Vertex, &broken), &corners));
    try std.testing.expectEqual(@as(f32, 0), uv_density.of(@as([]const Vertex, &square(1, 1, 0)), &.{ 0, 1, 900 }));
}

test "uv_density: a second layout has a density of its own" {
    const vertices = square(10, 1, 0);
    var uvs: [4][2]f32 = undefined;
    for (&uvs, vertices) |*uv, vertex| uv.* = .{ vertex.u * 5, vertex.v * 5 };
    try expectJustUnder(0.5, uv_density.ofLayout(@as([]const Vertex, &vertices), &uvs, &corners));
    try std.testing.expectEqual(@as(f32, 0), uv_density.ofLayout(@as([]const Vertex, &vertices), uvs[0..2], &corners));
}
