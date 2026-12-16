/// Chunk system — spatial partitioning for large worlds.
///
/// Manages terrain/object chunks in a grid, loading/unloading based on viewer position.
/// Each chunk has a fixed world-space size and contains generated mesh data.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("../../scene/mesh/mesh.zig");
const terrain = @import("../terrain.zig");
const Mesh = mesh_mod.Mesh;

/// 2D chunk coordinate.
pub const ChunkCoord = struct {
    x: i32,
    z: i32,

    pub fn eql(self: ChunkCoord, other: ChunkCoord) bool {
        return self.x == other.x and self.z == other.z;
    }

    pub fn hash(self: ChunkCoord) u64 {
        const hx: u64 = @bitCast(@as(i64, self.x));
        const hz: u64 = @bitCast(@as(i64, self.z));
        return hx *% 73856093 +% hz *% 19349663;
    }
};

/// A single chunk of the world.
pub const Chunk = struct {
    coord: ChunkCoord,
    mesh: ?Mesh,
    state: ChunkState,

    pub const ChunkState = enum {
        unloaded,
        loading,
        loaded,
    };

    pub fn deinit(self: *Chunk) void {
        if (self.mesh) |*m| {
            m.deinit();
        }
    }
};

/// Chunk manager — handles loading/unloading of terrain chunks.
pub const ChunkManager = struct {
    chunks: std.AutoHashMap(ChunkCoord, Chunk),
    allocator: std.mem.Allocator,
    chunk_size: f32,
    view_distance: u32,
    terrain_params: terrain.TerrainParams,

    pub fn init(allocator: std.mem.Allocator, chunk_size: f32, view_distance: u32, params: terrain.TerrainParams) ChunkManager {
        return .{
            .chunks = std.AutoHashMap(ChunkCoord, Chunk).init(allocator),
            .allocator = allocator,
            .chunk_size = chunk_size,
            .view_distance = view_distance,
            .terrain_params = params,
        };
    }

    /// Get the chunk coordinate for a world position.
    pub fn worldToChunk(self: *const ChunkManager, world_x: f32, world_z: f32) ChunkCoord {
        return .{
            .x = @intFromFloat(@floor(world_x / self.chunk_size)),
            .z = @intFromFloat(@floor(world_z / self.chunk_size)),
        };
    }

    /// Update chunks around viewer position. Loads nearby chunks, unloads far ones.
    pub fn update(self: *ChunkManager, viewer_x: f32, viewer_z: f32) !void {
        const center = self.worldToChunk(viewer_x, viewer_z);
        const vd: i32 = @intCast(self.view_distance);

        // Load chunks within view distance
        var z: i32 = center.z - vd;
        while (z <= center.z + vd) : (z += 1) {
            var x: i32 = center.x - vd;
            while (x <= center.x + vd) : (x += 1) {
                const coord = ChunkCoord{ .x = x, .z = z };
                if (!self.chunks.contains(coord)) {
                    try self.loadChunk(coord);
                }
            }
        }

        // Unload chunks outside view distance (collect keys first)
        var to_remove: std.ArrayList(ChunkCoord) = .empty;
        defer to_remove.deinit(self.allocator);

        var iter = self.chunks.iterator();
        while (iter.next()) |entry| {
            const coord = entry.key_ptr.*;
            const dx = @abs(coord.x - center.x);
            const dz = @abs(coord.z - center.z);
            if (dx > vd + 1 or dz > vd + 1) {
                try to_remove.append(self.allocator, coord);
            }
        }

        for (to_remove.items) |coord| {
            if (self.chunks.getPtr(coord)) |chunk| {
                chunk.deinit();
            }
            _ = self.chunks.remove(coord);
        }
    }

    /// Load a single chunk by generating its terrain.
    fn loadChunk(self: *ChunkManager, coord: ChunkCoord) !void {
        var params = self.terrain_params;
        params.size = self.chunk_size;
        params.offset_x = @as(f32, @floatFromInt(coord.x)) * self.chunk_size;
        params.offset_z = @as(f32, @floatFromInt(coord.z)) * self.chunk_size;

        const mesh = try terrain.generateTerrain(self.allocator, params);
        try self.chunks.put(coord, .{
            .coord = coord,
            .mesh = mesh,
            .state = .loaded,
        });
    }

    /// Get a loaded chunk by coordinate.
    pub fn getChunk(self: *const ChunkManager, coord: ChunkCoord) ?*const Chunk {
        return self.chunks.getPtr(coord);
    }

    /// Number of currently loaded chunks.
    pub fn loadedCount(self: *const ChunkManager) usize {
        return self.chunks.count();
    }

    pub fn deinit(self: *ChunkManager) void {
        var iter = self.chunks.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.chunks.deinit();
    }
};

test {
    _ = @import("heightmap_tests.zig");
}
