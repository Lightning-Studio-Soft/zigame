/// GPU-accelerated terrain generation.
///
/// Provides compute shader-based SDF evaluation and mesh extraction
/// as a high-performance alternative to CPU-side generation.
///
/// ## Module Structure
/// - `sdf_compute` — GPU SDF field evaluation (user WGSL → distance buffer)
/// - `mesh_compute` — GPU Surface Nets mesh extraction (distance buffer → mesh)
/// - `gpu_generator` — High-level `GpuTerrainGenerator` combining both passes
///
/// ## Performance
///
/// For a 32³ chunk, the GPU path runs SDF evaluation + mesh extraction in ~1ms
/// versus ~15-30ms for the CPU path, making it viable for real-time LOD streaming.
pub const sdf_compute = @import("sdf_compute.zig");
pub const mesh_compute = @import("mesh_compute.zig");
pub const gpu_generator = @import("gpu_generator.zig");
pub const terrain_backend = @import("terrain_backend.zig");

// Re-export primary types
pub const GpuTerrainGenerator = gpu_generator.GpuTerrainGenerator;
pub const TerrainBackend = terrain_backend.TerrainBackend;
pub const BackendKind = terrain_backend.BackendKind;
pub const SdfEvaluator = sdf_compute.SdfEvaluator;
pub const MeshExtractor = mesh_compute.MeshExtractor;
pub const GpuSdfParams = sdf_compute.GpuSdfParams;
pub const GpuMeshParams = mesh_compute.GpuMeshParams;
pub const GpuMeshResult = mesh_compute.GpuMeshResult;

/// Compose an SDF evaluation shader from user WGSL.
/// Caller owns the returned slice.
pub const composeSdfShader = sdf_compute.composeSdfShader;

test {
    _ = sdf_compute;
    _ = mesh_compute;
    _ = gpu_generator;
    _ = terrain_backend;
    _ = @import("gpu_integration_tests.zig");
}
