const std = @import("std");
const expect = std.testing.expect;
const cone_gen = @import("cone.zig").cone;

test "cone vertex count" {
    var mesh = try cone_gen(std.testing.allocator, 1.0, 2.0, 16);
    defer mesh.deinit();
    // side: 16*3=48, bottom: 16*3=48 = 96
    try expect(mesh.vertexCount() == 96);
}

test "cone triangles divisible by 3" {
    var mesh = try cone_gen(std.testing.allocator, 0.5, 1.0, 8);
    defer mesh.deinit();
    try expect(mesh.indexCount() % 3 == 0);
}

test "cone min segments clamped" {
    var mesh = try cone_gen(std.testing.allocator, 1.0, 1.0, 1);
    defer mesh.deinit();
    // Clamped to 3: side=9, bottom=9 = 18
    try expect(mesh.vertexCount() == 18);
}
