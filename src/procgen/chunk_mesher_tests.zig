//! One chunk sampled and meshed: a sphere comes out closed and wound outward,
//! neighbours agree across their shared face, no surface is no mesh, and the
//! same grid is the same bytes (docs/PROCGEN.md → "Chunks and meshing").
const std = @import("std");
const mesher = @import("chunk_mesher.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// An analytic sphere: the mesher's reference shape.
const Sphere = struct {
    center: [3]f32,
    radius: f32,

    pub fn density(self: Sphere, p: [3]f32) f32 {
        const dx = p[0] - self.center[0];
        const dy = p[1] - self.center[1];
        const dz = p[2] - self.center[2];
        return @sqrt(dx * dx + dy * dy + dz * dz) - self.radius;
    }
};

fn asMesh(chunk: *const mesher.ChunkMesh) mesh_mod.Mesh {
    return .{ .vertices = chunk.vertices, .indices = chunk.indices, .allocator = allocator };
}

test "a sphere inside one chunk meshes closed, outward and on its surface" {
    const sphere = Sphere{ .center = .{ 8, 8, 8 }, .radius = 5 };
    var grid = try mesher.sampleGridWith(allocator, sphere, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1, 16);
    defer grid.deinit();
    try expectEqual(@as(u32, 19), grid.n);
    try expect(grid.hasSurface());
    var chunk = (try mesher.extract(allocator, &grid, null)) orelse return error.TestUnexpectedResult;
    defer chunk.deinit();
    try expect(chunk.triangleCount() > 200);
    try expectEqual(@as(usize, 1), chunk.parts.len);
    try expectEqual(@as(u32, 0), chunk.parts[0].first);
    try expectEqual(@as(usize, chunk.indices.len), chunk.parts[0].count);
    for (chunk.vertices, chunk.biomes) |vertex, biome| {
        try expectEqual(@as(u8, 0), biome);
        // Within a cell of the true surface.
        try expect(@abs(sphere.density(.{ vertex.px, vertex.py, vertex.pz })) < 1);
        // The normal points out of the sphere.
        const outward = (vertex.px - 8) * vertex.nx + (vertex.py - 8) * vertex.ny + (vertex.pz - 8) * vertex.nz;
        try expect(outward > 0);
    }
    const census = mesh_mod.windingCensus(&asMesh(&chunk));
    try expectEqual(@as(usize, 0), census.inward);
    try expectEqual(@as(usize, 0), census.out_of_range);
    try expect(census.outward() > 0);
    try expect(chunk.min[0] > 2 and chunk.max[0] < 14);
    // Closed: every edge is shared by exactly two triangles.
    try expectClosed(&chunk);
}

fn expectClosed(chunk: *const mesher.ChunkMesh) !void {
    var edges = std.AutoHashMap(u64, u32).init(allocator);
    defer edges.deinit();
    var corner: usize = 0;
    while (corner + 2 < chunk.indices.len) : (corner += 3) {
        const tri = chunk.indices[corner..][0..3];
        for (0..3) |side| {
            const a = tri[side];
            const b = tri[(side + 1) % 3];
            const key = (@as(u64, @min(a, b)) << 32) | @as(u64, @max(a, b));
            const slot = try edges.getOrPutValue(key, 0);
            slot.value_ptr.* += 1;
        }
    }
    var iterator = edges.valueIterator();
    while (iterator.next()) |count| try expectEqual(@as(u32, 2), count.*);
}

test "two neighbouring chunks agree across their shared face, bit for bit" {
    const sphere = Sphere{ .center = .{ 8.3, 4.1, 4.7 }, .radius = 3.3 };
    var left = try mesher.sampleGridWith(allocator, sphere, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1, 8);
    defer left.deinit();
    var right = try mesher.sampleGridWith(allocator, sphere, .{ 0, 0, 0 }, .{ 8, 0, 0 }, 1, 8);
    defer right.deinit();
    var left_mesh = (try mesher.extract(allocator, &left, null)) orelse return error.TestUnexpectedResult;
    defer left_mesh.deinit();
    var right_mesh = (try mesher.extract(allocator, &right, null)) orelse return error.TestUnexpectedResult;
    defer right_mesh.deinit();
    // Every left vertex within a cell of the face has a twin on the right.
    var matched: u32 = 0;
    for (left_mesh.vertices) |vertex| {
        if (vertex.px < 7 or vertex.px > 9) continue;
        var found = false;
        for (right_mesh.vertices) |other| {
            if (other.px == vertex.px and other.py == vertex.py and other.pz == vertex.pz) {
                found = true;
                break;
            }
        }
        try expect(found);
        matched += 1;
    }
    try expect(matched > 4);
}

test "a grid with no crossing is no mesh, and the same grid is the same digest" {
    const far = Sphere{ .center = .{ 100, 100, 100 }, .radius = 1 };
    var empty = try mesher.sampleGridWith(allocator, far, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1, 8);
    defer empty.deinit();
    try expect(!empty.hasSurface());
    try expect((try mesher.extract(allocator, &empty, null)) == null);

    const sphere = Sphere{ .center = .{ 4, 4, 4 }, .radius = 2.5 };
    var grid = try mesher.sampleGridWith(allocator, sphere, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1, 8);
    defer grid.deinit();
    var first = (try mesher.extract(allocator, &grid, null)) orelse return error.TestUnexpectedResult;
    defer first.deinit();
    var second = (try mesher.extract(allocator, &grid, null)) orelse return error.TestUnexpectedResult;
    defer second.deinit();
    try expectEqual(first.digest(), second.digest());
    try expectEqual(first.vertices.len, second.vertices.len);
}

test "a planet chunk from the field carries biomes and one part per material" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const field = field_mod.Field.init(&graph, .{ .kind = .planet, .radius = 60, .max_height = 6, .seed = 7 });
    // A chunk on the surface at the north pole.
    var grid = try mesher.sampleGrid(allocator, &field, &.{}, .{ 0, 0, 0 }, .{ -8, 52, -8 }, 1, 16);
    defer grid.deinit();
    var chunk = (try mesher.extract(allocator, &grid, &field)) orelse return error.TestUnexpectedResult;
    defer chunk.deinit();
    try expect(chunk.parts.len >= 1);
    var covered: usize = 0;
    var last_end: u32 = 0;
    for (chunk.parts) |part| {
        try expectEqual(last_end, part.first);
        try expect(part.material < graph.material_count);
        last_end = part.first + part.count;
        covered += part.count;
    }
    try expectEqual(chunk.indices.len, covered);
    for (chunk.biomes) |biome| try expect(biome < graph.material_count);
    const census = mesh_mod.windingCensus(&asMesh(&chunk));
    try expectEqual(@as(usize, 0), census.inward);
}
