/// Octree LOD system — hierarchical spatial subdivision for terrain rendering.
///
/// FVoxelRenderTree approach:
/// - Octree nodes represent cubic regions of the world
/// - Each node has a LOD level (0 = highest detail)
/// - Nodes subdivide when camera is close enough (screen-size metric)
/// - Nodes collapse when camera moves away
/// - Leaf nodes are the ones that get meshed and rendered
///
/// The octree supports:
/// - Adaptive LOD based on distance from camera
/// - Maximum depth (= maximum detail level)
/// - Smooth transitions (node tracks its target LOD vs current)
/// - Neighbor awareness for seam-free meshing
const std = @import("std");
const math = @import("../../math/vec.zig");

/// Octree node key — identifies a node by LOD level and grid position.
pub const NodeKey = struct {
    /// LOD level (0 = leaf/highest detail, increases with coarser LOD).
    lod: u8,
    /// Grid position at this LOD level.
    x: i32,
    y: i32,
    z: i32,

    pub fn eql(self: NodeKey, other: NodeKey) bool {
        return self.lod == other.lod and self.x == other.x and self.y == other.y and self.z == other.z;
    }

    /// Get the parent node (one LOD level coarser).
    pub fn parent(self: NodeKey) NodeKey {
        return .{
            .lod = self.lod + 1,
            .x = @divFloor(self.x, 2),
            .y = @divFloor(self.y, 2),
            .z = @divFloor(self.z, 2),
        };
    }

    /// Get child node at given index (0-7).
    pub fn child(self: NodeKey, index: u3) NodeKey {
        std.debug.assert(self.lod > 0);
        return .{
            .lod = self.lod - 1,
            .x = self.x * 2 + @as(i32, if (index & 1 != 0) @as(i32, 1) else @as(i32, 0)),
            .y = self.y * 2 + @as(i32, if (index & 2 != 0) @as(i32, 1) else @as(i32, 0)),
            .z = self.z * 2 + @as(i32, if (index & 4 != 0) @as(i32, 1) else @as(i32, 0)),
        };
    }

    /// World-space bounds of this node (min corner and size).
    pub fn worldBounds(self: NodeKey, base_chunk_size: f32) [2][3]f32 {
        const node_size = base_chunk_size * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(self.lod)));
        return .{
            .{ @as(f32, @floatFromInt(self.x)) * node_size, @as(f32, @floatFromInt(self.y)) * node_size, @as(f32, @floatFromInt(self.z)) * node_size },
            .{ node_size, node_size, node_size },
        };
    }

    /// Distance from a point to the closest point on this node's AABB.
    pub fn distanceToPoint(self: NodeKey, base_chunk_size: f32, px: f32, py: f32, pz: f32) f32 {
        const bounds = self.worldBounds(base_chunk_size);
        const min = bounds[0];
        const size = bounds[1];

        const dx = @max(@max(min[0] - px, 0.0), px - (min[0] + size[0]));
        const dy = @max(@max(min[1] - py, 0.0), py - (min[1] + size[1]));
        const dz = @max(@max(min[2] - pz, 0.0), pz - (min[2] + size[2]));

        return @sqrt(dx * dx + dy * dy + dz * dz);
    }
};

/// State of an octree node.
pub const NodeState = enum {
    /// Leaf node — should be meshed and rendered at this LOD.
    leaf,
    /// Internal node — subdivided into 8 children.
    subdivided,
    /// Pending subdivision — children being generated.
    pending_subdivide,
    /// Pending collapse — children being removed.
    pending_collapse,
};

/// A node in the octree.
pub const OctreeNode = struct {
    key: NodeKey,
    state: NodeState,
    /// Whether this node's mesh is ready for rendering.
    mesh_ready: bool = false,
    /// Whether this node has been queued for mesh generation.
    mesh_queued: bool = false,
};

/// LOD configuration.
pub const LodConfig = struct {
    /// Maximum octree depth (0 = just root nodes).
    max_depth: u8 = 6,
    /// Base chunk size at LOD 0 (world units).
    base_chunk_size: f32 = 32.0,
    /// Quality exponent — higher = more aggressive LOD dropoff with distance.
    quality_exponent: f32 = 1.0,
    /// Minimum quality threshold — below this, subdivide.
    min_quality: f32 = 1.0,
    /// Maximum quality threshold — above this, collapse.
    max_quality: f32 = 4.0,
    /// Maximum number of visible chunks (performance limit).
    max_chunks: u32 = 4096,
};

/// Octree LOD manager.
///
/// Manages a forest of octrees (8 root nodes covering the world).
/// On each `update()`, traverses the tree and decides which nodes to
/// subdivide or collapse based on camera distance.
pub const OctreeLod = struct {
    nodes: std.AutoHashMap(NodeKey, OctreeNode),
    /// Nodes that are leaves and should be rendered.
    render_list: std.ArrayList(NodeKey) = .empty,
    /// Nodes that need mesh generation.
    mesh_queue: std.ArrayList(NodeKey) = .empty,
    config: LodConfig,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: LodConfig) OctreeLod {
        return .{
            .nodes = std.AutoHashMap(NodeKey, OctreeNode).init(allocator),
            .render_list = .empty,
            .mesh_queue = .empty,
            .config = config,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *OctreeLod) void {
        self.nodes.deinit();
        self.render_list.deinit(self.allocator);
        self.mesh_queue.deinit(self.allocator);
    }

    /// Update the octree based on camera position.
    /// Returns the list of nodes that need mesh generation.
    pub fn update(self: *OctreeLod, camera_x: f32, camera_y: f32, camera_z: f32) !void {
        self.render_list.clearRetainingCapacity();
        self.mesh_queue.clearRetainingCapacity();

        // Ensure root nodes exist (LOD = max_depth, covering the area around camera)
        const root_lod = self.config.max_depth;
        const root_size = self.config.base_chunk_size * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(root_lod)));
        const root_x: i32 = @intFromFloat(@floor(camera_x / root_size));
        const root_y: i32 = @intFromFloat(@floor(camera_y / root_size));
        const root_z: i32 = @intFromFloat(@floor(camera_z / root_size));

        // Create 2x2x2 root nodes around camera
        var root_keys: [8]NodeKey = undefined;
        var root_count: usize = 0;
        var rz: i32 = root_z - 1;
        while (rz <= root_z) : (rz += 1) {
            var ry: i32 = root_y - 1;
            while (ry <= root_y) : (ry += 1) {
                var rx: i32 = root_x - 1;
                while (rx <= root_x) : (rx += 1) {
                    const key = NodeKey{ .lod = root_lod, .x = rx, .y = ry, .z = rz };
                    if (!self.nodes.contains(key)) {
                        try self.nodes.put(key, .{
                            .key = key,
                            .state = .leaf,
                        });
                    }
                    root_keys[root_count] = key;
                    root_count += 1;
                }
            }
        }

        // Traverse from roots, deciding subdivide/collapse
        var stack: std.ArrayList(NodeKey) = .empty;
        defer stack.deinit(self.allocator);

        for (root_keys[0..root_count]) |key| {
            try stack.append(self.allocator, key);
        }

        while (stack.items.len > 0) {
            const key = stack.pop().?;
            const node = self.nodes.get(key) orelse continue;

            // Compute quality metric (distance / chunk_size^exponent)
            // Lower = camera is close = need more detail
            const distance = key.distanceToPoint(self.config.base_chunk_size, camera_x, camera_y, camera_z);
            const chunk_size = self.config.base_chunk_size * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(key.lod)));
            const quality = if (distance == 0.0) 0.0 else distance / std.math.pow(f32, chunk_size, self.config.quality_exponent);

            switch (node.state) {
                .leaf => {
                    if (quality < self.config.min_quality and key.lod > 0 and self.render_list.items.len < self.config.max_chunks) {
                        // Subdivide: create 8 children
                        try self.subdivideNode(key);
                        // Push children for further traversal
                        for (0..8) |i| {
                            try stack.append(self.allocator, key.child(@intCast(i)));
                        }
                    } else {
                        // Keep as leaf — add to render list
                        try self.render_list.append(self.allocator, key);
                        if (!node.mesh_ready and !node.mesh_queued) {
                            try self.mesh_queue.append(self.allocator, key);
                            if (self.nodes.getPtr(key)) |node_ptr| {
                                node_ptr.mesh_queued = true;
                            }
                        }
                    }
                },
                .subdivided => {
                    if (quality > self.config.max_quality) {
                        // Collapse: remove children and become leaf
                        self.collapseNode(key);
                        try self.render_list.append(self.allocator, key);
                    } else {
                        // Continue traversal into children
                        for (0..8) |i| {
                            const child_key = key.child(@intCast(i));
                            if (self.nodes.contains(child_key)) {
                                try stack.append(self.allocator, child_key);
                            }
                        }
                    }
                },
                .pending_subdivide, .pending_collapse => {
                    // In transition — keep in render list
                    try self.render_list.append(self.allocator, key);
                },
            }
        }
    }

    /// Mark a node's mesh as ready.
    pub fn markMeshReady(self: *OctreeLod, key: NodeKey) void {
        if (self.nodes.getPtr(key)) |node| {
            node.mesh_ready = true;
            node.mesh_queued = false;
        }
    }

    /// These found no place: the next `update` has them in its queue again.
    pub fn askAgain(self: *OctreeLod, keys: []const NodeKey) void {
        for (keys) |key| if (self.nodes.getPtr(key)) |node| {
            node.mesh_queued = false;
        };
    }

    /// Get nodes that need mesh generation.
    pub fn getMeshQueue(self: *const OctreeLod) []const NodeKey {
        return self.mesh_queue.items;
    }

    /// Get nodes that should be rendered.
    pub fn getRenderList(self: *const OctreeLod) []const NodeKey {
        return self.render_list.items;
    }

    fn subdivideNode(self: *OctreeLod, key: NodeKey) !void {
        // Create 8 children
        for (0..8) |i| {
            const child_key = key.child(@intCast(i));
            if (!self.nodes.contains(child_key)) {
                try self.nodes.put(child_key, .{
                    .key = child_key,
                    .state = .leaf,
                });
            }
        }
        // Mark parent as subdivided
        if (self.nodes.getPtr(key)) |node| {
            node.state = .subdivided;
        }
    }

    fn collapseNode(self: *OctreeLod, key: NodeKey) void {
        // Remove all children recursively
        for (0..8) |i| {
            const child_key = key.child(@intCast(i));
            if (self.nodes.get(child_key)) |child_node| {
                if (child_node.state == .subdivided) {
                    self.collapseNode(child_key);
                }
                _ = self.nodes.remove(child_key);
            }
        }
        // Mark as leaf
        if (self.nodes.getPtr(key)) |node| {
            node.state = .leaf;
            node.mesh_ready = false;
            node.mesh_queued = false;
        }
    }

    /// Number of active nodes.
    pub fn nodeCount(self: *const OctreeLod) usize {
        return self.nodes.count();
    }
};

test {
    _ = @import("octree_tests.zig");
}
