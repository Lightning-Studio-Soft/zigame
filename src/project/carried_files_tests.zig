//! `carried_files.zig`: what a build would carry, told without one. That it is
//! what a build does carry is `web_archive_tests.zig`'s, which has both.
const std = @import("std");
const carried_files = @import("carried_files.zig");

const testing = std.testing;

fn write(tmp: *std.testing.TmpDir, path: []const u8, bytes: usize) !void {
    if (std.fs.path.dirname(path)) |folder| try tmp.dir.createDirPath(testing.io, folder);
    const data = try testing.allocator.alloc(u8, bytes);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "carried files: the largest first, two alike by name, and nothing of the workshop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(&tmp, "project.json", 10);
    try write(&tmp, "assets/b.png", 700);
    try write(&tmp, "assets/a.png", 700);
    try write(&tmp, "assets/kits/deep/down/theme.wav", 5000);
    try write(&tmp, "empty.txt", 0);
    // A game may have called a table of its own that before there were any
    // measurements beside a recording.
    try write(&tmp, "data/engine.perf.json", 20);
    // None of these ships, however large.
    for ([_][]const u8{ "dist/My Game/game", ".zigame/cooked/a.png", ".git/objects/ab", "assets/hero.blend", "studio.pfx", "bug.replay.perf.json", "AGENTS.md", ".env", "server/.env.local" }) |path| try write(&tmp, path, 90_000);

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const files = try carried_files.list(arena, testing.io, root, .{});
    const expected = [_]carried_files.File{
        .{ .path = "assets/kits/deep/down/theme.wav", .bytes = 5000 },
        .{ .path = "assets/a.png", .bytes = 700 },
        .{ .path = "assets/b.png", .bytes = 700 },
        .{ .path = "data/engine.perf.json", .bytes = 20 },
        .{ .path = "project.json", .bytes = 10 },
        .{ .path = "empty.txt", .bytes = 0 },
    };
    try testing.expectEqual(expected.len, files.len);
    for (expected, files) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqual(want.bytes, got.bytes);
    }
    // A folder that is not there carries nothing.
    try testing.expectEqual(@as(usize, 0), (try carried_files.list(arena, testing.io, try std.fs.path.join(arena, &.{ root, "gone" }), .{})).len);
}

test "carried files: what may hold a key stays behind at any depth, and so do older builds wherever they lie" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const left = [_][]const u8{
        ".envrc",                                     ".env-local",                                           "server/prod.env",
        "packages/x/.codex/config.toml",              "packages/x/.claude/a.md",                              "packages/x/.mcp.json",
        "packages/x/.agents/mcp_config.json",         "builds/Old/zigame-launch.json",                        "builds/Old/game/hero.png",
        "builds/Half/.zigame-unfinished",             "builds/Half/game/hero.png",                            "builds/Old-update/latest.json",
        "builds/Old-update/readme",                   "builds/Old-web/game.tar",                              "builds/Old-web/zigame.js",
        "builds/Old-web/zigame.wasm",                 "builds/Old.app/Contents/Resources/zigame-launch.json", "builds/Old.app/Contents/MacOS/Old",
        "builds/linux-x86_64/Old/zigame-launch.json", "builds/linux-x86_64/Old/Old",
    };
    // Called like one, and the game's all the same.
    const taken = [_][]const u8{
        "assets/door-single/door.png", "assets/door-update/door.png",   "assets/box.app/box.png",            "builds/plan.txt",
        "tools/door-single/door",      "tools/door-update/latest.json", "tools/Box.app/Contents/Info.plist", "levels.zip",
        "tools/door-setup.exe",        "data/levels.tar.gz",            "scripts/_agents/helper.lua",        "server/example.env",
        "tools/zigame.js",             "z/.agent.lua",
    };
    for (left ++ taken) |path| try write(&tmp, path, 1);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "builds/Old-update/latest.json", .data = "{ \"zigame_update\": 1 }" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try expectCarried(&taken, try carried_files.list(arena, testing.io, root, .{}));

    // What `publish.include` names goes along, and nothing else for it: neither what
    // is in such a folder nor what no game may carry.
    for ([_][]const u8{ "server/.codex/.env", "server/.codex/notes.md", "keys/studio.pfx", "keys/hero.blend", "keys/.git/config" }) |path| try write(&tmp, path, 1);
    const rule: carried_files.Rule = .{ .include = &.{ "./server/prod.env", "server/.codex/", "builds/Old-update", "keys/studio.pfx", "keys/hero.blend", "keys/.git", "packages/x" } };
    try expectCarried(&(taken ++ [_][]const u8{ "server/prod.env", "server/.codex/notes.md", "keys/studio.pfx", "builds/Old-update/latest.json", "builds/Old-update/readme" }), try carried_files.list(arena, testing.io, root, rule));
    const asked = [_]struct { []const u8, ?[]const u8 }{
        .{ "server/prod.env", null },
        .{ "server/.codex/notes.md", null },
        .{ "server/.codex/.env", "server/.codex/.env" },
        .{ "packages/x/.codex/config.toml", "packages/x/.codex" },
        .{ "keys/.git/config", "keys/.git" },
        .{ "keys/hero.blend", "keys/hero.blend" },
        .{ "builds/Old/game/hero.png", "builds/Old" },
    };
    for (asked) |one| {
        errdefer std.debug.print("{s}\n", .{one[0]});
        try testing.expectEqualDeep(one[1], rule.stopsAt(testing.io, root, one[0]));
    }
}

fn expectCarried(wanted: []const []const u8, files: []const carried_files.File) !void {
    errdefer for (files) |file| std.debug.print("carried: {s}\n", .{file.path});
    for (wanted) |path| {
        errdefer std.debug.print("missing: {s}\n", .{path});
        for (files) |file| {
            if (std.mem.eql(u8, file.path, path)) break;
        } else return error.NotCarried;
    }
    try testing.expectEqual(wanted.len, files.len);
}
