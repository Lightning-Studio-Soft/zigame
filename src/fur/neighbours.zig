const std = @import("std");
const Mesh = @import("../scene/mesh/mesh.zig").Mesh;

/// The same incident-edge length taps for the shader and the ray.
pub fn build(arena: std.mem.Allocator, mesh: Mesh) ![][4]u32 {
    const taps = try arena.alloc([4]u32, mesh.vertices.len);
    const scores = try arena.alloc([4]f32, mesh.vertices.len);
    @memset(scores, @splat(0));
    for (mesh.vertices, taps) |vertex, *tap| tap.* = @splat(packUv(vertex.u, vertex.v));
    const n = if (mesh.indices.len != 0) mesh.indices.len else mesh.vertices.len;
    for (0..n / 3) |tri| {
        const first: u32 = @intCast(tri * 3);
        const ids = if (mesh.indices.len != 0) mesh.indices[first..][0..3].* else [3]u32{ first, first + 1, first + 2 };
        for (ids) |from| for (ids) |to| {
            if (from == to) continue;
            const a = mesh.vertices[from];
            const b = mesh.vertices[to];
            const du = b.u - a.u;
            const dv = b.v - a.v;
            for ([_]f32{ du, -du, dv, -dv }, 0..) |score, axis| {
                if (score <= scores[from][axis]) continue;
                scores[from][axis] = score;
                taps[from][axis] = packUv(a.u + 0.65 * du, a.v + 0.65 * dv);
            }
        };
    }
    return taps;
}

fn packUv(u: f32, v: f32) u32 {
    if (!std.math.isFinite(u) or !std.math.isFinite(v)) return 0;
    const x: u32 = @intFromFloat(@round(@min(1, @max(0, u)) * 65535));
    const y: u32 = @intFromFloat(@round(@min(1, @max(0, v)) * 65535));
    return x | (y << 16);
}
