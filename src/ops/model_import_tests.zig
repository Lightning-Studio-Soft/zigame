//! FBX and OBJ through the doors a person and an agent use (docs/ASSETS.md →
//! "FBX and OBJ"): `import_asset`, `import_assets`, `fetch_asset`. What lands
//! in the project is a `.glb`, measured.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const asset_ops = @import("asset_ops.zig");
const components = @import("../components/mod.zig");
const fbx = @import("../assets/fbx.zig");
const fbx_fixtures = @import("../assets/fbx_fixtures.zig");
const fixtures = @import("../assets/fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const zip_fixtures = @import("../assets/zip_fixtures.zig");
const update = @import("../package/update.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const Fixture = struct {
    scratch: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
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
        session.asset_host.converter = fbx.convert;
        return .{ .scratch = scratch, .tmp = tmp, .downloads = downloads, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
        self.scratch.deinit();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.scratch.allocator();
    }

    fn drop(self: *Fixture, rel: []const u8, bytes: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena(), &.{ self.downloads, rel });
        const io = blocking_io.io();
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn model(self: *Fixture, path: []const u8) !gltf.Model {
        const absolute = try self.session.project.resolve(self.arena(), path);
        return gltf.loadFile(allocator, absolute, null);
    }

    /// How many files of `extension` the project's assets hold.
    fn count(self: *Fixture, extension: []const u8) !usize {
        const list = try self.session.ops().listAssets(allocator);
        defer Session.freeAssetSummaries(allocator, list);
        var found: usize = 0;
        for (list) |summary| {
            if (std.mem.endsWith(u8, summary.path, extension)) found += 1;
        }
        return found;
    }
};

fn says(lines: []const []const u8, needle: []const u8) bool {
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

fn box(fixture: *Fixture, options: fbx_fixtures.Box) ![]const u8 {
    return fbx_fixtures.box(fixture.arena(), options);
}

test "model_import: an .fbx becomes a .glb in metres, standing where it was dropped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.drop("Crate.fbx", try box(&fixture, .{ .z_up = true }));
    const result = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 2, 0, -3 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqualStrings("assets/models/Crate.glb", result.asset_path);
    try expectEqualStrings("Crate", result.entity_name);
    for ([3]f32{ 1, 2, 0.5 }, result.size.?) |want, have| try testing.expectApproxEqAbs(want, have, 1e-4);
    try expectEqual(@as(f32, 1), result.scale);
    const transform = fixture.session.world.getComponent(result.entity.?, components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 0), transform.position[1], 1e-4);
    try expectEqual(@as(f32, 1), transform.scale[0]);
    // Nothing the engine can't read is left behind, and the sidecar says where
    // it came from.
    try expectEqual(@as(usize, 0), try fixture.count(".fbx"));
    try expectEqualStrings("Crate.fbx", import_settings.read(allocator, &fixture.session.project, result.asset_path).source.text());
    try expect(says(result.warnings, "Crate.fbx was converted"));
}

test "model_import: a building the file says is 150 m long stays 150 m" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.drop("Hall.fbx", try box(&fixture, .{ .size = .{ 15000, 2000, 3000 } }));
    // The second time, the file is already there.
    for (0..2) |_| {
        const result = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
        defer Session.freeImportResult(allocator, result);
        try testing.expectApproxEqAbs(@as(f32, 150), result.size.?[0], 1e-2);
        const transform = fixture.session.world.getComponent(result.entity.?, components.Transform).?;
        try expectEqual(@as(f32, 1), transform.scale[0]);
    }
}

test "model_import: an .obj says no unit, so its size is read as a .glb's is" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.drop("sign/square.mtl", fbx_fixtures.square_mtl);
    const sign = try fixture.drop("sign/sign.obj", fbx_fixtures.square_obj);
    const small = try fixture.session.ops().importAsset(allocator, .{ .source_path = sign, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, small);
    try expectEqualStrings("assets/models/sign.glb", small.asset_path);
    try testing.expectApproxEqAbs(@as(f32, 1), small.size.?[0], 1e-4);
    var model = try fixture.model(small.asset_path);
    defer model.deinit();
    try expectEqualStrings("Red", model.materials[0].name);

    const tall = try fixture.drop("man.obj", "v 0 0 0\nv 50 0 0\nv 0 180 0\nf 1 2 3\n");
    const man = try fixture.session.ops().importAsset(allocator, .{ .source_path = tall, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, man);
    try testing.expectApproxEqAbs(@as(f32, 1.8), man.size.?[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.01), import_settings.read(allocator, &fixture.session.project, man.asset_path).scale, 1e-6);
}

test "model_import: the same .fbx changed and imported again replaces its .glb, wherever it is used" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.drop("Crate.fbx", try box(&fixture, .{}));
    const first = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .fit_height = 4, .checkpoint = false });
    defer Session.freeImportResult(allocator, first);
    _ = try fixture.drop("Crate.fbx", try box(&fixture, .{ .color = .{ 0, 1, 0 } }));
    const again = try fixture.session.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, again);
    try expectEqualStrings(first.asset_path, again.asset_path);
    try expect(!again.deduplicated);
    try expect(says(again.warnings, "replaced"));
    try expectEqual(@as(usize, 1), try fixture.count(".glb"));
    // The size it was given stays.
    try testing.expectApproxEqAbs(@as(f32, 4), again.size.?[1], 1e-3);
    var model = try fixture.model(again.asset_path);
    defer model.deinit();
    try expectEqual(@as(f32, 1), model.materials[0].base_color[1]);

    // And through the door that takes many files.
    _ = try fixture.drop("Crate.fbx", try box(&fixture, .{ .color = .{ 0, 0, 1 } }));
    var many = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{source}, .checkpoint = false });
    defer many.deinit();
    try expectEqual(@as(usize, 1), many.files.len);
    try expectEqualStrings(first.asset_path, many.files[0].path);
    try expect(!many.files[0].deduplicated);
    try expectEqual(@as(usize, 1), try fixture.count(".glb"));
    try testing.expectApproxEqAbs(@as(f32, 2), import_settings.read(allocator, &fixture.session.project, first.asset_path).scale, 1e-6);
}

test "model_import: a file that only says it is an .fbx is refused with a reason, and nothing is kept" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.drop("Crate.fbx", "Kaydara FBX Binary");
    try testing.expectError(error.InvalidField, fixture.session.ops().importAsset(allocator, .{ .source_path = source }));
    var many = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{source} });
    defer many.deinit();
    try expectEqual(@as(usize, 0), many.files.len);
    try expectEqual(@as(usize, 1), many.skipped.len);
    try expect(std.mem.indexOf(u8, many.skipped[0].reason, "can't be read") != null);
    try expectEqual(@as(usize, 0), try fixture.count(".glb"));
}

// ─── Kits ───────────────────────────────────────────────────────────────────

test "model_import: a kit of .fbx files shares one texture between its .glb files" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const atlas = try fixtures.checkerPng(fixture.arena(), 2, 4, .{ 200, 60, 40, 255 }, .{ 40, 160, 60, 255 });
    const archive = try zip_fixtures.build(fixture.arena(), &.{
        .{ .name = "forest/Models/crate.fbx", .bytes = try box(&fixture, .{ .texture = "atlas.png", .normal_map = "atlas_n.png" }) },
        .{ .name = "forest/Models/chest.fbx", .bytes = try box(&fixture, .{ .name = "Chest", .size = .{ 80, 60, 50 }, .texture = "C:\\\\art\\\\atlas.png", .normal_map = "atlas_n.png" }) },
        .{ .name = "forest/Models/sign.obj", .bytes = fbx_fixtures.square_obj },
        .{ .name = "forest/Models/square.mtl", .bytes = fbx_fixtures.square_mtl },
        .{ .name = "forest/Textures/Atlas.png", .bytes = atlas },
        .{ .name = "forest/forest.unitypackage", .bytes = "?" },
    });
    const path = try fixture.drop("forest.zip", archive);
    var result = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{path}, .checkpoint = false });
    defer result.deinit();
    try expectEqualStrings("", result.refused);
    for ([_][]const u8{ "crate", "chest", "sign" }) |name| {
        const at = try std.fmt.allocPrint(fixture.arena(), "assets/forest/Models/{s}.glb", .{name});
        try expect(fixture.session.project.exists(at));
        try expect(import_settings.read(allocator, &fixture.session.project, at).source.length > 0);
    }
    // Beside the models once, named by both, held in neither.
    for ([_][]const u8{ "assets/forest/Models/crate.glb", "assets/forest/Models/chest.glb" }) |at| {
        var model = try fixture.model(at);
        defer model.deinit();
        try expectEqual(@as(usize, 1), model.dependencies.len);
        try expectEqualStrings("atlas.png", model.dependencies[0]);
    }
    // One thing left behind: the Unity package. Not the .mtl, which was read.
    try expectEqual(@as(usize, 1), result.skipped.len);
    try expect(std.mem.indexOf(u8, result.skipped[0].name, "*.unitypackage") != null);
    // What two models have in common is said once.
    var said: usize = 0;
    for (result.warnings) |line| {
        if (std.mem.indexOf(u8, line, "normal atlas_n.png") != null) said += 1;
    }
    try expectEqual(@as(usize, 1), said);
    try expect(says(result.warnings, "and 1 more"));

    // The same kit again makes the same bytes, so nothing is written and no second folder.
    var again = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{path}, .checkpoint = false });
    defer again.deinit();
    try expectEqual(result.files.len, again.files.len);
    for (again.files, result.files) |second, first| {
        try expect(second.deduplicated);
        try expectEqualStrings(first.path, second.path);
    }
    try expectEqual(@as(usize, 3), try fixture.count(".glb"));
}

test "model_import: a model a kit ships as .glb too is taken once, as the .glb" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    const crate = try box(&fixture, .{});
    const archive = try zip_fixtures.build(fixture.arena(), &.{
        .{ .name = "kit/Models/GLB format/block.glb", .bytes = cube },
        .{ .name = "kit/Models/FBX format/block.fbx", .bytes = crate },
        .{ .name = "kit/Models/OBJ format/block.obj", .bytes = fbx_fixtures.square_obj },
        .{ .name = "kit/Models/FBX format/crate.fbx", .bytes = crate },
        .{ .name = "kit/Models/OBJ format/crate.obj", .bytes = fbx_fixtures.square_obj },
    });
    const path = try fixture.drop("kit.zip", archive);
    var result = try fixture.session.ops().importAssets(allocator, .{ .sources = &.{path}, .checkpoint = false });
    defer result.deinit();
    try expectEqual(@as(usize, 2), result.files.len);
    try expectEqual(@as(usize, 2), try fixture.count(".glb"));
    // The .fbx and the .obj of the block, and the .obj of the crate.
    try expectEqual(@as(usize, 3), result.skipped.len);
    for (result.skipped) |item| try expect(std.mem.indexOf(u8, item.reason, "the kit has the same models as") != null);
}

// ─── The web ────────────────────────────────────────────────────────────────

const FakeWeb = struct {
    body: []const u8,

    fn fetcher(self: *FakeWeb) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch } };
    }

    fn fetch(context: *anyopaque, _: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeWeb = @ptrCast(@alignCast(context));
        sink.writeAll(self.body) catch return error.WriteFailed;
    }
};

test "model_import: fetch_asset takes an .fbx, by its name or by its first bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var web = FakeWeb{ .body = try box(&fixture, .{ .texture = "wood.png" }) };
    fixture.session.asset_host.fetcher = web.fetcher();
    var result = try fixture.session.ops().fetchAsset(allocator, .{ .url = "https://example.org/Crate.fbx", .checkpoint = false });
    defer result.deinit();
    try expectEqualStrings("", result.refused);
    try expectEqualStrings("assets/models/Crate.glb", result.files[0].path);
    try expect(says(result.warnings, "wood.png"));
    const named = (try asset_ops.downloadName(fixture.arena(), "https://example.org/get?id=4", "Kaydara FBX Binary  \x00\x1a\x00rest")).?;
    try expectEqualStrings("get.fbx", named);
}
