//! Extra detail levels for scattered meshes. The ordinary simplifier can
//! stop while hundreds of separate shells still cost thousands of triangles.
//! At a few pixels across, group nearby corners, then discard triangles that
//! close up or repeat. A shell inside one cell disappears as a whole.
//! Only indices change, so even project shaders read the original colours,
//! normals and UVs. Built once on the model worker.
const std = @import("std");
const gltf = @import("gltf.zig");
const mesh = @import("../scene/mesh/mesh.zig");
const Level = @import("mesh_simplify.zig").Level;
const Allocator = std.mem.Allocator;

const widths = [_]u16{ 12, 8, 5, 3, 2 };
pub const most = widths.len;

const Cell = struct {
    sum: [3]f64 = @splat(0),
    count: u32 = 0,
    nearest: f64 = std.math.inf(f64),
    vertex: u32 = 0,
};

fn position(vertex: mesh.Vertex) [3]f32 {
    return .{ vertex.px, vertex.py, vertex.pz };
}

/// The same winding starting at any of the three corners names one face.
/// Keep the other winding too, for the far side of a thin wall.
fn face(a: u16, b: u16, c: u16) u64 {
    const order: [3]u16 = if (a < b and a < c) .{ a, b, c } else if (b < c) .{ b, c, a } else .{ c, a, b };
    return @as(u64, order[0]) << 32 | @as(u64, order[1]) << 16 | order[2];
}

pub fn attach(scratch: Allocator, model: *gltf.Model) Allocator.Error!void {
    const keep = model.arena.allocator();
    for (model.primitives, 0..) |*primitive, index| {
        if (primitive.mesh.indices.len < @import("mesh_levels.zig").fewest_triangles * 3) continue;
        if (@import("mesh_prepare.zig").blends(model, primitive)) continue;
        const last: Level = if (primitive.levels.len > 0)
            primitive.levels[primitive.levels.len - 1]
        else
            .{ .indices = primitive.mesh.indices, .err = 0 };
        if (last.indices.len <= 48 * 3) continue;
        const box = primitive.local_bounds orelse continue;
        primitive.scatter_levels = for (model.primitives[0..index]) |*other| {
            if (other.mesh.indices.ptr == primitive.mesh.indices.ptr and other.mesh.vertices.ptr == primitive.mesh.vertices.ptr) break other.scatter_levels;
        } else try build(keep, scratch, primitive.mesh, box, last);
    }
}

/// Work from the source rather than the last level. A shell that has almost
/// closed up there may still fill a few cells. Take the corner nearest each
/// cell's mean, so the order of the triangles does not bias the silhouette.
fn build(keep: Allocator, scratch: Allocator, source: mesh.Mesh, box: gltf.Bounds, last: Level) Allocator.Error![]const Level {
    const extent = box.extent();
    const longest = std.mem.max(f32, &extent);
    if (!(longest > 0) or !std.math.isFinite(longest)) return &.{};
    for (extent) |side| if (!(side >= 0)) return &.{};
    for (source.vertices) |vertex| {
        for (position(vertex)) |p| if (!std.math.isFinite(p)) return &.{};
    }
    const ids = try scratch.alloc(u16, source.vertices.len);
    defer scratch.free(ids);
    const cells = try scratch.alloc(Cell, std.math.pow(usize, widths[0], 3));
    defer scratch.free(cells);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(scratch);
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(scratch);
    var result: [most]Level = undefined;
    var count: usize = 0;
    errdefer for (result[0..count]) |level| keep.free(level.indices);
    var previous = last;
    for (widths) |width| {
        const across: f32 = @floatFromInt(width);
        var bins: [3]f32 = undefined;
        for (&bins, extent) |*slot, side| slot.* = @max(2, @ceil(side / longest * across));
        @memset(cells[0 .. @as(usize, width) * width * width], .{});
        for (source.vertices, ids) |vertex, *id| {
            const point = position(vertex);
            var key: u16 = 0;
            for (point, box.min, extent, bins) |p, low, side, n| {
                const at = if (side > 0) (p - low) / side * n else 0;
                key = key * width + @as(u16, @intFromFloat(std.math.clamp(at, 0, n - 1)));
            }
            id.* = key;
            const cell = &cells[key];
            cell.count += 1;
            for (&cell.sum, point) |*sum, p| sum.* += p;
        }
        for (source.vertices, ids, 0..) |vertex, id, index| {
            const cell = &cells[id];
            var squared: f64 = 0;
            for (cell.sum, position(vertex)) |sum, p| {
                const d = sum / @as(f64, @floatFromInt(cell.count)) - p;
                squared += d * d;
            }
            if (squared < cell.nearest) {
                cell.nearest = squared;
                cell.vertex = @intCast(index);
            }
        }
        seen.clearRetainingCapacity();
        indices.clearRetainingCapacity();
        var kept = gltf.Bounds.empty;
        var start: usize = 0;
        while (start < source.indices.len) : (start += 3) {
            const corners = source.indices[start..][0..3];
            const a = ids[corners[0]];
            const b = ids[corners[1]];
            const c = ids[corners[2]];
            if (a == b or b == c or c == a) continue;
            if ((try seen.getOrPut(scratch, face(a, b, c))).found_existing) continue;
            for ([_]u16{ a, b, c }) |id| {
                const vertex = cells[id].vertex;
                kept.include(position(source.vertices[vertex]));
                try indices.append(scratch, vertex);
            }
            if (indices.items.len * 4 > previous.indices.len * 3) break;
        }
        if (indices.items.len * 4 > previous.indices.len * 3 or indices.items.len < 4 * 3) continue;
        // Avoid replacing a long, thin model by one surviving tip.
        if (std.mem.max(f32, &kept.extent()) < longest * 0.5) continue;
        // One cell diagonal, in model units. Preserve the increasing order
        // even where the last ordinary level already had a larger error.
        const err = @max(previous.err, longest * (@sqrt(@as(f32, 3)) / across));
        if (!std.math.isFinite(err)) break;
        previous = .{ .indices = try keep.dupe(u32, indices.items), .err = err };
        result[count] = previous;
        count += 1;
    }
    return keep.dupe(Level, result[0..count]);
}

test "ModelScatter: dense curves end at tens of triangles with source indices and no repeated faces" {
    const allocator = std.testing.allocator;
    var sphere = try @import("../scene/mesh/sphere.zig").sphere(allocator, 1, 40, 24);
    defer sphere.deinit();
    var box = gltf.Bounds.empty;
    for (sphere.vertices) |v| box.include(position(v));
    const levels = try build(allocator, allocator, sphere, box, .{ .indices = sphere.indices, .err = 0.1 });
    defer @import("mesh_levels.zig").free(allocator, levels);
    try std.testing.expect(levels.len >= 3);
    var last = sphere.indices.len;
    var error_before: f32 = 0.1;
    for (levels) |level| {
        try std.testing.expect(level.indices.len < last and level.err >= error_before);
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(allocator);
        var at: usize = 0;
        while (at < level.indices.len) : (at += 3) {
            const corners = level.indices[at..][0..3];
            for (corners) |index| try std.testing.expect(index < sphere.vertices.len);
            const key = face(@intCast(corners[0]), @intCast(corners[1]), @intCast(corners[2]));
            try std.testing.expect(!(try seen.getOrPut(allocator, key)).found_existing);
        }
        error_before = level.err;
        last = level.indices.len;
    }
    try std.testing.expect(last <= 48 * 3);
}

test "ModelScatter: a subpixel shell goes whole and a reversed face survives" {
    const allocator = std.testing.allocator;
    var vertices: [7]mesh.Vertex = @splat(std.mem.zeroes(mesh.Vertex));
    for (&vertices, [_][3]f32{
        .{ 0, 0, 0 },          .{ 1, 0, 0 },           .{ 0, 1, 0 },           .{ 0, 0, 1 },
        .{ 0.72, 0.72, 0.72 }, .{ 0.721, 0.72, 0.72 }, .{ 0.72, 0.721, 0.72 },
    }) |*v, p| {
        v.px = p[0];
        v.py = p[1];
        v.pz = p[2];
    }
    const indices = [_]u32{ 0, 1, 2, 0, 2, 1, 0, 1, 3, 0, 2, 3, 1, 2, 3, 1, 2, 0, 4, 5, 6 };
    const levels = try build(allocator, allocator, .{
        .vertices = &vertices,
        .indices = &indices,
        .allocator = allocator,
    }, .{ .min = @splat(0), .max = @splat(1) }, .{ .indices = &indices, .err = 0 });
    defer @import("mesh_levels.zig").free(allocator, levels);
    try std.testing.expectEqual(1, levels.len);
    try std.testing.expectEqualSlices(u32, indices[0..15], levels[0].indices);
}
