const std = @import("std");
const expect = std.testing.expect;
const cylinder_gen = @import("cylinder.zig").cylinder;

test "cylinder vertex count" {
    var mesh = try cylinder_gen(std.testing.allocator, 1.0, 2.0, 16);
    defer mesh.deinit();
    // side: 16*6=96, top: 16*3=48, bottom: 16*3=48 = 192
    try expect(mesh.vertexCount() == 192);
}

test "cylinder triangles divisible by 3" {
    var mesh = try cylinder_gen(std.testing.allocator, 0.5, 1.0, 8);
    defer mesh.deinit();
    try expect(mesh.indexCount() % 3 == 0);
}

test "cylinder min segments clamped" {
    var mesh = try cylinder_gen(std.testing.allocator, 1.0, 1.0, 1);
    defer mesh.deinit();
    // Clamped to 3: side=18, top=9, bottom=9 = 36
    try expect(mesh.vertexCount() == 36);
}
