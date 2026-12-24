//! Flat ground in few triangles (docs/PROCGEN.md → "Collision"): a level floor is few of
//! them, a chunk ends as it did, nothing is further from where it was than a few
//! millimetres, and a land of wide cells is as it was.
const std = @import("std");
const chunk_thin = @import("chunk_thin.zig");
const chunk_join = @import("chunk_join.zig");
const chunk_world = @import("chunk_world.zig");
const graph_mod = @import("graph.zig");
const steady_memory = @import("../util/steady_memory.zig");

const ChunkWorld = chunk_world.ChunkWorld;
const ChunkKey = chunk_world.ChunkKey;
const ChunkMesh = chunk_world.ChunkMesh;
const Spec = chunk_world.Spec;
const Vector = @Vector(3, f32);
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const level =
    \\{"surface": "floor", "nodes": [{"name": "floor", "kind": "constant", "value": 0}]}
;

const hills =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.15, "octaves": 3}]}
;

/// Cells of 6.6 cm, sixteen a chunk: a cave's.
const small = Spec{ .kind = .volume, .size = .{ 4, 4, 4 }, .seed = 11, .max_height = 0.8, .resolution = 16, .detail = 2 };

/// A room with its floor two metres under level ground.
const room = Spec{ .kind = .volume, .size = .{ 8, 8, 8 }, .seed = 1, .max_height = 1, .resolution = 16, .detail = 3 };

fn digRoom(world: *ChunkWorld) !ChunkKey {
    _ = try world.edit(.{ .op = .dig, .shape = .box, .center = .{ 0, -1.4, 0 }, .half_extents = .{ 1.6, 0.6, 1.6 } });
    // The chunk with the middle of the floor.
    var at: [3]u16 = undefined;
    for (&at, [3]f32{ 0.3, -2, 0.3 }, world.root_min) |*index, place, low| index.* = @intFromFloat(@floor((place - low) / world.chunkSize(0)));
    return .{ .level = 0, .x = at[0], .y = at[1], .z = at[2] };
}

/// The edges of a mesh that have a triangle on one side only, in order.
fn edgesOf(mesh: *const ChunkMesh) !std.ArrayList([2]u32) {
    var uses: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
    defer uses.deinit(allocator);
    const indices = mesh.surface();
    for (indices, 0..) |from, corner| {
        const to = indices[if (corner % 3 == 2) corner - 2 else corner + 1];
        const slot = try uses.getOrPut(allocator, .{ @min(from, to), @max(from, to) });
        slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
    }
    var open: std.ArrayList([2]u32) = .empty;
    errdefer open.deinit(allocator);
    var each = uses.iterator();
    while (each.next()) |entry| if (entry.value_ptr.* % 2 == 1) try open.append(allocator, entry.key_ptr.*);
    std.mem.sort([2]u32, open.items, {}, struct {
        fn lessThan(_: void, one: [2]u32, other: [2]u32) bool {
            return if (one[0] != other[0]) one[0] < other[0] else one[1] < other[1];
        }
    }.lessThan);
    return open;
}

/// No vertex is moved, so the same numbers are the same edges.
fn expectSameEdges(whole: *const ChunkMesh, solid: *const ChunkMesh) !void {
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(whole.vertices), std.mem.sliceAsBytes(solid.vertices));
    var were = try edgesOf(whole);
    defer were.deinit(allocator);
    var are = try edgesOf(solid);
    defer are.deinit(allocator);
    try std.testing.expectEqualSlices([2]u32, were.items, are.items);
}

fn dot(left: Vector, right: Vector) f32 {
    return @reduce(.Add, left * right);
}

fn cross(left: Vector, right: Vector) Vector {
    return .{ left[1] * right[2] - left[2] * right[1], left[2] * right[0] - left[0] * right[2], left[0] * right[1] - left[1] * right[0] };
}

/// The triangles of a mesh, to measure to.
const Faces = struct {
    list: std.ArrayList(Face) = .empty,

    const Face = struct {
        corners: [3]Vector,
        low: Vector,
        high: Vector,
        facing: Vector,

        fn distance(self: *const Face, point: Vector) f32 {
            var over = dot(self.facing, self.facing) > 0;
            var nearest = std.math.inf(f32);
            for (self.corners, 0..) |from, side| {
                const edge = self.corners[(side + 1) % 3] - from;
                const way = point - from;
                if (dot(cross(edge, way), self.facing) < 0) over = false;
                const share = std.math.clamp(dot(way, edge) / dot(edge, edge), 0, 1);
                const off = way - edge * @as(Vector, @splat(share));
                nearest = @min(nearest, dot(off, off));
            }
            if (over) return @abs(dot(point - self.corners[0], self.facing)) / @sqrt(dot(self.facing, self.facing));
            return @sqrt(nearest);
        }
    };

    fn of(mesh: *const ChunkMesh) !Faces {
        var self = Faces{};
        errdefer self.deinit();
        const indices = mesh.surface();
        for (0..indices.len / 3) |triangle| {
            var face: Face = undefined;
            for (&face.corners, indices[triangle * 3 ..][0..3]) |*corner, index| {
                const vertex = mesh.vertices[index];
                corner.* = .{ vertex.px, vertex.py, vertex.pz };
            }
            face.low = @min(face.corners[0], face.corners[1], face.corners[2]);
            face.high = @max(face.corners[0], face.corners[1], face.corners[2]);
            face.facing = cross(face.corners[1] - face.corners[0], face.corners[2] - face.corners[0]);
            try self.list.append(allocator, face);
        }
        return self;
    }

    fn deinit(self: *Faces) void {
        self.list.deinit(allocator);
    }

    fn distance(self: *const Faces, point: Vector) f32 {
        var nearest = std.math.inf(f32);
        for (self.list.items) |*face| {
            if (@reduce(.Max, @max(face.low - point, point - face.high)) >= nearest) continue;
            nearest = @min(nearest, face.distance(point));
        }
        return nearest;
    }

    fn area(self: *const Faces) f32 {
        var sum: f32 = 0;
        for (self.list.items) |*face| sum += @sqrt(dot(face.facing, face.facing)) / 2;
        return sum;
    }
};

test "chunk_thin: a level metre of a cave's floor is few triangles, and ends as it did" {
    var graph = try graph_mod.Graph.parse(allocator, level);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, room, .{});
    defer world.deinit();
    const key = try digRoom(&world);
    var whole = try chunk_join.wholeOf(&world, key) orelse return error.TestUnexpectedResult;
    defer whole.deinit();
    var solid = try chunk_join.solidOf(&world, key) orelse return error.TestUnexpectedResult;
    defer solid.deinit();
    errdefer std.debug.print("{d} triangles, {d} of them solid\n", .{ whole.triangleCount(), solid.triangleCount() });
    try expectEqual(@as(usize, 512), whole.triangleCount());
    try expect(solid.triangleCount() < 100);
    try expectSameEdges(&whole, &solid);
    // All of the floor, none of it twice, and none turned over.
    var were = try Faces.of(&whole);
    defer were.deinit();
    var are = try Faces.of(&solid);
    defer are.deinit();
    try std.testing.expectApproxEqAbs(were.area(), are.area(), 1e-4);
    for (are.list.items) |*face| {
        try expect(face.facing[1] > 0);
        for (face.corners) |corner| try std.testing.expectApproxEqAbs(@as(f32, -2), corner[1], 1e-4);
    }
}

test "chunk_thin: a land of small cells is one surface still, within millimetres of where it was" {
    var graph = try graph_mod.Graph.parse(allocator, hills);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, small, .{});
    defer world.deinit();
    // A pit, a room with its corners and a heap, over the borders between chunks.
    _ = try world.edit(.{ .op = .dig, .center = world.surfacePoint(.{ 0.3, 1, 0.2 }), .radius = 0.9 });
    _ = try world.edit(.{ .op = .dig, .shape = .box, .center = .{ -0.9, -1, -0.7 }, .half_extents = .{ 0.7, 0.4, 0.6 } });
    _ = try world.edit(.{ .op = .fill, .center = world.surfacePoint(.{ 1.2, 1, 1.1 }), .radius = 0.5 });
    const tolerance = chunk_thin.toleranceOf(world.cellSize(0)).?;
    // Each place once, whatever chunk it is from.
    var places: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    defer places.deinit(allocator);
    var edges: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
    defer edges.deinit(allocator);
    var before: usize = 0;
    var after: usize = 0;
    // The most a vertex that went is off the ground, and the ground off where it was.
    var off: f32 = 0;
    var away: f32 = 0;
    const along = world.finestAlong();
    for (0..along[0]) |x| for (0..along[1]) |y| for (0..along[2]) |z| {
        const key = ChunkKey{ .level = 0, .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) };
        var whole = try chunk_join.wholeOf(&world, key) orelse continue;
        defer whole.deinit();
        var solid = try chunk_join.solidOf(&world, key) orelse return error.TestUnexpectedResult;
        defer solid.deinit();
        try expectSameEdges(&whole, &solid);
        before += whole.triangleCount();
        after += solid.triangleCount();
        var were = try Faces.of(&whole);
        defer were.deinit();
        var are = try Faces.of(&solid);
        defer are.deinit();
        for (whole.surface()) |index| {
            const vertex = whole.vertices[index];
            off = @max(off, are.distance(.{ vertex.px, vertex.py, vertex.pz }));
        }
        for (are.list.items) |*face| {
            const half: Vector = @splat(0.5);
            const third: Vector = @splat(1.0 / 3.0);
            for ([_]Vector{
                (face.corners[0] + face.corners[1]) * half,
                (face.corners[1] + face.corners[2]) * half,
                (face.corners[2] + face.corners[0]) * half,
                (face.corners[0] + face.corners[1] + face.corners[2]) * third,
            }) |point| away = @max(away, were.distance(point));
        }
        const indices = solid.surface();
        for (0..indices.len / 3) |triangle| {
            var ids: [3]u32 = undefined;
            for (&ids, indices[triangle * 3 ..][0..3]) |*id, index| {
                const vertex = solid.vertices[index];
                var place: [3]u32 = undefined;
                // -0 and 0 are one number.
                for (&place, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*bits, value| bits.* = @bitCast(value + 0.0);
                const slot = try places.getOrPut(allocator, place);
                if (!slot.found_existing) slot.value_ptr.* = places.count();
                id.* = slot.value_ptr.*;
            }
            for (ids, 0..) |from, side| {
                const to = ids[(side + 1) % 3];
                const slot = try edges.getOrPut(allocator, .{ @min(from, to), @max(from, to) });
                slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
            }
        }
    };
    var open: usize = 0;
    var uses = edges.valueIterator();
    while (uses.next()) |count| open += count.* % 2;
    errdefer std.debug.print("{d} triangles, {d} of them solid, {d} open edges; what went is {d:.5} m off at most, what is there {d:.5} m, and {d:.5} m is allowed\n", .{ before, after, open, off, away, tolerance });
    try expectEqual(@as(usize, 0), open);
    try expect(off <= tolerance + 1e-5);
    // Only the vertices that went are measured: between two of them the old ground bends
    // another way than the new, and there it may be off a little more.
    try expect(away <= 2 * tolerance);
    try expect(before > 10_000 and after * 2 < before);
}

test "chunk_thin: a land of wide cells is as it was" {
    var graph = try graph_mod.Graph.parse(allocator, level);
    defer graph.deinit();
    // Of 27 cm.
    var wide = room;
    wide.resolution = 8;
    wide.detail = 2;
    var world = try ChunkWorld.init(allocator, &graph, wide, .{});
    defer world.deinit();
    try expectEqual(@as(?f32, null), chunk_thin.toleranceOf(world.cellSize(0)));
    const key = try digRoom(&world);
    var whole = try chunk_join.wholeOf(&world, key) orelse return error.TestUnexpectedResult;
    defer whole.deinit();
    var solid = try chunk_join.solidOf(&world, key) orelse return error.TestUnexpectedResult;
    defer solid.deinit();
    try expect(whole.triangleCount() > 50);
    try expectEqual(whole.digest(), solid.digest());
}

test "chunk_thin: a floor there is no memory to thin is as it was, and thin the next time" {
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
    var graph = try graph_mod.Graph.parse(allocator, level);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, room, .{});
    defer world.deinit();
    const key = try digRoom(&world);
    world.options.chunk_allocator = failing.allocator();
    var mesh = try chunk_join.wholeOf(&world, key) orelse return error.TestUnexpectedResult;
    defer mesh.deinit();
    const before = mesh.digest();
    var failures: usize = 0;
    while (true) : (failures += 1) {
        failing.fail_index = failing.alloc_index + failures;
        chunk_thin.thin(&mesh, world.cellSize(0)) catch |err| {
            try expectEqual(error.OutOfMemory, err);
            try expectEqual(before, mesh.digest());
            continue;
        };
        break;
    }
    try expect(failures > 1);
    try expect(mesh.triangleCount() < 100);
}
