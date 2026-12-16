/// zigame-procgen: Noise, terrain, SDF, chunk management, meshing.
/// Depends on core (math). CPU-only by default; gpu_terrain needs rendering module.
pub const noise = @import("procgen/noise.zig");
pub const terrain = @import("procgen/terrain.zig");
pub const sdf = @import("procgen/sdf/mod.zig");
pub const generators = @import("procgen/generators/mod.zig");
pub const meshing = @import("procgen/meshing/mod.zig");
pub const chunk = @import("procgen/chunk/mod.zig");
pub const gpu_terrain = @import("procgen/gpu/mod.zig");
pub const thread_pool_mod = @import("util/thread_pool.zig");

// Noise shortcuts
pub const perlin2d = noise.perlin2d;
pub const perlin3d = noise.perlin3d;
pub const fbm2d = noise.fbm2d;
pub const fbm3d = noise.fbm3d;
pub const ridge2d = noise.ridge2d;
pub const ridge3d = noise.ridge3d;
pub const batchPerlin2d = noise.batchPerlin2d;
pub const batchPerlin3d = noise.batchPerlin3d;
pub const batchFbm2d = noise.batchFbm2d;
pub const batchFbm3d = noise.batchFbm3d;

// Legacy terrain
pub const TerrainParams = terrain.TerrainParams;
pub const generateTerrain = terrain.generateTerrain;

// SDF framework
pub const SdfVolume = sdf.SdfVolume;
pub const Bounds = sdf.Bounds;
pub const Shape = sdf.Shape;
pub const CsgOp = sdf.CsgOp;
pub const Modifier = sdf.Modifier;
pub const SdfNode = sdf.SdfNode;
pub const SdfScene = sdf.SdfScene;
pub const Generator = sdf.Generator;
pub const GeneratorParams = sdf.GeneratorParams;
pub const SceneBasedGenerator = sdf.SceneBasedGenerator;

// Built-in generators
pub const PlanetGenerator = generators.PlanetGenerator;
pub const PlanetParams = generators.PlanetParams;
pub const SdfParams = generators.FlatTerrainParams;
pub const generateSdf = generators.generateFlatTerrain;
pub const generateSphereSdf = generators.generateSphereSdf;

// Meshing
pub const extractMesh = meshing.extractMesh;

// Chunk management
pub const OctreeLod = chunk.OctreeLod;
pub const LodConfig = chunk.LodConfig;
pub const NodeKey = chunk.NodeKey;
pub const VolumetricChunkManager = chunk.VolumetricChunkManager;
pub const VolumetricConfig = chunk.VolumetricConfig;
pub const ChunkManager = chunk.ChunkManager;
pub const ChunkCoord = chunk.ChunkCoord;
pub const Chunk = chunk.Chunk;

// GPU terrain
pub const GpuTerrainGenerator = gpu_terrain.GpuTerrainGenerator;
pub const TerrainBackend = gpu_terrain.TerrainBackend;
pub const BackendKind = gpu_terrain.BackendKind;
pub const SdfEvaluator = gpu_terrain.SdfEvaluator;
pub const MeshExtractor = gpu_terrain.MeshExtractor;
pub const GpuSdfParams = gpu_terrain.GpuSdfParams;
pub const GpuMeshParams = gpu_terrain.GpuMeshParams;
pub const GpuMeshResult = gpu_terrain.GpuMeshResult;
pub const composeSdfShader = gpu_terrain.composeSdfShader;

// Thread pool
pub const ThreadPool = thread_pool_mod.ThreadPool;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
