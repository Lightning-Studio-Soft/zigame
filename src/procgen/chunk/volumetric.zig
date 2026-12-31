/// Volumetric chunk manager — octree LOD + async SDF/Surface Nets mesh generation.
///
/// This is the high-level system that ties together:
/// - Octree LOD (`octree.zig`) for spatial subdivision decisions
/// - SDF terrain generation (`sdf_terrain.zig`) for volumetric distance fields
/// - Surface Nets (`surface_nets.zig`) for mesh extraction from SDFs
/// - Thread pool (`util/thread_pool.zig`) for async background generation
///
/// Architecture:
/// - Camera position drives octree updates (subdivide/collapse)
/// - Octree produces a mesh queue of nodes needing generation
/// - Thread pool workers generate SDF + extract mesh for each node
/// - Completed meshes are handed back and stored for rendering
///
/// Usage:
/// ```zig
/// var mgr = VolumetricChunkManager.init(allocator, .{});
/// defer mgr.deinit();
///
/// // Each frame:
/// try mgr.update(camera_x, camera_y, camera_z);
///
/// // Get meshes to render:
/// for (mgr.getRenderChunks()) |chunk| {
///     // Upload chunk.mesh to GPU and draw
/// }
/// ```
const std = @import("std");
const octree = @import("octree.zig");
const sdf = @import("../sdf/core.zig");
const surface_nets = @import("../meshing/surface_nets.zig");
const thread_pool_mod = @import("../../util/thread_pool.zig");
const blocking_io = @import("../../util/blocking_io.zig");
const mesh_mod = @import("../../scene/mesh/mesh.zig");
const terrain_backend_mod = @import("../gpu/terrain_backend.zig");
const Mesh = mesh_mod.Mesh;
const NodeKey = octree.NodeKey;
const OctreeLod = octree.OctreeLod;
const LodConfig = octree.LodConfig;
const SdfVolume = sdf.SdfVolume;
const Bounds = sdf.Bounds;
const Generator = sdf.Generator;
const GeneratorParams = sdf.GeneratorParams;
const TerrainBackend = terrain_backend_mod.TerrainBackend;

/// Configuration for the volumetric chunk manager.
pub const VolumetricConfig = struct {
    /// Octree LOD config.
    lod: LodConfig = .{},
    /// SDF generator — CPU-only evaluation function (legacy).
    /// Prefer `terrain_backend` which auto-detects GPU.
    generator: ?Generator = null,
    /// Unified terrain backend — auto-detects GPU, falls back to CPU.
    /// Takes priority over `generator` when set.
    terrain_backend: ?*TerrainBackend = null,
    /// Base grid resolution (voxels per side per chunk).
    resolution: u32 = 32,
    /// Number of worker threads for mesh generation.
    num_workers: u32 = 4,
    /// Maximum tasks queued at once.
    max_queue: u32 = 64,
    /// Resolution scale per LOD level. LOD 0 uses full resolution, each higher LOD halves it.
    scale_resolution_with_lod: bool = true,
    /// Base seed for generation.
    seed: i32 = 42,
};

/// A generated volumetric chunk with mesh data.
pub const VolumetricChunk = struct {
    key: NodeKey,
    mesh: Mesh,

    pub fn deinit(self: *VolumetricChunk) void {
        self.mesh.deinit();
    }
};

/// Context passed to worker threads for mesh generation.
const GenerateContext = struct {
    key: NodeKey,
    gen_params: GeneratorParams,
    gen: Generator,
    allocator: std.mem.Allocator,
};

/// Result from worker thread.
const GenerateResult = struct {
    mesh: ?Mesh,
};

const Pool = thread_pool_mod.ThreadPool(GenerateContext, GenerateResult);

/// Volumetric chunk manager — manages the full pipeline from LOD to rendered mesh.
pub const VolumetricChunkManager = struct {
    octree_lod: OctreeLod,
    pool: Pool,
    /// Stored meshes keyed by NodeKey.
    chunks: std.AutoHashMap(NodeKey, VolumetricChunk),
    config: VolumetricConfig,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: VolumetricConfig) !VolumetricChunkManager {
        return .{
            .octree_lod = OctreeLod.init(allocator, config.lod),
            .pool = try Pool.init(blocking_io.io(), allocator, config.num_workers, config.max_queue),
            .chunks = std.AutoHashMap(NodeKey, VolumetricChunk).init(allocator),
            .config = config,
            .allocator = allocator,
        };
    }

    /// Update the chunk manager — call once per frame with camera position.
    ///
    /// This:
    /// 1. Updates octree LOD (subdivide/collapse nodes)
    /// 2. Submits new mesh generation tasks for nodes that need them
    /// 3. Polls completed meshes from worker threads
    /// 4. Removes meshes for collapsed nodes
    pub fn update(self: *VolumetricChunkManager, camera_x: f32, camera_y: f32, camera_z: f32) !void {
        // Step 1: Update octree
        try self.octree_lod.update(camera_x, camera_y, camera_z);

        // Step 2: Submit mesh generation for queued nodes
        const mesh_queue = self.octree_lod.getMeshQueue();
        for (mesh_queue, 0..) |key, asked| {
            // Don't re-submit if we already have a mesh
            if (self.chunks.contains(key)) {
                self.octree_lod.markMeshReady(key);
                continue;
            }

            const gen_params = self.paramsForNode(key);

            // Prefer terrain backend (GPU-accelerated, runs synchronously — GPU is fast)
            if (self.config.terrain_backend) |tb| {
                const mesh = tb.generateChunk(self.allocator, gen_params) catch continue;
                if (mesh.vertexCount() == 0) {
                    var m = mesh;
                    m.deinit();
                    self.octree_lod.markMeshReady(key);
                    continue;
                }
                try self.chunks.put(key, .{ .key = key, .mesh = mesh });
                self.octree_lod.markMeshReady(key);
                continue;
            }

            // Fall back to CPU generator on thread pool
            const gen = self.config.generator orelse continue;

            const submitted = self.pool.submit(
                .{
                    .key = key,
                    .gen_params = gen_params,
                    .gen = gen,
                    .allocator = self.allocator,
                },
                generateChunkMesh,
            );
            if (!submitted) {
                // No room: these ask again with the next update.
                self.octree_lod.askAgain(mesh_queue[asked..]);
                break;
            }
        }

        // Step 3: Poll completed meshes
        while (self.pool.poll()) |completion| {
            if (completion.result.mesh) |mesh| {
                // Store the mesh
                const existing = self.chunks.getPtr(completion.context.key);
                if (existing) |chunk| {
                    chunk.deinit();
                }
                try self.chunks.put(completion.context.key, .{
                    .key = completion.context.key,
                    .mesh = mesh,
                });
                self.octree_lod.markMeshReady(completion.context.key);
            }
        }

        // Step 4: Remove chunks that are no longer in the render list
        const render_list = self.octree_lod.getRenderList();
        var to_remove: std.ArrayList(NodeKey) = .empty;
        defer to_remove.deinit(self.allocator);

        var chunk_iter = self.chunks.iterator();
        while (chunk_iter.next()) |entry| {
            var found = false;
            for (render_list) |render_key| {
                if (entry.key_ptr.eql(render_key)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                try to_remove.append(self.allocator, entry.key_ptr.*);
            }
        }

        for (to_remove.items) |key| {
            if (self.chunks.getPtr(key)) |chunk| {
                chunk.deinit();
            }
            _ = self.chunks.remove(key);
        }
    }

    /// Get all chunks that have meshes ready for rendering.
    pub fn getRenderChunks(self: *const VolumetricChunkManager) []const VolumetricChunk {
        // Return values slice from the hash map — caller iterates
        // We can't easily return a slice of values from AutoHashMap,
        // so callers should use the iterator instead.
        _ = self;
        @compileError("use iterateRenderChunks() instead");
    }

    /// Iterator over chunks with ready meshes that are in the render list.
    pub fn iterateRenderChunks(self: *const VolumetricChunkManager) RenderChunkIterator {
        return .{
            .inner = self.chunks.iterator(),
        };
    }

    /// Number of chunks with generated meshes.
    pub fn meshCount(self: *const VolumetricChunkManager) usize {
        return self.chunks.count();
    }

    /// Number of pending mesh generation tasks.
    pub fn pendingCount(self: *VolumetricChunkManager) u32 {
        return self.pool.pendingCount();
    }

    /// Cancel all pending generation tasks (e.g., on teleport).
    pub fn cancelPending(self: *VolumetricChunkManager) void {
        self.pool.cancelAll();
    }

    pub fn deinit(self: *VolumetricChunkManager) void {
        self.pool.deinit();

        var chunk_iter = self.chunks.iterator();
        while (chunk_iter.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.chunks.deinit();
        self.octree_lod.deinit();
    }

    /// Compute generator params for a specific octree node.
    ///
    /// Public because the LOD-to-resolution mapping is part of what the manager
    /// promises (a coarse node costs fewer voxels), and a test that asserts it
    /// through `update` would be asserting the thread pool's timing instead.
    pub fn paramsForNode(self: *const VolumetricChunkManager, key: NodeKey) GeneratorParams {
        const world_bounds = key.worldBounds(self.config.lod.base_chunk_size);
        const node_size = world_bounds[1][0]; // cubic, so all axes same

        var resolution = self.config.resolution;

        // Scale resolution with LOD — coarser nodes get fewer voxels
        if (self.config.scale_resolution_with_lod and key.lod > 0) {
            const min_res: u32 = 8;
            const shift: u5 = @intCast(@min(key.lod, 4));
            resolution = @max(min_res, resolution >> shift);
        }

        return .{
            .bounds = .{
                .min = world_bounds[0],
                .max = .{
                    world_bounds[0][0] + node_size,
                    world_bounds[0][1] + node_size,
                    world_bounds[0][2] + node_size,
                },
            },
            .resolution = resolution,
            .lod = key.lod,
            .seed = self.config.seed,
        };
    }
};

/// Iterator that yields VolumetricChunks.
pub const RenderChunkIterator = struct {
    inner: std.AutoHashMap(NodeKey, VolumetricChunk).Iterator,

    pub fn next(self: *RenderChunkIterator) ?*const VolumetricChunk {
        if (self.inner.next()) |entry| {
            return entry.value_ptr;
        }
        return null;
    }
};

/// Worker function — runs on thread pool. Invokes generator then extracts mesh.
fn generateChunkMesh(ctx: GenerateContext) GenerateResult {
    // Generate SDF volume via the pluggable generator
    var volume = ctx.gen.generate(ctx.allocator, ctx.gen_params) catch {
        return .{ .mesh = null };
    };
    defer volume.deinit();

    // Extract mesh via Surface Nets
    const mesh = surface_nets.extractMesh(ctx.allocator, &volume) catch {
        return .{ .mesh = null };
    };

    // If mesh is empty (no surface in this chunk), return null
    if (mesh.vertexCount() == 0) {
        var m = mesh;
        m.deinit();
        return .{ .mesh = null };
    }

    return .{ .mesh = mesh };
}

test {
    _ = @import("volumetric_tests.zig");
}
