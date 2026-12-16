/// Planet SDF generator — spherical terrain with surface features.
///
/// Generates a planet as a displaced sphere:
/// 1. Base shape: sphere of given radius centered at origin
/// 2. Radial displacement: FBM noise along the surface normal (radial direction)
///    produces mountains, valleys, continental shapes
/// 3. Cave carving: 3D ridge noise hollows out subsurface tunnels
/// 4. Craters (optional): subtracted spheres at noise-determined positions
///
/// The generator implements the `Generator` interface from `sdf.zig`,
/// so it plugs directly into `VolumetricChunkManager`.
///
/// Usage:
/// ```zig
/// const planet = PlanetGenerator.init(.{
///     .radius = 500.0,
///     .surface_amplitude = 30.0,
///     .cave_density = 0.3,
/// });
/// var mgr = try VolumetricChunkManager.init(allocator, .{
///     .generator = planet.generator(),
/// });
/// ```
const std = @import("std");
const noise = @import("../noise.zig");
const sdf = @import("../sdf/core.zig");
const SdfVolume = sdf.SdfVolume;
const Bounds = sdf.Bounds;
const Generator = sdf.Generator;
const GeneratorParams = sdf.GeneratorParams;

/// Planet generation parameters.
pub const PlanetParams = struct {
    /// Planet center in world space.
    center: [3]f32 = .{ 0, 0, 0 },
    /// Base planet radius (before displacement).
    radius: f32 = 500.0,
    /// Maximum surface displacement amplitude.
    surface_amplitude: f32 = 30.0,
    /// Surface noise frequency (lower = larger continents).
    surface_frequency: f32 = 0.003,
    /// Surface noise octaves.
    surface_octaves: u32 = 8,
    /// Surface noise lacunarity.
    surface_lacunarity: f32 = 2.0,
    /// Surface noise persistence (lower = smoother).
    surface_persistence: f32 = 0.5,
    /// Ridge noise weight for mountains (0 = no ridges, 1 = full ridge).
    ridge_weight: f32 = 0.4,
    /// Ridge noise frequency.
    ridge_frequency: f32 = 0.005,
    /// Ridge octaves.
    ridge_octaves: u32 = 5,
    /// Cave density (0 = no caves, higher = more caves).
    cave_density: f32 = 0.3,
    /// Cave noise frequency.
    cave_frequency: f32 = 0.02,
    /// Cave noise threshold — above this, carve.
    cave_threshold: f32 = 0.55,
    /// Cave octaves.
    cave_octaves: u32 = 3,
    /// Maximum cave depth below surface (world units).
    cave_max_depth: f32 = 50.0,
    /// Base seed for all noise layers.
    seed: i32 = 42,
    /// Sea level relative to radius (0 = at radius, negative = below).
    sea_level: f32 = -2.0,
    /// Whether to flatten below sea level (fills oceans).
    flatten_oceans: bool = false,
};

/// Planet SDF generator.
pub const PlanetGenerator = struct {
    params: PlanetParams,

    pub fn init(params: PlanetParams) PlanetGenerator {
        return .{ .params = params };
    }

    /// Evaluate the planet distance at a single world-space point.
    pub fn distanceAt(self: *const PlanetGenerator, p: [3]f32) f32 {
        const cx = self.params.center[0];
        const cy = self.params.center[1];
        const cz = self.params.center[2];

        const dx = p[0] - cx;
        const dy = p[1] - cy;
        const dz = p[2] - cz;
        const dist_from_center = @sqrt(dx * dx + dy * dy + dz * dz);

        // Avoid division by zero at exact center
        if (dist_from_center < 0.001) return -self.params.radius;

        // Normalized direction (= surface normal for a sphere)
        const inv_dist = 1.0 / dist_from_center;
        const nx = dx * inv_dist;
        const ny = dy * inv_dist;
        const nz = dz * inv_dist;

        // Surface point on the unit sphere — used for noise sampling
        // This gives latitude/longitude-independent noise (no poles artifact)
        const sx = nx;
        const sy = ny;
        const sz = nz;

        // Layer 1: Continental FBM displacement
        const fbm_val = noise.fbm3d(
            self.params.seed,
            sx * self.params.radius * self.params.surface_frequency,
            sy * self.params.radius * self.params.surface_frequency,
            sz * self.params.radius * self.params.surface_frequency,
            self.params.surface_octaves,
            self.params.surface_lacunarity,
            self.params.surface_persistence,
        );

        // Layer 2: Ridge noise for mountain ranges
        var ridge_val: f32 = 0;
        if (self.params.ridge_weight > 0) {
            ridge_val = noise.ridge3d(
                self.params.seed +% 500,
                sx * self.params.radius * self.params.ridge_frequency,
                sy * self.params.radius * self.params.ridge_frequency,
                sz * self.params.radius * self.params.ridge_frequency,
                self.params.ridge_octaves,
                2.0,
                0.5,
            );
        }

        // Combine: FBM for base terrain + ridges for peaks
        const displacement = (fbm_val * (1.0 - self.params.ridge_weight) +
            ridge_val * self.params.ridge_weight) * self.params.surface_amplitude;

        // Effective radius at this point on the surface
        var effective_radius = self.params.radius + displacement;

        // Optional ocean flattening
        if (self.params.flatten_oceans) {
            const sea_radius = self.params.radius + self.params.sea_level;
            effective_radius = @max(effective_radius, sea_radius);
        }

        // Base SDF: distance from surface
        var dist = dist_from_center - effective_radius;

        // Layer 3: Cave carving (only below surface)
        if (self.params.cave_density > 0 and dist < 0) {
            // Only carve within cave_max_depth of the surface
            const depth_below_surface = -dist;
            if (depth_below_surface < self.params.cave_max_depth) {
                const cave_noise_val = noise.ridge3d(
                    self.params.seed +% 1000,
                    p[0] * self.params.cave_frequency,
                    p[1] * self.params.cave_frequency,
                    p[2] * self.params.cave_frequency,
                    self.params.cave_octaves,
                    2.0,
                    0.5,
                );

                if (cave_noise_val > self.params.cave_threshold) {
                    // Smooth carving factor based on depth (fade near surface and deep)
                    const depth_ratio = depth_below_surface / self.params.cave_max_depth;
                    // Fade: strongest in the middle, weak near surface and at max depth
                    const depth_fade = 4.0 * depth_ratio * (1.0 - depth_ratio);
                    const carve_strength = (cave_noise_val - self.params.cave_threshold) /
                        (1.0 - self.params.cave_threshold) * self.params.cave_density * depth_fade;
                    dist = std.math.lerp(dist, carve_strength * 2.0, carve_strength);
                }
            }
        }

        return dist;
    }

    /// Generate an SdfVolume for a chunk of the planet.
    /// Implements the Generator interface.
    pub fn generate(self: *const PlanetGenerator, allocator: std.mem.Allocator, params: GeneratorParams) !SdfVolume {
        const resolution = params.resolution;
        const total = @as(usize, resolution) * resolution * resolution;
        const vol_size = params.bounds.size();
        const cell_size = vol_size[0] / @as(f32, @floatFromInt(resolution - 1));

        const distances = try allocator.alloc(f32, total);

        for (0..resolution) |zi| {
            const z = params.bounds.min[2] + @as(f32, @floatFromInt(zi)) * cell_size;
            for (0..resolution) |yi| {
                const y = params.bounds.min[1] + @as(f32, @floatFromInt(yi)) * cell_size;
                for (0..resolution) |xi| {
                    const x = params.bounds.min[0] + @as(f32, @floatFromInt(xi)) * cell_size;
                    const idx = zi * resolution * resolution + yi * resolution + xi;

                    // Normalize distance by cell size for consistent gradient magnitude
                    distances[idx] = self.distanceAt(.{ x, y, z }) / cell_size;
                }
            }
        }

        return SdfVolume{
            .distances = distances,
            .resolution = resolution,
            .cell_size = cell_size,
            .origin = params.bounds.min,
            .allocator = allocator,
        };
    }

    /// Get the Generator interface for use with VolumetricChunkManager.
    pub fn generator(self: *const PlanetGenerator) Generator {
        return Generator.from(PlanetGenerator, self);
    }

    /// Compute the surface distance from a point to the planet surface.
    /// Useful for LOD calculations — returns distance to the nearest surface,
    /// not distance to center.
    pub fn surfaceDistance(self: *const PlanetGenerator, px: f32, py: f32, pz: f32) f32 {
        return @abs(self.distanceAt(.{ px, py, pz }));
    }
};

test {
    _ = @import("planet_tests.zig");
}
