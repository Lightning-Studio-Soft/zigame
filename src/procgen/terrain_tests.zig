const std = @import("std");
const expect = std.testing.expect;
const terrain = @import("terrain.zig");

test "terrain generates correct vertex count" {
    var mesh = try terrain.generateTerrain(std.testing.allocator, .{ .resolution = 16 });
    defer mesh.deinit();
    try expect(mesh.vertexCount() == 16 * 16);
}

test "terrain generates correct index count" {
    var mesh = try terrain.generateTerrain(std.testing.allocator, .{ .resolution = 16 });
    defer mesh.deinit();
    try expect(mesh.indexCount() == 15 * 15 * 6);
}

test "terrain indices divisible by 3" {
    var mesh = try terrain.generateTerrain(std.testing.allocator, .{ .resolution = 32 });
    defer mesh.deinit();
    try expect(mesh.indexCount() % 3 == 0);
}

test "terrain normals are unit length" {
    var mesh = try terrain.generateTerrain(std.testing.allocator, .{
        .resolution = 8,
        .height_scale = 5.0,
    });
    defer mesh.deinit();
    for (mesh.vertices) |v| {
        const len = @sqrt(v.nx * v.nx + v.ny * v.ny + v.nz * v.nz);
        try expect(@abs(len - 1.0) < 0.001);
    }
}

test "every terrain triangle is wound counter-clockwise seen from above (the winding contract)" {
    // A `Terrain` component is drawn through the back-face-culled forward
    // pipeline (docs/RENDERING.md -> "Terrain and water"), so an inward
    // triangle would show the underside's shading, not a hole.
    const mesh_mod = @import("../scene/mesh/mesh.zig");
    var mesh = try terrain.generateTerrain(std.testing.allocator, .{ .resolution = 24, .height_scale = 6, .frequency = 0.2, .seed = 9 });
    defer mesh.deinit();
    const census = mesh_mod.windingCensus(&mesh);
    try std.testing.expectEqual(@as(usize, 23 * 23 * 2), census.triangles);
    try std.testing.expectEqual(@as(usize, 0), census.inward);
    try std.testing.expectEqual(@as(usize, 0), census.out_of_range);
}
