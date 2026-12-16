//! **Scattering** (docs/PROCGEN.md → "Scattering"): foliage and rocks as
//! instances of a primitive on a chunk's surface, by biome and slope, from the
//! generator graph's `scatter` rules.
//!
//! Per chunk and per rule, every triangle of the chunk's mesh (in index order)
//! expects `density × area` instances: the whole part always, the fraction by
//! a draw. Each instance lands at a drawn point of its triangle, is kept when
//! the triangle's biome is one the rule names and its slope — one minus the
//! triangle's normal against the world's up there — is no more than
//! `slope_max`, stands upright along that up (a planet's radius) turned by a
//! drawn heading, and is scaled by the rule's size with its jitter.
//!
//! **Deterministic.** The draws are SplitMix64 from (the world's seed,
//! the rule's `seed_offset`, the triangle's PLACE — its centroid's bits, never
//! its index), the heading is a rejection-sampled unit vector (no trigonometry,
//! no libm), and a chunk's mesh is itself a pure function — so a chunk's
//! scatter is too, on every thread and every target. Keyed by place, a dig
//! regrows only what grew on the triangles it reshaped: every other triangle
//! keeps its corners bit for bit, so its trees stay where they stood.
//! Every triangle belongs to exactly one chunk of a level (the mesher emits a
//! quad only in its own cells), so nothing is scattered twice along a seam.
const std = @import("std");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");
const mesher = @import("chunk_mesher.zig");
const wfc = @import("wfc.zig");
const structures = @import("structures.zig");

/// The most instances one chunk holds (a dense rule on a big chunk stops here).
pub const max_per_chunk: usize = 4096;

/// One placed instance: its three axes already scaled and its position, in
/// the world's local space — the rows of the matrix the renderer multiplies by
/// the entity's. Plain `f32`s and a `u32` (no padding), so a chunk's digest
/// hashes its bytes.
pub const Instance = extern struct {
    axis_x: [3]f32,
    axis_y: [3]f32,
    axis_z: [3]f32,
    position: [3]f32,
    /// Which of the graph's scatter rules.
    rule: u32,
};

comptime {
    std.debug.assert(@sizeOf(Instance) == 52);
}

/// **The scatter of one chunk**: `mesh` at octree `level`. Owned by
/// `allocator`; empty when no rule grows at this level.
pub fn forChunk(allocator: std.mem.Allocator, mesh: *const mesher.ChunkMesh, graph: *const graph_mod.Graph, spec: field_mod.Spec, level: u8) error{OutOfMemory}![]Instance {
    var any = false;
    for (graph.scatter[0..graph.scatter_count]) |rule| {
        if (level <= rule.max_level and rule.density > 0) any = true;
    }
    if (!any) return &.{};
    var out: std.ArrayList(Instance) = .empty;
    errdefer out.deinit(allocator);
    const world_seed: u64 = @bitCast(@as(i64, spec.seed));
    for (mesh.parts) |part| {
        const first_triangle = part.first / 3;
        const triangle_count = part.count / 3;
        for (0..triangle_count) |offset| {
            const triangle: u32 = first_triangle + @as(u32, @intCast(offset));
            const corners = mesh.indices[triangle * 3 ..][0..3];
            const a = positionOf(mesh.vertices[corners[0]]);
            const b = positionOf(mesh.vertices[corners[1]]);
            const c = positionOf(mesh.vertices[corners[2]]);
            const ab = sub(b, a);
            const ac = sub(c, a);
            const doubled = cross(ab, ac);
            const doubled_area = length(doubled);
            if (!(doubled_area > 1e-9)) continue;
            const area = doubled_area * 0.5;
            const normal = scale(doubled, 1 / doubled_area);
            const centroid = scale(add(add(a, b), c), 1.0 / 3.0);
            const up: [3]f32 = switch (spec.kind) {
                .planet => normalize(centroid) orelse .{ 0, 1, 0 },
                .volume => .{ 0, 1, 0 },
            };
            const slope = 1 - dot(normal, up);
            for (graph.scatter[0..graph.scatter_count], 0..) |rule, rule_index| {
                if (level > rule.max_level or rule.density <= 0) continue;
                if (rule.biomes != 0 and (part.material > 15 or (rule.biomes & (@as(u16, 1) << @intCast(part.material))) == 0)) continue;
                if (slope > rule.slope_max) continue;
                const rule_seed = world_seed +% @as(u64, @bitCast(@as(i64, rule.seed_offset))) +% @as(u64, rule_index) *% 0x100_0000_01B3;
                // Keyed by WHERE the triangle is, never by its index: a dig
                // remeshes a chunk and renumbers every triangle, and a tree
                // metres from the crater must not move (the Seedworld live
                // drive saw two pines pop up beside the explorer). A triangle
                // the dig did not reach has the same corners, bit for bit.
                var stream = wfc.Stream.init(structures.mix(rule_seed, placeKey(centroid)));
                const expected = rule.density * area;
                // A coarse triangle of a 100 km planet is ~3e9 m²: past what
                // a u32 holds, and far past what a chunk keeps anyway.
                if (!(expected > 0)) continue;
                const capped = @min(expected, @as(f32, @floatFromInt(max_per_chunk)));
                var count: u32 = @intFromFloat(@floor(capped));
                if (unit(stream.next()) < capped - @floor(capped)) count += 1;
                for (0..count) |_| {
                    if (out.items.len >= max_per_chunk) return out.toOwnedSlice(allocator);
                    var u = unit(stream.next());
                    var v = unit(stream.next());
                    if (u + v > 1) {
                        u = 1 - u;
                        v = 1 - v;
                    }
                    const point = add(a, add(scale(ab, u), scale(ac, v)));
                    const heading = headingIn(&stream, up);
                    const size = 1 + rule.scale_jitter * (unit(stream.next()) * 2 - 1);
                    const axis_z = cross(heading, up);
                    try out.append(allocator, .{
                        .axis_x = scale(heading, rule.scale[0] * size),
                        .axis_y = scale(up, rule.scale[1] * size),
                        .axis_z = scale(axis_z, rule.scale[2] * size),
                        .position = sub(point, scale(up, rule.sink)),
                        .rule = @intCast(rule_index),
                    });
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// A drawn unit direction perpendicular to `up`: a point in the square kept
/// inside the unit disc, on the tangent plane (no angle, no trigonometry).
fn headingIn(stream: *wfc.Stream, up: [3]f32) [3]f32 {
    const tangents = structures.tangentsOf(up);
    var tries: u8 = 0;
    while (tries < 8) : (tries += 1) {
        const a = unit(stream.next()) * 2 - 1;
        const b = unit(stream.next()) * 2 - 1;
        const len_sq = a * a + b * b;
        if (len_sq > 1 or len_sq < 0.01) continue;
        const inv = 1 / @sqrt(len_sq);
        return add(scale(tangents[0], a * inv), scale(tangents[1], b * inv));
    }
    return tangents[0];
}

/// One number for a place: the bits of a point's three coordinates.
fn placeKey(point: [3]f32) u64 {
    var hasher: std.hash.Wyhash = .init(0x5CA7_7E00_9A1C_0027);
    hasher.update(std.mem.asBytes(&point));
    return hasher.final();
}

/// A 64-bit draw as a number in [0, 1), from its top 24 bits.
fn unit(bits: u64) f32 {
    return @as(f32, @floatFromInt(bits >> 40)) * (1.0 / 16777216.0);
}

/// Hash of a chunk's scatter, byte for byte.
pub fn digest(instances: []const Instance) u64 {
    return std.hash.Wyhash.hash(0x5CA7_7E00_0027, std.mem.sliceAsBytes(instances));
}

fn positionOf(vertex: mesher.Vertex) [3]f32 {
    return .{ vertex.px, vertex.py, vertex.pz };
}

fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scale(a: [3]f32, factor: f32) [3]f32 {
    return .{ a[0] * factor, a[1] * factor, a[2] * factor };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn length(a: [3]f32) f32 {
    return @sqrt(dot(a, a));
}

fn normalize(a: [3]f32) ?[3]f32 {
    const len = length(a);
    if (!(len > 1e-6)) return null;
    return scale(a, 1 / len);
}

test {
    _ = @import("scatter_tests.zig");
}
