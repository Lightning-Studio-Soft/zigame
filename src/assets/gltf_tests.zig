const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// Where a primitive's transform puts the local origin.
fn origin(transform: math.Mat) math.Vec {
    return math.mul(math.vec4(0, 0, 0, 1), transform);
}

test "triangle .gltf: data-URI buffer, flat normals and sequential indices" {
    const json = try fixtures.triangleGltf(allocator);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();

    try expectEqual(@as(usize, 1), model.primitives.len);
    const primitive = model.primitives[0];
    try expectEqualStrings("Tri", primitive.name);
    try expectEqual(@as(usize, 3), primitive.mesh.vertexCount());
    try expectEqual(@as(usize, 1), primitive.mesh.triangleCount());
    try expect(primitive.material == null);
    for (primitive.mesh.vertices) |vertex| {
        // CCW in XY seen from +Z: the flat normal points down +Z.
        try expectApproxEqAbs(@as(f32, 0), vertex.nx, 1e-6);
        try expectApproxEqAbs(@as(f32, 0), vertex.ny, 1e-6);
        try expectApproxEqAbs(@as(f32, 1), vertex.nz, 1e-6);
    }
    try expectEqual(@as(u32, 2), primitive.mesh.indices[2]);
    try expectEqual(@as(usize, 0), model.dependencies.len);
}

test "cube .glb: normals, uvs, uint16 indices, material and embedded PNG" {
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    try expectEqual(gltf.glb_magic, std.mem.readInt(u32, glb[0..4], .little));
    try expectEqual(@as(u32, @intCast(glb.len)), std.mem.readInt(u32, glb[8..12], .little));

    var model = try gltf.parse(allocator, glb, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 1), model.primitives.len);
    const primitive = model.primitives[0];
    try expectEqualStrings("Crate", primitive.name);
    try expectEqual(@as(usize, 24), primitive.mesh.vertexCount());
    try expectEqual(@as(usize, 12), primitive.mesh.triangleCount());
    try expectEqual(@as(u32, 23), primitive.mesh.indices[35]);
    // The +Z face's first corner: normal +Z, uv (0, 1).
    const first = primitive.mesh.vertices[0];
    try expectApproxEqAbs(@as(f32, 1), first.nz, 1e-6);
    try expectApproxEqAbs(@as(f32, 0), first.u, 1e-6);
    try expectApproxEqAbs(@as(f32, 1), first.v, 1e-6);
    // Every vertex sits on the unit cube.
    for (primitive.mesh.vertices) |vertex| {
        try expectApproxEqAbs(@as(f32, 0.5), @abs(vertex.px), 1e-6);
        try expectApproxEqAbs(@as(f32, 0.5), @abs(vertex.py), 1e-6);
        try expectApproxEqAbs(@as(f32, 0.5), @abs(vertex.pz), 1e-6);
    }

    try expectEqual(@as(?u32, 0), primitive.material);
    const material = model.materials[0];
    try expectEqualStrings("Crate", material.name);
    try expectApproxEqAbs(@as(f32, 0.7), material.roughness, 1e-6);
    try expectApproxEqAbs(@as(f32, 0), material.metallic, 1e-6);
    try expectEqual(@as(?u32, 0), material.base_color_image);
    const image = model.images[0];
    try expectEqualStrings("image/png", image.mime_type);
    var decoded = try png.decode(allocator, image.bytes.?);
    defer decoded.deinit(allocator);
    try expectEqual(@as(u32, 8), decoded.width);
}

test "a parsed GLB owns its data: the source bytes can be freed afterwards" {
    const glb = try fixtures.cubeGlb(allocator);
    var model = try gltf.parse(allocator, glb, null, null);
    defer model.deinit();
    // Scribble over and free the file bytes: the model must not point into them.
    @memset(glb, 0xAA);
    allocator.free(glb);
    var decoded = try png.decode(allocator, model.images[0].bytes.?);
    defer decoded.deinit(allocator);
    try expectEqual(@as(u32, 8), decoded.height);
    try expectApproxEqAbs(@as(f32, 0.5), @abs(model.primitives[0].mesh.vertices[5].px), 1e-6);
    try expectEqual(@as(u32, 23), model.primitives[0].mesh.indices[35]);
}

test "two nodes: TRS and matrix transforms, names, the #Name selector" {
    const json = try fixtures.twoNodeGltf(allocator);
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();

    try expectEqual(@as(usize, 2), model.primitives.len);
    try expectEqualStrings("Left", model.primitives[0].name);
    try expectEqualStrings("Right", model.primitives[1].name);
    try expect(model.hasPrimitiveNamed("Right"));
    try expect(!model.hasPrimitiveNamed("Root"));
    try expect(!model.hasPrimitiveNamed("Missing"));

    const left = origin(model.primitives[0].transform);
    try expectApproxEqAbs(@as(f32, -1), left[0], 1e-5);
    try expectApproxEqAbs(@as(f32, 0), left[1], 1e-5);

    const right = origin(model.primitives[1].transform);
    try expectApproxEqAbs(@as(f32, 1), right[0], 1e-5);
    // Scale 2: the local point (1, 0, 0) lands at x = 1 + 2.
    const far = math.mul(math.vec4(1, 0, 0, 1), model.primitives[1].transform);
    try expectApproxEqAbs(@as(f32, 3), far[0], 1e-5);
    // Both share the same geometry.
    try expectEqual(@as(usize, 3), model.primitives[1].mesh.vertexCount());
    try expectEqual(@as(usize, 2), model.triangleCount());
}

test "nested nodes compose parent transforms" {
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[
        \\  {"name":"Parent","translation":[0,5,0],"scale":[2,2,2],"children":[1]},
        \\  {"name":"Child","translation":[1,0,0],"mesh":0}
        \\],
        \\"scenes":[{"nodes":[0]}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 1), model.primitives.len);
    try expectEqualStrings("Child", model.primitives[0].name);
    // Child origin: parent scale 2 applied to (1,0,0), then parent translation.
    const at = origin(model.primitives[0].transform);
    try expectApproxEqAbs(@as(f32, 2), at[0], 1e-5);
    try expectApproxEqAbs(@as(f32, 5), at[1], 1e-5);
}

test "without scenes every parentless node is a root; unnamed nodes get node<i>" {
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"mesh":0,"children":[1]},{"mesh":0},{"mesh":0}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 3), model.primitives.len);
    try expectEqualStrings("node0", model.primitives[0].name);
    try expectEqualStrings("node1", model.primitives[1].name);
    try expectEqualStrings("node2", model.primitives[2].name);
}

test "non-TRIANGLES primitives are skipped and a file with no nodes draws its meshes" {
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"name":"Mixed","primitives":[
        \\  {"attributes":{"POSITION":0},"mode":1},
        \\  {"attributes":{"POSITION":0}}
        \\]}]}
    ;
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 1), model.primitives.len);
    try expectEqualStrings("Mixed", model.primitives[0].name);
}

test "interleaved buffer views (byteStride) and normalized ubyte texcoords" {
    // Three vertices of [position f32x3 | uv u8x2 (normalized) | pad] = 16 bytes each.
    var bin: [48]u8 = undefined;
    @memset(&bin, 0);
    const positions = [3][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    const uvs = [3][2]u8{ .{ 0, 0 }, .{ 255, 0 }, .{ 0, 255 } };
    for (0..3) |vertex| {
        for (0..3) |lane| std.mem.writeInt(u32, bin[vertex * 16 + lane * 4 ..][0..4], @bitCast(positions[vertex][lane]), .little);
        bin[vertex * 16 + 12] = uvs[vertex][0];
        bin[vertex * 16 + 13] = uvs[vertex][1];
    }
    const uri = try fixtures.dataUri(allocator, &bin);
    defer allocator.free(uri);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":48,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":48,"byteStride":16}}],
        \\"accessors":[
        \\  {{"bufferView":0,"byteOffset":0,"componentType":5126,"count":3,"type":"VEC3"}},
        \\  {{"bufferView":0,"byteOffset":12,"componentType":5121,"normalized":true,"count":3,"type":"VEC2"}}
        \\],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"TEXCOORD_0":1}}}}]}}],
        \\"nodes":[{{"mesh":0}}]}}
    , .{uri});
    defer allocator.free(json);
    var model = try gltf.parse(allocator, json, null, null);
    defer model.deinit();
    const vertices = model.primitives[0].mesh.vertices;
    try expectApproxEqAbs(@as(f32, 1), vertices[1].px, 1e-6);
    try expectApproxEqAbs(@as(f32, 1), vertices[1].u, 1e-6);
    try expectApproxEqAbs(@as(f32, 0), vertices[1].v, 1e-6);
    try expectApproxEqAbs(@as(f32, 1), vertices[2].v, 1e-6);
}

/// A resolver serving one named file from memory.
const MemoryResolver = struct {
    name: []const u8,
    bytes: []const u8,
    requests: usize = 0,

    fn resolver(self: *MemoryResolver) gltf.Resolver {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, alloc: std.mem.Allocator, uri: []const u8) anyerror![]u8 {
        const self: *MemoryResolver = @ptrCast(@alignCast(ctx));
        self.requests += 1;
        if (!std.mem.eql(u8, uri, self.name)) return error.FileNotFound;
        return alloc.dupe(u8, self.bytes);
    }
};

test "external buffers and images go through the resolver and are recorded as dependencies" {
    var bin: [36]u8 = undefined;
    const positions = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (positions, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    var resolver = MemoryResolver{ .name = "tri.bin", .bytes = &bin };
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"tri.bin"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"mesh":0}]}
    ;
    var model = try gltf.parse(allocator, json, resolver.resolver(), null);
    defer model.deinit();
    try expectEqual(@as(usize, 1), resolver.requests);
    try expectEqual(@as(usize, 1), model.dependencies.len);
    try expectEqualStrings("tri.bin", model.dependencies[0]);

    // Without a resolver the same file cannot load, and the diagnostic says why.
    var diag = gltf.Diag{};
    try std.testing.expectError(error.MissingResource, gltf.parse(allocator, json, null, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "tri.bin") != null);
}

test "a JPEG image is kept like a PNG: in a data URI, in the buffer and in a file beside the model" {
    const photo = jpegSeed("420-35x27.jpg");
    const uri = try fixtures.dataUri(allocator, photo);
    defer allocator.free(uri);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":{d}}}],
        \\"images":[{{"uri":"{s}"}},{{"bufferView":0,"mimeType":"image/jpeg"}},{{"uri":"photo.jpg"}}]}}
    , .{ photo.len, photo.len, uri });
    defer allocator.free(json);
    const glb = try gltf.encodeGlb(allocator, json, photo);
    defer allocator.free(glb);
    var resolver = MemoryResolver{ .name = "photo.jpg", .bytes = photo };
    var model = try gltf.parse(allocator, glb, resolver.resolver(), null);
    defer model.deinit();
    try expectEqual(@as(usize, 3), model.images.len);
    for (model.images) |image| {
        try expectEqualStrings("image/jpeg", image.mime_type);
        try std.testing.expectEqualSlices(u8, photo, image.bytes orelse return error.ImageDropped);
    }
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "malformed files are rejected with a diagnostic" {
    var diag = gltf.Diag{};
    try std.testing.expectError(error.InvalidJson, gltf.parse(allocator, "{not json", null, &diag));
    try expect(diag.message().len > 0);

    // A GLB header that declares more bytes than it has.
    var bogus: [20]u8 = undefined;
    std.mem.writeInt(u32, bogus[0..4], gltf.glb_magic, .little);
    std.mem.writeInt(u32, bogus[4..8], 2, .little);
    std.mem.writeInt(u32, bogus[8..12], 999, .little);
    @memset(bogus[12..], 0);
    try std.testing.expectError(error.InvalidGlb, gltf.parse(allocator, &bogus, null, &diag));

    // An accessor that runs past its buffer view.
    const overrun =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}
    ;
    try std.testing.expectError(error.InvalidDocument, gltf.parse(allocator, overrun, null, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "accessors[0]") != null);

    // A sparse block naming no indices is malformed (`gltf_sparse_tests.zig`
    // has the well-formed ones and the rest of the hostile ones).
    const sparse =
        \\{"asset":{"version":"2.0"},
        \\"accessors":[{"componentType":5126,"count":3,"type":"VEC3","sparse":{"count":1}}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}
    ;
    try std.testing.expectError(error.InvalidDocument, gltf.parse(allocator, sparse, null, &diag));
    try expectEqualStrings("accessors[0].sparse has no indices", diag.message());
}

test "encodeGlb pads chunks to four bytes and round-trips" {
    const glb = try gltf.encodeGlb(allocator, "{\"asset\":{\"version\":\"2.0\"}}", "abcde");
    defer allocator.free(glb);
    try expectEqual(@as(usize, 0), glb.len % 4);
    var model = try gltf.parse(allocator, glb, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 0), model.primitives.len);
}

test "percentDecode unescapes %XX and leaves the rest alone" {
    const decoded = try gltf.percentDecode(allocator, "my%20file%2Fbin%zz");
    defer allocator.free(decoded);
    try expectEqualStrings("my file/bin%zz", decoded);
}

test "checkerPng alternates the two colours" {
    const bytes = try fixtures.checkerPng(allocator, 2, 1, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 2), image.width);
    try expectEqual(@as(u8, 255), image.rgba[0]);
    try expectEqual(@as(u8, 0), image.rgba[4]);
    try expectEqual(@as(u8, 0), image.rgba[8]);
    try expectEqual(@as(u8, 255), image.rgba[12]);
}

test "an external file the document names many times is loaded once" {
    // Found by the fuzz harness (docs/TESTING.md -> "Fuzzing"): 6 KB of JSON
    // naming one texture hundreds of times loaded it hundreds of times — a
    // file that names a 200 MB texture 300 times asked for 60 GB.
    var bin: [36]u8 = undefined;
    const positions = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (positions, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    var resolver = MemoryResolver{ .name = "tri.bin", .bytes = &bin };
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"tri.bin"},{"byteLength":36,"uri":"tri.bin"},{"byteLength":36,"uri":"tri.bin"}],
        \\"bufferViews":[{"buffer":2,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"images":[{"uri":"tri.bin"},{"uri":"tri.bin"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"mesh":0}]}
    ;
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, json, resolver.resolver(), &diag);
    defer model.deinit();
    try expectEqual(@as(usize, 1), resolver.requests);
    try expectEqual(@as(usize, 1), model.dependencies.len);
    try expectEqual(@as(usize, 3), model.triangleCount() * 3);
}

test "adversarial-b3: glTF refuses excessive animation count and sampler amplification" {
    // 600 empty animations exceeds max_animations (512).
    var many: std.Io.Writer.Allocating = .init(allocator);
    defer many.deinit();
    try many.writer.writeAll("{\"asset\":{\"version\":\"2.0\"},\"animations\":[");
    for (0..600) |index| {
        if (index > 0) try many.writer.writeByte(',');
        try many.writer.writeAll("{\"samplers\":[],\"channels\":[]}");
    }
    try many.writer.writeAll("]}");
    var diag = gltf.Diag{};
    try std.testing.expectError(error.InvalidDocument, gltf.parse(allocator, many.written(), null, &diag));

    // One 200 KB accessor referenced by 1000 samplers would amplify to >200 MB of f32s.
    const bin = try allocator.alloc(u8, 50_000 * 4);
    defer allocator.free(bin);
    @memset(bin, 0);
    var resolver = MemoryResolver{ .name = "keys.bin", .bytes = bin };
    var amp: std.Io.Writer.Allocating = .init(allocator);
    defer amp.deinit();
    try amp.writer.writeAll(
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":200000,"uri":"keys.bin"}],
        \\"bufferViews":[{"buffer":0,"byteLength":200000}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":50000,"type":"SCALAR"}],
        \\"animations":[{"samplers":[
    );
    for (0..400) |index| {
        if (index > 0) try amp.writer.writeByte(',');
        try amp.writer.writeAll("{\"input\":0,\"output\":0}");
    }
    try amp.writer.writeAll("],\"channels\":[]}]}");
    try std.testing.expectError(error.InvalidDocument, gltf.parse(allocator, amp.written(), resolver.resolver(), &diag));
}
