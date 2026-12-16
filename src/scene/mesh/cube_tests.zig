const std = @import("std");
const expect = std.testing.expect;
const cube = @import("cube.zig").cube;

test "cube has 24 vertices (4 per face * 6 faces)" {
    var mesh = try cube(std.testing.allocator);
    defer mesh.deinit();
    try expect(mesh.vertexCount() == 24);
}

test "cube has 36 indices (6 per face * 6 faces)" {
    var mesh = try cube(std.testing.allocator);
    defer mesh.deinit();
    try expect(mesh.indexCount() == 36);
}

test "cube has 12 triangles" {
    var mesh = try cube(std.testing.allocator);
    defer mesh.deinit();
    try expect(mesh.triangleCount() == 12);
}
