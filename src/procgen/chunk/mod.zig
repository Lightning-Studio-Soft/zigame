/// Chunk management — spatial subdivision, LOD, and async generation.
///
/// Provides the runtime systems that drive terrain generation:
/// - `octree`: Octree-based LOD with camera-distance subdivision
/// - `volumetric`: Full pipeline manager (octree + Generator + Surface Nets + thread pool)
/// - `heightmap`: Legacy heightmap-based chunk system (non-SDF)
pub const octree = @import("octree.zig");
pub const volumetric = @import("volumetric.zig");
pub const heightmap = @import("heightmap.zig");

pub const OctreeLod = octree.OctreeLod;
pub const LodConfig = octree.LodConfig;
pub const NodeKey = octree.NodeKey;
pub const VolumetricChunkManager = volumetric.VolumetricChunkManager;
pub const VolumetricConfig = volumetric.VolumetricConfig;
pub const ChunkManager = heightmap.ChunkManager;
pub const ChunkCoord = heightmap.ChunkCoord;
pub const Chunk = heightmap.Chunk;

test {
    _ = octree;
    _ = volumetric;
    _ = heightmap;
}
