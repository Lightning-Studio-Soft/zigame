const std = @import("std");
const expect = std.testing.expect;
const octree = @import("octree.zig");

test "OctreeLod initializes with no nodes" {
    const allocator = std.testing.allocator;
    var lod = octree.OctreeLod.init(allocator, .{});
    defer lod.deinit();
    try expect(lod.nodeCount() == 0);
}

test "OctreeLod update creates root nodes" {
    const allocator = std.testing.allocator;
    var lod = octree.OctreeLod.init(allocator, .{ .max_depth = 3 });
    defer lod.deinit();

    try lod.update(0.0, 0.0, 0.0);
    try expect(lod.nodeCount() > 0);
    try expect(lod.getRenderList().len > 0);
}

test "OctreeLod subdivides near camera" {
    const allocator = std.testing.allocator;
    var lod = octree.OctreeLod.init(allocator, .{
        .max_depth = 2,
        .base_chunk_size = 32.0,
        .min_quality = 2.0,
        .max_quality = 8.0,
    });
    defer lod.deinit();

    // Camera at origin — should subdivide nearby nodes
    try lod.update(0.0, 0.0, 0.0);
    const first_count = lod.nodeCount();
    try expect(first_count > 8); // More than just roots
}

test "NodeKey parent-child relationship" {
    const key = octree.NodeKey{ .lod = 2, .x = 1, .y = 0, .z = 1 };
    const child0 = key.child(0);
    try expect(child0.lod == 1);
    try expect(child0.x == 2);
    try expect(child0.y == 0);
    try expect(child0.z == 2);

    const child7 = key.child(7);
    try expect(child7.x == 3);
    try expect(child7.y == 1);
    try expect(child7.z == 3);

    // Parent of child should recover original at same scale
    const parent = child0.parent();
    try expect(parent.lod == 2);
    try expect(parent.x == 1);
    try expect(parent.y == 0);
    try expect(parent.z == 1);
}

test "NodeKey distance to point" {
    const key = octree.NodeKey{ .lod = 0, .x = 0, .y = 0, .z = 0 };
    const base_size: f32 = 32.0;

    // Point inside the node bounds → distance = 0
    const d_inside = key.distanceToPoint(base_size, 16.0, 16.0, 16.0);
    try expect(d_inside == 0.0);

    // Point outside
    const d_outside = key.distanceToPoint(base_size, 64.0, 0.0, 0.0);
    try expect(d_outside > 0.0);
}

test "OctreeLod mesh queue populated for new leaves" {
    const allocator = std.testing.allocator;
    var lod = octree.OctreeLod.init(allocator, .{ .max_depth = 1 });
    defer lod.deinit();

    try lod.update(0.0, 0.0, 0.0);
    // New leaf nodes should be queued for mesh generation
    try expect(lod.getMeshQueue().len > 0);
}

test "OctreeLod markMeshReady removes from queue on next update" {
    const allocator = std.testing.allocator;
    var lod = octree.OctreeLod.init(allocator, .{ .max_depth = 1 });
    defer lod.deinit();

    try lod.update(0.0, 0.0, 0.0);
    const queue = lod.getMeshQueue();
    try expect(queue.len > 0);

    // Mark all queued nodes as ready
    for (queue) |key| {
        lod.markMeshReady(key);
    }

    // Next update — same position, no new nodes should be queued
    try lod.update(0.0, 0.0, 0.0);
    try expect(lod.getMeshQueue().len == 0);
}
