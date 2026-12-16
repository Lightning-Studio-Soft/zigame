//! A glTF material's alpha test and sidedness in the loader: `alphaMode:
//! "MASK"` becomes `Material.alpha_cutoff` (`alphaCutoff`, 0.5 by default,
//! held to [0, 1]); `OPAQUE`, `BLEND` and no mode are no test (0); and
//! `doubleSided` becomes `Material.double_sided`. A character's drawn eyes and
//! mouth are cut-out decals: read as opaque they drew as black rectangles, and
//! a collar's single-sided inside drew as the outline behind it.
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

fn materialOf(material_json: []const u8) !gltf.Material {
    const json = try triangleWearing(material_json);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 1), model.materials.len);
    return model.materials[0];
}

test "alpha: MASK is an alpha test at alphaCutoff, 0.5 when the file gives none" {
    // What Blender's exporter writes for a decal whose alpha goes through a Round node.
    try testing.expectApproxEqAbs(@as(f32, 0.5), (try materialOf(
        \\{"name":"decal_eye","alphaMode":"MASK","pbrMetallicRoughness":{"baseColorFactor":[1,1,1,1]}}
    )).alpha_cutoff, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), (try materialOf(
        \\{"alphaMode":"MASK","alphaCutoff":0.3}
    )).alpha_cutoff, 1e-6);
}

test "alpha: OPAQUE, BLEND and no mode are no alpha test" {
    try testing.expectEqual(@as(f32, 0), (try materialOf(
        \\{"name":"skin","alphaMode":"OPAQUE","alphaCutoff":0.4}
    )).alpha_cutoff);
    try testing.expectEqual(@as(f32, 0), (try materialOf(
        \\{"alphaMode":"BLEND"}
    )).alpha_cutoff);
    try testing.expectEqual(@as(f32, 0), (try materialOf(
        \\{"name":"plain"}
    )).alpha_cutoff);
}

test "alpha: a stranger's cutoff is held to [0, 1], and a wrong type reads as the default" {
    try testing.expectEqual(@as(f32, 1), (try materialOf(
        \\{"alphaMode":"MASK","alphaCutoff":7}
    )).alpha_cutoff);
    try testing.expectEqual(@as(f32, 0), (try materialOf(
        \\{"alphaMode":"MASK","alphaCutoff":-2}
    )).alpha_cutoff);
    try testing.expectApproxEqAbs(@as(f32, 0.5), (try materialOf(
        \\{"alphaMode":"MASK","alphaCutoff":"half"}
    )).alpha_cutoff, 1e-6);
    try testing.expectEqual(@as(f32, 0), (try materialOf(
        \\{"alphaMode":3}
    )).alpha_cutoff);
}

test "alpha: doubleSided is read, and a material without it is single-sided" {
    try testing.expect((try materialOf(
        \\{"name":"collar","doubleSided":true}
    )).double_sided);
    try testing.expect(!(try materialOf(
        \\{"name":"skin"}
    )).double_sided);
    try testing.expect(!(try materialOf(
        \\{"doubleSided":"yes"}
    )).double_sided);
}
