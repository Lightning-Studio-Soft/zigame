/// Cone mesh generator — cone along Y axis with flat bottom cap.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const pi = std.math.pi;

/// Generate a cone along Y axis with tip at top, centered at origin.
/// - `radius`: base radius
/// - `height`: total height
/// - `segments`: radial divisions (min 3)
pub fn cone(allocator: std.mem.Allocator, radius: f32, height: f32, segments: u32) !Mesh {
    const segs = @max(segments, 3);
    const half_h = height * 0.5;

    // Slope normal components
    const slope_len = @sqrt(radius * radius + height * height);
    const ny = radius / slope_len;
    const nr = height / slope_len;

    // Side: segs triangles = 3 verts * segs
    // Bottom cap: segs triangles = 3 verts * segs
    const total_verts = segs * 3 + segs * 3;

    var vertices = try allocator.alloc(Vertex, total_verts);
    errdefer allocator.free(vertices);
    var vi: usize = 0;

    // Side wall
    const tip = math.vec3(0, half_h, 0);
    for (0..segs) |i| {
        const fi: f32 = @floatFromInt(i);
        const fi1: f32 = @floatFromInt(i + 1);
        const fsegs: f32 = @floatFromInt(segs);

        const a0 = 2.0 * pi * fi / fsegs;
        const a1 = 2.0 * pi * fi1 / fsegs;

        const c0 = @cos(a0);
        const s0 = @sin(a0);
        const c1 = @cos(a1);
        const s1 = @sin(a1);

        const base0 = math.vec3(radius * c0, -half_h, radius * s0);
        const base1 = math.vec3(radius * c1, -half_h, radius * s1);

        const n0 = math.vec3(nr * c0, ny, nr * s0);
        const n1 = math.vec3(nr * c1, ny, nr * s1);
        // Tip normal: average of edge normals
        const mid_a = (a0 + a1) * 0.5;
        const n_tip = math.vec3(nr * @cos(mid_a), ny, nr * @sin(mid_a));

        vertices[vi + 0] = Vertex.new(tip, n_tip, math.vec2(0.5, 0));
        vertices[vi + 1] = Vertex.new(base1, n1, math.vec2(fi1 / fsegs, 1));
        vertices[vi + 2] = Vertex.new(base0, n0, math.vec2(fi / fsegs, 1));
        vi += 3;
    }

    // Bottom cap
    const bot_n = math.vec3_down;
    const bot_center = math.vec3(0, -half_h, 0);
    for (0..segs) |i| {
        const fi: f32 = @floatFromInt(i);
        const fi1: f32 = @floatFromInt(i + 1);
        const fsegs: f32 = @floatFromInt(segs);

        const a0 = 2.0 * pi * fi / fsegs;
        const a1 = 2.0 * pi * fi1 / fsegs;

        vertices[vi + 0] = Vertex.new(bot_center, bot_n, math.vec2(0.5, 0.5));
        vertices[vi + 1] = Vertex.new(math.vec3(radius * @cos(a0), -half_h, radius * @sin(a0)), bot_n, math.vec2(@cos(a0) * 0.5 + 0.5, @sin(a0) * 0.5 + 0.5));
        vertices[vi + 2] = Vertex.new(math.vec3(radius * @cos(a1), -half_h, radius * @sin(a1)), bot_n, math.vec2(@cos(a1) * 0.5 + 0.5, @sin(a1) * 0.5 + 0.5));
        vi += 3;
    }

    // Sequential indices
    var indices = try allocator.alloc(u32, total_verts);
    for (0..total_verts) |idx| {
        indices[idx] = @intCast(idx);
    }

    return .{
        .vertices = vertices,
        .indices = indices,
        .allocator = allocator,
    };
}

test {
    _ = @import("cone_tests.zig");
}
