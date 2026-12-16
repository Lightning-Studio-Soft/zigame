/// Plane mesh generator — flat quad on XZ axis.
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const std = @import("std");

/// Generate a plane on the XZ axis centered at origin.
pub fn plane(allocator: std.mem.Allocator, size: f32) !Mesh {
    const half = size * 0.5;
    const up = math.vec3_up;
    var vertices = try allocator.alloc(Vertex, 4);
    vertices[0] = Vertex.new(math.vec3(-half, 0, half), up, math.vec2(0, 0));
    vertices[1] = Vertex.new(math.vec3(half, 0, half), up, math.vec2(1, 0));
    vertices[2] = Vertex.new(math.vec3(half, 0, -half), up, math.vec2(1, 1));
    vertices[3] = Vertex.new(math.vec3(-half, 0, -half), up, math.vec2(0, 1));

    var indices = try allocator.alloc(u32, 6);
    indices[0] = 0;
    indices[1] = 1;
    indices[2] = 2;
    indices[3] = 0;
    indices[4] = 2;
    indices[5] = 3;

    return .{
        .vertices = vertices,
        .indices = indices,
        .allocator = allocator,
    };
}

test {
    _ = @import("plane_tests.zig");
}
