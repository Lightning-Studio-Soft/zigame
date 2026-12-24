//! `assets/mesh_prepare.zig`: an arranged model draws the triangles the file
//! has, each corner carrying everything it carried, with fewer vertices.
const std = @import("std");
const gltf = @import("gltf.zig");
const mesh_prepare = @import("mesh_prepare.zig");
const dense_models = @import("../harness/dense_models.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;

fn parse(family: dense_models.Family) !gltf.Model {
    const entry = for (dense_models.models) |entry| {
        if (entry.family == family) break entry;
    } else unreachable;
    const bytes = try dense_models.glb(allocator, entry, 16);
    defer allocator.free(bytes);
    var diag = gltf.Diag{};
    return gltf.parse(allocator, bytes, null, &diag);
}

/// Give every primitive a skin, colours, a second layout and two morph targets, made from
/// where each vertex is, so a vertex that loses its own shows.
fn dress(model: *gltf.Model) !void {
    const arena = model.arena.allocator();
    for (model.primitives) |*primitive| {
        const vertices = primitive.mesh.vertices;
        const skin = try arena.alloc(gltf.SkinVertex, vertices.len);
        const colors = try arena.alloc([4]u8, vertices.len);
        const laid = try arena.alloc([2]f32, vertices.len);
        const moves = try arena.alloc([3]f32, vertices.len);
        const turns = try arena.alloc([3]f32, vertices.len);
        for (vertices, skin, colors, laid, moves, turns) |vertex, *joint, *color, *second, *move, *turn| {
            second.* = .{ vertex.px + 7, vertex.pz * 3 };
            const half = std.math.clamp(vertex.py * 0.2, 0, 1);
            joint.* = .{ .joints = .{ @intFromBool(vertex.px > 0), 2, 0, 0 }, .weights = .{ half, 1 - half, 0, 0 } };
            color.* = .{ if (vertex.pz > 0) 255 else 10, 20, 30, 40 };
            move.* = .{ vertex.px * 2, 0, vertex.pz };
            turn.* = .{ 0, vertex.nx, 0 };
        }
        const targets = try arena.alloc(gltf.MorphTarget, 2);
        targets[0] = .{ .positions = moves, .normals = turns };
        targets[1] = .{ .positions = try arena.dupe([3]f32, turns) };
        primitive.skin_vertices = skin;
        primitive.colors = colors;
        primitive.uvs1 = laid;
        primitive.morph = .{ .targets = targets };
    }
}

/// Every triangle's three corners with all they carry, as text, sorted.
fn triangles(arena: std.mem.Allocator, primitive: *const gltf.Primitive) ![][]const u8 {
    const list = try arena.alloc([]const u8, primitive.mesh.indices.len / 3);
    for (list, 0..) |*slot, triangle| {
        var text: std.ArrayList(u8) = .empty;
        for (primitive.mesh.indices[triangle * 3 ..][0..3]) |index| {
            try text.appendSlice(arena, std.mem.asBytes(&primitive.mesh.vertices[index]));
            if (primitive.skin_vertices) |items| try text.appendSlice(arena, std.mem.asBytes(&items[index]));
            if (primitive.colors) |items| try text.appendSlice(arena, &items[index]);
            if (primitive.uvs1) |items| try text.appendSlice(arena, std.mem.asBytes(&items[index]));
            if (primitive.morph) |morph| for (morph.targets) |target| {
                try text.appendSlice(arena, std.mem.asBytes(&target.positions[index]));
                if (target.normals) |items| try text.appendSlice(arena, std.mem.asBytes(&items[index]));
            };
        }
        slot.* = text.items;
    }
    std.mem.sort([]const u8, list, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    return list;
}

test "mesh_prepare: every corner keeps its skin, colour, second layout and morph targets, and fewer vertices are shaded" {
    for ([_]dense_models.Family{ .statue, .house, .broadleaf }) |family| {
        var plain = try parse(family);
        defer plain.deinit();
        try dress(&plain);
        var arranged = try parse(family);
        defer arranged.deinit();
        try dress(&arranged);
        const sum = try mesh_prepare.arrange(allocator, &arranged);
        // A house is boxes: a corner is only ever shared inside one face.
        if (family == .house) try std.testing.expectEqual(sum.before.shaded, sum.after.shaded) else try std.testing.expect(sum.after.shaded * 10 < sum.before.shaded * 9);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (plain.primitives, arranged.primitives) |*before, *after| {
            const expected = try triangles(arena.allocator(), before);
            const actual = try triangles(arena.allocator(), after);
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |left, right| try std.testing.expectEqualSlices(u8, left, right);
            try std.testing.expectEqual(after.mesh.vertices.len, after.skin_vertices.?.len);
            try std.testing.expectEqual(after.mesh.vertices.len, after.uvs1.?.len);
            try std.testing.expectEqual(after.mesh.vertices.len, after.morph.?.targets[1].positions.len);
        }
    }
}

test "mesh_prepare: a mesh two nodes place is arranged once and stays one array" {
    var model = try parse(.crate);
    defer model.deinit();
    const arena = model.arena.allocator();
    const twice = try arena.alloc(gltf.Primitive, 2);
    twice[0] = model.primitives[0];
    twice[1] = model.primitives[0];
    twice[1].node = 1;
    model.primitives = twice;
    const sum = try mesh_prepare.arrange(allocator, &model);
    try std.testing.expectEqual(@as(usize, 1), sum.meshes);
    try std.testing.expectEqual(twice[0].mesh.vertices.ptr, twice[1].mesh.vertices.ptr);
    try std.testing.expectEqual(twice[0].mesh.vertices.len, twice[1].mesh.vertices.len);
}

test "mesh_prepare: what blends, and triangles on the same three points, stay in the file's order" {
    // Glass: the triangles as they were, whatever number their corners have now.
    var plain = try parse(.statue);
    defer plain.deinit();
    for ([_]enum { glass, glass_variant, coincident }{ .glass, .glass_variant, .coincident }) |kind| {
        var model = try parse(.statue);
        defer model.deinit();
        if (kind == .glass) {
            model.materials[model.primitives[0].material.?].base_color[3] = 0.5;
        } else if (kind == .glass_variant) {
            // Opaque as the file leaves it, glass in its second look.
            const arena = model.arena.allocator();
            const materials = try arena.alloc(gltf.Material, model.materials.len + 1);
            @memcpy(materials[0..model.materials.len], model.materials);
            materials[model.materials.len] = .{ .base_color = .{ 1, 1, 1, 0.5 } };
            const looks = try arena.alloc(?gltf.Wear, 2);
            looks[0] = null;
            looks[1] = .{ .material = @intCast(model.materials.len) };
            model.materials = materials;
            model.primitives[0].variants = looks;
        } else {
            // The last triangle again, seen from behind.
            const arena = model.arena.allocator();
            const old = model.primitives[0].mesh.indices;
            const indices = try arena.alloc(u32, old.len + 3);
            @memcpy(indices[0..old.len], old);
            indices[old.len..][0..3].* = .{ old[old.len - 1], old[old.len - 2], old[old.len - 3] };
            model.primitives[0].mesh.indices = indices;
        }
        const sum = try mesh_prepare.arrange(allocator, &model);
        try std.testing.expectEqual(@as(usize, 1), sum.order_kept);
        const before = plain.primitives[0].mesh;
        const after = model.primitives[0].mesh;
        for (before.indices, after.indices[0..before.indices.len]) |old, new| {
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before.vertices[old]), std.mem.asBytes(&after.vertices[new]));
        }
    }
}

test "mesh_prepare: an index past the vertices leaves the mesh alone" {
    var model = try parse(.crate);
    defer model.deinit();
    const indices = @constCast(model.primitives[0].mesh.indices);
    indices[4] = std.math.maxInt(u32);
    const sum = try mesh_prepare.arrange(allocator, &model);
    try std.testing.expectEqual(@as(usize, 0), sum.meshes);
}

test "mesh_prepare: running out of memory anywhere gives everything back" {
    try std.testing.checkAllAllocationFailures(steady_memory.allocator, struct {
        fn run(failing: std.mem.Allocator) !void {
            var model = try parse(.crate);
            defer model.deinit();
            _ = try mesh_prepare.arrange(failing, &model);
        }
    }.run, .{});
}

test "mesh_prepare: a primitive has the per-vertex arrays this file knows" {
    // A new field on `Primitive` fails here: when it holds one entry per
    // vertex, add it to `eachStream`, `shorten` and `wearStreams`.
    const known = [_][]const u8{ "name", "mesh", "transform", "material", "skin", "skin_vertices", "colors", "node", "morph", "levels", "uvs1", "second_uv", "variants", "uv_density", "pose_bounds" };
    const actual = std.meta.fieldNames(gltf.Primitive);
    for (actual) |name| {
        for (known) |one| {
            if (std.mem.eql(u8, name, one)) break;
        } else {
            std.debug.print("mesh_prepare does not know Primitive.{s}\n", .{name});
            return error.UnknownStream;
        }
    }
}
