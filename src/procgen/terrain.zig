/// Terrain generation — height map from noise functions.
///
/// Generates mesh data for terrain patches using configurable noise parameters.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const noise = @import("noise.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

/// Terrain generation parameters.
pub const TerrainParams = struct {
    /// World-space size of the terrain patch.
    size: f32 = 64.0,
    /// Grid resolution (vertices per side).
    resolution: u32 = 64,
    /// Maximum height.
    height_scale: f32 = 10.0,
    /// Noise frequency.
    frequency: f32 = 0.05,
    /// FBM octaves.
    octaves: u32 = 6,
    /// FBM lacunarity.
    lacunarity: f32 = 2.0,
    /// FBM persistence.
    persistence: f32 = 0.5,
    /// World offset for tiling chunks.
    offset_x: f32 = 0.0,
    offset_z: f32 = 0.0,
    /// Noise seed for variation.
    seed: i32 = 42,
};

/// Generate a terrain mesh from noise.
/// Returns a Mesh with smooth normals computed from finite differences.
pub fn generateTerrain(allocator: std.mem.Allocator, params: TerrainParams) !Mesh {
    const res = params.resolution;
    const vert_count = res * res;
    const idx_count = (res - 1) * (res - 1) * 6;

    var vertices = try allocator.alloc(Vertex, vert_count);
    var indices = try allocator.alloc(u32, idx_count);

    const step = params.size / @as(f32, @floatFromInt(res - 1));

    // Generate height values
    var heights = try allocator.alloc(f32, vert_count);
    defer allocator.free(heights);

    for (0..res) |z_idx| {
        for (0..res) |x_idx| {
            const fz: f32 = @floatFromInt(z_idx);
            const fx: f32 = @floatFromInt(x_idx);
            const world_x = fx * step + params.offset_x;
            const world_z = fz * step + params.offset_z;
            const h = noise.fbm2d(
                params.seed,
                world_x * params.frequency,
                world_z * params.frequency,
                params.octaves,
                params.lacunarity,
                params.persistence,
            ) * params.height_scale;
            heights[z_idx * res + x_idx] = h;
        }
    }

    // Generate vertices with normals from finite differences
    for (0..res) |z_idx| {
        for (0..res) |x_idx| {
            const fz: f32 = @floatFromInt(z_idx);
            const fx: f32 = @floatFromInt(x_idx);
            const idx = z_idx * res + x_idx;
            const h = heights[idx];

            const x = fx * step - params.size * 0.5;
            const z = fz * step - params.size * 0.5;

            // Compute normal from neighboring heights
            const h_l = if (x_idx > 0) heights[idx - 1] else h;
            const h_r = if (x_idx < res - 1) heights[idx + 1] else h;
            const h_d = if (z_idx > 0) heights[idx - res] else h;
            const h_u = if (z_idx < res - 1) heights[idx + res] else h;

            const nx = h_l - h_r;
            const nz = h_d - h_u;
            const ny = 2.0 * step;
            const len = @sqrt(nx * nx + ny * ny + nz * nz);

            vertices[idx] = Vertex.new(
                math.vec3(x, h, z),
                math.vec3(nx / len, ny / len, nz / len),
                math.vec2(fx / @as(f32, @floatFromInt(res - 1)), fz / @as(f32, @floatFromInt(res - 1))),
            );
        }
    }

    // Generate indices
    var ii: usize = 0;
    for (0..res - 1) |z_idx| {
        for (0..res - 1) |x_idx| {
            const tl: u32 = @intCast(z_idx * res + x_idx);
            const tr = tl + 1;
            const bl = tl + @as(u32, @intCast(res));
            const br = bl + 1;

            indices[ii + 0] = tl;
            indices[ii + 1] = bl;
            indices[ii + 2] = tr;
            indices[ii + 3] = tr;
            indices[ii + 4] = bl;
            indices[ii + 5] = br;
            ii += 6;
        }
    }

    return .{
        .vertices = vertices,
        .indices = indices,
        .allocator = allocator,
    };
}

/// Sample local terrain height at `(local_x, local_z)` using the exact formula
/// `WorldRenderer` uses (`height_scale = height * 0.5`). Returns `null` when
/// `(local_x, local_z)` lies outside `[-size / 2, +size / 2]`.
pub fn sampleLocalHeight(size: f32, height: f32, frequency: f32, octaves: u32, seed: i32, local_x: f32, local_z: f32) ?f32 {
    const half = size * 0.5;
    if (local_x < -half or local_x > half or local_z < -half or local_z > half) return null;
    return noise.fbm2d(seed, (local_x + half) * frequency, (local_z + half) * frequency, octaves, 2.0, 0.5) * height * 0.5;
}

/// Sample local terrain unit normal at `(local_x, local_z)` via central
/// finite differences matching `generateTerrain`. Returns `null` outside bounds.
pub fn sampleLocalNormal(size: f32, resolution: u32, height: f32, frequency: f32, octaves: u32, seed: i32, local_x: f32, local_z: f32) ?[3]f32 {
    const half = size * 0.5;
    if (local_x < -half or local_x > half or local_z < -half or local_z > half) return null;
    const step = @max(size / @as(f32, @floatFromInt(@max(resolution, 2) - 1)), 0.05);
    const x_l = @max(-half, local_x - step);
    const x_r = @min(half, local_x + step);
    const z_d = @max(-half, local_z - step);
    const z_u = @min(half, local_z + step);
    const h_l = noise.fbm2d(seed, (x_l + half) * frequency, (local_z + half) * frequency, octaves, 2.0, 0.5) * height * 0.5;
    const h_r = noise.fbm2d(seed, (x_r + half) * frequency, (local_z + half) * frequency, octaves, 2.0, 0.5) * height * 0.5;
    const h_d = noise.fbm2d(seed, (local_x + half) * frequency, (z_d + half) * frequency, octaves, 2.0, 0.5) * height * 0.5;
    const h_u = noise.fbm2d(seed, (local_x + half) * frequency, (z_u + half) * frequency, octaves, 2.0, 0.5) * height * 0.5;
    const dx = @max(x_r - x_l, 1e-4);
    const dz = @max(z_u - z_d, 1e-4);
    const nx = (h_l - h_r) / dx;
    const nz = (h_d - h_u) / dz;
    const ny: f32 = 1.0;
    const len = @sqrt(nx * nx + ny * ny + nz * nz);
    return .{ nx / len, ny / len, nz / len };
}

test {
    _ = @import("terrain_tests.zig");
}
