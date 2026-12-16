const std = @import("std");
const expect = std.testing.expect;
const surface_nets = @import("surface_nets.zig");
const sdf = @import("../generators/flat_terrain.zig");

test "extractMesh from sphere produces vertices" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSphereSdf(allocator, 16, 4.0);
    defer volume.deinit();

    var mesh = try surface_nets.extractMesh(allocator, &volume);
    defer mesh.deinit();

    // Sphere should produce a mesh with vertices and triangles
    try expect(mesh.vertices.len > 0);
    try expect(mesh.indices.len > 0);
    // Triangle count should be divisible by 3
    try expect(mesh.indices.len % 3 == 0);
}

test "extractMesh from empty volume produces no mesh" {
    const allocator = std.testing.allocator;
    // All positive = all air, no surface
    const res: u32 = 8;
    const total = @as(usize, res) * res * res;
    const distances = try allocator.alloc(f32, total);
    defer allocator.free(distances);
    @memset(distances, 1.0);

    var volume = sdf.SdfVolume{
        .distances = distances,
        .resolution = res,
        .cell_size = 1.0,
        .origin = .{ 0, 0, 0 },
        .allocator = allocator,
    };

    var mesh = try surface_nets.extractMesh(allocator, &volume);
    defer mesh.deinit();

    try expect(mesh.vertices.len == 0);
}

test "extractMesh from terrain SDF produces mesh" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSdf(allocator, .{
        .resolution = 16,
        .base_height = 0.5,
        .cave_threshold = 0.0, // No caves for simpler test
    });
    defer volume.deinit();

    var mesh = try surface_nets.extractMesh(allocator, &volume);
    defer mesh.deinit();

    try expect(mesh.vertices.len > 0);
    try expect(mesh.indices.len > 0);
    try expect(mesh.indices.len % 3 == 0);
}
