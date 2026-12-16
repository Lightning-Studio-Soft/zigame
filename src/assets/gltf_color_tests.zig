//! `COLOR_0` vertex colours in the loader (docs/RENDERING.md → "Outlines"):
//! floats and normalized bytes both decode to RGBA bytes, a VEC3 is opaque,
//! the flat-normal unweld carries them per corner, a file without them has
//! none, and a malformed set is refused with its reason.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A one-triangle glTF with `COLOR_0` of the given accessor shape, optionally
/// without normals (the unweld path).
fn coloredTriangle(kind: []const u8, component: u32, normalized: bool, with_normals: bool, color_bytes: []const u8) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    const normals = [_]f32{ 0, 0, 1, 0, 0, 1, 0, 0, 1 };
    for (positions) |value| {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @bitCast(value), .little);
        try bin.appendSlice(allocator, &word);
    }
    const normals_offset = bin.items.len;
    for (normals) |value| {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @bitCast(value), .little);
        try bin.appendSlice(allocator, &word);
    }
    const colors_offset = bin.items.len;
    try bin.appendSlice(allocator, color_bytes);
    while (bin.items.len % 4 != 0) try bin.append(allocator, 0);
    const uri = try fixtures.dataUri(allocator, bin.items);
    defer allocator.free(uri);
    const normal_attribute: []const u8 = if (with_normals) ",\"NORMAL\":1" else "";
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":{d},"uri":"{s}"}}],
        \\"bufferViews":[
        \\  {{"buffer":0,"byteOffset":0,"byteLength":36}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":36}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}}],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}},
        \\  {{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}},
        \\  {{"bufferView":2,"componentType":{d},"count":3,"type":"{s}","normalized":{s}}}],
        \\"meshes":[{{"name":"Tri","primitives":[{{"attributes":{{"POSITION":0{s},"COLOR_0":2}}}}]}}],
        \\"nodes":[{{"name":"Tri","mesh":0}}],"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ bin.items.len, uri, normals_offset, colors_offset, color_bytes.len, component, kind, if (normalized) "true" else "false", normal_attribute });
}

fn floatBytes(values: []const f32) ![]u8 {
    const out = try allocator.alloc(u8, values.len * 4);
    for (values, 0..) |value, index| std.mem.writeInt(u32, out[index * 4 ..][0..4], @bitCast(value), .little);
    return out;
}

test "COLOR_0 as VEC4 floats decodes to RGBA bytes, clamped" {
    const bytes = try floatBytes(&.{ 1, 0, 0, 1, 0, 0.5, 0, 0.25, 2.0, -1.0, 0.2, 0.0 });
    defer allocator.free(bytes);
    const json = try coloredTriangle("VEC4", 5126, false, true, bytes);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    const colors = model.primitives[0].colors orelse return error.NoColors;
    try testing.expectEqual(@as(usize, 3), colors.len);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, colors[0]);
    try testing.expectEqual([4]u8{ 0, 128, 0, 64 }, colors[1]);
    try testing.expectEqual([4]u8{ 255, 0, 51, 0 }, colors[2]);
}

test "COLOR_0 as normalized VEC3 bytes is opaque; a VEC3 float too" {
    const json = try coloredTriangle("VEC3", 5121, true, true, &.{ 255, 128, 0, 10, 20, 30, 0, 0, 255 });
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    const colors = model.primitives[0].colors orelse return error.NoColors;
    try testing.expectEqual([4]u8{ 255, 128, 0, 255 }, colors[0]);
    try testing.expectEqual([4]u8{ 10, 20, 30, 255 }, colors[1]);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, colors[2]);
}

test "COLOR_0 follows the flat-normal unweld: one colour per corner" {
    const bytes = try floatBytes(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1 });
    defer allocator.free(bytes);
    const json = try coloredTriangle("VEC3", 5126, false, false, bytes);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    const primitive = model.primitives[0];
    const colors = primitive.colors orelse return error.NoColors;
    try testing.expectEqual(primitive.mesh.vertices.len, colors.len);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, colors[0]);
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, colors[1]);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, colors[2]);
}

test "a file without COLOR_0 has no colours, and an unnormalized byte set is refused" {
    const plain = try fixtures.triangleGltf(allocator);
    defer allocator.free(plain);
    var model = try gltf.parse(allocator, plain, null, null);
    defer model.deinit();
    try testing.expect(model.primitives[0].colors == null);

    const json = try coloredTriangle("VEC3", 5121, false, true, &.{ 255, 128, 0, 10, 20, 30, 0, 0, 255 });
    defer allocator.free(json);
    var diag = gltf.Diag{};
    try testing.expectError(error.InvalidDocument, gltf.parse(allocator, json, null, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "COLOR_0") != null);
}
