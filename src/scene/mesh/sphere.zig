/// Sphere mesh generator — UV sphere centered at origin.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const pi = std.math.pi;

/// Generate a UV sphere centered at origin.
/// - `radius`: sphere radius
/// - `segments`: horizontal divisions (longitude, min 3)
/// - `rings`: vertical divisions (latitude, min 2)
pub fn sphere(allocator: std.mem.Allocator, radius: f32, segments: u32, rings: u32) !Mesh {
    const segs = @max(segments, 3);
    const rngs = @max(rings, 2);

    const vert_count = (segs + 1) * (rngs + 1);
    const idx_count = segs * rngs * 6;

    var vertices = try allocator.alloc(Vertex, vert_count);
    errdefer allocator.free(vertices);
    var indices = try allocator.alloc(u32, idx_count);

    // Generate vertex grid
    var vi: usize = 0;
    for (0..rngs + 1) |j| {
        const v_coord = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(rngs));
        const phi = v_coord * pi;

        for (0..segs + 1) |i| {
            const u_coord = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs));
            const theta = u_coord * 2.0 * pi;

            // **The poles are snapped, not computed.** `@sin(pi)` is
            // -8.74e-8 in f32, not 0, which puts the bottom row's whole ring
            // at radius -4.4e-8 instead of on the axis. Nothing renders
            // differently at that size, but the ring is MIRRORED (its x and z
            // negated), so the pole fan is no longer arealess and no longer
            // wound like the rest of the surface — a winding census then reads
            // 32 triangles of float noise as real geometry pointing the wrong
            // way, and the count depends on the tessellation. Snapped, both
            // pole fans are exactly degenerate at every `rings` value.
            const sp: f32 = if (j == 0 or j == rngs) 0.0 else @sin(phi);
            const cp: f32 = if (j == 0) 1.0 else if (j == rngs) -1.0 else @cos(phi);
            const st = @sin(theta);
            const ct = @cos(theta);

            const x = sp * ct;
            const y = cp;
            const z = sp * st;

            vertices[vi] = Vertex.new(
                math.vec3(radius * x, radius * y, radius * z),
                math.vec3(x, y, z), // normal = normalized position for sphere
                math.vec2(u_coord, v_coord),
            );
            vi += 1;
        }
    }

    // Generate indices. **Counter-clockwise seen from outside** — the contract
    // in `mesh.zig`, which `mesh_winding_tests.zig` measures. `tl -> tr` runs
    // with increasing theta and `tl -> bl` runs down towards the south pole,
    // so `tl, tr, bl` turns the way the outward normal points; the other order
    // (`tl, bl, tr`, which this shipped until 2026-09-06) shows the camera the
    // inside of the far hemisphere.
    var ii: usize = 0;
    for (0..rngs) |j| {
        for (0..segs) |i| {
            const row_width = segs + 1;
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
    _ = @import("sphere_tests.zig");
}
