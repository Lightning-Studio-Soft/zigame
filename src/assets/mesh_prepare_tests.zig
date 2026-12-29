//! `assets/mesh_prepare.zig`: an arranged model draws the triangles the file
//! has, each corner carrying everything it carried, with fewer vertices.
const std = @import("std");
const glb_writer = @import("glb_writer.zig");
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

/// Give every primitive a skin, colours, a second layout and three morph targets, made from
/// where each vertex is, so a vertex that loses its own shows. The third keeps the vertices
/// it moves alone.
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
        var listed: std.ArrayList(u32) = .empty;
        var lifted: std.ArrayList([3]f32) = .empty;
        for (vertices, 0..) |vertex, index| if (vertex.px > 0) {
            try listed.append(arena, @intCast(index));
            try lifted.append(arena, .{ 0, vertex.px, 0 });
        };
        const targets = try arena.alloc(gltf.MorphTarget, 3);
        targets[2] = .{ .vertices = listed.items, .positions = lifted.items, .normals = try arena.dupe([3]f32, lifted.items) };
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
                try text.appendSlice(arena, std.mem.asBytes(&target.moveOf(index)));
                const turned = gltf.MorphTarget{ .vertices = target.vertices, .positions = target.normals orelse continue };
                try text.appendSlice(arena, std.mem.asBytes(&turned.moveOf(index)));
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
            const listed = after.morph.?.targets[2].vertices.?;
            try std.testing.expect(std.sort.isSorted(u32, listed, {}, std.sort.asc(u32)));
            try std.testing.expect(listed.len > 0 and listed[listed.len - 1] < after.mesh.vertices.len);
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
    // vertex, add it to `eachStream`, `ownStreams`, `shorten` and `wearStreams`.
    // `levels` and `scatter_levels` name vertices by their numbers: `finishModel`
    // makes both after `arrange`, the last to change the order. `local_bounds` is one box.
    const known = [_][]const u8{ "name", "mesh", "transform", "material", "skin", "skin_vertices", "colors", "node", "morph", "levels", "scatter_levels", "local_bounds", "uvs1", "second_uv", "variants", "uv_density", "pose_bounds" };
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

/// One mesh of a grid that two nodes wear with two skins, each at rest somewhere else
/// than the file has its points, and a third as it is; `shapes` of them move a patch each.
fn twoSkins(shapes: usize) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const side = 20;
    const positions = try arena.alloc([3]f32, side * side);
    const normals = try arena.alloc([3]f32, side * side);
    const joints = try arena.alloc([4]u16, side * side);
    const weights = try arena.alloc([4]f32, side * side);
    for (positions, normals, joints, weights, 0..) |*position, *normal, *joint, *weight, index| {
        position.* = .{ @floatFromInt(index % side), @floatFromInt(index / side), 0 };
        normal.* = .{ 0, 0, 1 };
        joint.* = .{ 0, 0, 0, 0 };
        weight.* = .{ 1, 0, 0, 0 };
    }
    // The triangles in an order that is worth arranging.
    var random = std.Random.DefaultPrng.init(5);
    const corners = try arena.alloc([3]u32, (side - 1) * (side - 1) * 2);
    for (0..(side - 1) * (side - 1)) |cell| {
        const at: u32 = @intCast(cell / (side - 1) * side + cell % (side - 1));
        corners[cell * 2] = .{ at, at + 1, at + side };
        corners[cell * 2 + 1] = .{ at + 1, at + side + 1, at + side };
    }
    random.random().shuffle([3]u32, corners);
    const targets = try arena.alloc(glb_writer.Target, shapes);
    for (targets, 0..) |*target, shape| {
        var listed: std.ArrayList(u32) = .empty;
        var moves: std.ArrayList([3]f32) = .empty;
        for (0..side * side) |index| if (index % 13 == shape) {
            try listed.append(arena, @intCast(index));
            try moves.append(arena, .{ 0, 0, @floatFromInt(index + 1) });
        };
        target.* = .{ .vertices = listed.items, .positions = moves.items };
    }
    const nodes = [_]glb_writer.Node{
        .{ .name = "BoneA", .translation = .{ 100, 0, 0 } },
        .{ .name = "BoneB", .translation = .{ 0, 200, 0 } },
        .{ .name = "A", .mesh = 0, .skin = 0 },
        .{ .name = "B", .mesh = 0, .skin = 1 },
        .{ .name = "Plain", .mesh = 0 },
    };
    const still = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return glb_writer.encode(allocator, &.{
        .nodes = &nodes,
        .roots = &.{ 0, 1, 2, 3, 4 },
        .meshes = &.{.{ .name = "Cloth", .primitives = &.{.{ .positions = positions, .normals = normals, .joints = joints, .weights = weights, .indices = @ptrCast(corners), .targets = targets }} }},
        .skins = &.{ .{ .joints = &.{0}, .inverse_bind = &.{still} }, .{ .joints = &.{1}, .inverse_bind = &.{still} } },
    });
}

test "hostile: a small file whose one long mesh seventy skins wear is left as it is, not copied for each" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const skins = 70;
    const corners = try arena.alloc(u32, 999_999);
    for (corners, 0..) |*corner, index| corner.* = @intCast(index % 3);
    var nodes: std.ArrayList(glb_writer.Node) = .empty;
    var worn: std.ArrayList(glb_writer.Skin) = .empty;
    const still = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    for (0..skins) |index| {
        const joint = try arena.dupe(u32, &.{@intCast(index * 2)});
        try nodes.append(arena, .{ .name = "Bone", .translation = .{ @floatFromInt(index + 1), 0, 0 } });
        try nodes.append(arena, .{ .name = "Body", .mesh = 0, .skin = @intCast(index) });
        try worn.append(arena, .{ .joints = joint, .inverse_bind = &.{still} });
    }
    const roots = try arena.alloc(u32, nodes.items.len);
    for (roots, 0..) |*root, index| root.* = @intCast(index);
    const bytes = try glb_writer.encode(allocator, &.{
        .nodes = nodes.items,
        .roots = roots,
        .meshes = &.{.{ .name = "Long", .primitives = &.{.{
            .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } },
            .normals = &.{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 1 } },
            .joints = &@as([3][4]u16, @splat(@splat(0))),
            .weights = &@as([3][4]f32, @splat(.{ 1, 0, 0, 0 })),
            .indices = corners,
        }} }},
        .skins = worn.items,
    });
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try std.testing.expectEqual(@as(usize, skins), model.primitives.len);
    try std.testing.expect(model.primitives[0].mesh.vertices.ptr != model.primitives[1].mesh.vertices.ptr);
    const before = model.arena.queryCapacity();
    try std.testing.expectEqual(@as(usize, 0), (try mesh_prepare.arrange(allocator, &model)).meshes);
    try std.testing.expectEqual(before, model.arena.queryCapacity());
    try std.testing.expectEqualSlices(u32, corners, model.primitives[skins - 1].mesh.indices);
}

test "a mesh that two skins wear is arranged for each without spoiling the other" {
    var wrong: usize = 0;
    for ([_]usize{ 0, 3 }) |shapes| {
        const bytes = try twoSkins(shapes);
        defer allocator.free(bytes);
        var plain = try gltf.parse(allocator, bytes, null, null);
        defer plain.deinit();
        var arranged = try gltf.parse(allocator, bytes, null, null);
        defer arranged.deinit();
        _ = try mesh_prepare.arrange(allocator, &arranged);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (plain.primitives, arranged.primitives) |*before, *after| {
            const expected = try triangles(arena.allocator(), before);
            const actual = try triangles(arena.allocator(), after);
            for (expected, actual) |left, right| wrong += @intFromBool(!std.mem.eql(u8, left, right));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

/// One mesh of two parts worn by five nodes: skin A twice, skin B, which turns and
/// shrinks it, skin C, which rests where the file has it, and no skin at all.
fn manyWearers(shapes: usize, plain_first: bool) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const side = 24;
    var parts: [2]glb_writer.Primitive = undefined;
    for (&parts, 0..) |*part, which| {
        const positions = try arena.alloc([3]f32, side * side);
        const normals = try arena.alloc([3]f32, side * side);
        const joints = try arena.alloc([4]u16, side * side);
        const weights = try arena.alloc([4]f32, side * side);
        const colors = try arena.alloc([4]u8, side * side);
        for (positions, normals, joints, weights, colors, 0..) |*position, *normal, *joint, *weight, *color, index| {
            const x: f32 = @floatFromInt(index % side);
            const y: f32 = @floatFromInt(index / side);
            position.* = .{ x * 0.1, y * 0.1, @as(f32, @floatFromInt(which)) + 0.05 * @sin(x) };
            normal.* = .{ 0, 0, 1 };
            joint.* = .{ 0, 1, 0, 0 };
            weight.* = .{ 1 - y / side * 0.4, y / side * 0.4, 0, 0 };
            color.* = .{ @intCast(index % 251), 10, 20, 255 };
        }
        var random = std.Random.DefaultPrng.init(5 + which);
        const corners = try arena.alloc([3]u32, (side - 1) * (side - 1) * 2);
        for (0..(side - 1) * (side - 1)) |cell| {
            const at: u32 = @intCast(cell / (side - 1) * side + cell % (side - 1));
            corners[cell * 2] = .{ at, at + 1, at + side };
            corners[cell * 2 + 1] = .{ at + 1, at + side + 1, at + side };
        }
        random.random().shuffle([3]u32, corners);
        const targets = try arena.alloc(glb_writer.Target, shapes);
        for (targets, 0..) |*target, shape| {
            var listed: std.ArrayList(u32) = .empty;
            var moves: std.ArrayList([3]f32) = .empty;
            var turns: std.ArrayList([3]f32) = .empty;
            for (0..side * side) |index| if ((index / 3) % 13 == shape) {
                try listed.append(arena, @intCast(index));
                try moves.append(arena, .{ 0, 0.01, @as(f32, @floatFromInt(index % 17)) * 0.02 });
                try turns.append(arena, .{ 0.2, 0, 0 });
            };
            target.* = .{ .vertices = if (shape % 2 == 0) listed.items else null, .positions = moves.items, .normals = turns.items };
            if (shape % 2 == 1) {
                const all = try arena.alloc([3]f32, side * side);
                for (all, 0..) |*move, index| move.* = .{ 0, 0, @as(f32, @floatFromInt(index)) * 0.001 };
                const none = try arena.alloc([3]f32, side * side);
                @memset(none, @splat(0));
                target.* = .{ .positions = all, .normals = none };
            }
        }
        part.* = .{ .positions = positions, .normals = normals, .joints = joints, .weights = weights, .colors = colors, .indices = @ptrCast(corners), .targets = targets };
    }
    const wearers = [_]glb_writer.Node{
        .{ .name = "A", .mesh = 0, .skin = 0 },
        .{ .name = "B", .mesh = 0, .skin = 1 },
        .{ .name = "A again", .mesh = 0, .skin = 0 },
        .{ .name = "C", .mesh = 0, .skin = 2 },
        .{ .name = "Plain", .mesh = 0, .translation = .{ 9, 0, 0 } },
    };
    var nodes: [11]glb_writer.Node = undefined;
    for (0..3) |skin| {
        nodes[skin * 2] = .{ .name = "Root", .translation = .{ if (skin == 0) 5 else 0, if (skin == 1) 3 else 0, 0 }, .rotation = if (skin == 1) .{ 0, 0.7071068, 0, 0.7071068 } else .{ 0, 0, 0, 1 }, .scale = @splat(if (skin == 1) 0.5 else 1) };
        nodes[skin * 2 + 1] = .{ .name = "Tip", .translation = .{ if (skin == 0) 5 else 0, 1, 0 } };
    }
    for (wearers, 0..) |wearer, index| nodes[if (plain_first) 10 - index else 6 + index] = wearer;
    const still = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return glb_writer.encode(allocator, &.{
        .nodes = &nodes,
        .roots = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 },
        .meshes = &.{.{ .name = "Cloth", .primitives = &parts }},
        .skins = &.{
            .{ .joints = &.{ 0, 1 }, .inverse_bind = &.{ still, still } },
            .{ .joints = &.{ 2, 3 }, .inverse_bind = &.{ still, still } },
            .{ .joints = &.{ 4, 5 }, .inverse_bind = &.{ still, still } },
        },
    });
}

test "three skins, one at rest where the file has it, and no skin at all wear one mesh whole, and its levels" {
    const mesh_levels = @import("mesh_levels.zig");
    for ([_]usize{ 0, 6 }) |shapes| for ([_]bool{ false, true }) |plain_first| {
        const bytes = try manyWearers(shapes, plain_first);
        defer allocator.free(bytes);
        var plain = try gltf.parse(allocator, bytes, null, null);
        defer plain.deinit();
        var arranged = try gltf.parse(allocator, bytes, null, null);
        defer arranged.deinit();
        // Two parts, each once for skin A, once for B, and once for C and the plain node.
        try std.testing.expectEqual(@as(usize, 6), (try mesh_prepare.arrange(allocator, &arranged)).meshes);
        try mesh_levels.attach(allocator, &arranged, null);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (plain.primitives, arranged.primitives) |*before, *after| {
            const expected = try triangles(arena.allocator(), before);
            const actual = try triangles(arena.allocator(), after);
            for (expected, actual) |left, right| try std.testing.expectEqualSlices(u8, left, right);
            try std.testing.expect(after.levels.len > 0);
            for (after.levels) |level| try std.testing.expect(std.mem.max(u32, level.indices) < after.mesh.vertices.len);
        }
    };
}

/// A file of a few hundred bytes: a mesh of `indices` that are all the first of three
/// points, which an accessor without bytes says.
fn onePointGlb(indices: usize) ![]u8 {
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    try json.writer.print(
        \\{{"asset":{{"version":"2.0"}},"nodes":[{{"mesh":0}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":0}},"indices":1}}]}}],
        \\"accessors":[{{"componentType":5126,"type":"VEC3","count":3}},{{"componentType":5121,"type":"SCALAR","count":{d}}}]}}
    , .{indices});
    return gltf.encodeGlb(allocator, json.written(), &.{});
}

test "hostile: a small file whose million triangles meet in one point is left in its order, and at once" {
    const bytes = try onePointGlb(999_999);
    defer allocator.free(bytes);
    try std.testing.expect(bytes.len < 600);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    // Without the bound this goes on for hours.
    const sum = try mesh_prepare.arrange(allocator, &model);
    try std.testing.expectEqual(@as(usize, 1), sum.order_kept);
    try @import("mesh_levels.zig").attach(allocator, &model, null);
}

test "hostile: what a model's meshes may cost to put in order is counted over all of them" {
    const bytes = try manyWearers(0, false);
    defer allocator.free(bytes);
    // Six meshes of 576 points, about 11,000 looks each.
    for ([_]u64{ 1 << 30, 30_000, 0 }, [_]usize{ 0, 4, 6 }) |looks, kept| {
        var plain = try gltf.parse(allocator, bytes, null, null);
        defer plain.deinit();
        var model = try gltf.parse(allocator, bytes, null, null);
        defer model.deinit();
        const sum = try mesh_prepare.arrangeWithin(allocator, &model, looks);
        try std.testing.expectEqual(@as(usize, 6), sum.meshes);
        try std.testing.expectEqual(kept, sum.order_kept);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (plain.primitives, model.primitives) |*before, *after| {
            for (try triangles(arena.allocator(), before), try triangles(arena.allocator(), after)) |left, right| try std.testing.expectEqualSlices(u8, left, right);
        }
    }
}
