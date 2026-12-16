/// Cube mesh generator — unit cube centered at origin.
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const std = @import("std");
const Vec = math.Vec;

/// Generate a unit cube (1x1x1) centered at origin with per-face normals.
pub fn cube(allocator: std.mem.Allocator) !Mesh {
    const positions = [8]Vec{
        math.vec3(-0.5, -0.5, 0.5),
        math.vec3(0.5, -0.5, 0.5),
        math.vec3(0.5, 0.5, 0.5),
        math.vec3(-0.5, 0.5, 0.5),
        math.vec3(-0.5, -0.5, -0.5),
        math.vec3(0.5, -0.5, -0.5),
        math.vec3(0.5, 0.5, -0.5),
        math.vec3(-0.5, 0.5, -0.5),
    };

    const face_data = [6]struct { verts: [4]u8, normal: Vec }{
        .{ .verts = .{ 0, 1, 2, 3 }, .normal = math.vec3(0, 0, 1) },
        .{ .verts = .{ 5, 4, 7, 6 }, .normal = math.vec3(0, 0, -1) },
        .{ .verts = .{ 4, 0, 3, 7 }, .normal = math.vec3(-1, 0, 0) },
        .{ .verts = .{ 1, 5, 6, 2 }, .normal = math.vec3(1, 0, 0) },
        .{ .verts = .{ 3, 2, 6, 7 }, .normal = math.vec3(0, 1, 0) },
        .{ .verts = .{ 4, 5, 1, 0 }, .normal = math.vec3(0, -1, 0) },
    };

    const uvs = [4]Vec{
        math.vec2(0, 0),
        math.vec2(1, 0),
        math.vec2(1, 1),
        math.vec2(0, 1),
    };

    var vertices = try allocator.alloc(Vertex, 24);
    errdefer allocator.free(vertices);
    var indices = try allocator.alloc(u32, 36);

    for (face_data, 0..) |face, fi| {
        for (face.verts, 0..) |vi, j| {
            vertices[fi * 4 + j] = Vertex.new(positions[vi], face.normal, uvs[j]);
        }
        const base: u32 = @intCast(fi * 4);
        indices[fi * 6 + 0] = base + 0;
        indices[fi * 6 + 1] = base + 1;
        indices[fi * 6 + 2] = base + 2;
        indices[fi * 6 + 3] = base + 0;
        indices[fi * 6 + 4] = base + 2;
        indices[fi * 6 + 5] = base + 3;
    }

    return .{
        .vertices = vertices,
        .indices = indices,
        .allocator = allocator,
    };
}

test {
    _ = @import("cube_tests.zig");
}
