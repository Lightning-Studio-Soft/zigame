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
    for (try carried_files.list(arena, testing.io, project.root)) |file| {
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
    for ([_][]const u8{ ".env", ".env.local", ".env.production", ".ENV", ".env.example.local", ".env.examples", ".env.sample2", ".env.", ".env.default" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(private_files.isEnv(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(carried_files.isSkipped(name, depth));
    }
    for ([_][]const u8{ ".env.example", ".Env.Example", ".env.sample", ".env.template", ".env.dist", ".env.defaults", ".envrc", ".environment", "env", "game.env", ".en", "" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(!private_files.isEnv(name));
        for ([_]usize{ 0, 3 }) |depth| try testing.expect(!carried_files.isSkipped(name, depth));
    }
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

    // The example is shared, a folder of that name is no file, and in the others stands nothing of the project's.
    for ([_][]const u8{ "server/.env.example", "server/.env.sample", "tools/.env/lib/site.py", "dist/game/.env", ".zigame/.env", ".claude/worktrees/lane/.env" }) |path| try project.writeFile(path, "API_KEY=");
    try testing.expectEqual(@as(usize, 0), (try private_files.envFiles(arena, testing.io, project.root)).len);
    try testing.expectEqualStrings("", try said(arena, &project, &registry));

    const from = " out of every build and, when new, out of every checkpoint: many tools keep their keys in a file of this name. What the game itself reads needs another name\n";
    try project.writeFile("server/.env.local", "API_KEY=for this person alone");
    try testing.expectEqualStrings("info server/.env.local: it stays" ++ from, try said(arena, &project, &registry));
    try project.writeFile(".env", "API_KEY=for this person alone");
    try testing.expectEqualStrings("info .env: it and 1 more like it stay" ++ from, try said(arena, &project, &registry));
}
