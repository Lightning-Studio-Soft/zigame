/// Surface Nets — SDF mesh extraction algorithm.
///
/// Extracts a triangle mesh from a signed distance field volume.
/// Places one vertex per surface-crossing cell (dual contouring family),
/// positioned at the average of edge crossings. Produces smoother meshes
/// than Marching Cubes with fewer vertices and no ambiguity cases.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("../../scene/mesh/mesh.zig");
const sdf = @import("../sdf/core.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;
const SdfVolume = sdf.SdfVolume;

/// An empty mesh — what an extraction with no surface in it hands back.
///
/// `Mesh` is two owned slices and an allocator now (it used to be two
/// `ArrayList`s behind a `Mesh.init`), and freeing a zero-length slice is a
/// no-op, so this is safe to `deinit` like any other.
pub fn emptyMesh(allocator: std.mem.Allocator) Mesh {
    return .{ .vertices = &.{}, .indices = &.{}, .allocator = allocator };
}

/// Extract a mesh from an SDF volume using Naive Surface Nets.
///
/// For each cell that contains a sign change across any of its 12 edges,
/// place a vertex at the average position of all edge crossings within that cell.
/// Then connect adjacent surface cells with quads (split into triangles).
pub fn extractMesh(allocator: std.mem.Allocator, volume: *const SdfVolume) !Mesh {
    const res = volume.resolution;
    if (res < 2) return emptyMesh(allocator);

    const grid = res - 1; // Number of cells per axis

    // Phase 1: Find surface cells and compute vertex positions.
    // A cell is "surface" if at least one of its 8 corners has a different sign.
    var vertex_positions: std.ArrayList([3]f32) = .empty;
    defer vertex_positions.deinit(allocator);
    var vertex_normals: std.ArrayList([3]f32) = .empty;
    defer vertex_normals.deinit(allocator);

    // Map from cell coordinate to vertex index (-1 means no vertex)
    const cell_count = @as(usize, grid) * grid * grid;
    var cell_to_vertex = try allocator.alloc(i32, cell_count);
    defer allocator.free(cell_to_vertex);
    @memset(cell_to_vertex, -1);

    // Corner offsets for a cube cell (8 corners)
    const corner_offsets = [8][3]u32{
        .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 },
        .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 1, 1 }, .{ 1, 1, 1 },
    };

    // 12 edges of a cube, defined as pairs of corner indices
    const edges = [12][2]u3{
        .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 }, // X-aligned
        .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 }, // Y-aligned
        .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 }, // Z-aligned
    };

    for (0..grid) |cz| {
        for (0..grid) |cy| {
            for (0..grid) |cx| {
                // Sample 8 corners of this cell
                var corner_values: [8]f32 = undefined;
                for (0..8) |i| {
                    const gx: u32 = @intCast(cx + corner_offsets[i][0]);
                    const gy: u32 = @intCast(cy + corner_offsets[i][1]);
                    const gz: u32 = @intCast(cz + corner_offsets[i][2]);
                    corner_values[i] = volume.getUnchecked(gx, gy, gz);
                }

                // Check if this cell has a sign change (surface crossing)
                const sign0 = corner_values[0] >= 0.0;
                var is_surface = false;
                for (1..8) |i| {
                    if ((corner_values[i] >= 0.0) != sign0) {
                        is_surface = true;
                        break;
                    }
                }
                if (!is_surface) continue;

                // Compute vertex position as average of edge crossings
                var sum_x: f32 = 0.0;
                var sum_y: f32 = 0.0;
                var sum_z: f32 = 0.0;
                var crossing_count: f32 = 0.0;

                for (edges) |edge| {
                    const d0 = corner_values[edge[0]];
                    const d1 = corner_values[edge[1]];

                    // Sign change on this edge?
                    if ((d0 >= 0.0) == (d1 >= 0.0)) continue;

                    // Linear interpolation of crossing point
                    const t = d0 / (d0 - d1);
                    const c0 = corner_offsets[edge[0]];
                    const c1 = corner_offsets[edge[1]];

                    sum_x += @as(f32, @floatFromInt(c0[0])) + t * (@as(f32, @floatFromInt(c1[0])) - @as(f32, @floatFromInt(c0[0])));
                    sum_y += @as(f32, @floatFromInt(c0[1])) + t * (@as(f32, @floatFromInt(c1[1])) - @as(f32, @floatFromInt(c0[1])));
                    sum_z += @as(f32, @floatFromInt(c0[2])) + t * (@as(f32, @floatFromInt(c1[2])) - @as(f32, @floatFromInt(c0[2])));
                    crossing_count += 1.0;
                }

                if (crossing_count == 0.0) continue;

                // Average crossing position within the cell
                const inv_count = 1.0 / crossing_count;
                const vx = (@as(f32, @floatFromInt(cx)) + sum_x * inv_count) * volume.cell_size;
                const vy = (@as(f32, @floatFromInt(cy)) + sum_y * inv_count) * volume.cell_size;
                const vz = (@as(f32, @floatFromInt(cz)) + sum_z * inv_count) * volume.cell_size;

                // Compute normal from SDF gradient (central differences)
                const gx: u32 = @intCast(cx);
                const gy: u32 = @intCast(cy);
                const gz: u32 = @intCast(cz);
                const nx = (volume.getUnchecked(gx + 1, gy, gz) - volume.getUnchecked(gx, gy, gz));
                const ny = (volume.getUnchecked(gx, gy + 1, gz) - volume.getUnchecked(gx, gy, gz));
                const nz = (volume.getUnchecked(gx, gy, gz + 1) - volume.getUnchecked(gx, gy, gz));
                const len = @sqrt(nx * nx + ny * ny + nz * nz);
                const inv_len = if (len > 1e-8) 1.0 / len else 0.0;

                const cell_idx = cz * grid * grid + cy * grid + cx;
                cell_to_vertex[cell_idx] = @intCast(vertex_positions.items.len);
                try vertex_positions.append(allocator, .{ vx, vy, vz });
                try vertex_normals.append(allocator, .{ nx * inv_len, ny * inv_len, nz * inv_len });
            }
        }
    }

    // Phase 2: Generate quads between adjacent surface cells.
    // For each edge between two adjacent cells that both have vertices,
    // if there's a sign change across the shared face, emit a quad.
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(allocator);

    // For each internal edge along X, Y, Z axes:
    // Check the 4 cells that share that edge and emit a quad if they all have vertices.
    // Simplified approach: for each face between adjacent cells, emit 2 triangles.
    for (0..grid) |cz| {
        for (0..grid) |cy| {
            for (0..grid) |cx| {
                const cell_idx = cz * grid * grid + cy * grid + cx;
                const v0 = cell_to_vertex[cell_idx];
                if (v0 < 0) continue;

                // Check X+ neighbor
                if (cx + 1 < grid) {
                    const neighbor_idx = cz * grid * grid + cy * grid + (cx + 1);
                    const v1 = cell_to_vertex[neighbor_idx];
                    if (v1 >= 0) {
                        // Check if the shared face has a sign change
                        const d_here: u32 = @intCast(cx + 1);
                        const d_y: u32 = @intCast(cy);
                        const d_z: u32 = @intCast(cz);
                        const face_val = volume.getUnchecked(d_here, d_y, d_z);
                        // Connect with Y+ and Z+ neighbors for quad
                        if (cy + 1 < grid and cz + 1 < grid) {
                            _ = face_val;
                            const vy_idx = (cz) * grid * grid + (cy + 1) * grid + cx;
                            const vz_idx = (cz + 1) * grid * grid + cy * grid + cx;
                            const v_y = cell_to_vertex[vy_idx];
                            const v_z = cell_to_vertex[vz_idx];
                            _ = v_y;
                            _ = v_z;
                        }
                    }
                }

                // Emit triangles for X-axis edges
                if (cx + 1 < grid and cy + 1 < grid) {
                    const idx_01 = cz * grid * grid + cy * grid + (cx + 1);
                    const idx_10 = cz * grid * grid + (cy + 1) * grid + cx;
                    const idx_11 = cz * grid * grid + (cy + 1) * grid + (cx + 1);
                    const v01 = cell_to_vertex[idx_01];
                    const v10 = cell_to_vertex[idx_10];
                    const v11 = cell_to_vertex[idx_11];
                    if (v01 >= 0 and v10 >= 0 and v11 >= 0) {
                        // Check sign change on shared edge
                        const gx: u32 = @intCast(cx + 1);
                        const gy: u32 = @intCast(cy + 1);
                        const gz: u32 = @intCast(cz);
                        const d = volume.getUnchecked(gx, gy, gz);
                        if (d >= 0.0) {
                            // Wind CCW for outward-facing
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v01));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v10));
                        } else {
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v10));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v01));
                        }
                    }
                }

                // Emit triangles for Y-axis edges
                if (cx + 1 < grid and cz + 1 < grid) {
                    const idx_01 = (cz + 1) * grid * grid + cy * grid + cx;
                    const idx_10 = cz * grid * grid + cy * grid + (cx + 1);
                    const idx_11 = (cz + 1) * grid * grid + cy * grid + (cx + 1);
                    const v01 = cell_to_vertex[idx_01];
                    const v10 = cell_to_vertex[idx_10];
                    const v11 = cell_to_vertex[idx_11];
                    if (v01 >= 0 and v10 >= 0 and v11 >= 0) {
                        const gx: u32 = @intCast(cx + 1);
                        const gy: u32 = @intCast(cy);
                        const gz: u32 = @intCast(cz + 1);
                        const d = volume.getUnchecked(gx, gy, gz);
                        if (d >= 0.0) {
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v10));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v01));
                        } else {
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v01));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v10));
                        }
                    }
                }

                // Emit triangles for Z-axis edges
                if (cy + 1 < grid and cz + 1 < grid) {
                    const idx_01 = (cz + 1) * grid * grid + cy * grid + cx;
                    const idx_10 = cz * grid * grid + (cy + 1) * grid + cx;
                    const idx_11 = (cz + 1) * grid * grid + (cy + 1) * grid + cx;
                    const v01 = cell_to_vertex[idx_01];
                    const v10 = cell_to_vertex[idx_10];
                    const v11 = cell_to_vertex[idx_11];
                    if (v01 >= 0 and v10 >= 0 and v11 >= 0) {
                        const gx: u32 = @intCast(cx);
                        const gy: u32 = @intCast(cy + 1);
                        const gz: u32 = @intCast(cz + 1);
                        const d = volume.getUnchecked(gx, gy, gz);
                        if (d >= 0.0) {
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v01));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v10));
                        } else {
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v10));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v0));
                            try indices.append(allocator, @intCast(v11));
                            try indices.append(allocator, @intCast(v01));
                        }
                    }
                }
            }
        }
    }

    // Convert to Mesh
    const vert_count = vertex_positions.items.len;
    const idx_count = indices.items.len;

    if (vert_count == 0 or idx_count == 0) {
        return emptyMesh(allocator);
    }

    var vertices = try allocator.alloc(Vertex, vert_count);
    for (0..vert_count) |i| {
        const pos = vertex_positions.items[i];
        const norm = vertex_normals.items[i];
        vertices[i] = Vertex.new(
            math.vec3(pos[0], pos[1], pos[2]),
            math.vec3(norm[0], norm[1], norm[2]),
            math.vec2(pos[0] / volume.cell_size / @as(f32, @floatFromInt(volume.resolution)), pos[2] / volume.cell_size / @as(f32, @floatFromInt(volume.resolution))),
        );
    }

    const mesh_indices = try allocator.alloc(u32, idx_count);
    @memcpy(mesh_indices, indices.items);

    return Mesh{
        .vertices = vertices,
        .indices = mesh_indices,
        .allocator = allocator,
    };
}

test {
    _ = @import("surface_nets_tests.zig");
}
