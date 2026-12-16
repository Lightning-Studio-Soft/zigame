//! A glTF material's glow in the loader (docs/ASSETS.md): `emissiveFactor` times `KHR_materials_emissive_strength`
//! becomes `Material.emissive`, the radiance an entity — and a crowd that
//! wears its model's look — draws; a material without one emits nothing, and
//! a stranger's nonsense (a negative, a string, a short array, a strength past
//! any real light) is held to a finite, non-negative radiance.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A one-triangle glTF whose one primitive wears `materials[0]`, the given
/// material JSON.
fn triangleWearing(material_json: []const u8) ![]u8 {
    var bin: [36]u8 = undefined;
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (positions, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    const uri = try fixtures.dataUri(allocator, &bin);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":36,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}}],
        \\"materials":[{s}],
        \\"meshes":[{{"name":"Tri","primitives":[{{"attributes":{{"POSITION":0}},"material":0}}]}}],
        \\"nodes":[{{"name":"Tri","mesh":0}}],"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ uri, material_json });
}

fn emissiveOf(material_json: []const u8) ![3]f32 {
    const json = try triangleWearing(material_json);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 1), model.materials.len);
    return model.materials[0].emissive;
}

fn expectRadiance(expected: [3]f32, actual: [3]f32) !void {
    for (expected, actual) |want, got| try testing.expectApproxEqAbs(want, got, 1e-5);
}

test "emissive: emissiveFactor times KHR_materials_emissive_strength is the material's radiance" {
    // What Blender's exporter writes for an Emission Strength of 6.
    try expectRadiance(.{ 6, 2.16, 0.48 }, try emissiveOf(
        \\{"name":"glow","emissiveFactor":[1,0.36,0.08],"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":6}}}
    ));
    // The factor alone is a strength of 1.
    try expectRadiance(.{ 0.5, 0.25, 0 }, try emissiveOf(
        \\{"emissiveFactor":[0.5,0.25,0]}
    ));
}

test "emissive: a material with no emission glows not at all" {
    try expectRadiance(.{ 0, 0, 0 }, try emissiveOf(
        \\{"name":"steel","pbrMetallicRoughness":{"baseColorFactor":[0.2,0.2,0.25,1],"metallicFactor":0.5}}
    ));
    // A strength with no factor: the factor's default is black.
    try expectRadiance(.{ 0, 0, 0 }, try emissiveOf(
        \\{"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":40}}}
    ));
}

test "emissive: a stranger's numbers stay a finite, non-negative radiance" {
    // Negative lanes are black, a string lane is black, missing lanes are black.
    try expectRadiance(.{ 0, 0, 0.75 }, try emissiveOf(
        \\{"emissiveFactor":[-1,"bright",0.75]}
    ));
    try expectRadiance(.{ 0.25, 0, 0 }, try emissiveOf(
        \\{"emissiveFactor":[0.25]}
    ));
    // A negative strength glows not at all; one past any light is capped.
    try expectRadiance(.{ 0, 0, 0 }, try emissiveOf(
        \\{"emissiveFactor":[1,1,1],"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":-3}}}
    ));
    const capped = try emissiveOf(
        \\{"emissiveFactor":[1,0.5,0],"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":1e300}}}
    );
    try testing.expect(std.math.isFinite(capped[0]));
    try testing.expectEqual(gltf.max_emissive_strength, capped[0]);
    try testing.expectEqual(gltf.max_emissive_strength * 0.5, capped[1]);
    // A factor that is not an array, a strength that is not a number: ignored.
    try expectRadiance(.{ 0, 0, 0 }, try emissiveOf(
        \\{"emissiveFactor":"orange","extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":"lots"}}}
    ));
}
