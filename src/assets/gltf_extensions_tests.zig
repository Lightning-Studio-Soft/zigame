//! glTF extensions (docs/ASSETS.md → "glTF extensions"): the ones the loader
//! reads change what it builds, one the file REQUIRES and the loader does not
//! read refuses the file in words that name it, and one it merely uses is left
//! out and said so once.
const std = @import("std");
const gltf = @import("gltf.zig");
const import = @import("import.zig");
const fixtures = @import("fixtures.zig");
const fixture = @import("material_fixture.zig");
const surface_layers = @import("surface_layers.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A one-triangle glTF: `head` is put before its other top-level keys (end it
/// with a comma), `material` is its one material, `node` goes inside its node.
/// Its UVs are (0, 0), (1, 0), (0, 1) and its positions the same as floats.
fn triangle(head: []const u8, material: []const u8, node: []const u8) ![]u8 {
    var bin: [60]u8 = undefined;
    const numbers = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1 };
    for (numbers, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    const uri = try fixtures.dataUri(allocator, &bin);
    defer allocator.free(uri);
    const picture = try fixtures.checkerPng(allocator, 2, 2, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(picture);
    const picture_uri = try fixtures.dataUri(allocator, picture);
    defer allocator.free(picture_uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},{s}
        \\"buffers":[{{"byteLength":60,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":24}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"}}],
        \\"images":[{{"uri":"{s}"}}],"textures":[{{"source":0}}],
        \\"materials":[{s}],
        \\"meshes":[{{"name":"Tri","primitives":[{{"attributes":{{"POSITION":0,"TEXCOORD_0":1}},"material":0}}]}}],
        \\"nodes":[{{"name":"Tri","mesh":0{s}}}]}}
    , .{ head, uri, picture_uri, material, node });
}

fn parseTriangle(head: []const u8, material: []const u8, diag: ?*gltf.Diag) !gltf.Model {
    const json = try triangle(head, material, "");
    defer allocator.free(json);
    return gltf.parse(allocator, json, null, diag);
}

fn expectHas(text: []const u8, wanted: []const []const u8) !void {
    for (wanted) |part| {
        if (std.mem.indexOf(u8, text, part) != null) continue;
        std.debug.print("\"{s}\" does not say \"{s}\"\n", .{ text, part });
        return error.TestUnexpectedResult;
    }
}

fn expectNotes(model: *const gltf.Model, wanted: []const []const []const u8) !void {
    var lines = model.notes.lines();
    for (wanted) |parts| try expectHas(lines.next() orelse return error.NothingSaid, parts);
    if (lines.next()) |extra| {
        std.debug.print("said too: {s}\n", .{extra});
        return error.TestUnexpectedResult;
    }
}

test "extensionsRequired: one the loader does not read refuses the file and names it" {
    var diag = gltf.Diag{};
    try testing.expectError(error.Unsupported, parseTriangle(
        \\"extensionsRequired":["KHR_texture_transform","KHR_node_hover"],
    , "{}", &diag));
    try expectHas(diag.message(), &.{ "KHR_node_hover", "export it again without" });
    // A name that is not one (it would reach a terminal and the chat) is not repeated.
    try testing.expectError(error.Unsupported, parseTriangle(
        \\"extensionsRequired":["EXT_\u001b[31m"],
    , "{}", &diag));
    try testing.expect(std.mem.indexOfScalar(u8, diag.message(), 0x1b) == null);
}

test "extensionsRequired: a compressed file says it needs converting, and which command does it" {
    for ([_][2][]const u8{
        .{ "KHR_draco_mesh_compression", "Draco" },
        .{ "EXT_meshopt_compression", "meshopt" },
        .{ "KHR_texture_basisu", "KTX2" },
        .{ "EXT_texture_webp", "WebP" },
    }) |row| {
        const head = try std.fmt.allocPrint(allocator, "\"extensionsRequired\":[\"{s}\"],", .{row[0]});
        defer allocator.free(head);
        var diag = gltf.Diag{};
        try testing.expectError(error.Unsupported, parseTriangle(head, "{}", &diag));
        try expectHas(diag.message(), &.{ row[1], row[0], "converting", "zigame asset <dir> add" });
    }
}

test "extensionsUsed: what is not read is one line that names it; what is read says nothing" {
    var quiet = try parseTriangle(
        \\"extensionsUsed":["KHR_texture_transform","KHR_mesh_quantization","KHR_materials_unlit","KHR_materials_emissive_strength"],
        \\"extensionsRequired":["KHR_texture_transform","KHR_mesh_quantization","KHR_materials_unlit","KHR_materials_emissive_strength"],
    , "{}", null);
    defer quiet.deinit();
    try expectNotes(&quiet, &.{});

    // Draco beside plain geometry: the plain copy is what is read, nothing is lost.
    var loud = try parseTriangle(
        \\"extensionsUsed":["KHR_materials_pbrSpecularGlossiness","KHR_draco_mesh_compression","KHR_materials_unlit","KHR_materials_dispersion"],
    , "{}", null);
    defer loud.deinit();
    try expectNotes(&loud, &.{&.{ "KHR_materials_pbrSpecularGlossiness and KHR_materials_dispersion", "without" }});

    // A stranger's list of hundreds is cut, not printed.
    var many = try parseTriangle(
        \\"extensionsUsed":["EXT_a","EXT_b","EXT_c","EXT_d","EXT_e","EXT_f","EXT_g","EXT_h"],
    , "{}", null);
    defer many.deinit();
    try expectNotes(&many, &.{&.{ "EXT_a", "and 3 more" }});
}

test "KHR_texture_transform: offset, rotation and scale are in the UVs" {
    const material =
        \\{"pbrMetallicRoughness":{"baseColorTexture":{"index":0,"extensions":{"KHR_texture_transform":
        \\{"offset":[0.25,0.5],"rotation":1.5707963267948966,"scale":[2,4]}}}}}
    ;
    var model = try parseTriangle("", material, null);
    defer model.deinit();
    // Scale, then a quarter turn (u' = v, v' = -u), then the offset.
    const wanted = [3][2]f32{ .{ 0.25, 0.5 }, .{ 0.25, -1.5 }, .{ 4.25, 0.5 } };
    for (model.primitives[0].mesh.vertices, wanted) |vertex, uv| {
        try testing.expectApproxEqAbs(uv[0], vertex.u, 1e-5);
        try testing.expectApproxEqAbs(uv[1], vertex.v, 1e-5);
    }
    try expectNotes(&model, &.{});

    // Nonsense moves nothing, and no UV is ever an infinity.
    var wild = try parseTriangle("",
        \\{"pbrMetallicRoughness":{"baseColorTexture":{"index":0,"extensions":{"KHR_texture_transform":
        \\{"offset":["a",1e300],"rotation":1e300,"scale":[1e300]}}}}}
    , null);
    defer wild.deinit();
    for (wild.primitives[0].mesh.vertices) |vertex| {
        try testing.expect(std.math.isFinite(vertex.u) and std.math.isFinite(vertex.v));
    }
}

test "the five maps of a material, their numbers, and the second UV set one of them is laid out by" {
    var model = try parseTriangle("",
        \\{"normalTexture":{"index":0,"scale":0.5},"occlusionTexture":{"index":0,"strength":0.25,"texCoord":1},
        \\"emissiveFactor":[1,1,1],"emissiveTexture":{"index":0},"pbrMetallicRoughness":
        \\{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":0}}},
        \\{"normalTexture":{"index":0,"scale":"x"},"occlusionTexture":{"index":7,"strength":9}}
    , null);
    defer model.deinit();
    const worn = model.materials[0];
    for ([_]gltf.Map{ .base_color, .metallic_roughness, .normal, .occlusion, .emissive }) |map| try testing.expectEqual(@as(?u32, 0), worn.imageOf(map));
    try testing.expectEqual(@as(f32, 0.5), worn.normal_scale);
    try testing.expectEqual(@as(f32, 0.25), worn.occlusion_strength);
    const primitive = model.primitives[0];
    try testing.expectEqual(primitive.mesh.vertices.len, primitive.uvs1.?.len);
    try testing.expect(primitive.second_uv.eql(.initOne(.occlusion)));
    // Nonsense is the default, and a picture the file has not got is no map.
    try testing.expectEqual(@as(f32, 1), model.materials[1].normal_scale);
    try testing.expectEqual(@as(f32, 1), model.materials[1].occlusion_strength);
    try testing.expectEqual(@as(?u32, null), model.materials[1].imageOf(.occlusion));
    try expectNotes(&model, &.{&.{ "occlusion", "does not hold" }});
}

test "gltf_material: a file's layers are read, held to their ranges, and their maps only where they show" {
    const names = "\"KHR_materials_clearcoat\",\"KHR_materials_sheen\",\"KHR_materials_ior\",\"KHR_materials_specular\",\"KHR_materials_transmission\",\"KHR_materials_volume\",\"KHR_materials_anisotropy\",\"KHR_materials_iridescence\",\"KHR_materials_diffuse_transmission\"";
    var model = try parseTriangle("\"extensionsRequired\":[" ++ names ++ "],\"extensionsUsed\":[" ++ names ++ "],",
        \\{"extensions":{
        \\"KHR_materials_clearcoat":{"clearcoatFactor":0.5,"clearcoatRoughnessFactor":0.25,"clearcoatTexture":{"index":0,"texCoord":1},"clearcoatNormalTexture":{"index":0,"scale":2}},
        \\"KHR_materials_sheen":{"sheenColorFactor":[0.25,0.5,1],"sheenRoughnessFactor":0.75},
        \\"KHR_materials_ior":{"ior":0},
        \\"KHR_materials_specular":{"specularFactor":0.5,"specularColorFactor":[2,1,0]},
        \\"KHR_materials_transmission":{"transmissionFactor":0.5},
        \\"KHR_materials_volume":{"thicknessFactor":3,"attenuationDistance":4,"attenuationColor":[0.5,0.25,1]},
        \\"KHR_materials_anisotropy":{"anisotropyStrength":0.5,"anisotropyRotation":3.14159265},
        \\"KHR_materials_iridescence":{"iridescenceFactor":0.5,"iridescenceIor":2,"iridescenceThicknessMinimum":200,"iridescenceThicknessMaximum":300},
        \\"KHR_materials_diffuse_transmission":{"diffuseTransmissionFactor":0.25,"diffuseTransmissionColorFactor":[0,1,0]}}},
        \\{"extensions":{"KHR_materials_clearcoat":{"clearcoatFactor":1e30,"clearcoatRoughnessFactor":"x"},
        \\"KHR_materials_sheen":{"sheenRoughnessFactor":0.5,"sheenColorTexture":{"index":0}},
        \\"KHR_materials_volume":{"attenuationDistance":-1},"KHR_materials_iridescence":[]}},
        \\{"extensions":{"KHR_materials_unlit":{},"KHR_materials_clearcoat":{"clearcoatFactor":1,"clearcoatTexture":{"index":0}}}}
    , null);
    defer model.deinit();
    try expectNotes(&model, &.{});
    const worn = model.materials[0];
    const want = surface_layers.Layers{
        .ior = 1000,
        .specular = 0.5,
        .specular_color = .{ 2, 1, 0 },
        .clearcoat = 0.5,
        .clearcoat_roughness = 0.25,
        .clearcoat_normal_scale = 2,
        .sheen_color = .{ 0.25, 0.5, 1 },
        .sheen_roughness = 0.75,
        .anisotropy = 0.5,
        .anisotropy_rotation = worn.layers.anisotropy_rotation,
        .iridescence = 0.5,
        .iridescence_ior = 2,
        .iridescence_thickness_min = 200,
        .iridescence_thickness = 300,
        .transmission = 0.5,
        .thickness = 3,
        .attenuation_distance = 4,
        .attenuation_color = .{ 0.5, 0.25, 1 },
        .diffuse_transmission = 0.25,
        .diffuse_transmission_color = .{ 0, 1, 0 },
    };
    try testing.expectEqual(want, worn.layers);
    try testing.expectApproxEqAbs(@as(f32, 180), worn.layers.anisotropy_rotation, 1e-3);
    try testing.expectEqual(@as(?u32, 0), worn.imageOf(.clearcoat));
    try testing.expectEqual(@as(?u32, 0), worn.imageOf(.clearcoat_normal));
    // The coat's map is the first to name a layout, so its is the mesh's own.
    try testing.expect(model.primitives[0].second_uv.eql(.initOne(.clearcoat_normal)));
    // A stranger's numbers are held, and a map of a layer it does not wear is none.
    const wild = model.materials[1];
    try testing.expectEqual(@as(f32, 1), wild.layers.clearcoat);
    try testing.expectEqual(@as(f32, 0), wild.layers.clearcoat_roughness);
    try testing.expectEqual(@as(f32, 0), wild.layers.attenuation_distance);
    try testing.expect(wild.layers.worn().eql(.initOne(.coat)));
    try testing.expectEqual(@as(?u32, null), wild.imageOf(.sheen_color));
    // Flat colour is nothing but itself.
    try testing.expect(model.materials[2].layers.worn().eql(.empty));
    try testing.expectEqual(@as(?u32, null), model.materials[2].imageOf(.clearcoat));
}

test "a mesh has two UV layouts: what a third would have laid out is said" {
    var model = try parseTriangle("",
        \\{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}},
        \\"emissiveFactor":[1,1,1],"emissiveTexture":{"index":0,"extensions":{"KHR_texture_transform":{"scale":[2,2]}}},
        \\"normalTexture":{"index":0,"extensions":{"KHR_texture_transform":{"scale":[3,3]}}}}
    , null);
    defer model.deinit();
    try expectNotes(&model, &.{&.{ "emissive", "third way" }});
}

test "KHR_materials_unlit: the material is flat colour" {
    var model = try parseTriangle("",
        \\{"extensions":{"KHR_materials_unlit":{}}},{"extensions":{}}
    , null);
    defer model.deinit();
    try testing.expect(model.materials[0].unlit);
    try testing.expect(!model.materials[1].unlit);
}

test "KHR_mesh_quantization: integer positions, normals and UVs are the floats they stand for" {
    // Positions as normalized shorts, normals as normalized bytes, UVs as
    // plain (not normalized) unsigned shorts put right by a texture transform.
    var bin: [48]u8 = @splat(0);
    const positions = [3][3]i16{ .{ 0, 0, 0 }, .{ 32767, 0, 0 }, .{ 0, 16384, 0 } };
    const uvs = [3][2]u16{ .{ 0, 0 }, .{ 4095, 0 }, .{ 0, 4095 } };
    for (positions, uvs, 0..) |position, uv, index| {
        for (position, 0..) |value, lane| std.mem.writeInt(i16, bin[index * 8 + lane * 2 ..][0..2], value, .little);
        bin[24 + index * 4 + 2] = 127;
        for (uv, 0..) |value, lane| std.mem.writeInt(u16, bin[36 + index * 4 + lane * 2 ..][0..2], value, .little);
    }
    const uri = try fixtures.dataUri(allocator, &bin);
    defer allocator.free(uri);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"extensionsUsed":["KHR_mesh_quantization","KHR_texture_transform"],
        \\"extensionsRequired":["KHR_mesh_quantization","KHR_texture_transform"],
        \\"buffers":[{{"byteLength":48,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":24,"byteStride":8}},{{"buffer":0,"byteOffset":24,"byteLength":12,"byteStride":4}},
        \\{{"buffer":0,"byteOffset":36,"byteLength":12,"byteStride":4}}],
        \\"accessors":[{{"bufferView":0,"componentType":5122,"normalized":true,"count":3,"type":"VEC3"}},
        \\{{"bufferView":1,"componentType":5120,"normalized":true,"count":3,"type":"VEC3"}},
        \\{{"bufferView":2,"componentType":5123,"count":3,"type":"VEC2"}}],
        \\"images":[],"textures":[{{}}],
        \\"materials":[{{"pbrMetallicRoughness":{{"baseColorTexture":{{"index":0,"extensions":{{"KHR_texture_transform":{{"scale":[0.0002442002442002442,0.0002442002442002442]}}}}}}}}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"material":0}}]}}],
        \\"nodes":[{{"mesh":0,"scale":[2,2,2]}}]}}
    , .{uri});
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    const vertices = model.primitives[0].mesh.vertices;
    try testing.expectApproxEqAbs(@as(f32, 1), vertices[1].px, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), vertices[2].py, 1e-4);
    for (vertices) |vertex| try testing.expectApproxEqAbs(@as(f32, 1), vertex.nz, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), vertices[1].u, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), vertices[2].v, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), model.bounds().?.max[0], 1e-5);
}

test "a texture only in a format the loader does not read is left out, and said once" {
    const json = try triangle(
        \\"extensionsUsed":["EXT_texture_webp"],
    , "{}", "");
    defer allocator.free(json);
    // The two textures name their picture only through the extension.
    const without = try std.mem.replaceOwned(u8, allocator, json, "\"textures\":[{\"source\":0}]", "\"textures\":[{\"extensions\":{\"EXT_texture_webp\":{\"source\":0}}}]");
    defer allocator.free(without);
    const worn = try std.mem.replaceOwned(u8, allocator, without, "\"materials\":[{}]",
        \\"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}},{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}}]
    );
    defer allocator.free(worn);
    var model = try gltf.parse(allocator, worn, null, null);
    defer model.deinit();
    try testing.expectEqual(@as(?u32, null), model.materials[0].base_color_image);
    try expectNotes(&model, &.{&.{ "WebP", "EXT_texture_webp", "untextured", "zigame asset <dir> add" }});
}

test "an import's measurements carry what the model leaves out" {
    const json = try triangle(
        \\"extensionsUsed":["KHR_materials_dispersion"],
    , "{}", "");
    defer allocator.free(json);
    const info = try import.inspect(allocator, .model, "tri.gltf", json);
    var lines = info.notes.lines();
    try expectHas(lines.next() orelse return error.NothingSaid, &.{"KHR_materials_dispersion"});
}

test "gltf_material: a file's variants are read by name, and what each primitive wears in them" {
    const spec = fixture.Spec{
        .materials = "{\"name\":\"Own\"},{\"name\":\"Blue\"},{\"name\":\"Red\"}",
        .head = "\"extensionsUsed\":[\"KHR_materials_variants\"],\"extensions\":{\"KHR_materials_variants\":{\"variants\":[{\"name\":\"Midnight\"},{\"name\":\"Beach\"},{\"name\":\"Plain\"},7]}},",
        // The same material for two, a variant that is not there, and one that is no number.
        .primitive = ",\"extensions\":{\"KHR_materials_variants\":{\"mappings\":[{\"material\":1,\"variants\":[0,9,-1,\"x\"]},{\"material\":2,\"variants\":[1]},{\"variants\":[2]},5]}}",
        .second_at = 3,
    };
    const bytes = try fixture.glb(allocator, spec);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 4), model.variants.len);
    try testing.expectEqualStrings("Beach", model.variants[1]);
    try testing.expectEqual(@as(?u32, 0), model.findVariant("midnight"));
    try testing.expectEqual(@as(?u32, null), model.findVariant("Dusk"));
    try testing.expectEqual(@as(usize, 2), model.primitives.len);
    for (model.primitives) |primitive| {
        for ([_]?u32{ null, 0, 1, 2, 3, 900 }, [_]u32{ 0, 1, 2, 0, 0, 0 }) |variant, material| {
            try testing.expectEqual(@as(?u32, material), primitive.wear(variant).material);
        }
    }
    try expectNotes(&model, &.{});

    // A material that is not there is a broken file, as it is for the primitive itself.
    var broken = spec;
    broken.primitive = ",\"extensions\":{\"KHR_materials_variants\":{\"mappings\":[{\"material\":3,\"variants\":[0]}]}}";
    const bad = try fixture.glb(allocator, broken);
    defer allocator.free(bad);
    try testing.expectError(error.InvalidDocument, gltf.parse(allocator, bad, null, null));
}
