/// Cylinder mesh generator — capped cylinder along Y axis.
const std = @import("std");
const math = @import("../../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

const pi = std.math.pi;

/// Generate a capped cylinder along Y axis centered at origin.
/// - `radius`: cylinder radius
/// - `height`: total height
/// - `segments`: radial divisions (min 3)
pub fn cylinder(allocator: std.mem.Allocator, radius: f32, height: f32, segments: u32) !Mesh {
    const segs = @max(segments, 3);
    const half_h = height * 0.5;

    // Side: 2 triangles per segment = 6 verts/seg
    // Top cap: segs triangles = 3 verts * segs
    // Bottom cap: same
    const side_verts = segs * 6;
    const cap_verts = segs * 3;
    const total_verts = side_verts + cap_verts * 2;

    var vertices = try allocator.alloc(Vertex, total_verts);
    errdefer allocator.free(vertices);
    var vi: usize = 0;

    // Side wall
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

        const uv0 = fi / fsegs;
        const uv1 = fi1 / fsegs;

        const p0t = math.vec3(radius * c0, half_h, radius * s0);
        const p1t = math.vec3(radius * c1, half_h, radius * s1);
        const p0b = math.vec3(radius * c0, -half_h, radius * s0);
        const p1b = math.vec3(radius * c1, -half_h, radius * s1);

        const n0 = math.vec3(c0, 0, s0);
        const n1 = math.vec3(c1, 0, s1);

        // Triangle 1: p0t, p1t, p1b
        vertices[vi + 0] = Vertex.new(p0t, n0, math.vec2(uv0, 0));
        vertices[vi + 1] = Vertex.new(p1t, n1, math.vec2(uv1, 0));
        vertices[vi + 2] = Vertex.new(p1b, n1, math.vec2(uv1, 1));
        // Triangle 2: p0t, p1b, p0b
        vertices[vi + 3] = Vertex.new(p0t, n0, math.vec2(uv0, 0));
        vertices[vi + 4] = Vertex.new(p1b, n1, math.vec2(uv1, 1));
        vertices[vi + 5] = Vertex.new(p0b, n0, math.vec2(uv0, 1));
        vi += 6;
    }

    // Top cap. **Counter-clockwise seen from outside** — the contract in
    // `mesh.zig`, measured by `mesh_winding_tests.zig`. Seen from ABOVE (the
    // +Y normal's side) the angles run clockwise, because +x cross +z is -y,
    // so the fan is `centre, a1, a0`. `cone.zig`'s bottom cap already had the
    // mirror of this right; both of this file's caps shipped reversed until
    // 2026-09-06, which is why a `cylinder` seen from above showed the ground
    // through itself.
    const top_n = math.vec3_up;
    for (0..segs) |i| {
        const fi: f32 = @floatFromInt(i);
        const fi1: f32 = @floatFromInt(i + 1);
        const fsegs: f32 = @floatFromInt(segs);

        const a0 = 2.0 * pi * fi / fsegs;
        const a1 = 2.0 * pi * fi1 / fsegs;

        vertices[vi + 0] = Vertex.new(math.vec3(0, half_h, 0), top_n, math.vec2(0.5, 0.5));
        vertices[vi + 1] = Vertex.new(math.vec3(radius * @cos(a1), half_h, radius * @sin(a1)), top_n, math.vec2(@cos(a1) * 0.5 + 0.5, @sin(a1) * 0.5 + 0.5));
        vertices[vi + 2] = Vertex.new(math.vec3(radius * @cos(a0), half_h, radius * @sin(a0)), top_n, math.vec2(@cos(a0) * 0.5 + 0.5, @sin(a0) * 0.5 + 0.5));
        vi += 3;
    }

    // Bottom cap — the mirror of the top: seen from BELOW the angles run
    // counter-clockwise, so the fan is `centre, a0, a1`.
    const bot_n = math.vec3_down;
    for (0..segs) |i| {
        const fi: f32 = @floatFromInt(i);
        const fi1: f32 = @floatFromInt(i + 1);
        const fsegs: f32 = @floatFromInt(segs);

        const a0 = 2.0 * pi * fi / fsegs;
        const a1 = 2.0 * pi * fi1 / fsegs;

        vertices[vi + 0] = Vertex.new(math.vec3(0, -half_h, 0), bot_n, math.vec2(0.5, 0.5));
        vertices[vi + 1] = Vertex.new(math.vec3(radius * @cos(a0), -half_h, radius * @sin(a0)), bot_n, math.vec2(@cos(a0) * 0.5 + 0.5, @sin(a0) * 0.5 + 0.5));
        vertices[vi + 2] = Vertex.new(math.vec3(radius * @cos(a1), -half_h, radius * @sin(a1)), bot_n, math.vec2(@cos(a1) * 0.5 + 0.5, @sin(a1) * 0.5 + 0.5));
        vi += 3;
    }

    // Build sequential indices (non-indexed draw, but Mesh expects indices)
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
    _ = @import("cylinder_tests.zig");
}
