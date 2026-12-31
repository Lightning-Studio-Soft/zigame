//! The volumetric chunk manager over a real thread pool.
//!
//! ⚠ These were written against a `VolumetricConfig.sdf` field that no longer
//! exists and waited on `std.time.sleep`, which the pinned Zig has not got —
//! neither was noticed because the file was in no test root
//! (docs/TESTING.md -> "A test file nobody imports"). Every wait here now spins
//! on `pendingCount`, with no deadline and no cap on the spins (a count of
//! spins is a clock too), so a generated chunk is a FACT the test waited for
//! rather than a race it hoped for, and the tests assert meshes with vertices
//! in them instead of "iteration did not crash".
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const vol_chunk = @import("volumetric.zig");
const octree_mod = @import("octree.zig");
const core = @import("../sdf/core.zig");
const planet_mod = @import("../generators/planet.zig");
const Patience = @import("../../harness/patience.zig").Patience;

/// A small planet the chunks around the origin actually intersect, so a
/// generated chunk has a surface in it.
const planet = planet_mod.PlanetGenerator.init(.{
    .center = .{ 0, 0, 0 },
    .radius = 12.0,
    .surface_amplitude = 2.0,
});

/// Spin until the manager has nothing outstanding, however long its workers
/// take (CI's hang stop names a wait that never ends).
fn drain(manager: *vol_chunk.VolumetricChunkManager) void {
    var patience: Patience = .start(std.testing.io, "the chunks to generate");
    while (manager.pendingCount() > 0) {
        if (patience.due()) std.debug.print("  {d} pending\n", .{manager.pendingCount()});
        std.Thread.yield() catch {};
    }
}

test "VolumetricChunkManager initializes" {
    var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
        .num_workers = 2,
        .max_queue = 16,
        .resolution = 8,
        .lod = .{ .max_depth = 3, .base_chunk_size = 16.0 },
    });
    defer mgr.deinit();

    try expectEqual(@as(usize, 0), mgr.meshCount());
    try expectEqual(@as(u32, 0), mgr.pendingCount());
}

test "VolumetricChunkManager generates chunks on update" {
    var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
        .num_workers = 2,
        .max_queue = 32,
        .resolution = 8,
        .generator = planet.generator(),
        .lod = .{
            .max_depth = 2,
            .base_chunk_size = 16.0,
            .min_quality = 0.5,
            .max_quality = 8.0,
        },
    });
    defer mgr.deinit();

    // First update — creates octree nodes and submits generation tasks
    try mgr.update(0.0, 0.0, 0.0);
    try expect(mgr.octree_lod.nodeCount() > 0);

    // Wait for the workers, then poll the completions in.
    drain(&mgr);
    try mgr.update(0.0, 0.0, 0.0);

    // A planet of radius 12 crosses the chunks around the origin, so at least
    // one of them came back with a surface in it.
    try expect(mgr.meshCount() > 0);
}

/// `planet`, and which pieces of it somebody asked for.
const Made = struct {
    count: std.atomic.Value(u32) = .init(0),
    places: [1024][4]f32 = undefined,

    fn generator(self: *Made) core.Generator {
        return .{ .ctx = @ptrCast(self), .generateFn = generate };
    }

    fn generate(ctx: *const anyopaque, allocator: std.mem.Allocator, params: core.GeneratorParams) anyerror!core.SdfVolume {
        const self: *Made = @ptrCast(@alignCast(@constCast(ctx)));
        self.places[self.count.fetchAdd(1, .acq_rel)] = placeOf(params);
        return planet.generate(allocator, params);
    }

    fn has(self: *const Made, params: core.GeneratorParams) bool {
        for (self.places[0..self.count.load(.acquire)]) |place| if (std.meta.eql(place, placeOf(params))) return true;
        return false;
    }

    fn placeOf(params: core.GeneratorParams) [4]f32 {
        return .{ params.bounds.min[0], params.bounds.min[1], params.bounds.min[2], params.bounds.max[0] };
    }
};

test "VolumetricChunkManager makes every piece, also those the pool had no room for at first" {
    const Case = struct { depth: u8, then: f32 };
    // Far more pieces than places in the queue. And as many as there are places, all of them done and waiting to
    // be fetched when the eye goes on to where there are others.
    for ([_]Case{ .{ .depth = 3, .then = 16 }, .{ .depth = 1, .then = 48 } }) |case| {
        var made: Made = .{};
        var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
            .num_workers = 4,
            .max_queue = 64,
            .resolution = 8,
            .generator = made.generator(),
            .lod = .{ .max_depth = case.depth, .base_chunk_size = 16.0 },
        });
        defer mgr.deinit();
        try mgr.update(16, 16, 16);
        for (0..20) |_| {
            drain(&mgr);
            try mgr.update(case.then, 16, 16);
        }
        const pieces = mgr.octree_lod.getRenderList();
        try expect(pieces.len >= 64);
        var missing: usize = 0;
        for (pieces) |key| missing += @intFromBool(!made.has(mgr.paramsForNode(key)));
        errdefer std.debug.print("a tree {d} deep, seen from {d} m: {d} of {d} pieces are never made\n", .{ case.depth, case.then, missing, pieces.len });
        try expectEqual(0, missing);
    }
}

test "VolumetricChunkManager cancel clears pending" {
    var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
        .num_workers = 1,
        .max_queue = 32,
        .resolution = 16,
        .generator = planet.generator(),
        .lod = .{ .max_depth = 3, .base_chunk_size = 16.0 },
    });
    defer mgr.deinit();

    // Generate some work, then teleport.
    try mgr.update(0.0, 0.0, 0.0);
    mgr.cancelPending();

    // Whatever was already in flight finishes; nothing queued survives.
    drain(&mgr);
    try expectEqual(@as(u32, 0), mgr.pendingCount());
}

test "VolumetricChunkManager paramsForNode scales resolution" {
    var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
        .num_workers = 1,
        .max_queue = 4,
        .resolution = 32,
        .lod = .{ .max_depth = 4, .base_chunk_size = 32.0 },
        .scale_resolution_with_lod = true,
    });
    defer mgr.deinit();

    // LOD 0 — full resolution
    const key0 = octree_mod.NodeKey{ .lod = 0, .x = 0, .y = 0, .z = 0 };
    try expectEqual(@as(u32, 32), mgr.paramsForNode(key0).resolution);

    // LOD 2 — resolution / 4
    const key2 = octree_mod.NodeKey{ .lod = 2, .x = 0, .y = 0, .z = 0 };
    try expectEqual(@as(u32, 8), mgr.paramsForNode(key2).resolution);

    // LOD 4 — resolution / 16, clamped at the minimum
    const key4 = octree_mod.NodeKey{ .lod = 4, .x = 0, .y = 0, .z = 0 };
    try expectEqual(@as(u32, 8), mgr.paramsForNode(key4).resolution);
}

test "VolumetricChunkManager iterate render chunks" {
    var mgr = try vol_chunk.VolumetricChunkManager.init(std.testing.allocator, .{
        .num_workers = 2,
        .max_queue = 32,
        .resolution = 8,
        .generator = planet.generator(),
        .lod = .{
            .max_depth = 2,
            .base_chunk_size = 16.0,
            .min_quality = 0.5,
            .max_quality = 8.0,
        },
    });
    defer mgr.deinit();

    try mgr.update(0.0, 8.0, 0.0); // camera at y=8, inside the terrain
    drain(&mgr);
    try mgr.update(0.0, 8.0, 0.0);

    // Every chunk the manager offers to a renderer has geometry in it — an
    // empty one is dropped by the worker, so a zero-vertex chunk here is a leak
    // in the pipeline rather than a quiet nothing.
    var iter = mgr.iterateRenderChunks();
    var count: usize = 0;
    while (iter.next()) |chunk| {
        try expect(chunk.mesh.vertexCount() > 0);
        try expect(chunk.mesh.indexCount() % 3 == 0);
        count += 1;
    }
    try expectEqual(mgr.meshCount(), count);
    try expect(count > 0);
}
