//! `Model.applyImport`: the model keys of an import sidecar (`scale`,
//! `up_axis`, `merge`; docs/ASSETS.md → "Import settings") acting on a parsed
//! file. Every expectation is a number worked out by hand from the fixture's
//! own vertices, so a matrix applied the wrong way round fails by name.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const rigged_simple_bytes = @embedFile("fixtures/RiggedSimple.glb");

/// The triangle (0,0,0) (1,0,0) (0,1,0) as a base64 buffer, shared by the
/// hand-written documents below.
const triangle_buffer = "data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA";

fn parseCube() !gltf.Model {
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    return gltf.parse(allocator, glb, null, null);
}

fn parseTwoNodes() !gltf.Model {
    const json = try fixtures.twoNodeGltf(allocator);
    defer allocator.free(json);
    return gltf.parse(allocator, json, null, null);
}

fn expectPoint(expected: [3]f32, actual: [3]f32) !void {
    for (0..3) |axis| try expectApproxEqAbs(expected[axis], actual[axis], 1e-5);
}

fn expectBounds(model: *const gltf.Model, min: [3]f32, max: [3]f32) !void {
    const box = model.bounds() orelse return error.NoVertices;
    try expectPoint(min, box.min);
    try expectPoint(max, box.max);
}

test "the default import options change nothing" {
    var model = try parseTwoNodes();
    defer model.deinit();
    try expect((gltf.ImportOptions{}).isNone());
    const before = model.bounds().?;
    try model.applyImport(.{});
    try expectEqual(@as(usize, 2), model.primitives.len);
    const after = model.bounds().?;
    try expectPoint(before.min, after.min);
    try expectPoint(before.max, after.max);
}

test "scale 0.01 brings a centimetre cube to a centimetre, bounds and all" {
    var model = try parseCube();
    defer model.deinit();
    try expectBounds(&model, .{ -0.5, -0.5, -0.5 }, .{ 0.5, 0.5, 0.5 });
    try model.applyImport(.{ .scale = 0.01 });
    // The vertices are untouched (a skinned mesh needs its bind pose); the
    // PLACEMENT carries the scale, exactly as the renderer composes it.
    try expectApproxEqAbs(@as(f32, 0.5), @abs(model.primitives[0].mesh.vertices[0].px), 1e-6);
    try expectBounds(&model, .{ -0.005, -0.005, -0.005 }, .{ 0.005, 0.005, 0.005 });
}

test "the import scale composes AFTER the node's own transform" {
    var model = try parseTwoNodes();
    defer model.deinit();
    try model.applyImport(.{ .scale = 2 });
    // `Right` is scale 2 then +1 on X in the file, so its origin sits at x = 1
    // in the file and at x = 2 once the whole file is doubled. Scaling first
    // and translating after would have left it at 1.
    const right = gltf.placePoint(model.primitives[1].transform, .{ 0, 0, 0 });
    try expectPoint(.{ 2, 0, 0 }, right);
    // Its far corner (1, 0, 0) is at 1 + 2 = 3 in the file, 6 here.
    try expectPoint(.{ 6, 0, 0 }, gltf.placePoint(model.primitives[1].transform, .{ 1, 0, 0 }));
}

test "up_axis z turns the file's +Z into the engine's +Y" {
    // One quad standing 2 m tall along the FILE's +Z.
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"
    ++ triangle_buffer ++
        \\"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"name":"Mast","mesh":0,"rotation":[0.70710678,0,0,0.70710678],"scale":[1,2,1]}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    // In the file: +90 degrees about X sends the triangle's +Y edge to +Z,
    // stretched to 2 — a mast along the file's up.
    try expectBounds(&model, .{ 0, 0, 0 }, .{ 1, 0, 2 });

    try model.applyImport(.{ .z_up = true });
    // In the engine: the same mast stands along +Y, and nothing moved in X.
    try expectBounds(&model, .{ 0, 0, 0 }, .{ 1, 2, 0 });
    // The rule in one point each: (x, y, z) of the file lands at (x, z, -y).
    const root = (gltf.ImportOptions{ .z_up = true }).rootMatrix();
    try expectPoint(.{ 0, 1, 0 }, gltf.placePoint(root, .{ 0, 0, 1 }));
    try expectPoint(.{ 0, 0, 1 }, gltf.placePoint(root, .{ 0, -1, 0 }));
    try expectPoint(.{ 3, 0, 0 }, gltf.placePoint(root, .{ 3, 0, 0 }));
    // ...and the scale rides the same matrix.
    const both = (gltf.ImportOptions{ .z_up = true, .scale = 0.5 }).rootMatrix();
    try expectPoint(.{ 0, 0.5, 0 }, gltf.placePoint(both, .{ 0, 0, 1 }));
}

test "merge bakes two nodes into one mesh with the node transforms in its vertices" {
    var model = try parseTwoNodes();
    defer model.deinit();
    const before = model.bounds().?;
    try model.applyImport(.{ .merge = true });

    try expectEqual(@as(usize, 1), model.primitives.len);
    const merged = model.primitives[0];
    try expectEqualStrings(gltf.merged_name, merged.name);
    try expectEqual(@as(usize, 6), merged.mesh.vertexCount());
    try expectEqual(@as(usize, 2), merged.mesh.triangleCount());
    // The placement is gone into the vertices: nothing is left to compose.
    try expectPoint(.{ 0, 0, 0 }, gltf.placePoint(merged.transform, .{ 0, 0, 0 }));
    // `Left` (-1 on X) then `Right` (scale 2, +1 on X), in file order.
    const expected = [6][3]f32{
        .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ -1, 1, 0 },
        .{ 1, 0, 0 },  .{ 3, 0, 0 }, .{ 1, 2, 0 },
    };
    for (expected, merged.mesh.vertices) |point, vertex| try expectPoint(point, .{ vertex.px, vertex.py, vertex.pz });
    // Indices were offset past the first primitive's vertices.
    try expectEqual(@as(u32, 3), merged.mesh.indices[3]);
    // The same geometry, drawn once: the box around it has not moved.
    const after = model.bounds().?;
    try expectPoint(before.min, after.min);
    try expectPoint(before.max, after.max);
}

test "merge with a scale: the bake is the node's, the scale is still the root's" {
    var model = try parseTwoNodes();
    defer model.deinit();
    try model.applyImport(.{ .merge = true, .scale = 0.5 });
    try expectEqual(@as(usize, 1), model.primitives.len);
    try expectBounds(&model, .{ -0.5, 0, 0 }, .{ 1.5, 1, 0 });
}

test "merge keeps the material of the first primitive that has one" {
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"
    ++ triangle_buffer ++
        \\"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"materials":[{"name":"Paint"},{"name":"Rust"}],
        \\"meshes":[
        \\  {"primitives":[{"attributes":{"POSITION":0}}]},
        \\  {"primitives":[{"attributes":{"POSITION":0},"material":1}]},
        \\  {"primitives":[{"attributes":{"POSITION":0},"material":0}]}
        \\],
        \\"nodes":[{"mesh":0},{"mesh":1},{"mesh":2}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try model.applyImport(.{ .merge = true });
    try expectEqual(@as(usize, 1), model.primitives.len);
    try expectEqual(@as(?u32, 1), model.primitives[0].material);
}

test "merge keeps a mirrored node's triangles facing out" {
    // The same triangle twice: as authored, and mirrored in X. A mirror flips
    // the winding, and the renderer culls by winding — baked naively, the
    // mirrored copy would show its back.
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"
    ++ triangle_buffer ++
        \\"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"name":"Plain","mesh":0},{"name":"Mirrored","mesh":0,"scale":[-1,1,1]}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try model.applyImport(.{ .merge = true });
    const mesh = model.primitives[0].mesh;
    try expectEqual(@as(usize, 2), mesh.triangleCount());
    var triangle: usize = 0;
    while (triangle < 2) : (triangle += 1) {
        var corners: [3]math.Vec = undefined;
        for (0..3) |corner| {
            const vertex = mesh.vertices[mesh.indices[triangle * 3 + corner]];
            corners[corner] = math.vec3(vertex.px, vertex.py, vertex.pz);
        }
        // The face the index order describes...
        const face = math.normalize3(math.cross3(corners[1] - corners[0], corners[2] - corners[0]));
        // ...agrees with the stored normal, which is what lighting reads.
        const stored = mesh.vertices[mesh.indices[triangle * 3]];
        const agreement = face[0] * stored.nx + face[1] * stored.ny + face[2] * stored.nz;
        try expectApproxEqAbs(@as(f32, 1), agreement, 1e-5);
    }
}

test "merge rotates normals with the node, and keeps them unit length under scale" {
    // Rotated a quarter turn about Y and stretched: the flat +Z normal of the
    // file's triangle must come out as +X, still of length 1.
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"
    ++ triangle_buffer ++
        \\"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"mesh":0,"rotation":[0,0.70710678,0,0.70710678],"scale":[3,1,1]},{"mesh":0}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try model.applyImport(.{ .merge = true });
    const turned = model.primitives[0].mesh.vertices[0];
    try expectPoint(.{ 1, 0, 0 }, .{ turned.nx, turned.ny, turned.nz });
    const plain = model.primitives[0].mesh.vertices[3];
    try expectPoint(.{ 0, 0, 1 }, .{ plain.nx, plain.ny, plain.nz });
}

test "merge leaves a skinned primitive alone, and the root still places it" {
    var model = try gltf.parse(allocator, rigged_simple_bytes, null, null);
    defer model.deinit();
    var skinned_before: usize = 0;
    for (model.primitives) |primitive| {
        if (primitive.skin != null) skinned_before += 1;
    }
    try expect(skinned_before > 0);

    try model.applyImport(.{ .merge = true, .scale = 0.25 });
    var skinned_after: usize = 0;
    for (model.primitives) |primitive| {
        if (primitive.skin == null) continue;
        skinned_after += 1;
        // Its vertices move with joints, never with a node, so baking would
        // freeze it: it keeps its bind pose and its buffer, and only the root
        // (the file-wide scale) is composed onto its placement.
        try expect(primitive.skin_vertices != null);
        try expectPoint(.{ 0.25, 0, 0 }, gltf.placePoint(primitive.transform, .{ 1, 0, 0 }));
    }
    try expectEqual(skinned_before, skinned_after);
}

test "Bounds.transformed is the box around the transformed corners" {
    const box = gltf.Bounds{ .min = .{ -1, 0, -2 }, .max = .{ 1, 3, 2 } };
    const turned = box.transformed((gltf.ImportOptions{ .z_up = true, .scale = 2 }).rootMatrix());
    // (x, y, z) -> 2 * (x, z, -y)
    try expectPoint(.{ -2, -4, -6 }, turned.min);
    try expectPoint(.{ 2, 4, 0 }, turned.max);
}
