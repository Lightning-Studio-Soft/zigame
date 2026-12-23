//! The CPU half of loading (`assets/decode.zig`) in the fast tier, through an
//! in-memory `Reader` — the same seam the GPU tests use to hand the background
//! loader a slow disk. Every path the cache takes is here: a PNG in both
//! colour spaces with and without its chain, a sidecar that decides for it, a
//! glTF whose external buffer comes through the reader too, a merged model, a
//! tile map, a material file, and the failures that answer null.
const std = @import("std");
const decode = @import("decode.zig");
const fixtures = @import("fixtures.zig");
const import_settings = @import("import_settings.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;

/// Files by absolute path, served from memory; counts every read.
const MemoryDisk = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    reads: usize = 0,

    fn deinit(self: *MemoryDisk) void {
        self.files.deinit(allocator);
    }

    fn put(self: *MemoryDisk, path: []const u8, bytes: []const u8) !void {
        try self.files.put(allocator, path, bytes);
    }

    fn reader(self: *MemoryDisk) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        _ = io;
        const self: *MemoryDisk = @ptrCast(@alignCast(ctx.?));
        self.reads += 1;
        const bytes = self.files.get(path) orelse return error.FileNotFound;
        if (bytes.len > limit) return error.StreamTooLong;
        return alloc.dupe(u8, bytes);
    }

    fn source(self: *MemoryDisk) decode.Source {
        return .{ .io = std.testing.io, .reader = self.reader(), .allocator = allocator };
    }
};

test "a PNG decodes into its whole chain, and the sidecar can turn the chain off" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const checker = try fixtures.checkerPng(allocator, 2, 8, .{ 255, 255, 255, 255 }, .{ 255, 0, 0, 255 });
    defer allocator.free(checker);
    try disk.put("/p/assets/checker.png", checker);

    var mipped = decode.decodeTexture(disk.source(), "assets/checker.png", "/p/assets/checker.png", import_settings.default, .srgb).?;
    defer mipped.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 16), mipped.chain.width());
    try std.testing.expectEqual(@as(u32, 5), mipped.chain.wanted);
    try std.testing.expectEqual(@as(u32, 5), mipped.chain.built);
    try std.testing.expectEqual(@import("mip_chain.zig").Encoding.srgb, mipped.encoding);

    var flat_settings = import_settings.default;
    flat_settings.mipmaps = false;
    flat_settings.color_space = .linear;
    var flat = decode.decodeTexture(disk.source(), "assets/checker.png", "/p/assets/checker.png", flat_settings, .srgb).?;
    defer flat.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), flat.chain.wanted);
    // The file says it holds numbers, and the file wins over the slot.
    try std.testing.expectEqual(@import("mip_chain.zig").Encoding.linear, flat.encoding);
    try std.testing.expectEqual(@as(usize, 2), disk.reads);
}

test "a JPEG decodes into the same chain as the PNG of its pixels, alone and inside a model" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const photo = jpegSeed("420-35x27.jpg");
    try disk.put("/p/assets/photo.jpg", photo);
    try disk.put("/p/assets/photo.png", @embedFile("../image/fixtures/420.png"));
    var want = decode.decodeTexture(disk.source(), "assets/photo.png", "/p/assets/photo.png", import_settings.default, .srgb).?;
    defer want.deinit(allocator);
    var got = decode.decodeTexture(disk.source(), "assets/photo.jpg", "/p/assets/photo.jpg", import_settings.default, .srgb).?;
    defer got.deinit(allocator);
    try std.testing.expectEqual(want.chain.built, got.chain.built);
    for (want.chain.levels(), got.chain.levels()) |a, b| try std.testing.expectEqualSlices(u8, a.rgba, b.rgba);

    const uri = try fixtures.dataUri(allocator, photo);
    defer allocator.free(uri);
    const model = try std.fmt.allocPrint(allocator, "{{\"asset\":{{\"version\":\"2.0\"}},\"images\":[{{\"uri\":\"{s}\"}}],\"textures\":[{{\"source\":0}}],\"materials\":[{{\"pbrMetallicRoughness\":{{\"baseColorTexture\":{{\"index\":0}}}}}}]}}", .{uri});
    defer allocator.free(model);
    try disk.put("/p/assets/sign.gltf", model);
    var sign = decode.decodeModel(disk.source(), "assets/sign.gltf", "/p/assets/sign.gltf", import_settings.default).?;
    defer sign.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), sign.textureCount());
    try std.testing.expectEqualSlices(u8, want.chain.levels()[0].rgba, sign.images[0].?.levels()[0].rgba);
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "a picture longer than a texture may be comes halved, worn as a map too" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const rgba = try allocator.alloc(u8, 16_384 * 8 * 4);
    defer allocator.free(rgba);
    @memset(rgba, 200);
    const wide = try @import("../image/png.zig").encodeRgba(allocator, 16_384, 8, rgba);
    defer allocator.free(wide);
    try disk.put("/p/assets/wide.png", wide);
    var alone = decode.decodeTexture(disk.source(), "assets/wide.png", "/p/assets/wide.png", import_settings.default, .srgb).?;
    defer alone.deinit(allocator);
    var worn = decode.decodeMap(disk.source(), "assets/wide.png", "/p/assets/wide.png", import_settings.default, .color).?;
    defer worn.deinit(allocator);
    for ([_]*const decode.DecodedTexture{ &alone, &worn }) |one| {
        try std.testing.expectEqual([2]u32{ 8192, 4 }, [2]u32{ one.chain.width(), one.chain.height() });
        try std.testing.expectEqual([2]u32{ 16_384, 8 }, one.chain.whole.?);
        try std.testing.expectEqual(@import("mip_chain.zig").Coding.rgba8, one.chain.coding);
    }
}

test "a missing file and a file that is not a PNG both answer null" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    try disk.put("/p/assets/fake.png", "not a png at all");
    try std.testing.expect(decode.decodeTexture(disk.source(), "assets/none.png", "/p/assets/none.png", import_settings.default, .srgb) == null);
    try std.testing.expect(decode.decodeTexture(disk.source(), "assets/fake.png", "/p/assets/fake.png", import_settings.default, .srgb) == null);
}

test "the sidecar is read through the reader, and a broken one answers the defaults" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    try disk.put("/p/assets/a.png.import.json", "{\"mipmaps\": false, \"filter\": \"nearest\"}");
    try disk.put("/p/assets/b.png.import.json", "{\"mipmap\": false}");
    const good = decode.readSettings(disk.source(), "/p/assets/a.png.import.json", "assets/a.png.import.json");
    try std.testing.expect(!good.mipmaps);
    try std.testing.expectEqual(import_settings.Filter.nearest, good.filter);
    const broken = decode.readSettings(disk.source(), "/p/assets/b.png.import.json", "assets/b.png.import.json");
    try std.testing.expect(broken.mipmaps);
    const none = decode.readSettings(disk.source(), "/p/assets/c.png.import.json", "assets/c.png.import.json");
    try std.testing.expect(none.mipmaps);
}

test "a glTF's external buffer comes through the same reader" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    // The fixture triangle with its data URI swapped for a file next to it.
    var floats: [36]u8 = undefined;
    for ([_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, floats[index * 4 ..][0..4], @bitCast(value), .little);
    const document =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"tri%20angle.bin"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"name":"Triangle","primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"name":"Tri","mesh":0}],"scenes":[{"nodes":[0]}],"scene":0}
    ;
    try disk.put("/p/assets/tri.gltf", document);
    const bin_path = try std.fs.path.join(allocator, &.{ "/p/assets", "tri angle.bin" });
    defer allocator.free(bin_path);
    try disk.put(bin_path, &floats);

    var model = decode.decodeModel(disk.source(), "assets/tri.gltf", "/p/assets/tri.gltf", import_settings.default).?;
    defer model.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), model.model.primitives.len);
    try std.testing.expectEqual(@as(usize, 2), disk.reads);
    try std.testing.expectEqual(@as(usize, 1), model.model.dependencies.len);
}

test "a model's outside file is read by the name the loader checked, and none above its folder" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    try disk.put("/p/assets/tri.gltf",
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"buffers":[{"byteLength":36,"uri":"%252e%252e/secret.bin"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}]}
    );
    // `%252e` is the name `%2e`, no dot: this one is outside the model's folder.
    const outside = try std.fs.path.join(allocator, &.{ "/p/assets", "../secret.bin" });
    defer allocator.free(outside);
    try disk.put(outside, std.mem.asBytes(&positions));
    try std.testing.expect(decode.decodeModel(disk.source(), "assets/tri.gltf", "/p/assets/tri.gltf", import_settings.default) == null);
    const inside = try std.fs.path.join(allocator, &.{ "/p/assets", "%2e%2e/secret.bin" });
    defer allocator.free(inside);
    try disk.put(inside, std.mem.asBytes(&positions));
    var model = decode.decodeModel(disk.source(), "assets/tri.gltf", "/p/assets/tri.gltf", import_settings.default).?;
    model.deinit(allocator);
}

test "a model's sidecar keys are applied and its embedded image is decoded" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try disk.put("/p/assets/cube.glb", cube);
    const two = try fixtures.twoNodeGltf(allocator);
    defer allocator.free(two);
    try disk.put("/p/assets/two.gltf", two);

    var scaled_settings = import_settings.default;
    scaled_settings.scale = 0.5;
    var crate = decode.decodeModel(disk.source(), "assets/cube.glb", "/p/assets/cube.glb", scaled_settings).?;
    defer crate.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), crate.textureCount());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), crate.model.bounds().?.max[1], 1e-5);

    var merged_settings = import_settings.default;
    merged_settings.merge = true;
    var merged = decode.decodeModel(disk.source(), "assets/two.gltf", "/p/assets/two.gltf", merged_settings).?;
    defer merged.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), merged.model.primitives.len);

    try std.testing.expect(decode.decodeModel(disk.source(), "assets/none.glb", "/p/assets/none.glb", import_settings.default) == null);
}

test "a tile map and a material file parse, and a broken one answers null" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    try disk.put("/p/assets/level.map", "0,1\n-1,2\n");
    try disk.put("/p/assets/ragged.map", "0,1\n2\n");
    try disk.put("/p/assets/materials/red.json", "{\"base_color\": [1, 0, 0, 1]}");
    try disk.put("/p/assets/materials/typo.json", "{\"roughnes\": 1}");

    var grid = decode.decodeTilemap(disk.source(), "assets/level.map", "/p/assets/level.map").?;
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), grid.width);
    try std.testing.expectEqual(@as(i32, 2), grid.at(1, 1));
    try std.testing.expect(decode.decodeTilemap(disk.source(), "assets/ragged.map", "/p/assets/ragged.map") == null);

    const red = decode.decodeMaterial(disk.source(), "assets/materials/red.json", "/p/assets/materials/red.json").?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), red.base_color[1], 1e-6);
    try std.testing.expect(decode.decodeMaterial(disk.source(), "assets/materials/typo.json", "/p/assets/materials/typo.json") == null);
}

test "every allocation a model decode makes can fail without leaking" {
    var disk = MemoryDisk{};
    defer disk.deinit();
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try disk.put("/p/assets/cube.glb", cube);
    var settings = import_settings.default;
    settings.scale = 2;

    const needed = blk: {
        var counting = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        const source = decode.Source{ .io = std.testing.io, .reader = disk.reader(), .allocator = counting.allocator() };
        var model = decode.decodeModel(source, "assets/cube.glb", "/p/assets/cube.glb", settings).?;
        model.deinit(counting.allocator());
        break :blk counting.alloc_index;
    };
    try std.testing.expect(needed > 10);
    for (0..needed) |fail_index| {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        const source = decode.Source{ .io = std.testing.io, .reader = disk.reader(), .allocator = failing.allocator() };
        if (decode.decodeModel(source, "assets/cube.glb", "/p/assets/cube.glb", settings)) |loaded| {
            var model = loaded;
            model.deinit(failing.allocator());
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
