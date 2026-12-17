//! `import_assets`, `fetch_asset` and `credit_asset` end to end on a real
//! project (docs/ASSETS.md → "Importing a kit", "Fetching from the web",
//! "Credits and licences"): a kit in ONE call and ONE checkpoint, its licence
//! recorded and shown by `list_assets`, a download through a fake web (never
//! the network), and the refusals answered in words.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const asset_ops = @import("asset_ops.zig");
const fixtures = @import("../assets/fixtures.zig");
const zip_fixtures = @import("../assets/zip_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const credits_mod = @import("../assets/credits.zig");
const import_settings = @import("../assets/import_settings.zig");
const update = @import("../package/update.zig");
const validate = @import("../project/validate.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

/// A project (with git, so checkpoints are real) and a downloads folder
/// outside it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    downloads: []u8,
    session: *Session,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const downloads = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads" });
        errdefer allocator.free(downloads);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), downloads);
        if (git) {
            try test_project.createWithGit(root, "empty", "KitOps");
        } else {
            var project = try Project.createWithOptions(allocator, root, "empty", "KitOps", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .downloads = downloads, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.downloads);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn drop(self: *Fixture, rel: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.downloads, rel });
        errdefer allocator.free(path);
        const io = blocking_io.io();
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn importCaptions(self: *Fixture) !u32 {
        const log = try self.ops().history(allocator, .{});
        defer log.deinit();
        var count: u32 = 0;
        for (log.checkpoints) |checkpoint| {
            if (checkpoint.kind != .direct_edit) continue;
            if (std.mem.startsWith(u8, checkpoint.caption, "Imported ") or std.mem.startsWith(u8, checkpoint.caption, "Fetched ")) count += 1;
        }
        return count;
    }
};

/// A web that is a table: `url` answers `body`; anything else fails. Counts
/// every request.
const FakeWeb = struct {
    url: []const u8 = "",
    body: []const u8 = "",
    calls: u32 = 0,

    fn fetcher(self: *FakeWeb) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch } };
    }

    fn fetch(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeWeb = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (!std.mem.eql(u8, url, self.url)) return error.FetchFailed;
        sink.writeAll(self.body) catch return error.WriteFailed;
    }
};

/// A Kenney-shaped kit: GLBs naming `Textures/colormap.png` under
/// `Models/GLB format/`, an FBX, a licence. Caller frees the archive.
fn kenneyZip() ![]u8 {
    var bin: [36]u8 = undefined;
    for ([9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    const json =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":36}],"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],
        \\"images":[{"uri":"Textures/colormap.png"}],"textures":[{"source":0}],
        \\"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0},"material":0}]}],"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}]}
    ;
    const block = try gltf.encodeGlb(allocator, json, &bin);
    defer allocator.free(block);
    const colormap = try fixtures.checkerPng(allocator, 2, 4, .{ 200, 60, 40, 255 }, .{ 40, 160, 60, 255 });
    defer allocator.free(colormap);
    return zip_fixtures.build(allocator, &.{
        .{ .name = "kenney_platformer-kit/License.txt", .bytes = "License: (Creative Commons Zero, CC0)\nhttp://creativecommons.org/publicdomain/zero/1.0/\n" },
        .{ .name = "kenney_platformer-kit/Models/GLB format/block.glb", .bytes = block, .deflate = true },
        .{ .name = "kenney_platformer-kit/Models/GLB format/Textures/colormap.png", .bytes = colormap },
        .{ .name = "kenney_platformer-kit/Models/FBX format/block.fbx", .bytes = "Kaydara FBX Binary" },
    });
}

fn hasPath(result: *const api.ImportAssetsResult, path: []const u8) bool {
    for (result.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return true;
    }
    return false;
}

test "import_assets brings a whole kit and a loose sound in ONE call and ONE checkpoint, and records its licence" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const archive = try kenneyZip();
    defer allocator.free(archive);
    const kit_path = try fixture.drop("kenney_platformer-kit.zip", archive);
    defer allocator.free(kit_path);
    const wav = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt ";
    const sound_path = try fixture.drop("jump.wav", wav);
    defer allocator.free(sound_path);
    const before = try fixture.importCaptions();

    var result = try fixture.ops().importAssets(allocator, .{
        .sources = &.{ kit_path, sound_path },
        .credit = .{ .author = "Kenney", .source = "https://kenney.nl/assets/platformer-kit" },
    });
    defer result.deinit();
    try expectEqualStrings("", result.refused);
    try expect(hasPath(&result, "assets/kenney_platformer-kit/block.glb"));
    try expect(hasPath(&result, "assets/kenney_platformer-kit/Textures/colormap.png"));
    try expect(hasPath(&result, "assets/sounds/jump.wav"));
    try expect(result.skipped.len >= 1); // the FBX
    try expectEqual(before + 1, try fixture.importCaptions());

    // The licence the kit's own License.txt names, on the kit's folder; the
    // sound is credited on its own (it is outside the folder).
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
    defer credits.deinit();
    const kit_credit = credits.find("assets/kenney_platformer-kit/").?;
    try expectEqualStrings("CC0-1.0", kit_credit.license);
    try expectEqualStrings("Kenney", kit_credit.author);
    try expect(credits.find("assets/sounds/jump.wav") != null);
    try expect(fixture.session.project.exists(credits_mod.markdown_name));

    // `list_assets` shows it per file.
    const list = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, list);
    var shown = false;
    for (list) |summary| {
        if (!std.mem.eql(u8, summary.path, "assets/kenney_platformer-kit/Textures/colormap.png")) continue;
        try expectEqualStrings("CC0-1.0", summary.license);
        try expectEqualStrings("Kenney", summary.author);
        shown = true;
    }
    try expect(shown);
}

test "import_assets answers a refusal in words: a kind it does not know, a licence it does not know, a missing file" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const picture = try fixtures.checkerPng(allocator, 2, 2, .{ 1, 2, 3, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(picture);
    const path = try fixture.drop("tile.png", picture);
    defer allocator.free(path);

    var kinds = try fixture.ops().importAssets(allocator, .{ .sources = &.{path}, .kinds = "videos" });
    defer kinds.deinit();
    try expect(std.mem.indexOf(u8, kinds.refused, "videos") != null);
    var license = try fixture.ops().importAssets(allocator, .{ .sources = &.{path}, .credit = .{ .license = "GPL-3.0" } });
    defer license.deinit();
    try expect(std.mem.indexOf(u8, license.refused, "not a licence zigame knows") != null);
    var missing = try fixture.ops().importAssets(allocator, .{ .sources = &.{"definitely/not/here.zip"} });
    defer missing.deinit();
    try expect(std.mem.indexOf(u8, missing.refused, "cannot read") != null);
    // Nothing was copied by any of them.
    try expect(!fixture.session.project.exists("assets/textures/tile.png"));
}

test "fetch_asset downloads a kit through the fetcher, imports it and records the URL it came from" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const archive = try kenneyZip();
    defer allocator.free(archive);
    var web = FakeWeb{ .url = "https://example.org/downloads/kenney_platformer-kit.zip", .body = archive };
    fixture.session.asset_host.fetcher = web.fetcher();
    const before = try fixture.importCaptions();

    var result = try fixture.ops().fetchAsset(allocator, .{ .url = web.url, .kinds = "model" });
    defer result.deinit();
    try expectEqualStrings("", result.refused);
    try expectEqual(@as(u32, 1), web.calls);
    try expectEqual(@as(u64, archive.len), result.downloaded);
    try expect(hasPath(&result, "assets/kenney_platformer-kit/block.glb"));
    try expectEqual(before + 1, try fixture.importCaptions());

    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
    defer credits.deinit();
    const credit = credits.find("assets/kenney_platformer-kit/").?;
    try expectEqualStrings(web.url, credit.source);
    try expectEqualStrings("CC0-1.0", credit.license);
}

test "fetch_asset takes https only, keeps nothing past its size cap, and says why a download failed" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const picture = try fixtures.checkerPng(allocator, 2, 2, .{ 1, 2, 3, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(picture);
    var web = FakeWeb{ .url = "https://example.org/tile", .body = picture };
    fixture.session.asset_host.fetcher = web.fetcher();

    var plain = try fixture.ops().fetchAsset(allocator, .{ .url = "http://example.org/tile" });
    defer plain.deinit();
    try expect(std.mem.indexOf(u8, plain.refused, "https") != null);
    try expectEqual(@as(u32, 0), web.calls);

    fixture.session.asset_host.max_download_bytes = 16;
    var big = try fixture.ops().fetchAsset(allocator, .{ .url = web.url });
    defer big.deinit();
    try expect(std.mem.indexOf(u8, big.refused, "larger than") != null);
    fixture.session.asset_host.max_download_bytes = asset_ops.default_max_download_bytes;

    var gone = try fixture.ops().fetchAsset(allocator, .{ .url = "https://example.org/nothing.png" });
    defer gone.deinit();
    try expect(std.mem.indexOf(u8, gone.refused, "could not be downloaded") != null);

    // A URL with no extension: the bytes say it is a PNG.
    var named = try fixture.ops().fetchAsset(allocator, .{ .url = web.url, .credit = .{ .license = "CC0" } });
    defer named.deinit();
    try expectEqualStrings("", named.refused);
    try expect(hasPath(&named, "assets/textures/tile.png"));
    try expect(fixture.session.project.exists("assets/textures/tile.png"));

    // Bytes that are no asset at all are refused, not guessed at.
    web.body = "<html>not found</html>";
    var page = try fixture.ops().fetchAsset(allocator, .{ .url = web.url });
    defer page.deinit();
    try expect(std.mem.indexOf(u8, page.refused, "not a file the engine imports") != null);
}

test "fetch_asset refuses what it cannot honour before it downloads anything" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const zeros: [18]u8 = @splat(0);
    var web = FakeWeb{ .url = "https://example.org/kit.zip", .body = "PK\x05\x06" ++ zeros };
    fixture.session.asset_host.fetcher = web.fetcher();
    var kinds = try fixture.ops().fetchAsset(allocator, .{ .url = web.url, .kinds = "videos" });
    defer kinds.deinit();
    try expect(std.mem.indexOf(u8, kinds.refused, "videos") != null);
    var height = try fixture.ops().fetchAsset(allocator, .{ .url = web.url, .fit_height = -2 });
    defer height.deinit();
    try expect(std.mem.indexOf(u8, height.refused, "fit_height") != null);
    try expectEqual(@as(u32, 0), web.calls);
}

test "fetch_asset in a test build with no fetcher refuses: no test reaches the network" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try expect(fixture.session.asset_host.fetcher == null);
    var result = try fixture.ops().fetchAsset(allocator, .{ .url = "https://example.org/kit.zip" });
    defer result.deinit();
    try expect(std.mem.indexOf(u8, result.refused, "never reaches the network") != null);
}

test "a download's name comes from its URL, and its bytes when the URL names no kind" {
    const arena_state = try api.newArena(allocator);
    defer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    try expectEqualStrings("Fox.glb", (try asset_ops.downloadName(arena, "https://host/models/Fox.glb?raw=true", "glTF")).?);
    try expectEqualStrings("my kit.zip", (try asset_ops.downloadName(arena, "https://host/a/my%20kit.zip#x", "PK\x03\x04")).?);
    try expectEqualStrings("download.zip", (try asset_ops.downloadName(arena, "https://host/", "PK\x03\x04")).?);
    try expectEqualStrings("sky.hdr", (try asset_ops.downloadName(arena, "https://host/sky", "#?RADIANCE\n")).?);
    try expectEqualStrings("1234.jpg", (try asset_ops.downloadName(arena, "https://host/photo/1234", "\xff\xd8\xff\xe0\x00\x10JFIF")) orelse return error.JpegNotRecognised);
    // `%2f` decodes to nothing that could make a folder.
    try expectEqualStrings("..evil.png", (try asset_ops.downloadName(arena, "https://host/..%2fevil.png", "")).?);
    try expect(try asset_ops.downloadName(arena, "https://host/page", "<html>") == null);
    try expect(asset_ops.isHttps("HTTPS://host/x"));
    try expect(!asset_ops.isHttps("http://host/x"));
    try expect(!asset_ops.isHttps("https://"));
}

test "import_asset stands a model fit_height tall and records its credit" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const source = try fixture.drop("Fox.glb", fox_bytes);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{
        .source_path = source,
        .checkpoint = false,
        .fit_height = 0.6,
        .credit = .{ .license = "CC-BY 4.0", .author = "PixelMannen, tomkranis", .source = "https://github.com/KhronosGroup/glTF-Sample-Assets" },
    });
    defer Session.freeImportResult(allocator, result);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), result.size.?[1], 1e-3);
    const settings = import_settings.read(allocator, &fixture.session.project, result.asset_path);
    try std.testing.expectApproxEqAbs(result.scale, settings.scale, 1e-6);
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
    defer credits.deinit();
    try expectEqualStrings("CC-BY-4.0", credits.find(result.asset_path).?.license);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false, .credit = .{ .license = "nonsense" } }));
}

test "credit_asset records, merges, forgets and re-renders; check stops warning once the author is there" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("assets/music/theme.ogg", "OggS stand-in");
    try fixture.session.project.writeFile("assets/kit/a.glb", "stand-in");

    try fixture.ops().creditAsset(.{ .path = "assets/music/theme.ogg", .credit = .{ .license = "CC-BY-4.0" }, .checkpoint = false });
    {
        const diagnostics = try fixture.session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, diagnostics);
        try expect(hasDiagnostic(diagnostics.diagnostics, "needs attribution"));
    }
    // A later credit adds the author and keeps the licence.
    try fixture.ops().creditAsset(.{ .path = "assets/music/theme.ogg", .credit = .{ .author = "A Composer" }, .checkpoint = false });
    {
        const diagnostics = try fixture.session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, diagnostics);
        try expect(!hasDiagnostic(diagnostics.diagnostics, "needs attribution"));
    }
    var diag = credits_mod.Diag{};
    {
        var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
        defer credits.deinit();
        const entry = credits.find("assets/music/theme.ogg").?;
        try expectEqualStrings("CC-BY-4.0", entry.license);
        try expectEqualStrings("A Composer", entry.author);
    }

    // A folder record; a path that is not there; a credit with nothing in it.
    try fixture.ops().creditAsset(.{ .path = "kit/", .credit = .{ .license = "CC0" }, .checkpoint = false });
    try std.testing.expectError(error.NotFound, fixture.ops().creditAsset(.{ .path = "assets/nothing.png", .credit = .{ .license = "CC0" }, .checkpoint = false }));
    try std.testing.expectError(error.InvalidField, fixture.ops().creditAsset(.{ .path = "assets/kit/a.glb", .checkpoint = false }));
    try std.testing.expectError(error.InvalidField, fixture.ops().creditAsset(.{ .path = "../outside.png", .credit = .{ .license = "CC0" }, .checkpoint = false }));

    // A hand edit leaves CREDITS.md stale; refresh writes it again.
    try fixture.session.project.writeFile(credits_mod.markdown_name, "edited by hand");
    try fixture.ops().creditAsset(.{ .refresh = true, .checkpoint = false });
    const markdown = try fixture.session.project.readFile(allocator, credits_mod.markdown_name, 1 << 20);
    defer allocator.free(markdown);
    try expect(std.mem.indexOf(u8, markdown, "A Composer") != null);

    // Forgetting the last records removes both files.
    try fixture.ops().creditAsset(.{ .path = "assets/music/theme.ogg", .remove = true, .checkpoint = false });
    try fixture.ops().creditAsset(.{ .path = "assets/kit/", .remove = true, .checkpoint = false });
    try expect(!fixture.session.project.exists(credits_mod.file_name));
    try std.testing.expectError(error.NotFound, fixture.ops().creditAsset(.{ .path = "assets/kit/", .remove = true, .checkpoint = false }));
}

test "remove_asset takes the file's own credit with it, and leaves a folder's" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("assets/kit/a.png", "stand-in a");
    try fixture.session.project.writeFile("assets/kit/b.png", "stand-in b");
    try fixture.ops().creditAsset(.{ .path = "assets/kit/", .credit = .{ .license = "CC0" }, .checkpoint = false });
    try fixture.ops().creditAsset(.{ .path = "assets/kit/a.png", .credit = .{ .license = "own" }, .checkpoint = false });
    try fixture.ops().removeAsset(.{ .path = "assets/kit/a.png" });
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
    defer credits.deinit();
    try expect(credits.find("assets/kit/a.png") == null);
    try expect(credits.find("assets/kit/") != null);
}

fn hasDiagnostic(diagnostics: []const api.Diagnostic, needle: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, needle) != null) return true;
    }
    return false;
}

test "fetch_asset asks the person; import_assets and credit_asset are tools that write" {
    const fetch = for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "fetch_asset")) break tool;
    } else return error.TestExpectedEqual;
    try expect(fetch.requires_user_interaction and fetch.mutates);
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "import_assets") or std.mem.eql(u8, tool.name, "credit_asset")) {
            try expect(tool.mutates and !tool.requires_user_interaction);
        }
    }
}
