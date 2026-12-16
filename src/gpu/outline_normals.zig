//! The normals an inverted-hull outline pushes along (docs/RENDERING.md →
//! "Outlines"). A flat-shaded mesh — every engine primitive but the sphere,
//! every hard-edged prop, the fixtures' boxes — carries one normal per FACE
//! corner, so a hull pushed along the shading normals splits at every edge:
//! each face slides out on its own, the side faces stay edge-on to the
//! camera, and the line is missing wherever a silhouette runs along an
//! edge. The classic answer is a second set of normals for the hull alone,
//! smoothed over every vertex that shares a position, so the hull stays one
//! closed skin around the mesh and the line is continuous. Built once at
//! upload (`ForwardPipeline.uploadOutlineNormalsTo`), a third vertex buffer
//! only the outline pipelines read; the shading normals are untouched.
//!
//! Pure, core tier: welds by exact position (bit for bit, -0 folded into 0),
//! averages the normals that meet there, and falls back to a vertex's own
//! normal where the average cancels out (two opposite faces at one point).
const std = @import("std");
const mesh_mod = @import("../scene/mesh/mesh.zig");

const Allocator = std.mem.Allocator;
pub const Vertex = mesh_mod.Vertex;

/// A position, bit for bit, with -0.0 folded into 0.0 (`x + 0.0`).
const PositionKey = [3]u32;

fn keyOf(vertex: Vertex) PositionKey {
    return .{ @bitCast(vertex.px + 0.0), @bitCast(vertex.py + 0.0), @bitCast(vertex.pz + 0.0) };
}

/// One smoothed normal per vertex, in the vertices' order: the unit average
/// of every normal that shares the vertex's position. Caller frees.
pub fn smooth(allocator: Allocator, vertices: []const Vertex) Allocator.Error![][3]f32 {
    var sums: std.AutoHashMapUnmanaged(PositionKey, [3]f32) = .empty;
    defer sums.deinit(allocator);
    try sums.ensureTotalCapacity(allocator, @intCast(vertices.len));
    for (vertices) |vertex| {
        const entry = sums.getOrPutAssumeCapacity(keyOf(vertex));
        if (!entry.found_existing) entry.value_ptr.* = .{ 0, 0, 0 };
        entry.value_ptr[0] += vertex.nx;
        entry.value_ptr[1] += vertex.ny;
        entry.value_ptr[2] += vertex.nz;
    }
    const out = try allocator.alloc([3]f32, vertices.len);
    for (vertices, out) |vertex, *normal| {
        const sum = sums.get(keyOf(vertex)) orelse .{ vertex.nx, vertex.ny, vertex.nz };
        const length = @sqrt(sum[0] * sum[0] + sum[1] * sum[1] + sum[2] * sum[2]);
        if (length > 1e-6 and std.math.isFinite(length)) {
            normal.* = .{ sum[0] / length, sum[1] / length, sum[2] / length };
        } else {
            normal.* = .{ vertex.nx, vertex.ny, vertex.nz };
        }
    }
    return out;
}

test {
    _ = @import("outline_normals_tests.zig");
}
