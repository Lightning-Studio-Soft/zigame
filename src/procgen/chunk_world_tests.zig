//! The chunk world: keys and boxes, the LOD walk, stand-ins across a split
//! and a merge, eviction, regeneration, edits and their reach, threads
//! (docs/PROCGEN.md → "Streaming").
const std = @import("std");
const chunk_world = @import("chunk_world.zig");
const graph_mod = @import("graph.zig");
const jobs = @import("../util/jobs.zig");

const ChunkWorld = chunk_world.ChunkWorld;
const ChunkKey = chunk_world.ChunkKey;
const Graph = graph_mod.Graph;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const hills_json =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3}]}
;

const small = chunk_world.Spec{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3, .lod_distance = 1.5 };

test "chunk keys: parent and child round-trip, containment, order and packing" {
    const root = ChunkKey{ .level = 3, .x = 0, .y = 0, .z = 0 };
    for (0..8) |index| {
        const child = root.child(@intCast(index));
        try expectEqual(@as(u8, 2), child.level);
        try expect(child.parent().eql(root));
        try expect(root.contains(child));
        try expect(!child.contains(root));
        const grandchild = child.child(5);
        try expect(root.contains(grandchild));
        try expect(child.contains(grandchild));
        try expect(!child.child(2).contains(grandchild));
    }
    const a = ChunkKey{ .level = 0, .x = 1, .y = 2, .z = 3 };
    const b = ChunkKey{ .level = 0, .x = 1, .y = 2, .z = 4 };
    const c = ChunkKey{ .level = 1, .x = 0, .y = 0, .z = 0 };
    try expect(ChunkKey.lessThan({}, a, b));
    try expect(ChunkKey.lessThan({}, b, c));
    try expect(a.pack() != b.pack() and b.pack() != c.pack());
}

test "chunk boxes: the root spans the world, a level halves, children tile their parent" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    const root = world.rootKey();
    const root_box = world.chunkBox(root);
    try expectEqual(world.root_min[0], root_box.min[0]);
    try expectEqual(-world.root_min[0], root_box.max[0]);
    try expect(world.root_size > 88);
    try expectEqual(world.chunkSize(3) / 2, world.chunkSize(2));
    try expectEqual(world.chunkSize(0) / 8, world.cellSize(0));
    var volume: f32 = 0;
    for (0..8) |index| {
        const box = world.chunkBox(root.child(@intCast(index)));
        const side = box.max[0] - box.min[0];
        volume += side * side * side;
        try expect(box.min[0] >= root_box.min[0] and box.max[0] <= root_box.max[0]);
    }
    const root_side = root_box.max[0] - root_box.min[0];
    try std.testing.expectApproxEqRel(root_side * root_side * root_side, volume, 1e-4);
}

test "from orbit the leaves are coarse; at the surface the finest level appears; the same camera digests the same" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    try world.update(.{ 0, 300, 0 });
    try world.flush();
    const orbit = world.stats();
    try expect(orbit.visible > 0);
    try expectEqual(@as(u32, 0), orbit.per_level[0]);
    try expect(orbit.per_level[2] + orbit.per_level[3] > 0);
    try expect(orbit.triangles > 0);
    const orbit_digest = world.digest();
    try world.update(.{ 0, 300, 0 });
    try expectEqual(orbit_digest, world.digest());

    try world.update(.{ 0, 42, 0 });
    try world.flush();
    const ground = world.stats();
    try expect(ground.per_level[0] > 0);
    try expect(ground.visible > orbit.visible);
    try expect(world.digest() != orbit_digest);
}

test "a wanted leaf not built yet is stood in for by its built ancestor, and a merge by its built children" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{ .frame_budget_ms = 0 });
    defer world.deinit();
    // A low orbit where the root has split once: eight coarse leaves, built.
    try world.update(.{ 0, 120, 0 });
    try world.flush();
    const orbit_visible = world.stats().visible;
    try expect(orbit_visible >= 4);
    // Drop to the ground: the leaves split, almost none are built yet.
    try world.update(.{ 0, 42, 0 });
    const split = world.stats();
    try expect(split.pending > 0);
    try expect(split.visible > 0);
    // Every wanted leaf is covered: built itself, or an ancestor is visible.
    for (world.wantedChunks()) |key| {
        var covered = world.chunkAt(key) != null;
        var ancestor = key;
        while (!covered and ancestor.level < small.detail) {
            ancestor = ancestor.parent();
            if (world.chunkAt(ancestor)) |built| covered = built.visible;
        }
        try expect(covered);
    }
    try world.flush();
    try expectEqual(@as(u32, 0), world.stats().pending);
    // Back to orbit: the coarse leaves are wanted again and not built (they
    // were evicted); with no budget one is built and the fine children stand
    // in for the rest until they are.
    try world.update(.{ 0, 120, 0 });
    const merge = world.stats();
    try expect(merge.visible > 0);
    try expect(merge.pending > 0);
    try expect(merge.per_level[0] > 0);
    try world.flush();
    const settled = world.stats();
    try expectEqual(orbit_visible, settled.visible);
    // Eviction: nothing beyond the wanted leaves stays cached.
    try expectEqual(settled.wanted, settled.cached);
}

test "regenerate drops chunks in a region, or all of them, and they come back the same" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    try world.update(.{ 0, 42, 0 });
    try world.flush();
    const before = world.digest();
    const cached = world.stats().cached;
    const dropped = try world.regenerate(.{ 0, 40, 0 }, 6);
    try expect(dropped > 0 and dropped < cached);
    try expectEqual(dropped, world.stats().pending);
    try world.flush();
    try expectEqual(before, world.digest());
    const all = try world.regenerate(null, 0);
    try expectEqual(cached, all);
    try expectEqual(@as(u32, 0), world.stats().cached);
    try world.flush();
    try expectEqual(before, world.digest());
}

test "an edit reaches only the chunks near it, and a world given the log builds the same" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    try world.update(.{ 0, 42, 0 });
    try world.flush();
    const surface = world.surfacePoint(.{ 0, 1, 0 });
    const far = chunk_world.ChunkKey{ .level = 0, .x = 0, .y = 0, .z = 0 };
    const dig = chunk_world.ChunkWorld.editTouches;
    try expect(!dig(&world, .{ .center = surface, .radius = 1 }, far));
    const result = try world.edit(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 1.5 });
    try expect(result.chunks >= 1 and result.chunks <= 8);
    try expect(world.density(surface) > 0);
    try expectEqual(@as(u32, 1), world.stats().edits);

    const json = try world.edits.toJson(allocator);
    defer allocator.free(json);
    var replay = try ChunkWorld.init(allocator, &graph, small, .{});
    defer replay.deinit();
    try replay.resetEdits(json);
    try replay.update(.{ 0, 42, 0 });
    try replay.flush();
    try expectEqual(world.digest(), replay.digest());
    try std.testing.expectError(error.InvalidEdit, world.edit(.{ .radius = 0 }));
}

test "a volume streams and is ground below and air above" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    const spec = chunk_world.Spec{ .kind = .volume, .size = .{ 64, 32, 64 }, .seed = 9, .max_height = 3, .resolution = 8, .detail = 2 };
    var world = try ChunkWorld.init(allocator, &graph, spec, .{});
    defer world.deinit();
    try world.update(.{ 0, 6, 0 });
    try world.flush();
    const stats = world.stats();
    try expect(stats.visible > 0);
    try expect(stats.triangles > 0);
    const ground = world.surfacePoint(.{ 5, 0, 5 });
    try expect(world.density(.{ 5, ground[1] + 2, 5 }) > 0);
    try expect(world.density(.{ 5, ground[1] - 2, 5 }) < 0);
}

test "three threads build the same chunks as one" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var one = try ChunkWorld.init(allocator, &graph, small, .{ .threads = 1 });
    defer one.deinit();
    var three = try ChunkWorld.init(allocator, &graph, small, .{ .threads = 3 });
    defer three.deinit();
    try one.update(.{ 0, 42, 0 });
    try one.flush();
    try three.update(.{ 0, 42, 0 });
    try three.flush();
    try expectEqual(one.digest(), three.digest());
    try expectEqual(one.stats().visible, three.stats().visible);
}

test "a pool of one, of three and of eight threads builds every chunk to the same bytes, in whatever pieces the frames ask for it" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    // Caves, scatter and edits: everything a chunk is made of.
    const spec = chunk_world.Spec{ .kind = .volume, .size = .{ 96, 48, 96 }, .seed = 11, .max_height = 8, .resolution = 8, .detail = 3, .lod_distance = 1.5 };
    const path = [_][3]f32{ .{ -40, 10, 0 }, .{ -10, 9, 12 }, .{ 25, 12, 20 }, .{ 25, 12, 20 } };
    var wanted: [path.len]u64 = undefined;
    for ([_]u32{ 1, 3, 8 }) |threads| {
        var pool = try jobs.Pool.init(allocator, std.testing.io, threads);
        defer pool.deinit();
        for ([_]?f32{ null, 0, 2 }) |budget| {
            var world = try ChunkWorld.init(allocator, &graph, spec, .{ .pool = &pool, .chunk_allocator = std.heap.page_allocator, .frame_budget_ms = budget orelse 0, .io = if (budget == null) null else std.testing.io });
            defer world.deinit();
            _ = try world.edit(.{ .center = .{ -10, 0, 12 }, .radius = 5 });
            for (path, &wanted) |camera, *number| {
                // A few frames within the budget, then the rest at once.
                for (0..3) |_| try world.update(camera);
                try world.updateNear(camera, 20);
                try world.flush();
                const digest = world.digest();
                if (threads == 1 and budget == null) number.* = digest;
                try expectEqual(number.*, digest);
            }
        }
    }
}

test "a camera that stands still costs nothing once its view is there, and one chunk asked for by name is built whoever is next" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    const camera = [3]f32{ 0, 42, 0 };
    try world.update(camera);
    // The last in the queue, which the budget would come to at the very end.
    const last = world.pending.items[world.pending.items.len - 1];
    try expect(world.chunkAt(last) == null);
    try world.ensure(&.{last});
    try expect(world.chunkAt(last) != null);
    for (world.pending.items) |key| try expect(!key.eql(last));
    try world.flush();
    const digest = world.digest();
    const walks = world.choices;
    const settlings = world.settlings;
    const builds = world.stats().chunk_builds;
    for (0..5) |_| {
        try world.update(camera);
        try world.updateNear(camera, 30);
    }
    try expectEqual(walks, world.choices);
    try expectEqual(settlings, world.settlings);
    try expectEqual(builds, world.stats().chunk_builds);
    try expectEqual(digest, world.digest());
}

test "a chunk that is held stays when no camera wants it, is dug with the rest, and goes once it is let go" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    try world.update(.{ 0, 42, 0 });
    try world.flush();
    const surface = world.surfacePoint(.{ 0, 1, 0 });
    // The finest chunk with the pole's surface in it.
    var under: ?ChunkKey = null;
    for (world.visibleChunks()) |key| {
        const box = world.chunkBox(key);
        if (key.level == 0 and chunk_world.distanceToBox(surface, box) == 0) under = key;
    }
    const key = under orelse return error.TestUnexpectedResult;
    try expect(ChunkKey.unpack(key.pack()).eql(key));
    world.hold(key, true);
    try world.update(.{ 0, -90, 0 });
    try world.flush();
    const before = world.chunkAt(key) orelse return error.TestHeldChunkWasDropped;
    const version = before.version;
    const digest = before.mesh.?.digest();
    _ = try world.edit(.{ .center = surface, .radius = 2 });
    try expect(world.chunkAt(key).?.version != version);
    try expect(world.chunkAt(key).?.mesh.?.digest() != digest);
    world.hold(key, false);
    try world.update(.{ 0, -91, 0 });
    try expect(world.chunkAt(key) == null);
}

test "a walk of the octree there was no memory for leaves the list before it, and the next one is whole" {
    var graph = try Graph.parse(allocator, hills_json);
    defer graph.deinit();
    const eyes = [2][3]f32{ .{ 0, 400, 0 }, .{ 0, 42, 0 } };
    var fresh = try ChunkWorld.init(allocator, &graph, small, .{});
    defer fresh.deinit();
    try fresh.update(eyes[1]);
    // It outlives what was made with it.
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var world = try ChunkWorld.init(failing.allocator(), &graph, small, .{ .chunk_allocator = allocator });
    defer world.deinit();
    try world.update(eyes[0]);
    const before = try allocator.dupe(ChunkKey, world.wantedChunks());
    defer allocator.free(before);
    try expect(before.len > 0 and fresh.wantedChunks().len > 40 + before.len);
    var kept: usize = 0;
    var failures: usize = 0;
    while (true) : (failures += 1) {
        errdefer std.debug.print("allocation {d} failed: {d} chunks wanted, {d} before and {d} in a new world\n", .{ failures, world.wantedChunks().len, before.len, fresh.wantedChunks().len });
        // The memory runs out one allocation later each time.
        failing.fail_index = failing.alloc_index + failures;
        failing.resize_fail_index = failing.resize_index;
        const done = if (world.update(eyes[1])) |_| true else |_| false;
        failing.fail_index = std.math.maxInt(usize);
        if (done) break;
        const list = if (world.wantedChunks().len == before.len) before else fresh.wantedChunks();
        try std.testing.expectEqualSlices(ChunkKey, list, world.wantedChunks());
        kept += @intFromBool(list.ptr == before.ptr);
    }
    try std.testing.expectEqualSlices(ChunkKey, fresh.wantedChunks(), world.wantedChunks());
    try expect(kept > 1);
}
