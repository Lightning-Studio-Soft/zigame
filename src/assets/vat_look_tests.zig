//! A baked model's LOOK (`vat.zig`, docs/SCALE.md → "Vertex animation"):
//! every vertex carries what its primitive's material gives an entity — the
//! base colour, metal, roughness and glow `materialFromGltf` reads — so a
//! crowd that wears its model's look draws the colours and the glowing
//! accents the model has, in one draw. A primitive with no material wears the
//! renderer's default; a base-colour texture is left out (its factor stays)
//! and counted.
const std = @import("std");
const vat = @import("vat.zig");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Three triangles side by side, one primitive each: a glowing one, a metal
/// one and one with no material.
fn threeMaterials() ![]u8 {
    var bin: [3 * 36]u8 = undefined;
    for (0..3) |triangle| {
        const x: f32 = @floatFromInt(triangle * 2);
        const positions = [_]f32{ x, 0, 0, x + 1, 0, 0, x, 1, 0 };
        for (positions, 0..) |value, index| std.mem.writeInt(u32, bin[triangle * 36 + index * 4 ..][0..4], @bitCast(value), .little);
    }
    const uri = try fixtures.dataUri(allocator, &bin);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":108,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":36}},{{"buffer":0,"byteOffset":72,"byteLength":36}}],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}},
        \\  {{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3","min":[2,0,0],"max":[3,1,0]}},
        \\  {{"bufferView":2,"componentType":5126,"count":3,"type":"VEC3","min":[4,0,0],"max":[5,1,0]}}],
        \\"materials":[
        \\  {{"name":"glow","pbrMetallicRoughness":{{"baseColorFactor":[1,0.42,0.12,1],"metallicFactor":0,"roughnessFactor":0.5}},"emissiveFactor":[1,0.36,0.08],"extensions":{{"KHR_materials_emissive_strength":{{"emissiveStrength":6}}}}}},
        \\  {{"name":"steel","pbrMetallicRoughness":{{"baseColorFactor":[0.16,0.18,0.22,1],"metallicFactor":0.55,"roughnessFactor":0.34}}}}],
        \\"meshes":[{{"name":"Bug","primitives":[
        \\  {{"attributes":{{"POSITION":0}},"material":0}},
        \\  {{"attributes":{{"POSITION":1}},"material":1}},
        \\  {{"attributes":{{"POSITION":2}}}}]}}],
        \\"nodes":[{{"name":"Bug","mesh":0}}],"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{uri});
}

fn expectNear(expected: []const f32, actual: []const f32) !void {
    for (expected, actual) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-5);
}

test "vat look: every vertex wears its primitive's material — colour, metal, roughness and glow — as an entity draws it" {
    const json = try threeMaterials();
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    var baked = try vat.bake(allocator, &model, .{});
    defer baked.deinit();
    try expectEqual(@as(u32, 9), baked.vertexCount());
    // Two vec4 a vertex, after every frame, in the GPU's layout.
    try expectEqual(@as(usize, 9 * 8), baked.looks.len);
    for (0..3) |corner| {
        const glow = baked.look(@intCast(corner));
        try expectNear(&.{ 1, 0.42, 0.12 }, &glow.albedo);
        try expectNear(&.{ 6, 2.16, 0.48 }, &glow.emissive);
        try std.testing.expectApproxEqAbs(@as(f32, 0), glow.metallic, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), glow.roughness, 1e-6);

        const steel = baked.look(@intCast(3 + corner));
        try expectNear(&.{ 0.16, 0.18, 0.22 }, &steel.albedo);
        try expectNear(&.{ 0, 0, 0 }, &steel.emissive);
        try std.testing.expectApproxEqAbs(@as(f32, 0.55), steel.metallic, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.34), steel.roughness, 1e-6);

        // No material: the grey a MeshRenderer draws an untextured mesh in.
        const bare = baked.look(@intCast(6 + corner));
        try expectNear(&vat.default_look.albedo, &bare.albedo);
        try std.testing.expectApproxEqAbs(vat.default_look.roughness, bare.roughness, 1e-6);
    }
    try expectEqual(@as(u32, 0), baked.textured_primitives);
    // The bytes the GPU takes: albedo + metal, then glow + roughness.
    try expectEqual(@as(usize, 9 * 32), baked.lookBytes().len);
    try expectNear(&.{ 1, 0.42, 0.12, 0, 6, 2.16, 0.48, 0.5 }, baked.looks[0..8]);
}

test "vat look: a textured primitive keeps its factor and is counted, so the crowd can say what it leaves out" {
    const bytes = try fixtures.cubeGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    var baked = try vat.bake(allocator, &model, .{});
    defer baked.deinit();
    try expectEqual(@as(u32, 1), baked.textured_primitives);
    const factor = model.materials[model.primitives[0].material.?].base_color;
    try expectNear(factor[0..3], &baked.look(0).albedo);
}
