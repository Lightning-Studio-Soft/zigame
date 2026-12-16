const std = @import("std");
const expect = std.testing.expect;
const torus_gen = @import("torus.zig").torus;

test "torus vertex count matches formula" {
    var mesh = try torus_gen(std.testing.allocator, 1.0, 0.3, 16, 8);
    defer mesh.deinit();
    // (major+1) * (minor+1) = 17 * 9 = 153
    try expect(mesh.vertexCount() == 153);
}

test "torus index count matches formula" {
    var mesh = try torus_gen(std.testing.allocator, 1.0, 0.3, 16, 8);
    defer mesh.deinit();
    // major * minor * 6 = 16 * 8 * 6 = 768
    try expect(mesh.indexCount() == 768);
}

test "torus triangles divisible by 3" {
    var mesh = try torus_gen(std.testing.allocator, 2.0, 0.5, 32, 16);
    defer mesh.deinit();
    try expect(mesh.indexCount() % 3 == 0);
}
