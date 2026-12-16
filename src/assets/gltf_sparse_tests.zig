//! Sparse accessors (glTF 2.0 § 3.6.2.3, docs/ASSETS.md):
//! a few listed elements over a buffer view's, or over zeros when the
//! accessor has none — what Blender writes for shape keys by default
//! (`export_try_sparse_sk`). The hostile cases each name what they broke.
const std = @import("std");
const gltf = @import("gltf.zig");
const anim_fixtures = @import("anim_fixtures.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const Mat = @import("../math/vec.zig").Mat;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// Blender 5.2.2's own export of a 5×5-vertex card (`Card`, mesh `Plane`)
/// with one shape key, `Lift`, that moves its two top-right vertices +0.5 m
/// along x: `export_try_sparse_sk` (the default) wrote both of the target's
/// accessors as sparse over zeros, indices as UNSIGNED_BYTE. Made with
/// `bpy.ops.mesh.primitive_grid_add(x_subdivisions=4, y_subdivisions=4,
/// size=2)`, the key's vertices with `co.y > 0.9 and co.x > 0` moved, then
/// `bpy.ops.export_scene.gltf(export_format='GLB', export_morph=True,
/// export_materials='NONE', export_animations=False)`.
const blender_sparse_shape_key = @embedFile("fixtures/blender-sparse-shape-key.glb");

fn parseOrPrint(bytes: []const u8) !gltf.Model {
    var diag = gltf.Diag{};
    return gltf.parse(allocator, bytes, null, &diag) catch |err| {
        std.debug.print("parse failed: {s}\n", .{diag.message()});
        return err;
    };
}

test "sparse accessors: Blender's sparse shape key loads, the listed deltas over zeros" {
    var model = try parseOrPrint(blender_sparse_shape_key);
    defer model.deinit();
    try expectEqual(@as(usize, 1), model.primitives.len);
    const primitive = model.primitives[0];
    try expectEqual(@as(usize, 25), primitive.mesh.vertices.len);
    const morph = primitive.morph orelse return error.TestExpectedMorph;
    try expectEqual(@as(usize, 1), morph.targets.len);
    try std.testing.expectEqualStrings("Lift", morph.target_names[0]);
    const deltas = morph.targets[0].positions;
    try expectEqual(@as(usize, 25), deltas.len);
    var moved: usize = 0;
    for (deltas, primitive.mesh.vertices) |delta, vertex| {
        if (delta[0] == 0 and delta[1] == 0 and delta[2] == 0) continue;
        moved += 1;
        // The top-right pair: x > 0 on Blender's top edge, which glTF's
        // y-up turns into z = -1.
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), delta[0], 1e-6);
        try expect(vertex.px > 0);
        try std.testing.expectApproxEqAbs(@as(f32, -1), vertex.pz, 1e-6);
    }
    try expectEqual(@as(usize, 2), moved);
}

/// One triangle whose POSITION base is interleaved (16-byte stride) and whose
/// sparse block, with `index_type` indices, moves `element` to (5, 6, 7).
fn triangleOverBase(index_type: u32, element: u32) ![]u8 {
    var bin: [48 + 4 + 12]u8 = undefined;
    @memset(&bin, 0);
    const positions = [3][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    for (positions, 0..) |position, vertex| {
        for (position, 0..) |lane, at| std.mem.writeInt(u32, bin[vertex * 16 + at * 4 ..][0..4], @bitCast(lane), .little);
    }
    switch (index_type) {
        5121 => bin[48] = @intCast(element),
        5123 => std.mem.writeInt(u16, bin[48..50], @intCast(element), .little),
        else => std.mem.writeInt(u32, bin[48..52], element, .little),
    }
    for ([3]f32{ 5, 6, 7 }, 0..) |lane, at| std.mem.writeInt(u32, bin[52 + at * 4 ..][0..4], @bitCast(lane), .little);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":64}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":48,"byteStride":16}},{{"buffer":0,"byteOffset":48,"byteLength":4}},{{"buffer":0,"byteOffset":52,"byteLength":12}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3",
        \\  "sparse":{{"count":1,"indices":{{"bufferView":1,"componentType":{d}}},"values":{{"bufferView":2}}}}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}],"nodes":[{{"mesh":0}}]}}
    , .{index_type});
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, &bin);
}

test "sparse accessors: listed elements replace a strided buffer view's, with each index type" {
    for ([_]u32{ 5121, 5123, 5125 }) |index_type| {
        const glb = try triangleOverBase(index_type, 1);
        defer allocator.free(glb);
        var model = try parseOrPrint(glb);
        defer model.deinit();
        // No NORMAL: the flat-normal unweld keeps one vertex per index, in order.
        const vertices = model.primitives[0].mesh.vertices;
        try expectEqual(@as(usize, 3), vertices.len);
        try expectEqual(@as(f32, 0), vertices[0].px);
        try expectEqual(@as(f32, 5), vertices[1].px);
        try expectEqual(@as(f32, 6), vertices[1].py);
        try expectEqual(@as(f32, 7), vertices[1].pz);
        try expectEqual(@as(f32, 1), vertices[2].py);
    }
}

test "sparse accessors: over zeros, normalized colours decode and the unlisted stay zero" {
    // A triangle, and COLOR_0 as normalized UNSIGNED_BYTE VEC4 with no
    // buffer view: one listed element (vertex 2, UNSIGNED_INT index).
    var bin: [36 + 4 + 4]u8 = undefined;
    const positions = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (positions, 0..) |lane, at| std.mem.writeInt(u32, bin[at * 4 ..][0..4], @bitCast(lane), .little);
    std.mem.writeInt(u32, bin[36..40], 2, .little);
    bin[40..44].* = .{ 255, 0, 51, 255 };
    const json =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":44}],
        \\"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":4},{"buffer":0,"byteOffset":40,"byteLength":4}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
        \\  {"componentType":5121,"normalized":true,"count":3,"type":"VEC4",
        \\   "sparse":{"count":1,"indices":{"bufferView":1,"componentType":5125},"values":{"bufferView":2}}}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"COLOR_0":1}}]}],"nodes":[{"mesh":0}]}
    ;
    const glb = try gltf.encodeGlb(allocator, json, &bin);
    defer allocator.free(glb);
    var model = try parseOrPrint(glb);
    defer model.deinit();
    const colors = model.primitives[0].colors orelse return error.TestExpectedColors;
    try expectEqual([4]u8{ 0, 0, 0, 0 }, colors[0]);
    try expectEqual([4]u8{ 0, 0, 0, 0 }, colors[1]);
    try expectEqual([4]u8{ 255, 0, 51, 255 }, colors[2]);
}

// ---------------------------------------------------------------------------
// Every accessor sparse: the same model, read through every consumer.

/// A GLB's JSON and BIN chunks (the fixtures are well-formed).
fn splitGlb(glb: []const u8) struct { json: []const u8, bin: []const u8 } {
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    const json = glb[20..][0..json_len];
    const rest = glb[20 + json_len ..];
    if (rest.len < 8) return .{ .json = json, .bin = &.{} };
    const bin_len = std.mem.readInt(u32, rest[0..4], .little);
    return .{ .json = json, .bin = rest[8..][0..bin_len] };
}

fn intOf(value: ?std.json.Value) i64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |i| i,
        else => 0,
    };
}

/// `glb` with every accessor that has a buffer view rewritten as a sparse
/// accessor over zeros listing ALL its elements (UNSIGNED_INT indices
/// 0..count-1, the values copied out tightly packed): a different file that
/// must load to exactly the same model.
fn everyAccessorSparse(glb: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chunks = splitGlb(glb);
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, chunks.json, .{});
    var bin: std.ArrayList(u8) = .empty;
    try bin.appendSlice(arena, chunks.bin);
    const views = &root.object.getPtr("bufferViews").?.array;
    for (root.object.get("accessors").?.array.items) |*item| {
        const accessor = &item.object;
        const view_index = accessor.get("bufferView") orelse continue;
        const view = views.items[@intCast(intOf(view_index))].object;
        const component: usize = switch (intOf(accessor.get("componentType"))) {
            5120, 5121 => 1,
            5122, 5123 => 2,
            else => 4,
        };
        const type_name = accessor.get("type").?.string;
        const lanes: usize = if (std.mem.eql(u8, type_name, "SCALAR")) 1 else if (std.mem.eql(u8, type_name, "VEC2")) 2 else if (std.mem.eql(u8, type_name, "VEC3")) 3 else if (std.mem.eql(u8, type_name, "VEC4")) 4 else 16;
        const size = component * lanes;
        const stride: usize = if (view.get("byteStride")) |s| @intCast(intOf(s)) else size;
        const start: usize = @intCast(intOf(view.get("byteOffset")) + intOf(accessor.get("byteOffset")));
        const count: usize = @intCast(intOf(accessor.get("count")));

        while (bin.items.len % 4 != 0) try bin.append(arena, 0);
        const indices_at = bin.items.len;
        for (0..count) |element| {
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @intCast(element), .little);
            try bin.appendSlice(arena, &word);
        }
        const values_at = bin.items.len;
        for (0..count) |element| try bin.appendSlice(arena, chunks.bin[start + element * stride ..][0..size]);

        const first_view = views.items.len;
        for ([2][2]usize{ .{ indices_at, count * 4 }, .{ values_at, count * size } }) |span| {
            var new_view: std.json.ObjectMap = .empty;
            try new_view.put(arena, "buffer", .{ .integer = 0 });
            try new_view.put(arena, "byteOffset", .{ .integer = @intCast(span[0]) });
            try new_view.put(arena, "byteLength", .{ .integer = @intCast(span[1]) });
            try views.append(.{ .object = new_view });
        }
        var indices: std.json.ObjectMap = .empty;
        try indices.put(arena, "bufferView", .{ .integer = @intCast(first_view) });
        try indices.put(arena, "componentType", .{ .integer = 5125 });
        var values: std.json.ObjectMap = .empty;
        try values.put(arena, "bufferView", .{ .integer = @intCast(first_view + 1) });
        var sparse: std.json.ObjectMap = .empty;
        try sparse.put(arena, "count", .{ .integer = @intCast(count) });
        try sparse.put(arena, "indices", .{ .object = indices });
        try sparse.put(arena, "values", .{ .object = values });
        _ = accessor.orderedRemove("bufferView");
        _ = accessor.orderedRemove("byteOffset");
        try accessor.put(arena, "sparse", .{ .object = sparse });
    }
    try root.object.getPtr("buffers").?.array.items[0].object.put(arena, "byteLength", .{ .integer = @intCast(bin.items.len) });
    const json = try std.json.Stringify.valueAlloc(arena, root, .{});
    return gltf.encodeGlb(allocator, json, bin.items);
}

fn expectSameBytes(comptime T: type, a: []const T, b: []const T) !void {
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}

/// What every consumer read: vertices, indices, skin influences, colours,
/// morph deltas, inverse binds, keyframe times and values.
fn expectSameModel(dense: *const gltf.Model, sparse: *const gltf.Model) !void {
    try expectEqual(dense.primitives.len, sparse.primitives.len);
    for (dense.primitives, sparse.primitives) |a, b| {
        try expectSameBytes(Vertex, a.mesh.vertices, b.mesh.vertices);
        try expectSameBytes(u32, a.mesh.indices, b.mesh.indices);
        try expectEqual(a.skin_vertices == null, b.skin_vertices == null);
        if (a.skin_vertices) |influences| try expectSameBytes(gltf.SkinVertex, influences, b.skin_vertices.?);
        try expectEqual(a.morph == null, b.morph == null);
        if (a.morph) |morph| {
            try expectEqual(morph.targets.len, b.morph.?.targets.len);
            for (morph.targets, b.morph.?.targets) |ta, tb| try expectSameBytes([3]f32, ta.positions, tb.positions);
        }
    }
    try expectEqual(dense.skins.len, sparse.skins.len);
    for (dense.skins, sparse.skins) |a, b| try expectSameBytes(Mat, a.inverse_bind, b.inverse_bind);
    try expectEqual(dense.animations.len, sparse.animations.len);
    for (dense.animations, sparse.animations) |a, b| {
        for (a.samplers, b.samplers) |sa, sb| {
            try expectSameBytes(f32, sa.times, sb.times);
            try expectSameBytes(f32, sa.values, sb.values);
        }
    }
}

test "sparse accessors: every accessor rewritten sparse loads to the same model (skin, clips, morphs)" {
    const walker = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(walker);
    const morph = try anim_fixtures.morphGlb(allocator);
    defer allocator.free(morph);
    for ([_][]const u8{ walker, morph, blender_sparse_shape_key }) |glb| {
        var dense = try parseOrPrint(glb);
        defer dense.deinit();
        const rewritten = try everyAccessorSparse(glb);
        defer allocator.free(rewritten);
        var sparse = try parseOrPrint(rewritten);
        defer sparse.deinit();
        try expectSameModel(&dense, &sparse);
    }
}

// ---------------------------------------------------------------------------
// A stranger's file: every count, offset and index checked, the diagnostic
// naming the accessor and what is wrong.

fn expectRefused(glb: []const u8, needle: []const u8) !void {
    var diag = gltf.Diag{};
    try expectError(error.InvalidDocument, gltf.parse(allocator, glb, null, &diag));
    if (std.mem.indexOf(u8, diag.message(), needle) == null) {
        std.debug.print("diag \"{s}\" does not mention \"{s}\"\n", .{ diag.message(), needle });
        return error.TestUnexpectedDiag;
    }
}

/// The triangle-over-base document with its `sparse` block replaced.
fn triangleWithSparse(sparse: []const u8) ![]u8 {
    var bin: [76]u8 = @splat(0);
    std.mem.writeInt(u16, bin[48..50], 1, .little);
    std.mem.writeInt(u16, bin[50..52], 1, .little);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":76}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":48,"byteStride":16}},{{"buffer":0,"byteOffset":48,"byteLength":4}},{{"buffer":0,"byteOffset":52,"byteLength":24}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","sparse":{s}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}],"nodes":[{{"mesh":0}}]}}
    , .{sparse});
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, &bin);
}

test "sparse accessors: an index past the accessor's count is refused by name, nothing written" {
    for ([_]u32{ 5121, 5123, 5125 }) |index_type| {
        const glb = try triangleOverBase(index_type, 3);
        defer allocator.free(glb);
        try expectRefused(glb, "accessors[0].sparse.indices[0] is 3, past the accessor's 3 elements");
    }
    // The largest index each type holds.
    const huge = try triangleOverBase(5125, std.math.maxInt(u32));
    defer allocator.free(huge);
    try expectRefused(huge, "accessors[0].sparse.indices[0] is 4294967295");
}

test "sparse accessors: hostile blocks are refused with a diagnostic" {
    const cases = [_]struct { sparse: []const u8, says: []const u8 }{
        // Indices out of the spec's strictly increasing order (1, 1).
        .{ .sparse =
        \\{"count":2,"indices":{"bufferView":1,"componentType":5123},"values":{"bufferView":2,"byteOffset":0}}
        , .says = "accessors[0].sparse.indices[1] is 1, not above the index before it (1)" },
        // More replacements than the accessor has elements.
        .{ .sparse =
        \\{"count":4,"indices":{"bufferView":1,"componentType":5121},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse: count 4 is more than the accessor's 3 elements" },
        // Indices running past their view (2 x u32 = 8 bytes in 4).
        .{ .sparse =
        \\{"count":2,"indices":{"bufferView":1,"componentType":5125},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse.indices runs past its bufferView" },
        // Values running past their view (3 x 12 bytes in 24).
        .{ .sparse =
        \\{"count":3,"indices":{"bufferView":1,"componentType":5121},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse.values runs past its bufferView" },
        // A byteOffset at the end of the view leaves nothing for one value.
        .{ .sparse =
        \\{"count":1,"indices":{"bufferView":1,"componentType":5121},"values":{"bufferView":2,"byteOffset":24}}
        , .says = "accessors[0].sparse.values runs past its bufferView" },
        // A byteOffset no file can hold.
        .{ .sparse =
        \\{"count":1,"indices":{"bufferView":1,"componentType":5121,"byteOffset":4611686018427387904},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse.indices: byteOffset 4611686018427387904 out of range" },
        .{ .sparse =
        \\{"count":-1,"indices":{"bufferView":1,"componentType":5121},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse: count -1 out of range" },
        .{ .sparse =
        \\{"count":1,"indices":{"bufferView":1,"componentType":5126},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse.indices: componentType 5126" },
        .{ .sparse =
        \\{"count":1,"indices":{"bufferView":9,"componentType":5121},"values":{"bufferView":2}}
        , .says = "bufferView 9 out of range" },
        .{ .sparse =
        \\{"count":1,"values":{"bufferView":2}}
        , .says = "accessors[0].sparse has no indices" },
        .{ .sparse =
        \\{"count":1,"indices":{"bufferView":1,"componentType":5121}}
        , .says = "accessors[0].sparse has no values" },
        .{ .sparse =
        \\{"count":1,"indices":{"componentType":5121},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse.indices has no bufferView" },
        .{ .sparse =
        \\{"indices":{"bufferView":1,"componentType":5121},"values":{"bufferView":2}}
        , .says = "accessors[0].sparse has no count" },
        .{ .sparse = "7", .says = "accessors[0].sparse is not an object" },
    };
    for (cases) |case| {
        const glb = try triangleWithSparse(case.sparse);
        defer allocator.free(glb);
        try expectRefused(glb, case.says);
    }
}
