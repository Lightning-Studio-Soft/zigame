//! The asset tools through `tools.call` on a real session — the agent's door
//! (docs/ASSETS.md → "Importing a kit", "Fetching from the web", "Credits and
//! licences"): the argument mapping and the reply the model reads. The fetcher
//! is a fake; nothing here reaches the network.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const update = @import("../package/update.zig");
const fixtures = @import("../assets/fixtures.zig");
const zip_fixtures = @import("../assets/zip_fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

const Reply = struct {
    text: []const u8,
    failed: bool,
};

fn reply(ctx: tools.Context, tool: []const u8, arguments_json: []const u8) !Reply {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, tool, arguments.value.object, &out, &problem);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    const text = parsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
    return .{ .text = text, .failed = parsed.value.object.get("isError") != null };
}

fn contains(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text });
    return false;
}

const WebPage = struct {
    url: []const u8,
    body: []const u8,

    fn fetcher(self: *WebPage) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch } };
    }

    fn fetch(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *WebPage = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, url, self.url)) return error.FetchFailed;
        sink.writeAll(self.body) catch return error.WriteFailed;
    }
};

test "the agent imports a kit, fetches a model, credits it and reads the licences back, all through the tools" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Fox Hop", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    // A sound kit on disk: a folder of OGGs and a licence.
    const kit = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads", "kenney_impact-sounds" });
    defer allocator.free(kit);
    const io = blocking_io.io();
    try std.Io.Dir.cwd().createDirPath(io, kit);
    var kit_dir = try std.Io.Dir.cwd().openDir(io, kit, .{});
    defer kit_dir.close(io);
    try kit_dir.createDirPath(io, "Audio");
    try kit_dir.writeFile(io, .{ .sub_path = "Audio/footstep_grass_000.ogg", .data = "OggS step" });
    try kit_dir.writeFile(io, .{ .sub_path = "Audio/impactWood_heavy_000.ogg", .data = "OggS wood" });
    try kit_dir.writeFile(io, .{ .sub_path = "License.txt", .data = "Creative Commons Zero, CC0 http://creativecommons.org/publicdomain/zero/1.0/" });

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const kit_json = try std.fmt.allocPrint(arena, "{{\"paths\":[{f}],\"author\":\"Kenney\"}}", .{std.json.fmt(kit, .{})});
    const imported = try reply(ctx, "import_assets", kit_json);
    try expect(!imported.failed);
    try expect(contains(imported.text, "\"path\":\"assets/kenney_impact-sounds/footstep_grass_000.ogg\""));
    try expect(contains(imported.text, "\"kind\":\"sound\""));
    try expect(contains(imported.text, "licence CC0-1.0, read from the kit's License.txt"));
    try expect(contains(imported.text, "\"credited\":[\"assets/kenney_impact-sounds/\"]"));

    // A refusal reads as words, not an error code.
    const refused = try reply(ctx, "import_assets", "{\"paths\":[\"nowhere/at/all\"]}");
    try expect(refused.failed);
    try expect(contains(refused.text, "Nothing was imported: cannot read nowhere/at/all"));

    // import_assets runs without a card, so it never opens a network path
    // (Windows would hand that server the person's login hash), and in a
    // project opened without trusting it nothing outside the folder is read.
    const unc = try reply(ctx, "import_assets", "{\"paths\":[\"\\\\\\\\attacker\\\\share\\\\kit.zip\"]}");
    try expect(unc.failed and contains(unc.text, "network or device path"));
    const slashes = try reply(ctx, "import_assets", "{\"paths\":[\"//attacker/share/kit.zip\"]}");
    try expect(slashes.failed and contains(slashes.text, "network or device path"));
    session.trusted = false;
    const outside = try reply(ctx, "import_assets", kit_json);
    try expect(outside.failed and contains(outside.text, "without trusting"));
    session.trusted = true;

    // A model from the web: the URL is its source, the answer its size.
    var page = WebPage{ .url = "https://example.org/Fox.glb", .body = fox_bytes };
    session.asset_host.fetcher = page.fetcher();
    const fetched = try reply(ctx, "fetch_asset", "{\"url\":\"https://example.org/Fox.glb\",\"fit_height\":0.5,\"license\":\"CC-BY 4.0\"}");
    try expect(!fetched.failed);
    try expect(contains(fetched.text, "\"path\":\"assets/models/Fox.glb\""));
    try expect(contains(fetched.text, "\"size_m\":["));
    try expect(contains(fetched.text, "needs attribution"));
    const plain = try reply(ctx, "fetch_asset", "{\"url\":\"http://example.org/Fox.glb\"}");
    try expect(plain.failed and contains(plain.text, "only https://"));

    // The agent records the author the licence asks for.
    const credited = try reply(ctx, "credit_asset", "{\"path\":\"assets/models/Fox.glb\",\"author\":\"PixelMannen, tomkranis\"}");
    try expect(!credited.failed and contains(credited.text, "Credited assets/models/Fox.glb"));

    // list_assets answers each file's terms (its detail; by default counts
    // and a page of paths, `lean_answers_tests.zig`).
    const listed = try reply(ctx, "list_assets", "{\"detail\":true}");
    try expect(contains(listed.text, "\"license\":\"CC-BY-4.0\""));
    try expect(contains(listed.text, "\"author\":\"PixelMannen, tomkranis\""));
    try expect(contains(listed.text, "\"source\":\"https://example.org/Fox.glb\""));
    try expect(contains(listed.text, "\"license\":\"CC0-1.0\""));

    // Which of them may be used, and where: a script puts a name together.
    try expect(!contains(listed.text, "may_be_used"));
    try ops_mod.Project.writeFile(&session.project, "scripts/load.lua", "\nload(\"assets/models/\" .. name)\n");
    const wide = try reply(ctx, "list_assets", "{\"detail\":true}");
    try expect(contains(wide.text, "\"unused\":2,\"may_be_used\":1,"));
    try expect(contains(wide.text, "\"may_be_used\":true,\"used_in\":\"scripts/load.lua:2\""));

    // import_asset answers the size a centimetre model loads at, and its scale.
    const fox_path = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads", "fox-again.glb" });
    defer allocator.free(fox_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fox_path, .data = fox_bytes });
    const single_json = try std.fmt.allocPrint(arena, "{{\"path\":{f},\"fit_height\":0.5}}", .{std.json.fmt(fox_path, .{})});
    const single = try reply(ctx, "import_asset", single_json);
    try expect(!single.failed);
    try expect(contains(single.text, "\"size_m\":["));
}

test "adversarial-b3: untrusted import_assets refuses a symlink inside the project pointing outside" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const test_io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(test_io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "untrusted" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Untrusted", .{ .git = false });
    project.deinit();

    // A secret model outside the project, linked from inside the project.
    const outside_glb = try std.fs.path.join(allocator, &.{ buffer[0..length], "secret.glb" });
    defer allocator.free(outside_glb);
    try std.Io.Dir.cwd().writeFile(test_io, .{ .sub_path = outside_glb, .data = fox_bytes });
    const link_inside = try std.fs.path.join(allocator, &.{ root, "staged", "leak.glb" });
    defer allocator.free(link_inside);
    try std.Io.Dir.cwd().createDirPath(test_io, std.fs.path.dirname(link_inside).?);
    try std.Io.Dir.cwd().symLink(test_io, outside_glb, link_inside, .{});

    const session = try ops_mod.Session.openWith(allocator, test_io, root, .{ .trusted = false, .native = .off });
    defer session.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = test_io, .ops = session.ops(), .project_dir = root };
    const args = try std.fmt.allocPrint(arena, "{{\"paths\":[{f}]}}", .{std.json.fmt(link_inside, .{})});
    const answer = try reply(ctx, "import_assets", args);
    try expect(answer.failed and contains(answer.text, "without trusting"));
}

test "remove_file: the agent reads who uses a file, or that it went and Undo brings it back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Fox Hop", .{ .git = true });
    defer project.deinit();
    if (!project.exists(".git/refs/heads")) return error.SkipZigTest;
    try project.writeFile("assets/fox.png", "png");
    try project.writeFile("scripts/game.lua", "local fox = \"assets/fox.png\"\n");
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const used = try reply(ctx, "remove_file", "{\"path\": \"assets/fox.png\"}");
    try expect(used.failed);
    try std.testing.expectEqualStrings("Nothing was removed: assets/fox.png is used by scripts/game.lua:1. Change that first.", used.text);
    const gone = try reply(ctx, "remove_file", "{\"path\": \"scripts/game.lua\"}");
    try expect(!gone.failed);
    try std.testing.expectEqualStrings("Removed scripts/game.lua (29 bytes). Nothing used it. Undo brings it back.", gone.text);
    // With the script gone, nothing uses the picture.
    try expect(!(try reply(ctx, "remove_file", "{\"path\": \"assets/fox.png\"}")).failed);
}
