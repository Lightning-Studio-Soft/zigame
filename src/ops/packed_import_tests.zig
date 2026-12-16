//! Packed glTF models through the doors a person and an agent use
//! (docs/ASSETS.md → "Compressed models"): `import_asset`, `import_assets`.
//! What lands in the project is a model the engine reads.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const packed_models = @import("../assets/compressed/at_import.zig");
const zip_fixtures = @import("../assets/zip_fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const models = struct {
    const plain = @embedFile("../assets/compressed/fixtures/models/plain.glb");
    const draco = @embedFile("../assets/compressed/fixtures/models/draco_webp_bones.glb");
    const meshopt = @embedFile("../assets/compressed/fixtures/models/meshopt_copies.glb");
    const copies = @embedFile("../assets/compressed/fixtures/models/quantized.glb");
    const moss = @embedFile("../assets/compressed/fixtures/webp/lossy-larger.webp");
};

const Fixture = struct {
    scratch: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    downloads: []const u8,
    session: *Session,

    fn init() !Fixture {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        errdefer scratch.deinit();
        const held = scratch.allocator();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
        const root = try std.fs.path.join(held, &.{ base, "proj" });
        const downloads = try std.fs.path.join(held, &.{ base, "downloads" });
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .scratch = scratch, .tmp = tmp, .root = root, .downloads = downloads, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
        self.scratch.deinit();
    }

    fn write(self: *Fixture, folder: []const u8, rel: []const u8, bytes: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.scratch.allocator(), &.{ folder, rel });
        const io = blocking_io.io();
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn model(self: *Fixture, path: []const u8) !gltf.Model {
        const absolute = try self.session.project.resolve(self.scratch.allocator(), path);
        return gltf.loadFile(allocator, absolute, null);
    }

    /// Read `path` back: the engine reads it, with every triangle.
    fn expectReads(self: *Fixture, path: []const u8, want: []const u8) !void {
        var plain = try gltf.parse(allocator, want, null, null);
        defer plain.deinit();
        var got = try self.model(path);
        defer got.deinit();
        try expectEqual(plain.triangleCount(), got.triangleCount());
        for (plain.bounds().?.min, got.bounds().?.min) |one, other| try testing.expectApproxEqAbs(one, other, 2e-3);
        for (plain.bounds().?.max, got.bounds().?.max) |one, other| try testing.expectApproxEqAbs(one, other, 2e-3);
        const absolute = try self.session.project.resolve(self.scratch.allocator(), path);
        try expect(!(try packed_models.lookAt(allocator, testing.io, absolute)).any());
    }

    fn settings(self: *Fixture, path: []const u8) import_settings.Settings {
        return import_settings.read(allocator, &self.session.project, path);
    }
};

fn says(lines: []const []const u8, needle: []const u8) bool {
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

test "packed_import: a Draco and WebP model lands as a plain .glb that stands where it was dropped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.write(fixture.downloads, "Robot.glb", models.draco);
    const result = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 2, 0, -3 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqualStrings("assets/models/Robot.glb", result.asset_path);
    try expectEqualStrings("Robot", result.entity_name);
    try fixture.expectReads(result.asset_path, models.plain);
    try expect(says(result.warnings, "Robot.glb held Draco geometry, WebP textures and more than four bones to a vertex, which the import rewrote as plain glTF"));
    try expectEqualStrings("Robot.glb", fixture.settings(result.asset_path).source.text());
    // Imported again it is there already; changed, it takes its own place.
    const again = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, again);
    try expect(again.deduplicated);
    try expectEqualStrings(result.asset_path, again.asset_path);
    _ = try fixture.write(fixture.downloads, "Robot.glb", models.meshopt);
    const changed = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, changed);
    try expectEqualStrings(result.asset_path, changed.asset_path);
    try expect(!changed.deduplicated);
    try expect(says(changed.warnings, "Robot.glb is replaced"));
}

test "packed_import: a model put in the project by hand is converted where it is" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const absolute = try fixture.write(fixture.root, "assets/props/robot.glb", models.draco);
    try import_settings.write(allocator, &fixture.session.project, "assets/props/robot.glb", .{ .scale = 0.5 });
    // Named as everything in the project names it, then by its whole path.
    for ([_][]const u8{ "assets/props/robot.glb", absolute }) |path| {
        _ = try fixture.write(fixture.root, "assets/props/robot.glb", models.draco);
        const result = try fixture.session.ops().importAsset(allocator, .{ .source_path = path, .checkpoint = false });
        defer Session.freeImportResult(allocator, result);
        try expectEqualStrings("assets/props/robot.glb", result.asset_path);
        try expect(!result.deduplicated);
        try expect(!says(result.warnings, "replaced"));
        try fixture.expectReads(result.asset_path, models.plain);
        try expectEqual(@as(f32, 0.5), fixture.settings(result.asset_path).scale);
        try expectEqualStrings("robot.glb", fixture.settings(result.asset_path).source.text());
    }
    try expect(!fixture.session.project.exists("assets/models/robot.glb"));
}

/// A square that wears `moss.webp`, with its data inside the JSON.
fn mossSquare(arena: std.mem.Allocator, extent: f32) ![]const u8 {
    const positions = [_]f32{ 0, 0, 0, extent, 0, 0, 0, extent, 0, extent, extent, 0 };
    const uvs = [_]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
    const data = try std.mem.concat(arena, u8, &.{ std.mem.sliceAsBytes(&positions), std.mem.sliceAsBytes(&uvs) });
    const text = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    _ = std.base64.standard.Encoder.encode(text, data);
    return std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"TEXCOORD_0":1}},"material":0,"mode":5}}]}}],
        \\"materials":[{{"pbrMetallicRoughness":{{"baseColorTexture":{{"index":0}}}}}}],
        \\"textures":[{{"extensions":{{"EXT_texture_webp":{{"source":0}}}}}}],
        \\"images":[{{"uri":"../Textures/moss%201.webp"}}],
        \\"extensionsUsed":["EXT_texture_webp"],"extensionsRequired":["EXT_texture_webp"],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3","min":[0,0,0],"max":[{d},{d},0]}},
        \\{{"bufferView":1,"componentType":5126,"count":4,"type":"VEC2"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":32}}],
        \\"buffers":[{{"byteLength":{d},"uri":"data:application/octet-stream;base64,{s}"}}]}}
    , .{ extent, extent, data.len, text });
}

test "packed_import: the models of a kit share one unpacked picture" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.scratch.allocator();
    const inside = struct {
        fn moss(held: std.mem.Allocator, extent: f32) ![]const u8 {
            return std.mem.replaceOwned(u8, held, try mossSquare(held, extent), "../Textures/", "Textures/");
        }
    };
    const kit = try zip_fixtures.build(arena, &.{
        .{ .name = "Yard/small.gltf", .bytes = try inside.moss(arena, 1) },
        .{ .name = "Yard/large.gltf", .bytes = try inside.moss(arena, 2) },
        .{ .name = "Yard/robot.glb", .bytes = models.draco },
        .{ .name = "Yard/post.glb", .bytes = models.plain },
        .{ .name = "Yard/Textures/moss 1.webp", .bytes = models.moss },
    });
    const source = try fixture.write(fixture.downloads, "Yard.zip", kit);
    var result = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{source}, .checkpoint = false });
    defer result.deinit();
    try expectEqualStrings("", result.refused);
    for (result.skipped) |item| std.debug.print("skipped {s}: {s}\n", .{ item.name, item.reason });
    try expectEqual(@as(usize, 5), result.files.len);
    var pictures: usize = 0;
    for (result.files) |file| {
        if (file.kind == .texture) {
            pictures += 1;
            try expect(std.mem.endsWith(u8, file.path, "Textures/moss 1.png"));
        } else try expect(std.mem.endsWith(u8, file.path, ".glb"));
    }
    try expectEqual(@as(usize, 1), pictures);
    for (result.files) |file| if (std.mem.endsWith(u8, file.path, "large.glb")) {
        var model = try fixture.model(file.path);
        defer model.deinit();
        try expectEqual(@as(usize, 2), model.triangleCount());
        try expect(model.materials[0].base_color_image != null);
        try expectEqualStrings("large.gltf", fixture.settings(file.path).source.text());
    };
    try expect(says(result.warnings, "large.gltf and 1 more: held WebP textures and triangle strips, which the import rewrote as plain glTF"));
    try expect(says(result.warnings, "robot.glb: held Draco geometry"));
}

test "packed_import: several at once are converted where they are, and a broken one is named" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const one = try fixture.write(fixture.root, "assets/props/one.glb", models.draco);
    const two = try fixture.write(fixture.root, "assets/props/two.glb", models.meshopt);
    // Its first Draco mesh says it is of a version there has never been.
    const broken = try fixture.scratch.allocator().dupe(u8, models.draco);
    broken[std.mem.indexOf(u8, broken, "DRACO\x02\x02").? + 5] = 9;
    const bad = try fixture.write(fixture.downloads, "broken.glb", broken);
    var result = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{ one, two, bad }, .checkpoint = false });
    defer result.deinit();
    try expectEqual(@as(usize, 2), result.files.len);
    for (result.files, [_][]const u8{ "assets/props/one.glb", "assets/props/two.glb" }, [_][]const u8{ models.plain, models.copies }) |file, path, want| {
        try expectEqualStrings(path, file.path);
        try expect(!file.deduplicated);
        try fixture.expectReads(path, want);
    }
    try expectEqual(@as(usize, 1), result.skipped.len);
    try expectEqualStrings("broken.glb", result.skipped[0].name);
    try expectEqualStrings("it can't be read: the Draco geometry in bufferViews[0] uses a form of its format that is not read here", result.skipped[0].reason);
}

test "packed_import: a model's lamps stand in the scene with it, and its sun only where there is none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.scratch.allocator();
    const square = try std.mem.replaceOwned(u8, arena, try mossSquare(arena, 1), "../Textures/", "");
    const lit = try std.mem.concat(arena, u8, &.{
        \\{"extensions":{"KHR_lights_punctual":{"lights":[{"type":"point","intensity":4348.113,"range":6},{"type":"directional","intensity":2049}]}},
        \\"nodes":[{"mesh":0},{"name":"Lamp","translation":[0,3,0],"extensions":{"KHR_lights_punctual":{"light":0}}},{"name":"Sun","extensions":{"KHR_lights_punctual":{"light":1}}}],
        \\"scenes":[{"nodes":[0,1,2]}],
        ,
        square[1..],
    });
    // The square's own scene and nodes are the ones to leave out.
    const one_scene = try std.mem.replaceOwned(u8, arena, lit, "\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"mesh\":0}],\n", "");
    // Blender lists the lights among what a reader must know.
    const listed = "[\"EXT_texture_webp\"]";
    try expectEqual(@as(usize, 2), std.mem.count(u8, one_scene, listed));
    const lamp = try std.mem.replaceOwned(u8, arena, one_scene, listed, "[\"EXT_texture_webp\",\"KHR_lights_punctual\"]");
    const source = try fixture.write(fixture.downloads, "lamp.gltf", lamp);
    _ = try fixture.write(fixture.downloads, "moss 1.webp", models.moss);
    const kept = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, kept);
    try expect(says(kept.warnings, "it holds 2 light(s)"));
    try expect(!says(kept.warnings, "KHR_lights_punctual"));
    const result = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 2, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    const children = fixture.session.world.getChildren(result.entity.?) orelse return error.TestExpectedChildren;
    try expectEqual(@as(usize, 1), children.len);
    try expectEqualStrings("Lamp", fixture.session.world.getName(children[0]).?);
    const light = fixture.session.world.getComponent(children[0], components.LightComponent).?;
    try expectEqual(components.LightKind.point, light.kind);
    try testing.expectApproxEqAbs(@as(f32, 6.366), light.intensity, 1e-3);
    try expectEqual(@as(f32, 6), light.range);
    try expectEqual(@as(f32, 3), fixture.session.world.getComponent(children[0], components.Transform).?.position[1]);
    try expect(says(result.warnings, "1 light(s) came with it"));
    try expect(says(result.warnings, "its sun was left out, because the scene has one"));
}
