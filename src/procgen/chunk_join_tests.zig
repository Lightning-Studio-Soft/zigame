//! A `seamless` world is one surface (docs/PROCGEN.md → "Where detail levels
//! meet"): every edge of a drawn triangle is another's too, a vertex has one
//! normal wherever it is drawn, and no chunk is drawn over another — with
//! several levels in view, on the way there, and after digs across a border.
const std = @import("std");
const chunk_join = @import("chunk_join.zig");
const chunk_world = @import("chunk_world.zig");
const graph_mod = @import("graph.zig");
const edits_mod = @import("edits.zig");

const ChunkWorld = chunk_world.ChunkWorld;
const Spec = chunk_world.Spec;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Hills with cliffs and caves through them.
const hills =
    \\{"surface": "land", "caves": "caves", "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.02, "octaves": 4},
    \\  {"name": "crags", "kind": "ridged", "frequency": 0.04, "octaves": 3},
    \\  {"name": "where", "kind": "fbm", "frequency": 0.01, "octaves": 2, "seed_offset": 9},
    \\  {"name": "land", "kind": "blend", "a": "hills", "b": "crags", "mask": "where"},
    \\  {"name": "caves", "kind": "caves", "frequency": 0.05, "octaves": 3, "threshold": 0.7, "max_depth": 18, "surface_fade": 2}
    \\]}
;

const volume = Spec{ .kind = .volume, .size = .{ 220, 90, 220 }, .seed = 11, .max_height = 16, .resolution = 8, .detail = 5, .lod_distance = 1.2, .seamless = true };
const planet = Spec{ .kind = .planet, .radius = 50, .seed = 3, .max_height = 9, .resolution = 9, .detail = 5, .lod_distance = 1.1, .seamless = true };

/// A vertex is where it is and which way it looks, so that two drawn at one
/// place with two normals are two.
const Corner = [6]u32;

fn cornerOf(vertex: anytype) Corner {
    var corner: Corner = undefined;
    // -0 and 0 are one number.
    for ([6]f32{ vertex.px, vertex.py, vertex.pz, vertex.nx, vertex.ny, vertex.nz }, &corner) |value, *bits| bits.* = @bitCast(value + 0.0);
    return corner;
}

/// All that is drawn of a world, as one surface.
const Surface = struct {
    vertices: std.AutoHashMapUnmanaged(Corner, u32) = .empty,
    edges: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,
    triangles: usize = 0,

    fn deinit(self: *Surface) void {
        self.vertices.deinit(allocator);
        self.edges.deinit(allocator);
    }

    fn of(world: *const ChunkWorld) !Surface {
        var self = Surface{};
        errdefer self.deinit();
        for (world.visibleChunks()) |key| {
            const mesh = world.chunkAt(key).?.drawn() orelse continue;
            try self.add(mesh, mesh.indices);
        }
        return self;
    }

    fn add(self: *Surface, mesh: *const chunk_world.ChunkMesh, indices: []const u32) !void {
        for (0..indices.len / 3) |triangle| {
            var ids: [3]u32 = undefined;
            for (&ids, indices[triangle * 3 ..][0..3]) |*id, index| {
                const slot = try self.vertices.getOrPut(allocator, cornerOf(mesh.vertices[index]));
                if (!slot.found_existing) slot.value_ptr.* = @intCast(self.vertices.count());
                id.* = slot.value_ptr.*;
            }
            self.triangles += 1;
            for (0..3) |corner| {
                const a = ids[corner];
                const b = ids[(corner + 1) % 3];
                if (a == b) continue;
                const slot = try self.edges.getOrPut(allocator, .{ @min(a, b), @max(a, b) });
                if (!slot.found_existing) slot.value_ptr.* = 0;
                slot.value_ptr.* += 1;
            }
        }
    }

    /// Edges with nothing on their other side.
    fn open(self: *const Surface) usize {
        var count: usize = 0;
        var edges = self.edges.valueIterator();
        while (edges.next()) |uses| count += uses.* % 2;
        return count;
    }
};

fn expectOneSurface(world: *const ChunkWorld) !void {
    var surface = try Surface.of(world);
    defer surface.deinit();
    if (surface.open() == 0) return;
    std.debug.print("{d} triangles: {d} of {d} edges have nothing on their other side\n", .{ surface.triangles, surface.open(), surface.edges.count() });
    return error.TestNotOneSurface;
}

/// No chunk drawn is inside another.
fn expectNoOverlap(world: *const ChunkWorld) !void {
    for (world.visibleChunks()) |key| {
        var over = key;
        while (over.level < world.field.spec.detail) {
            over = over.parent();
            if (world.chunkAt(over)) |chunk| try expect(!chunk.visible);
        }
    }
}

fn levelsDrawn(world: *const ChunkWorld) usize {
    var count: usize = 0;
    for (world.stats().per_level) |chunks| count += @intFromBool(chunks > 0);
    return count;
}

test "chunk_join: several levels of a volume and of a planet are one surface, each vertex with one normal" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    for ([_]Spec{ volume, planet }, [_][3]f32{ .{ 12, 14, -20 }, .{ 40, 38, 10 } }) |spec, camera| {
        for ([_]bool{ true, false }) |seamless| {
            var chosen = spec;
            chosen.seamless = seamless;
            var world = try ChunkWorld.init(allocator, &graph, chosen, .{});
            defer world.deinit();
            try world.update(camera);
            try world.flush();
            try expect(levelsDrawn(&world) >= 3);
            if (seamless) {
                try expectOneSurface(&world);
                try expectNoOverlap(&world);
                try expect(world.stats().triangles > 10_000);
                continue;
            }
            // What the bands are made of: a chunk's apron, over its neighbours.
            var surface = try Surface.of(&world);
            defer surface.deinit();
            try expect(surface.open() > 100);
        }
    }
}

test "chunk_join: what a body stands on is the finest ground, one surface all over a land, whatever is drawn" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    const small_volume = Spec{ .kind = .volume, .size = .{ 70, 60, 70 }, .seed = 11, .max_height = 12, .resolution = 8, .detail = 3 };
    const small_planet = Spec{ .kind = .planet, .radius = 22, .seed = 3, .max_height = 5, .resolution = 8, .detail = 3 };
    for ([_]Spec{ small_volume, small_planet }) |spec| {
        var digests: [2]u64 = undefined;
        for ([_]bool{ false, true }, &digests) |seamless, *digest| {
            var chosen = spec;
            chosen.seamless = seamless;
            // All of it drawn as fine as there is, when it is one surface.
            chosen.lod_distance = if (seamless) 8 else 1;
            var world = try ChunkWorld.init(allocator, &graph, chosen, .{});
            defer world.deinit();
            // Across borders between chunks.
            const top = world.surfacePoint(.{ 0.1, 1, 0.1 });
            _ = try world.edit(.{ .op = .dig, .center = top, .radius = 5 });
            _ = try world.edit(.{ .op = .fill, .center = .{ top[0] + 8, top[1], top[2] }, .radius = 3 });
            try world.update(.{ 0, 60, 0 });
            try world.flush();
            var ground = Surface{};
            defer ground.deinit();
            var hasher: std.hash.Wyhash = .init(0);
            var drawn: usize = 0;
            var chunks: usize = 0;
            const along = world.finestAlong();
            for (0..along[0]) |x| for (0..along[1]) |y| for (0..along[2]) |z| {
                const key = chunk_world.ChunkKey{ .level = 0, .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) };
                var mesh = try chunk_join.solidOf(&world, key) orelse {
                    if (seamless) if (world.chunkAt(key)) |chunk| try expect(chunk.drawn() == null);
                    continue;
                };
                defer mesh.deinit();
                chunks += 1;
                try ground.add(&mesh, mesh.solid());
                hasher.update(std.mem.asBytes(&mesh.digest()));
                const chunk = world.chunkAt(key) orelse continue;
                if (!seamless or !chunk.visible) continue;
                drawn += 1;
                try expectEqual(mesh.digest(), digestOf(chunk.drawn()));
            };
            errdefer std.debug.print("{s}, seamless {}: {d} chunks, {d} of them drawn, {d} triangles, {d} open edges\n", .{ @tagName(spec.kind), seamless, chunks, drawn, ground.triangles, ground.open() });
            try expect(chunks > 60 and ground.triangles > 4000);
            try expectEqual(@as(usize, 0), ground.open());
            if (seamless) try expectEqual(chunks, drawn);
            digest.* = hasher.final();
        }
        // Drawn in one way or the other, it is the same ground.
        try expectEqual(digests[0], digests[1]);
    }
}

test "chunk_join: a place kept fine far from the camera is joined to the coarse land around it" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, volume, .{});
    defer world.deinit();
    const camera = [3]f32{ -90, 30, -90 };
    try world.update(camera);
    try world.flush();
    const before = world.digest();
    // Two hands on a hill far off, where the land is three levels coarser.
    const place = world.surfacePoint(.{ 60, 0, 55 });
    const boxes = [_]edits_mod.Box{ around(place, 0.5), around(.{ place[0] + 0.6, place[1] + 0.4, place[2] }, 0.5) };
    try expect(try world.keepFine(&boxes));
    try world.update(camera);
    try world.flush();
    var coarsest: u8 = 0;
    for (world.wantedChunks()) |key| {
        const from = chunk_world.distanceToBox(place, world.chunkBox(key));
        if (from < 0.5) try expectEqual(@as(u8, 0), key.level);
        if (from < world.chunkSize(0) * 1.5) coarsest = @max(coarsest, key.level);
    }
    try expect(coarsest >= 2);
    try expectOneSurface(&world);
    try expectNoOverlap(&world);
    // Named again, the other way round and moved a hair: the same land, and no walk.
    const fine = world.digest();
    const walks = world.choices;
    try expect(!try world.keepFine(&.{ around(.{ boxes[1].min[0] + 0.5, boxes[1].min[1] + 0.501, boxes[1].min[2] + 0.5 }, 0.5), boxes[0], boxes[1] }));
    try world.update(camera);
    try expectEqual(walks, world.choices);
    // Let go, it is as it was.
    try expect(try world.keepFine(&.{}));
    try world.update(camera);
    try world.flush();
    try expect(fine != before);
    try expectEqual(before, world.digest());
    // Off the world, or nowhere at all: nothing.
    try expect(!try world.keepFine(&.{ around(.{ 900, 0, 0 }, 1), around(.{ std.math.nan(f32), 0, 0 }, 1) }));
    try world.update(camera);
    try world.flush();
    try expectEqual(before, world.digest());
}

fn around(place: [3]f32, reach: f32) edits_mod.Box {
    return .{ .min = .{ place[0] - reach, place[1] - reach, place[2] - reach }, .max = .{ place[0] + reach, place[1] + reach, place[2] + reach } };
}

test "chunk_join: on the way there it is one surface too, once the land is there" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    // No clock: a chunk an update.
    var world = try ChunkWorld.init(allocator, &graph, volume, .{});
    defer world.deinit();
    try world.update(.{ -90, 20, -80 });
    try world.flush();
    var levels: usize = 0;
    var pending: usize = 0;
    for (0..60) |step| {
        // Faster than the chunks come.
        const along: f32 = @floatFromInt(step);
        try world.update(.{ -90 + along * 2.5, 20, -80 + along * 1.5 });
        try expectNoOverlap(&world);
        levels = @max(levels, levelsDrawn(&world));
        pending = @max(pending, world.stats().pending);
        if (step % 4 == 0) try expectOneSurface(&world);
    }
    try expect(levels >= 4 and pending > 20);
    try world.flush();
    try expectOneSurface(&world);
    // Everything wanted is drawn, and nothing else.
    try std.testing.expectEqualSlices(chunk_world.ChunkKey, world.wantedChunks(), world.visibleChunks());
}

/// Every chunk drawn is joined to the others that are, and to nothing else.
fn expectJoinedAsDrawn(world: *const ChunkWorld) !void {
    const cover = world.seams.drawn(world);
    for (world.visibleChunks()) |key| {
        const chunk = world.chunkAt(key).?;
        try expect(chunk.visible);
        try expectEqual(cover.placeOf(chunk).signature, chunk.joined_as);
    }
}

fn digestOf(mesh: ?*const chunk_world.ChunkMesh) u64 {
    return if (mesh) |drawn| drawn.digest() else 0;
}

/// Every chunk drawn is what a join of it makes now: none was passed over that
/// something near it changed for.
fn expectNothingMissed(world: *const ChunkWorld) !void {
    const cover = world.seams.drawn(world);
    for (world.visibleChunks()) |key| {
        const chunk = world.chunkAt(key).?;
        const place = cover.placeOf(chunk);
        var fresh = try chunk_join.join(cover, chunk, &place.around);
        defer if (fresh) |*mesh| mesh.deinit();
        try expectEqual(digestOf(if (fresh) |*mesh| mesh else null), digestOf(chunk.drawn()));
    }
}

/// Nothing is cached that is neither wanted nor drawn.
fn expectNothingLeftOver(world: *const ChunkWorld) !void {
    var chunks = world.chunks.valueIterator();
    while (chunks.next()) |chunk| try expect(chunk.visible or world.wants(chunk.key));
}

test "chunk_join: a view is joined over the frames it takes, and until then the one before is drawn, whole" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    // A clock, and no time at all: a frame does the least it can.
    var world = try ChunkWorld.init(allocator, &graph, volume, .{ .io = std.testing.io, .frame_budget_ms = 0 });
    defer world.deinit();
    try world.update(.{ -90, 20, -80 });
    try world.flush();
    const there = [3]f32{ 30, 22, 10 };
    var most: u64 = 0;
    var views: usize = 0;
    var frames: usize = 0;
    var cached: usize = 0;
    while (true) : (frames += 1) {
        try expect(frames < 5000);
        const joins = world.seams.joins;
        const before = world.settlings;
        try world.update(there);
        most = @max(most, world.seams.joins - joins);
        cached = @max(cached, world.stats().cached);
        if (world.settlings != before) {
            views += 1;
            if (views % 12 == 1) try expectOneSurface(&world);
            try expectNoOverlap(&world);
            try expectNothingLeftOver(&world);
        } else if (frames % 32 == 0) try expectJoinedAsDrawn(&world);
        if (world.stats().pending == 0) break;
    }
    try expectOneSurface(&world);
    // One for the view that is on its way and one for the next.
    if (most > 2) {
        std.debug.print("a frame made {d} joins, in {d} frames that showed {d} views\n", .{ most, frames, views });
        return error.TestExpectedLess;
    }
    try expect(views >= 3 and frames > 100);
    // It is the view of a world that had all the time it wanted.
    var other = try ChunkWorld.init(allocator, &graph, volume, .{});
    defer other.deinit();
    try other.update(there);
    try other.flush();
    try std.testing.expectEqualSlices(chunk_world.ChunkKey, other.visibleChunks(), world.visibleChunks());
    for (other.visibleChunks()) |key| {
        const one = if (world.chunkAt(key).?.drawn()) |mesh| mesh.digest() else 0;
        const wanted = if (other.chunkAt(key).?.drawn()) |mesh| mesh.digest() else 0;
        try expectEqual(wanted, one);
    }
    try expect(cached < 4 * world.wantedChunks().len);
}

test "chunk_join: what is dug while a view is on its way is there at once, and what is dropped takes it along" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    var small = volume;
    small.size = .{ 110, 60, 110 };
    small.detail = 4;
    var world = try ChunkWorld.init(allocator, &graph, small, .{ .io = std.testing.io, .frame_budget_ms = 0 });
    defer world.deinit();
    const there = [3]f32{ 12, 14, -20 };
    const ground = world.surfacePoint(.{ 12, 0, -20 });
    for (0..4) |way| {
        try world.update(.{ -45, 20, -40 });
        try world.flush();
        // Some of the way there, with a view half joined.
        var frames: usize = 0;
        while (frames < 24 or !world.seams.coming) : (frames += 1) {
            try expect(world.stats().pending > 0 or frames == 0);
            try world.update(there);
        }
        switch (way) {
            0 => {
                _ = try world.edit(.{ .op = .dig, .center = ground, .radius = 3 });
                try expect(world.density(ground) > 0);
            },
            1 => _ = try world.truncateEdits(0),
            2 => _ = try world.regenerate(ground, 30),
            else => {
                try world.resetEdits(null);
                try expectEqual(@as(usize, 0), world.visibleChunks().len);
                try world.update(there);
            },
        }
        // What was dropped is missing until it is built again.
        try expectEqual(way < 2, world.whole);
        if (world.whole) try expectOneSurface(&world);
        try expectNoOverlap(&world);
        try expectJoinedAsDrawn(&world);
        frames = 0;
        while (world.stats().pending > 0) : (frames += 1) {
            try expect(frames < 5000);
            try world.update(there);
        }
        try expectOneSurface(&world);
        try expectNothingLeftOver(&world);
        try std.testing.expectEqualSlices(chunk_world.ChunkKey, world.wantedChunks(), world.visibleChunks());
    }
}

test "chunk_join: digs, fills and smooths across a border between levels leave one surface, in the sky and in the deep too" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, volume, .{});
    defer world.deinit();
    const camera = [3]f32{ 12, 14, -20 };
    try world.update(camera);
    try world.flush();
    var meetings: usize = 0;
    // Where a finest chunk has a coarser one across its +x face.
    for (world.wantedChunks()) |key| {
        if (key.level != 0 or meetings == 3) continue;
        const beside = chunk_world.ChunkKey{ .level = 0, .x = key.x + 1, .y = key.y, .z = key.z };
        const chunk = world.chunkAt(key).?;
        if (chunk.mesh == null or !world.wants(beside.parent())) continue;
        meetings += 1;
        const box = world.chunkBox(key);
        const at = [3]f32{ box.max[0], (box.min[1] + box.max[1]) * 0.5, (box.min[2] + box.max[2]) * 0.5 };
        const ground = world.surfacePoint(at);
        _ = try world.edit(.{ .op = .dig, .center = ground, .radius = 5 });
        try expectOneSurface(&world);
        _ = try world.edit(.{ .op = .fill, .shape = .box, .center = .{ ground[0] + 2, ground[1] + 3, ground[2] + 6 }, .half_extents = .{ 4, 2, 3 } });
        try expectOneSurface(&world);
        _ = try world.edit(.{ .op = .smooth, .center = .{ ground[0], ground[1] + 1, ground[2] + 4 }, .radius = 7 });
        try expectOneSurface(&world);
    }
    try expectEqual(@as(usize, 3), meetings);
    // Past the highest peak and below the deepest cave no chunk was wanted.
    const before = world.wantedChunks().len;
    _ = try world.edit(.{ .op = .fill, .center = .{ 40, 38, 10 }, .radius = 4 });
    _ = try world.edit(.{ .op = .dig, .center = .{ -30, -40, 30 }, .radius = 3 });
    try expect(world.wantedChunks().len > before);
    try expectOneSurface(&world);
    try expect(world.density(.{ 40, 38, 10 }) < 0 and world.density(.{ -30, -40, 30 }) > 0);
    var highest: f32 = -1000;
    for (world.visibleChunks()) |key| if (world.chunkAt(key).?.drawn()) |mesh| {
        highest = @max(highest, mesh.max[1]);
    };
    try std.testing.expectApproxEqAbs(@as(f32, 42), highest, 0.6);
    // The same log in a fresh world is the same surface.
    var again = try ChunkWorld.init(allocator, &graph, volume, .{ .threads = 3 });
    defer again.deinit();
    for (world.edits.slice()) |edit| try again.edits.append(edit);
    try again.update(camera);
    try again.flush();
    try expectEqual(world.digest(), again.digest());
    try expectEqual(world.stats().triangles, again.stats().triangles);
}

test "chunk_join: chunks as wide as you like are one surface, also beside cells that do not end where they do" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const Land = struct { radius: f32, seed: i32, height: f32, resolution: u32, lod_distance: f32, camera: [3]f32 };
    for ([_]Land{
        .{ .radius = 40, .seed = 26, .height = 19, .resolution = 10, .lod_distance = 0.5, .camera = .{ 39, 15, 17 } },
        .{ .radius = 39, .seed = 95, .height = 12, .resolution = 10, .lod_distance = 1, .camera = .{ -31, -11, 27 } },
        .{ .radius = 49, .seed = 39, .height = 19, .resolution = 14, .lod_distance = 1, .camera = .{ -11, -29, 39 } },
    }) |land| {
        var world = try ChunkWorld.init(allocator, &graph, .{ .kind = .planet, .radius = land.radius, .seed = land.seed, .max_height = land.height, .resolution = land.resolution, .detail = 4, .lod_distance = land.lod_distance, .seamless = true }, .{});
        defer world.deinit();
        try world.update(land.camera);
        try world.flush();
        try expectOneSurface(&world);
    }
}

test "chunk_join: a chunk is joined again for a side that only its border brings the ground to" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const Step = struct { radius: f32, seed: i32, height: f32, from: [3]f32, to: [3]f32 };
    // Each step changes a coarse chunk beside one whose own corners say the ground
    // is not near it. Between the corners of another coarse one it is.
    for ([_]Step{
        .{ .radius = 42, .seed = 18, .height = 13, .from = .{ 34, 25, -16 }, .to = .{ 39, 26, -17 } },
        .{ .radius = 53, .seed = 59, .height = 14, .from = .{ 46, 31, -15 }, .to = .{ 48, 31, -17 } },
    }) |step| {
        var world = try ChunkWorld.init(allocator, &graph, .{ .kind = .planet, .radius = step.radius, .seed = step.seed, .max_height = step.height, .resolution = 8, .detail = 4, .lod_distance = 0.75, .seamless = true }, .{});
        defer world.deinit();
        for ([_][3]f32{ step.from, step.to }) |camera| {
            try world.update(camera);
            try world.flush();
            try expectOneSurface(&world);
            try expectNothingMissed(&world);
        }
    }
}

test "chunk_join: under a camera that travels a chunk is joined again when what it touches is other land, and seldom for less" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    const Seen = struct { version: u32, drawn: u32, digest: u64 };
    var alike: usize = 0;
    var others: usize = 0;
    for ([_]Spec{ volume, planet }, [_][3]f32{ .{ -70, 16, -60 }, .{ 40, 38, 10 } }, [_][3]f32{ .{ 5, 0, 3.5 }, .{ -3, 0.5, 4 } }) |spec, from, stride| {
        // As many cells a chunk as a scene has.
        var wide = spec;
        wide.resolution *= 2;
        wide.detail -= 1;
        var world = try ChunkWorld.init(allocator, &graph, wide, .{});
        defer world.deinit();
        var seen: std.AutoHashMapUnmanaged(u64, Seen) = .empty;
        defer seen.deinit(allocator);
        for (0..10) |step| {
            const along: f32 = @floatFromInt(step);
            try world.update(.{ from[0] + along * stride[0], from[1] + along * stride[1], from[2] + along * stride[2] });
            try world.flush();
            if (step == 9) try expectNothingMissed(&world);
            for (world.visibleChunks()) |key| {
                const chunk = world.chunkAt(key).?;
                const now = Seen{ .version = chunk.version, .drawn = chunk.drawnVersion(), .digest = digestOf(chunk.drawn()) };
                const slot = try seen.getOrPut(allocator, key.pack());
                if (slot.found_existing and slot.value_ptr.version == now.version and slot.value_ptr.drawn != now.drawn) {
                    if (slot.value_ptr.digest == now.digest) alike += 1 else others += 1;
                }
                slot.value_ptr.* = now;
            }
        }
    }
    if (others < 200 or alike * 3 > others) {
        std.debug.print("joined again: {d} into what they were, {d} into something else\n", .{ alike, others });
        return error.TestUnexpectedResult;
    }
}

test "chunk_join: a chunk is joined again only when what is around it changed" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, volume, .{});
    defer world.deinit();
    try world.update(.{ 12, 14, -20 });
    try world.flush();
    var before: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer before.deinit(allocator);
    for (world.visibleChunks()) |key| try before.put(allocator, key.pack(), world.chunkAt(key).?.drawnVersion());
    try world.update(.{ 12.01, 14, -20 });
    for (world.visibleChunks()) |key| try expectEqual(before.get(key.pack()).?, world.chunkAt(key).?.drawnVersion());
    const ground = world.surfacePoint(.{ 12, 0, -20 });
    const dug = try world.edit(.{ .op = .dig, .center = ground, .radius = 1 });
    var again: usize = 0;
    for (world.visibleChunks()) |key| again += @intFromBool(before.get(key.pack()).? != world.chunkAt(key).?.drawnVersion());
    try expect(again > 0 and again <= dug.chunks);
}
