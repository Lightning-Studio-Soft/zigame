/// Torus mesh generator — donut shape in XZ plane.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const pi = std.math.pi;

/// Generate a torus (donut) centered at origin in the XZ plane.
/// - `major_radius`: distance from center to tube center
/// - `minor_radius`: tube radius
/// - `major_segments`: divisions around the ring (min 3)
/// - `minor_segments`: divisions around the tube cross-section (min 3)
pub fn torus(allocator: std.mem.Allocator, major_radius: f32, minor_radius: f32, major_segments: u32, minor_segments: u32) !Mesh {
    const maj_segs = @max(major_segments, 3);
    const min_segs = @max(minor_segments, 3);

    const vert_count = (maj_segs + 1) * (min_segs + 1);
    const idx_count = maj_segs * min_segs * 6;

    var vertices = try allocator.alloc(Vertex, vert_count);
    errdefer allocator.free(vertices);
    var indices = try allocator.alloc(u32, idx_count);

    // Generate vertex grid
    var vi: usize = 0;
    for (0..maj_segs + 1) |j| {
        const fj: f32 = @floatFromInt(j);
        const fmaj: f32 = @floatFromInt(maj_segs);
        const theta = 2.0 * pi * fj / fmaj;
        const ct = @cos(theta);
        const st = @sin(theta);

        for (0..min_segs + 1) |i| {
            const fi: f32 = @floatFromInt(i);
            const fmin: f32 = @floatFromInt(min_segs);
            const phi = 2.0 * pi * fi / fmin;
            const cp = @cos(phi);
            const sp = @sin(phi);

            // Position on torus surface
            const x = (major_radius + minor_radius * cp) * ct;
            const y = minor_radius * sp;
            const z = (major_radius + minor_radius * cp) * st;

            // Normal: direction from ring center to surface point
            const nx = cp * ct;
            const ny = sp;
            const nz = cp * st;

            vertices[vi] = Vertex.new(
                math.vec3(x, y, z),
                math.vec3(nx, ny, nz),
                math.vec2(fj / fmaj, fi / fmin),
            );
            vi += 1;
        }
    }

    // Generate indices. **Counter-clockwise seen from outside** — the contract
    // in `mesh.zig`, which `mesh_winding_tests.zig` measures. `tl -> tr` runs
    // around the tube (phi) and `tl -> bl` runs around the ring (theta), so
    // `tl, tr, bl` turns the way the outward normal points; the other order
    // (`tl, bl, tr`, which this shipped until 2026-09-06) leaves every one of
    // the torus's 1024 triangles facing in.
    var ii: usize = 0;
    for (0..maj_segs) |j| {
        for (0..min_segs) |i| {
            const row_width = min_segs + 1;
            const tl: u32 = @intCast(j * row_width + i);
            const tr: u32 = tl + 1;
            const bl: u32 = tl + @as(u32, @intCast(row_width));
            const br: u32 = bl + 1;

            indices[ii + 0] = tl;
            indices[ii + 1] = tr;
            indices[ii + 2] = bl;
            indices[ii + 3] = tr;
            indices[ii + 4] = br;
            indices[ii + 5] = bl;
            ii += 6;
        }
    }

    return .{
        .vertices = vertices,
        .indices = indices,
        .allocator = allocator,
    };
}

test {
    _ = @import("torus_tests.zig");
}
