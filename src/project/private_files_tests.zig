//! `private_files.zig`: what may hold a key goes into no build, and what of it may
//! be the game's all the same is spoken of.
const std = @import("std");
const private_files = @import("private_files.zig");
const carried_files = @import("carried_files.zig");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const validate = @import("validate.zig");
const Project = @import("project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;

/// The lines of `zigame check` about what stays behind.
fn said(arena: std.mem.Allocator, project: *const Project, registry: *const component_registry.ComponentRegistry) ![]const u8 {
    var lines: std.ArrayList(u8) = .empty;
    const diagnostics = try validate.validateProject(allocator, project, registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "out of every build") == null) continue;
        try lines.print(arena, "{t} {s}: {s}\n", .{ diagnostic.severity, diagnostic.path orelse "", diagnostic.message });
    }
    return lines.items;
}

test "private_files: the settings in _agents/ go into no build, and a game's own files in a folder of that name are said to stay behind" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "game" });
    var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    // Settings alone: nobody misses them in a build, so nothing is said.
    try project.writeFile("_agents/mcp_config.json", "{\"env\":{\"API_KEY\":\"for this person alone\"}}");
    try project.writeFile("_agent/rules/style.md", "Short words.\n");
    try project.writeFile(".agents/skills/draw/logo.png", "a picture of the skill's");
    try testing.expectEqualStrings("", try said(arena, &project, &registry));

    try project.writeFile("_agents/enemies/scout.lua", "return {}\n");
    try project.writeFile("_agents/enemies/guard.lua", "return {}\n");
    try project.writeFile("_agents/faces/scout.png", "a face");
    try project.writeFile("_agent/hum.wav", "a sound");
    // Neither is an agent CLI's: another name, and one further down.
    try project.writeFile("agents/boss.lua", "return {}\n");
    try project.writeFile("scripts/_agents/helper.lua", "return {}\n");
    const why = " is where Antigravity CLI keeps its settings, and a server's key may be in them. What is the game's needs a folder with another name\n";
    const from = " out of every build and of a history that zigame begins: ";
    try testing.expectEqualStrings("warn _agents/enemies/guard.lua: it and 2 more like it stay" ++ from ++ "_agents/" ++ why ++
        "warn _agent/hum.wav: it stays" ++ from ++ "_agent/" ++ why, try said(arena, &project, &registry));

    var own: usize = 0;
    for (try carried_files.list(arena, testing.io, project.root, .{})) |file| {
        errdefer std.debug.print("carried: {s}\n", .{file.path});
        for (private_files.folders) |folder| {
            const inside = std.mem.startsWith(u8, file.path, folder) and file.path.len > folder.len and file.path[folder.len] == '/';
            try testing.expect(!inside);
        }
        if (std.mem.eql(u8, file.path, "agents/boss.lua") or std.mem.eql(u8, file.path, "scripts/_agents/helper.lua")) own += 1;
    }
    try testing.expectEqual(@as(usize, 2), own);
}

test "private_files: a .env is one wherever it is and however it is spelled, and an example is none" {
    for ([_][]const u8{ ".env", ".env.local", ".env.production", ".ENV", ".env.example.local", ".env.examples", ".env.sample2", ".env.", ".env.default", ".envrc", ".envrc.local", ".env-local", ".env_prod", ".env-examples", ".envs", ".environment", "prod.env", "game.env", "Prod.ENV", "my.example.env", "prod.env.local", "prod.env.bak", "x.env.old", "x.env.orig", ".x.env.swp", "x.env~", "#x.env#", "#.env#", "#.env.local#", "example.env.bak" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(private_files.isEnv(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(carried_files.isSkipped(name, depth));
    }
    for ([_][]const u8{ ".env.example", ".Env.Example", ".env.sample", ".env.template", ".env.dist", ".env.defaults", ".env-example", ".env_sample", ".envrc.example", "example.env", "Template.env", "env", "environment.lua", "prod.env.lua", ".en", "", "studio.env.hdr", "x.env.png", "x.bak", "#env#", "##", "#", "~" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(!private_files.isEnv(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(!carried_files.isSkipped(name, depth));
    }
}

test "private_files: a key of another tool is known by its name, and the half that is given away is none" {
    for ([_][]const u8{
        ".npmrc",     ".netrc",     "_netrc",     ".git-credentials", ".ssh",       ".aws",       "id_rsa",     "id_dsa",      "id_ecdsa",       "id_ed25519", "id_ed25519_sk", "id_rsa_work",
        "studio.pfx", "studio.P12", "AuthKey.p8", "play.jks",         "a.keystore", "studio.ppk", "id_rsa.bak", "id_ed25519~", "studio.pfx.old", ".npmrc~",    "#.netrc#",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(private_files.isKey(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(carried_files.isSkipped(name, depth));
    }
    for ([_][]const u8{ "id_rsa.pub", "id_ed25519.pub", "id_rsa.pub.bak", "id_rsa.png", "id_rsa.lua", "my_id_rsa", "npmrc", "ssh", "aws", ".awsome", "keystore", "server.pem", "game.key", "p8", "jks.lua", "studio.pfx.txt", "" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(!private_files.isKey(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(!carried_files.isSkipped(name, depth));
    }
}

test "private_files: a .pem and a .key are read as far as 64 KB for a private key, and no other file is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const head = "-----BEGIN PRIVATE KEY-----";
    // The first read ends in the middle of the words, and the last one before them.
    const long = try allocator.alloc(u8, 2 * private_files.key_look);
    defer allocator.free(long);
    for ([_]struct { name: []const u8, at: usize, found: bool }{
        .{ .name = "server.pem", .at = 0, .found = true },
        .{ .name = "server.KEY", .at = 300, .found = true },
        .{ .name = "server.key.bak", .at = 0, .found = true },
        .{ .name = "server.pem", .at = (8 << 10) - head.len + 7, .found = true },
        .{ .name = "server.pem", .at = private_files.key_look - head.len, .found = true },
        .{ .name = "server.pem", .at = private_files.key_look + (8 << 10), .found = false },
        .{ .name = "notes.txt", .at = 0, .found = false },
    }) |one| {
        errdefer std.debug.print("{s} with the words at {d}\n", .{ one.name, one.at });
        @memset(long, 'x');
        @memcpy(long[one.at..][0..head.len], head);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = one.name, .data = long });
        try testing.expectEqual(one.found, private_files.hasKey(testing.io, tmp.dir, one.name));
    }
    for ([_][]const u8{ "", "-----BEGIN CERTIFICATE-----\nMIIB\n", "-----BEGIN PUBLIC KEY-----\n", "PRIVATE KE" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "server.pem", .data = text });
        try testing.expect(!private_files.hasKey(testing.io, tmp.dir, "server.pem"));
    }
    try testing.expect(!private_files.hasKey(testing.io, tmp.dir, "gone.key"));
}

test "private_files: a project's .env files are named in one line, which is no warning" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "game" });
    var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    // The example is shared, and in the others stands nothing of the project's.
    for ([_][]const u8{ "server/.env.example", "server/.env.sample", "dist/game/.env", ".zigame/.env", ".claude/worktrees/lane/.env" }) |path| try project.writeFile(path, "API_KEY=");
    try testing.expectEqual(@as(usize, 0), (try private_files.envFiles(arena, testing.io, project.root)).len);
    try testing.expectEqualStrings("", try said(arena, &project, &registry));

    const from = " out of every build: somebody's keys may be in it. Nor does a checkpoint take in a new .env. What the game itself needs goes along once project.json names it: ";
    const several = " out of every build: somebody's keys may be in them. Nor does a checkpoint take in a new .env. What the game itself needs goes along once project.json names it: ";
    try project.writeFile("server/.env.local", "API_KEY=for this person alone");
    try testing.expectEqualStrings("info server/.env.local: it stays" ++ from ++ "\"publish\": {\"include\": [\"<file>\"]}\n", try said(arena, &project, &registry));
    try project.writeFile(".env", "API_KEY=for this person alone");
    try testing.expectEqualStrings("info .env: it and server/.env.local stay" ++ several ++ "\"publish\": {\"include\": [\"<file>\"]}\n", try said(arena, &project, &registry));
    // A folder of that name is no file, and stays behind all the same.
    try project.writeFile("tools/.env/lib/site.py", "pass\n");
    try testing.expectEqual(@as(usize, 2), (try private_files.envFiles(arena, testing.io, project.root)).len);
    try testing.expectEqualStrings("info .env: it, server/.env.local and tools/.env/ stay" ++ several ++ "\"publish\": {\"include\": [\"<file>\"]}\n", try said(arena, &project, &registry));
}

test "private_files: a build says in one line all that it leaves out for its name or for being an older build" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "game" });
    var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const goes_along = ". What the game itself needs goes along once project.json names it: \"publish\": {\"include\": [\"<file>\"]}\n";
    try project.writeFile("builds/Old/zigame-launch.json", "{}");
    try testing.expectEqualStrings("info builds/Old/: it stays out of every build: an older build is no part of the game" ++ goes_along, try said(arena, &project, &registry));
    for ([_][]const u8{ ".envrc", "builds/Half/.zigame-unfinished", "packages/x/.codex/config.toml", "packages/x/.mcp.json", "server/prod.env", "server/test.env" }) |path| try project.writeFile(path, "a key");
    // What may hold a key is named first.
    try testing.expectEqualStrings("info .envrc: it, packages/x/.codex/, packages/x/.mcp.json, server/prod.env, server/test.env, builds/Half/ and builds/Old/ stay out of every build: " ++
        "somebody's keys may be in them, and an older build is no part of the game. Nor does a checkpoint take in a new .env" ++ goes_along, try said(arena, &project, &registry));

    // What project.json names goes along, and is spoken of: it may still hold a key.
    try project.setManifestKey(allocator, "publish", "{\"include\":[\"./server/prod.env\",\"server/gone.env\",\"packages/x/.codex/config.toml\",\"certs/studio.pfx\",\"art/hero.blend\"]}");
    try project.writeFile("certs/studio.pfx", "a private key");
    try project.writeFile("art/hero.blend", "a model");
    const lines = try said(arena, &project, &registry);
    const named = "project.json names it under \"publish\": {\"include\": […]}";
    for ([_][]const u8{
        "info .envrc: it, packages/x/.codex/, packages/x/.mcp.json, server/test.env, builds/Half/ and builds/Old/ stay out of every build: ",
        "warn packages/x/.codex/config.toml: it stays out of every build, although " ++ named ++ ": packages/x/.codex goes into none\n",
        "warn art/hero.blend: it stays out of every build, although " ++ named ++ ": art/hero.blend goes into none\n",
    }) |wanted| {
        errdefer std.debug.print("not in:\n{s}\n{s}\n", .{ lines, wanted });
        try testing.expect(std.mem.indexOf(u8, lines, wanted) != null);
    }
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var told: [2]bool = @splat(false);
    for (diagnostics) |diagnostic| {
        const path = diagnostic.path orelse continue;
        if (std.mem.eql(u8, path, "./server/prod.env") and diagnostic.severity == .info) told[0] = std.mem.startsWith(u8, diagnostic.message, "it goes into every build");
        if (std.mem.eql(u8, path, "server/gone.env") and diagnostic.severity == .warn) told[1] = std.mem.startsWith(u8, diagnostic.message, "there is no such file");
    }
    try testing.expectEqual([2]bool{ true, true }, told);
}

test "private_files: a key of any tool is named in the build's line, also at the top of the project, and goes along once project.json names it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "game" });
    var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const key = "-----BEGIN EC PRIVATE KEY-----\n";
    const along = [_][]const u8{ "server/chain.pem", "data/door.key", "server/id_rsa.pub" };
    for (along) |path| try project.writeFile(path, "-----BEGIN CERTIFICATE-----\n");
    try testing.expectEqualStrings("", try said(arena, &project, &registry));
    for ([_][]const u8{ ".aws/credentials", ".npmrc", "certs/studio.pfx", "id_ed25519", "server/tls.key", "server/tls.pem" }) |path| try project.writeFile(path, key);
    const why = " stay out of every build: somebody's keys may be in them. What the game itself needs goes along once project.json names it: \"publish\": {\"include\": [\"<file>\"]}\n";
    try testing.expectEqualStrings("info .aws/: it, .npmrc, certs/studio.pfx, id_ed25519, server/tls.key and server/tls.pem" ++ why, try said(arena, &project, &registry));
    try expectWhich(arena, &project, &along, &.{ ".aws/credentials", ".npmrc", "certs/studio.pfx", "id_ed25519", "server/tls.key", "server/tls.pem" });

    try project.setManifestKey(allocator, "publish", "{\"include\":[\"server/tls.pem\",\"certs/studio.pfx\"]}");
    try testing.expectEqualStrings("info .aws/: it, .npmrc, id_ed25519 and server/tls.key" ++ why, try said(arena, &project, &registry));
    try expectWhich(arena, &project, &(along ++ [_][]const u8{ "server/tls.pem", "certs/studio.pfx" }), &.{ ".aws/credentials", ".npmrc", "id_ed25519", "server/tls.key" });
}

/// That a build carries every one of `along` and none of `left`.
fn expectWhich(arena: std.mem.Allocator, project: *const Project, along: []const []const u8, left: []const []const u8) !void {
    const files = try carried_files.list(arena, testing.io, project.root, .of(project));
    for ([_][]const []const u8{ along, left }, [_]bool{ true, false }) |paths, wanted| for (paths) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        const carried = for (files) |file| {
            if (std.mem.eql(u8, file.path, path)) break true;
        } else false;
        try testing.expectEqual(wanted, carried);
    };
}
