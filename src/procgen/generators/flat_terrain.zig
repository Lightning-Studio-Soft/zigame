/// SDF (Signed Distance Field) terrain generation — volumetric approach.
///
/// Generates a 3D distance field where:
/// - Negative values = inside solid terrain
/// - Positive values = outside (air)
/// - Zero crossing = the surface
///
/// The SDF is then meshed via Surface Nets (see surface_nets.zig).
/// This approach supports caves, overhangs, arches, and volumetric features
/// that a simple heightmap cannot represent.
const std = @import("std");
const noise = @import("../noise.zig");
const sdf = @import("../sdf/core.zig");

/// Re-export SdfVolume from the composable SDF module for backward compatibility.
pub const SdfVolume = sdf.SdfVolume;
pub const Generator = sdf.Generator;
pub const GeneratorParams = sdf.GeneratorParams;
pub const Bounds = sdf.Bounds;

/// SDF generation parameters (legacy flat-terrain generator).
pub const SdfParams = struct {
    /// Size of the volume in world units (cubic).
    size: f32 = 32.0,
    /// Grid resolution (voxels per side). Total voxels = resolution^3.
    resolution: u32 = 32,
    /// Base height where terrain surface sits (normalized 0-1 of volume).
    base_height: f32 = 0.4,
    /// Height noise frequency.
    height_frequency: f32 = 0.02,
    /// Height noise octaves.
    height_octaves: u32 = 6,
    /// Height noise lacunarity.
    height_lacunarity: f32 = 2.0,
    /// Height noise persistence.
    height_persistence: f32 = 0.5,
    /// Height noise amplitude (world units).
    height_amplitude: f32 = 12.0,
    /// Cave noise frequency (3D).
    cave_frequency: f32 = 0.04,
    /// Cave noise threshold — below this the SDF is carved out.
    cave_threshold: f32 = 0.35,
    /// Cave octaves.
    cave_octaves: u32 = 3,
    /// World offset for tiling.
    offset_x: f32 = 0.0,
    offset_y: f32 = 0.0,
    offset_z: f32 = 0.0,
    /// Base seed.
    seed: i32 = 42,
};

/// Generate an SDF volume using height-based terrain + 3D cave carving.
///
/// This approach:
/// 1. Sample height layer (2D FBM) to establish base terrain surface
/// 2. For each voxel, compute distance = y - height(x,z)
/// 3. Optionally carve caves using 3D ridge noise
///
/// The resulting SDF is ready for Surface Nets mesh extraction.
pub fn generateSdf(allocator: std.mem.Allocator, params: SdfParams) !SdfVolume {
    const res = params.resolution;
    const total = @as(usize, res) * res * res;
    const cell_size = params.size / @as(f32, @floatFromInt(res - 1));

    var distances = try allocator.alloc(f32, total);

    // First pass: compute height-based SDF
    // For each column (x,z), compute the height from FBM.
    // Then for each y in that column, distance = y_world - height.
    for (0..res) |zi| {
        const world_z = @as(f32, @floatFromInt(zi)) * cell_size + params.offset_z;
        for (0..res) |xi| {
            const world_x = @as(f32, @floatFromInt(xi)) * cell_size + params.offset_x;

            // Height from 2D FBM
            const terrain_height = noise.fbm2d(
                params.seed,
                world_x * params.height_frequency,
                world_z * params.height_frequency,
                params.height_octaves,
                params.height_lacunarity,
                params.height_persistence,
            ) * params.height_amplitude + params.base_height * params.size;

            for (0..res) |yi| {
                const world_y = @as(f32, @floatFromInt(yi)) * cell_size + params.offset_y;
                const idx = zi * res * res + yi * res + xi;

                // SDF: positive above surface, negative below
                var dist = world_y - terrain_height;

                // Normalize by cell size for consistent gradients
                dist /= cell_size;

                distances[idx] = dist;
            }
        }
    }

    // Second pass: carve caves using 3D ridge noise
    if (params.cave_threshold > 0.0) {
        const cave_seed = params.seed +% 1000;
        for (0..res) |zi| {
            const world_z = @as(f32, @floatFromInt(zi)) * cell_size + params.offset_z;
            for (0..res) |yi| {
                const world_y = @as(f32, @floatFromInt(yi)) * cell_size + params.offset_y;
                for (0..res) |xi| {
                    const world_x = @as(f32, @floatFromInt(xi)) * cell_size + params.offset_x;
                    const idx = zi * res * res + yi * res + xi;

                    // Only carve where we're currently solid (negative distance)
                    if (distances[idx] < 0.0) {
                        const cave_noise = noise.ridge3d(
                            cave_seed,
                            world_x * params.cave_frequency,
                            world_y * params.cave_frequency,
                            world_z * params.cave_frequency,
                            params.cave_octaves,
                            2.0,
                            0.5,
                        );

                        // If ridge noise exceeds threshold, carve (make positive)
                        if (cave_noise > params.cave_threshold) {
                            // Smooth carving: blend based on how much over threshold
                            const carve_strength = (cave_noise - params.cave_threshold) / (1.0 - params.cave_threshold);
                            distances[idx] = carve_strength * 2.0;
                        }
                    }
                }
            }
        }
    }

    return SdfVolume{
        .distances = distances,
        .resolution = res,
        .cell_size = cell_size,
        .origin = .{ params.offset_x, params.offset_y, params.offset_z },
        .allocator = allocator,
    };
}

/// Generate SDF for a sphere (useful for testing / planet generation).
pub fn generateSphereSdf(allocator: std.mem.Allocator, resolution: u32, radius: f32) !SdfVolume {
    const total = @as(usize, resolution) * resolution * resolution;
    const cell_size = (radius * 2.5) / @as(f32, @floatFromInt(resolution - 1));
    const center = radius * 1.25;

    var distances = try allocator.alloc(f32, total);

    for (0..resolution) |zi| {
        const z = @as(f32, @floatFromInt(zi)) * cell_size - center;
        for (0..resolution) |yi| {
            const y = @as(f32, @floatFromInt(yi)) * cell_size - center;
            for (0..resolution) |xi| {
                const x = @as(f32, @floatFromInt(xi)) * cell_size - center;
                const idx = zi * resolution * resolution + yi * resolution + xi;
                const dist_from_center = @sqrt(x * x + y * y + z * z);
                distances[idx] = (dist_from_center - radius) / cell_size;
            }
        }
    }

    return SdfVolume{
        .distances = distances,
        .resolution = resolution,
        .cell_size = cell_size,
        .origin = .{ -center, -center, -center },
        .allocator = allocator,
    };
}

test {
    _ = @import("flat_terrain_tests.zig");
}
