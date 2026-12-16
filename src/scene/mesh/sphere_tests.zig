const std = @import("std");
const expect = std.testing.expect;
const sphere_gen = @import("sphere.zig").sphere;

test "sphere vertex count matches formula" {
    var mesh = try sphere_gen(std.testing.allocator, 1.0, 16, 8);
    defer mesh.deinit();
    // (segments+1) * (rings+1) = 17 * 9 = 153
    try expect(mesh.vertexCount() == 153);
}

test "sphere index count matches formula" {
    var mesh = try sphere_gen(std.testing.allocator, 1.0, 16, 8);
    defer mesh.deinit();
    // segments * rings * 6 = 16 * 8 * 6 = 768
    try expect(mesh.indexCount() == 768);
}

test "sphere triangles divisible by 3" {
    var mesh = try sphere_gen(std.testing.allocator, 2.0, 32, 16);
    defer mesh.deinit();
    try expect(mesh.indexCount() % 3 == 0);
}

test "sphere min segments clamped" {
    var mesh = try sphere_gen(std.testing.allocator, 1.0, 1, 1);
    defer mesh.deinit();
    // Clamped to 3 segments, 2 rings: (3+1)*(2+1)=12 verts
    try expect(mesh.vertexCount() == 12);
}
