//! What a converted model holds, against the same model exported plain. The
//! fixtures are one small scene made for this (a six-boned tube with a shape
//! key and a clip, a card, three pebbles; `PORTING.md` says how), written by
//! Blender and by gltfpack.
const std = @import("std");
const convert_mod = @import("convert.zig");
const gltf = @import("../gltf.zig");
const ktx2 = @import("ktx2.zig");
const png = @import("../../image/png.zig");
const webp = @import("webp.zig");
const Budget = @import("budget.zig").Budget;

const testing = std.testing;

const plain = @embedFile("fixtures/models/plain.glb");
/// Draco geometry, WebP pictures and up to six bones to a vertex, by Blender.
const draco_webp_bones = @embedFile("fixtures/models/draco_webp_bones.glb");
/// The same scene by gltfpack: meshopt with its filters, copies as instances.
const meshopt_copies = @embedFile("fixtures/models/meshopt_copies.glb");
const quantized = @embedFile("fixtures/models/quantized.glb");

/// Files by name, as a folder would hold them.
const Folder = struct {
    files: []const struct { name: []const u8, bytes: []const u8 } = &.{},

    fn resolver(self: *const Folder) gltf.Resolver {
        return .{ .ctx = @constCast(self), .loadFn = load };
    }

    fn load(ctx: *anyopaque, allocator: std.mem.Allocator, uri: []const u8) anyerror![]u8 {
        const self: *const Folder = @ptrCast(@alignCast(ctx));
        for (self.files) |file| if (std.mem.eql(u8, file.name, uri)) return allocator.dupe(u8, file.bytes);
        return error.FileNotFound;
    }
};

const Converted = struct {
    budget: Budget,
    arena: std.heap.ArenaAllocator,
    diag: gltf.Diag = .{},
    result: ?convert_mod.Result = null,

    fn run(self: *Converted, bytes: []const u8, folder: Folder) convert_mod.Error!void {
        self.* = .{ .budget = .init(testing.allocator), .arena = undefined };
        self.budget.bytes_left = 64 << 20;
        self.budget.work_left = 50_000_000;
        self.arena = .init(self.budget.allocator());
        self.result = try convert_mod.convert(self.arena.allocator(), &self.budget, bytes, folder.resolver(), &self.diag);
    }

    fn model(self: *Converted) !gltf.Model {
        var diag = gltf.Diag{};
        return gltf.parse(testing.allocator, self.result.?.glb, null, &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
    }
};

const Corner = struct { position: [3]f32, normal: [3]f32, uv: [2]f32, skin: gltf.SkinVertex, morph: [3]f32 };

fn cornersOf(allocator: std.mem.Allocator, model: *const gltf.Model) ![]Corner {
    var corners: std.ArrayList(Corner) = .empty;
    for (model.primitives) |primitive| for (primitive.mesh.indices) |index| {
        const vertex = primitive.mesh.vertices[index];
        try corners.append(allocator, .{
            .position = gltf.placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz }),
            .normal = .{ vertex.nx, vertex.ny, vertex.nz },
            .uv = .{ vertex.u, vertex.v },
            .skin = if (primitive.skin_vertices) |skin| skin[index] else .{},
            .morph = if (primitive.morph) |morph| morph.targets[0].positions[index] else @splat(0),
        });
    };
    return corners.toOwnedSlice(allocator);
}

fn apart(one: anytype, other: @TypeOf(one)) f32 {
    var sum: f32 = 0;
    for (one, other) |left, right| sum += (left - right) * (left - right);
    return @sqrt(sum);
}

const Allowed = struct { position: f32, normal: f32, uv: f32, weight: f32, morph: f32 };

/// Every triangle of `want` is in `got` once, within `allowed`. Packers put the
/// triangles of a mesh, and the corners of a triangle, in an order of their own.
fn expectSameShape(want: *const gltf.Model, got: *const gltf.Model, allowed: Allowed) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const wanted = try cornersOf(arena.allocator(), want);
    const given = try cornersOf(arena.allocator(), got);
    try testing.expectEqual(wanted.len, given.len);
    const taken = try arena.allocator().alloc(bool, given.len / 3);
    @memset(taken, false);
    for (0..wanted.len / 3) |index| {
        const triangle = wanted[index * 3 ..][0..3];
        const twin = for (taken, 0..) |used, other| {
            if (used) continue;
            const candidate = given[other * 3 ..][0..3];
            const same = for (0..3) |turn| {
                if (for (triangle, 0..) |corner, at| {
                    if (!near(corner, candidate[(at + turn) % 3], allowed)) break false;
                } else true) break true;
            } else false;
            if (same) break other;
        } else {
            std.debug.print("triangle {d} at {any} is not there\n", .{ index, triangle[0].position });
            return error.TestExpectedEqual;
        };
        taken[twin] = true;
    }
}

fn near(one: Corner, other: Corner, allowed: Allowed) bool {
    if (apart(one.position, other.position) > allowed.position) return false;
    if (apart(one.normal, other.normal) > allowed.normal) return false;
    if (apart(one.uv, other.uv) > allowed.uv) return false;
    if (apart(one.morph, other.morph) > allowed.morph) return false;
    for (one.skin.joints, one.skin.weights) |bone, weight| {
        var held: f32 = 0;
        for (other.skin.joints, other.skin.weights) |twin, share| if (bone == twin) {
            held += share;
        };
        if (weight > 0 and @abs(held - weight) > allowed.weight) return false;
    }
    return true;
}

/// The largest difference between two PNGs where either can be seen.
fn pictureGap(one: []const u8, other: []const u8) !u32 {
    var left = try png.decode(testing.allocator, one);
    defer left.deinit(testing.allocator);
    var right = try png.decode(testing.allocator, other);
    defer right.deinit(testing.allocator);
    try testing.expectEqual(left.width, right.width);
    try testing.expectEqual(left.height, right.height);
    var most: u32 = 0;
    for (left.rgba, right.rgba, 0..) |from, to, byte| {
        if (left.rgba[byte | 3] == 0 and right.rgba[byte | 3] == 0) continue;
        most = @max(most, @abs(@as(i32, from) - to));
    }
    return most;
}

test "compressed convert: Blender's Draco, WebP and six-bone export is the plain export" {
    var made: Converted = undefined;
    try made.run(draco_webp_bones, .{});
    defer made.arena.deinit();
    try testing.expectFmt("Draco geometry, WebP textures and more than four bones to a vertex", "{f}", .{made.result.?.found});

    var diag = gltf.Diag{};
    var want = try gltf.parse(testing.allocator, plain, null, &diag);
    defer want.deinit();
    var got = try made.model();
    defer got.deinit();
    try testing.expectEqual(190, got.triangleCount());
    try testing.expectEqual(1, got.skins.len);
    try testing.expectEqual(want.skins[0].joints.len, got.skins[0].joints.len);
    try testing.expectEqual(want.animations[0].channels.len, got.animations[0].channels.len);
    try testing.expectEqualStrings("Fat", got.primitives[0].morph.?.target_names[0]);
    // Draco kept 14 bits of a position and 10 of a normal.
    try expectSameShape(&want, &got, .{ .position = 3e-4, .normal = 2e-3, .uv = 3e-4, .weight = 1e-4, .morph = 0 });
    try testing.expectEqual(want.images.len, got.images.len);
    for (want.images, got.images) |before, after| try testing.expect(try pictureGap(before.bytes.?, after.bytes.?) <= 29);
}

test "compressed convert: gltfpack's meshopt export with instances is its plain export" {
    var made: Converted = undefined;
    try made.run(meshopt_copies, .{});
    defer made.arena.deinit();
    try testing.expectFmt("meshopt buffers and instanced meshes", "{f}", .{made.result.?.found});

    var diag = gltf.Diag{};
    var want = try gltf.parse(testing.allocator, quantized, null, &diag);
    defer want.deinit();
    var got = try made.model();
    defer got.deinit();
    try testing.expectEqual(190, got.triangleCount());
    try testing.expectEqual(5, got.primitives.len);
    try expectSameShape(&want, &got, .{ .position = 5e-4, .normal = 1.2e-2, .uv = 0, .weight = 0, .morph = 0 });
    // Nothing of what was packed came along.
    try testing.expect(made.result.?.glb.len < quantized.len + 256);
}

test "compressed convert: a plain model has nothing to undo" {
    var made: Converted = undefined;
    for ([_][]const u8{ plain, quantized }) |bytes| {
        try made.run(bytes, .{});
        defer made.arena.deinit();
        try testing.expectEqual(null, made.result);
        try testing.expect(!(try convert_mod.look(testing.allocator, bytes)).any());
    }
    try testing.expectEqual(3, (try convert_mod.look(testing.allocator, draco_webp_bones)).draco);
}

/// A `.gltf` around base64 data: `{d}` is where the buffer's bytes go.
fn document(arena: std.mem.Allocator, data: []const u8, rest: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const text = try arena.alloc(u8, encoder.calcSize(data.len));
    return std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d},"uri":"data:application/octet-stream;base64,{s}"}}],{s}}}
    , .{ data.len, encoder.encode(text, data), rest });
}

/// Five points of a flat strip: two along the bottom, three along the top.
const five_points = [_][3]f32{ .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 2, 0, 0 } };

test "compressed convert: strips and fans become triangles that face the same way" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const indices = [_]u16{ 0, 1, 2, 3, 3, 4, 4, 2 };
    const data = try std.mem.concat(arena.allocator(), u8, &.{ std.mem.sliceAsBytes(&five_points), std.mem.sliceAsBytes(&indices) });
    const cases = [_]struct { mode: u8, indexed: bool, want: []const u32 }{
        .{ .mode = 5, .indexed = false, .want = &.{ 0, 1, 2, 1, 3, 2, 2, 3, 4 } },
        .{ .mode = 6, .indexed = false, .want = &.{ 1, 2, 0, 2, 3, 0, 3, 4, 0 } },
        // The two threes and the two fours join strips: no triangle has area.
        .{ .mode = 5, .indexed = true, .want = &.{ 0, 1, 2, 1, 3, 2 } },
    };
    for (cases) |case| {
        const rest = try std.fmt.allocPrint(arena.allocator(),
            \\"bufferViews":[{{"buffer":0,"byteLength":60}},{{"buffer":0,"byteOffset":60,"byteLength":16}}],
            \\"accessors":[{{"bufferView":0,"componentType":5126,"count":5,"type":"VEC3","min":[0,0,0],"max":[2,1,0]}},
            \\{{"bufferView":1,"componentType":5123,"count":8,"type":"SCALAR"}}],
            \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"mode":{d}{s}}}]}}],"nodes":[{{"mesh":0}}],"scenes":[{{"nodes":[0]}}]
        , .{ case.mode, if (case.indexed) ",\"indices\":1" else "" });
        var made: Converted = undefined;
        try made.run(try document(arena.allocator(), data, rest), .{});
        defer made.arena.deinit();
        try testing.expectFmt("triangle strips", "{f}", .{made.result.?.found});
        var got = try made.model();
        defer got.deinit();
        const mesh = got.primitives[0].mesh;
        try testing.expectEqual(case.want.len, mesh.indices.len);
        for (case.want, mesh.indices) |want, index| {
            const vertex = mesh.vertices[index];
            try testing.expectEqual(five_points[want], [3]f32{ vertex.px, vertex.py, vertex.pz });
        }
    }
}

test "compressed convert: the four bones that pull hardest stay, and pull as one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const points = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    const joints: [3][8]u8 = @splat(.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    const weights = [3][8]f32{
        .{ 0.05, 0.3, 0.05, 0.2, 0.1, 0.2, 0.1, 0 },
        .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0, 0, 0, 0, 0, 0, 0, 0.5 },
    };
    const data = try std.mem.concat(arena.allocator(), u8, &.{ std.mem.sliceAsBytes(&points), std.mem.sliceAsBytes(&joints), std.mem.sliceAsBytes(&weights) });
    const rest =
        \\"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24,"byteStride":8},{"buffer":0,"byteOffset":60,"byteLength":96,"byteStride":32}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},
        \\{"bufferView":1,"componentType":5121,"count":3,"type":"VEC4"},{"bufferView":1,"byteOffset":4,"componentType":5121,"count":3,"type":"VEC4"},
        \\{"bufferView":2,"componentType":5126,"count":3,"type":"VEC4"},{"bufferView":2,"byteOffset":16,"componentType":5126,"count":3,"type":"VEC4"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"JOINTS_1":2,"WEIGHTS_0":3,"WEIGHTS_1":4}}]}],
        \\"skins":[{"joints":[1,2,3,4,5,6,7,8]}],"scenes":[{"nodes":[0,1,2,3,4,5,6,7,8]}],
        \\"nodes":[{"mesh":0,"skin":0},{},{},{},{},{},{},{},{}]
    ;
    var made: Converted = undefined;
    try made.run(try document(arena.allocator(), data, rest), .{});
    defer made.arena.deinit();
    var got = try made.model();
    defer got.deinit();
    const skin = got.primitives[0].skin_vertices.?;
    var held: [8]f32 = @splat(0);
    for (skin[0].joints, skin[0].weights) |bone, weight| held[bone] += weight;
    for ([_]f32{ 0, 0.375, 0, 0.25, 0.125, 0.25, 0, 0 }, held) |want, weight| try testing.expectApproxEqAbs(want, weight, 1e-6);
    try testing.expectEqual(1, skin[1].weights[0]);
    var whole: f32 = 0;
    for (skin[2].joints, skin[2].weights) |bone, weight| if (bone == 7) {
        whole += weight;
    };
    try testing.expectEqual(1, whole);
}

const one_triangle = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };

test "compressed convert: each copy of an instanced mesh is a node under the one it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const places = [_][3]f32{ .{ 10, 0, 0 }, .{ 0, 20, 0 } };
    const half = std.math.sqrt1_2;
    const turns = [_][4]f32{ .{ 0, 0, 0, 1 }, .{ 0, 0, half, half } };
    const sizes = [_][3]f32{ .{ 1, 1, 1 }, .{ 2, 2, 2 } };
    const data = try std.mem.concat(arena.allocator(), u8, &.{ std.mem.sliceAsBytes(&one_triangle), std.mem.sliceAsBytes(&places), std.mem.sliceAsBytes(&turns), std.mem.sliceAsBytes(&sizes) });
    const rest =
        \\"extensionsUsed":["EXT_mesh_gpu_instancing"],"extensionsRequired":["EXT_mesh_gpu_instancing"],
        \\"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24},{"buffer":0,"byteOffset":60,"byteLength":32},{"buffer":0,"byteOffset":92,"byteLength":24}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},
        \\{"bufferView":1,"componentType":5126,"count":2,"type":"VEC3"},{"bufferView":2,"componentType":5126,"count":2,"type":"VEC4"},{"bufferView":3,"componentType":5126,"count":2,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],"scenes":[{"nodes":[0]}],
        \\"nodes":[{"name":"Leaf","mesh":0,"translation":[0,0,5],"extensions":{"EXT_mesh_gpu_instancing":{"attributes":{"TRANSLATION":1,"ROTATION":2,"SCALE":3}}}}]
    ;
    var made: Converted = undefined;
    try made.run(try document(arena.allocator(), data, rest), .{});
    defer made.arena.deinit();
    var got = try made.model();
    defer got.deinit();
    try testing.expectEqual(2, got.primitives.len);
    try testing.expectEqual(3, got.nodes.len);
    // `mesh: "x.glb#Leaf"` draws every copy, as it drew them all before.
    try testing.expectEqualStrings("Leaf", got.primitives[1].name);
    // The second copy is twice the size and a quarter turn round.
    const corner = gltf.placePoint(got.primitives[1].transform, .{ 1, 0, 0 });
    for ([3]f32{ 0, 22, 5 }, corner) |want, value| try testing.expectApproxEqAbs(want, value, 1e-5);
    try testing.expect(std.mem.indexOf(u8, made.result.?.glb, "gpu_instancing") == null);
}

const textured =
    \\"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24}],
    \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"}],
    \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"material":0}]}],"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
;
const textured_data = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1 };

test "compressed convert: KTX2 and WebP files beside a .gltf go into the .glb as PNG" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bark = @embedFile("fixtures/ktx2/uastc-plain.ktx2");
    const moss = @embedFile("fixtures/webp/lossy-larger.webp");
    const folder = Folder{ .files = &.{ .{ .name = "pictures/bark.ktx2", .bytes = bark }, .{ .name = "moss a.webp", .bytes = moss } } };
    const rest = textured ++
        \\"extensionsUsed":["KHR_texture_basisu","EXT_texture_webp"],"extensionsRequired":["KHR_texture_basisu"],
        \\"images":[{"uri":"nowhere.png"},{"uri":"pictures/bark.ktx2"},{"uri":"moss%20a.webp","name":"Moss"}],
        \\"textures":[{"extensions":{"KHR_texture_basisu":{"source":1}}},{"extensions":{"EXT_texture_webp":{"source":2}}}],
        \\"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":1}}},{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}}]
    ;
    const text = try document(arena.allocator(), std.mem.sliceAsBytes(&textured_data), rest);
    var made: Converted = undefined;
    try made.run(text, folder);
    defer made.arena.deinit();
    try testing.expectFmt("KTX2 textures and WebP textures", "{f}", .{made.result.?.found});
    // Read with nothing beside it.
    var got = try made.model();
    defer got.deinit();
    // The picture nothing shows is not there to be missed.
    try testing.expectEqual(2, got.images.len);
    try testing.expectEqual(1, got.materials[0].base_color_image.?);
    try testing.expectEqualStrings("Moss", got.images[1].name);
    var budget = Budget.init(arena.allocator());
    for (got.images, [_][]const [4]u8{ (try ktx2.decode(arena.allocator(), &budget, bark)).pixels, (try webp.decode(arena.allocator(), &budget, moss)).pixels }) |image, pixels| {
        const shown = try png.decode(arena.allocator(), image.bytes.?);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(pixels), shown.rgba);
    }
    // One that is a PNG after all is kept, and one that is no picture is not.
    const dot = try png.encodeRgba(arena.allocator(), 1, 1, &.{ 9, 8, 7, 255 });
    var mistaken: Converted = undefined;
    try mistaken.run(text, .{ .files = &.{ .{ .name = "pictures/bark.ktx2", .bytes = dot }, folder.files[1] } });
    defer mistaken.arena.deinit();
    try testing.expect(std.mem.indexOf(u8, mistaken.result.?.glb, dot) != null);
    try testing.expect(!(try convert_mod.look(testing.allocator, mistaken.result.?.glb)).any());
    var wrong: Converted = undefined;
    defer wrong.arena.deinit();
    try testing.expectError(error.InvalidModel, wrong.run(text, .{ .files = &.{ .{ .name = "pictures/bark.ktx2", .bytes = "a letter" }, folder.files[1] } }));
    try testing.expectEqualStrings("textures[0] shows a picture that is not what it says it is", wrong.diag.message());
    // One that is missing is named.
    var missing: Converted = undefined;
    defer missing.arena.deinit();
    try testing.expectError(error.MissingFile, missing.run(text, .{ .files = folder.files[0..1] }));
    try testing.expectEqualStrings("it needs moss a.webp, which is not beside it", missing.diag.message());
}

test "compressed convert: a texture with a plain picture too keeps that one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rest = textured ++
        \\"extensionsUsed":["EXT_texture_webp"],"images":[{"uri":"a.png"},{"uri":"a.webp"}],
        \\"textures":[{"source":0,"extensions":{"EXT_texture_webp":{"source":1}}}],
        \\"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}}]
    ;
    var made: Converted = undefined;
    try made.run(try document(arena.allocator(), std.mem.sliceAsBytes(&textured_data), rest), .{});
    defer made.arena.deinit();
    try testing.expectEqual(null, made.result);
}

test "compressed convert: an extension asked for and not used is asked for no more" {
    var made: Converted = undefined;
    try made.run(
        \\{"asset":{"version":"2.0"},"extensionsUsed":["KHR_draco_mesh_compression","KHR_materials_unlit"],"extensionsRequired":["KHR_draco_mesh_compression"]}
    , .{});
    defer made.arena.deinit();
    try testing.expect(std.mem.indexOf(u8, made.result.?.glb, "draco") == null);
    try testing.expect(std.mem.indexOf(u8, made.result.?.glb, "KHR_materials_unlit") != null);
}

test "compressed convert: a model cut short anywhere, or with a byte changed, is refused in words or read" {
    var random = std.Random.DefaultPrng.init(0x5eed);
    for ([_][]const u8{ draco_webp_bones, meshopt_copies }) |whole| {
        const bytes = try testing.allocator.dupe(u8, whole);
        defer testing.allocator.free(bytes);
        var refused: usize = 0;
        for (0..120) |round| {
            @memcpy(bytes, whole);
            var length = bytes.len;
            if (round % 3 == 0) {
                length = random.random().uintLessThan(usize, bytes.len);
                // The header says the shorter length too, so what is inside is read.
                if (length >= 12) std.mem.writeInt(u32, bytes[8..12], @intCast(length), .little);
            } else for (0..1 + round % 7) |_| {
                bytes[20 + random.random().uintLessThan(usize, bytes.len - 20)] = random.random().int(u8);
            }
            var made: Converted = undefined;
            defer made.arena.deinit();
            made.run(bytes[0..length], .{}) catch |err| {
                refused += 1;
                if (err != error.OutOfMemory) try testing.expect(made.diag.message().len > 0);
            };
        }
        try testing.expect(refused > 20);
    }
}

test "compressed convert: a file that lies about its size is refused before room is made for it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { rest: []const u8, err: convert_mod.Error, says: []const u8 }{
        .{
            .rest =
            \\"bufferViews":[{"buffer":0,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5126,"count":4294967295,"type":"VEC3"}],
            \\"meshes":[{"primitives":[{"attributes":{"POSITION":0},"mode":5}]}]
            ,
            .err = error.TooComplex,
            .says = "unpacked it is more than one import may take",
        },
        .{
            .rest =
            \\"bufferViews":[{"buffer":0,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5125,"count":900000,"type":"SCALAR"}],
            \\"meshes":[{"primitives":[{"attributes":{"POSITION":0},"indices":0,"mode":6}]}]
            ,
            .err = error.InvalidModel,
            .says = "accessors[0] runs past its bytes",
        },
        .{
            .rest =
            \\"bufferViews":[{"buffer":0,"byteLength":4294967295,"extensions":{"EXT_meshopt_compression":{"buffer":0,"byteLength":36,"byteStride":4,"count":1073741823,"mode":"ATTRIBUTES"}}}],
            \\"accessors":[{"bufferView":0,"componentType":5126,"count":1,"type":"SCALAR"}],"extensionsRequired":["EXT_meshopt_compression"]
            ,
            .err = error.TooComplex,
            .says = "unpacked it is more than one import may take",
        },
        .{
            .rest =
            \\"accessors":[{"componentType":5126,"count":70000,"type":"VEC3"}],"meshes":[{"primitives":[]}],
            \\"nodes":[{"mesh":0,"extensions":{"EXT_mesh_gpu_instancing":{"attributes":{"TRANSLATION":0}}}}]
            ,
            .err = error.TooComplex,
            .says = "it places more than 65536 copies",
        },
        .{
            .rest =
            \\"bufferViews":[{"buffer":0,"byteLength":36}],"accessors":[{"componentType":5126,"count":3,"type":"VEC3"}],
            \\"meshes":[{"primitives":[{"attributes":{"POSITION":0},"extensions":{"KHR_draco_mesh_compression":{"bufferView":7,"attributes":{"POSITION":0}}}}]}]
            ,
            .err = error.InvalidModel,
            .says = "bufferViews[7] is named and is not there",
        },
    };
    for (cases) |case| {
        var made: Converted = undefined;
        defer made.arena.deinit();
        try testing.expectError(case.err, made.run(try document(arena.allocator(), std.mem.sliceAsBytes(&one_triangle), case.rest), .{}));
        try testing.expectEqualStrings(case.says, made.diag.message());
    }
    // A thousand brackets would be a thousand calls deep.
    const brackets: [1000]u8 = @splat('[');
    var deep: Converted = undefined;
    defer deep.arena.deinit();
    try testing.expectError(error.InvalidModel, deep.run("{\"extras\":" ++ brackets, .{}));
    try testing.expectEqualStrings("its JSON is nested deeper than 64 levels", deep.diag.message());
}
