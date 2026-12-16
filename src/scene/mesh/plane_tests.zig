const std = @import("std");
const expect = std.testing.expect;
const plane_gen = @import("plane.zig").plane;

test "plane has 4 vertices" {
    var mesh = try plane_gen(std.testing.allocator, 2.0);
    defer mesh.deinit();
    try expect(mesh.vertexCount() == 4);
}

test "plane has 6 indices (2 triangles)" {
    var mesh = try plane_gen(std.testing.allocator, 2.0);
    defer mesh.deinit();
    try expect(mesh.indexCount() == 6);
}

test "plane has 2 triangles" {
    var mesh = try plane_gen(std.testing.allocator, 1.0);
    defer mesh.deinit();
    try expect(mesh.triangleCount() == 2);
}
