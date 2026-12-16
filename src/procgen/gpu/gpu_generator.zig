/// GPU Generator — full GPU pipeline for terrain generation.
///
/// Combines SDF evaluation + Surface Nets mesh extraction into a single
/// GPU-accelerated generator that can be used with `VolumetricChunkManager`.
///
/// ## Usage
///
/// ```zig
/// const planet_wgsl =
///     \\fn sdf_distance(p: vec3f) -> f32 {
///     \\    let center = vec3f(0.0, 0.0, 0.0);
///     \\    let radius = 500.0;
///     \\    return length(p - center) - radius;
///     \\}
/// ;
///
/// var gpu_gen = GpuTerrainGenerator.init(device, queue, instance, planet_wgsl);
/// defer gpu_gen.deinit();
///
/// // Use directly
/// var result = try gpu_gen.generateMesh(allocator, bounds, resolution);
/// defer result.deinit();
///
/// // Or plug into the chunk system via the Generator interface
/// const gen = gpu_gen.generator();
/// var mgr = try VolumetricChunkManager.init(allocator, .{ .generator = gen });
/// ```
///
/// ## Writing SDF Functions (WGSL)
///
/// Your WGSL must define exactly one function:
/// ```wgsl
/// fn sdf_distance(p: vec3f) -> f32 {
///     // Return signed distance: negative = inside solid, positive = air
///     return length(p) - 100.0; // example: sphere of radius 100
/// }
/// ```
///
/// Available in your function:
/// - `params.seed` (i32) — per-chunk seed for variation
/// - Standard WGSL math: `length`, `normalize`, `dot`, `cross`, `sin`, `cos`, etc.
///
/// For noise, include your own noise implementation in the WGSL string.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("../../gpu/compute.zig");
const sdf_compute = @import("sdf_compute.zig");
const mesh_compute = @import("mesh_compute.zig");
const sdf_core = @import("../sdf/core.zig");

const SdfVolume = sdf_core.SdfVolume;
const Bounds = sdf_core.Bounds;
const Generator = sdf_core.Generator;
const GeneratorParams = sdf_core.GeneratorParams;

/// GPU terrain generator — evaluates SDF + extracts mesh on the GPU.
pub const GpuTerrainGenerator = struct {
    sdf_evaluator: sdf_compute.SdfEvaluator,
    mesh_extractor: mesh_compute.MeshExtractor,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    instance: wgpu.WGPUInstance,

    /// Create a GPU terrain generator from user WGSL SDF function.
    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        instance: wgpu.WGPUInstance,
        allocator: std.mem.Allocator,
        sdf_wgsl: []const u8,
    ) !GpuTerrainGenerator {
        // `SdfEvaluator.init` prepends the prelude itself — composing here as
        // well would hand it two of them (and two `main`s).
        return .{
            .sdf_evaluator = try sdf_compute.SdfEvaluator.init(device, queue, instance, allocator, sdf_wgsl),
            .mesh_extractor = mesh_compute.MeshExtractor.init(device, queue, instance),
            .device = device,
            .queue = queue,
            .instance = instance,
        };
    }

    /// Generate an SDF volume on GPU and return it to CPU.
    /// This is the GPU equivalent of the CPU `Generator.generate()`.
    pub fn generate(self: *const GpuTerrainGenerator, allocator: std.mem.Allocator, params: GeneratorParams) !SdfVolume {
        const vol_size = params.bounds.size();
        const cell_size = vol_size[0] / @as(f32, @floatFromInt(params.resolution - 1));

        const gpu_params = sdf_compute.GpuSdfParams{
            .origin_x = params.bounds.min[0],
            .origin_y = params.bounds.min[1],
            .origin_z = params.bounds.min[2],
            .cell_size = cell_size,
            .resolution = params.resolution,
            .seed = params.seed,
        };

        const distances = try self.sdf_evaluator.evaluate(allocator, gpu_params);

        return SdfVolume{
            .distances = distances,
            .resolution = params.resolution,
            .cell_size = cell_size,
            .origin = params.bounds.min,
            .allocator = allocator,
        };
    }

    /// Generate a mesh directly on the GPU (SDF eval + Surface Nets in one shot).
    /// Returns raw vertex + index data — no CPU SDF evaluation needed.
    pub fn generateMesh(
        self: *const GpuTerrainGenerator,
        allocator: std.mem.Allocator,
        params: GeneratorParams,
    ) !mesh_compute.GpuMeshResult {
        const vol_size = params.bounds.size();
        const cell_size = vol_size[0] / @as(f32, @floatFromInt(params.resolution - 1));
        const resolution = params.resolution;
        const total_cells = @as(u64, resolution) * resolution * resolution;

        // Step 1: Evaluate SDF on GPU → storage buffer (no readback)
        const gpu_sdf_params = sdf_compute.GpuSdfParams{
            .origin_x = params.bounds.min[0],
            .origin_y = params.bounds.min[1],
            .origin_z = params.bounds.min[2],
            .cell_size = cell_size,
            .resolution = resolution,
            .seed = params.seed,
        };

        const params_buf = compute.createUniformBuffer(
            self.device,
            "sdf_params",
            std.mem.asBytes(&gpu_sdf_params),
        );
        defer wgpu.wgpuBufferRelease(params_buf);

        const distances_size = total_cells * @sizeOf(f32);
        const distances_buf = compute.createStorageBuffer(self.device, "sdf_distances", distances_size);
        defer wgpu.wgpuBufferRelease(distances_buf);

        // Bind group for SDF eval
        const sdf_entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, params_buf, @sizeOf(sdf_compute.GpuSdfParams)),
            compute.bufferBindGroupEntry(1, distances_buf, distances_size),
        };
        const sdf_bind_group = self.sdf_evaluator.pipeline.createBindGroup(&sdf_entries);
        defer wgpu.wgpuBindGroupRelease(sdf_bind_group);

        const wg = (resolution + 3) / 4;
        compute.ComputePass.dispatch(
            self.device,
            self.queue,
            &self.sdf_evaluator.pipeline,
            sdf_bind_group,
            wg,
            wg,
            wg,
        );

        // Step 2: Extract mesh from the GPU distance buffer (no CPU roundtrip)
        const mesh_params = mesh_compute.GpuMeshParams{
            .resolution = resolution,
            .cell_size = cell_size,
            .origin_x = params.bounds.min[0],
            .origin_y = params.bounds.min[1],
            .origin_z = params.bounds.min[2],
            .iso_level = 0.0,
        };

        return self.mesh_extractor.extract(allocator, distances_buf, mesh_params);
    }

    pub fn deinit(self: *GpuTerrainGenerator) void {
        self.sdf_evaluator.deinit();
        self.mesh_extractor.deinit();
    }
};

test {
    _ = @import("gpu_generator_tests.zig");
}
