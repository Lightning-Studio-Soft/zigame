//! `history_keys_check.zig`: a key in the project's history is spoken of, and one
//! that is only on the disk is not.
const std = @import("std");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const history_git = @import("../history/git.zig");
const history_keys_check = @import("history_keys_check.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const test_project = @import("test_project.zig");
const validate = @import("validate.zig");
const Project = @import("project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;

/// A project with a history, and what `zigame check` says of it.
const Game = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    project: Project,
    registry: component_registry.ComponentRegistry,

    fn init(game: *Game) !void {
        game.tmp = testing.tmpDir(.{});
        errdefer game.tmp.cleanup();
        game.arena_state = .init(allocator);
        errdefer game.arena_state.deinit();
        const arena = game.arena_state.allocator();
        const root = try std.fs.path.join(arena, &.{ try game.tmp.dir.realPathFileAlloc(testing.io, ".", arena), "game" });
        game.project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = true });
        errdefer game.project.deinit();
        game.registry = .init(allocator);
        errdefer game.registry.deinit();
        try components.registerBuiltins(&game.registry);
    }

    fn deinit(game: *Game) void {
        game.registry.deinit();
        game.project.deinit();
        game.arena_state.deinit();
        game.tmp.cleanup();
    }

    fn git(game: *Game, words: []const []const u8) ![]const u8 {
        var runner: history_git.Runner = .{ .io = testing.io, .root = game.project.root };
        return runner.output(game.arena_state.allocator(), words);
    }

    /// The files whose keys the check says are in the history, one a line.
    fn said(game: *Game) ![]const u8 {
        var paths: std.ArrayList(u8) = .empty;
        const diagnostics = try validate.validateProject(allocator, &game.project, &game.registry);
        defer validate.freeDiagnostics(allocator, diagnostics);
        for (diagnostics) |diagnostic| {
            if (!std.mem.startsWith(u8, diagnostic.message, "the project's history holds this")) continue;
            try testing.expectEqual(.warn, diagnostic.severity);
            // It says which commit.
            const commit = try game.git(&.{ "log", "-1", "--diff-filter=AM", "--format=%h", "--", diagnostic.path.? });
            const words = try std.fmt.allocPrint(game.arena_state.allocator(), "(commit {s})", .{commit});
            try testing.expect(std.mem.indexOf(u8, diagnostic.message, words) != null);
            try paths.print(game.arena_state.allocator(), "{s}\n", .{diagnostic.path.?});
        }
        return paths.items;
    }
};

test "history_keys_check: a key that the project's history holds is spoken of, also once it is taken out again" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    for ([_][]const u8{ manifest_sign.secret_path, ".env", "server/.env.local" }) |key| {
        errdefer std.debug.print("{s}\n", .{key});
        var game: Game = undefined;
        try game.init();
        defer game.deinit();
        const line = try std.fmt.allocPrint(game.arena_state.allocator(), "{s}\n", .{key});

        try game.project.writeFile(key, "for this computer alone");
        // One that may be shared is in no line.
        for ([_][]const u8{ "server/.env.example", "server/.env.dist" }) |path| try game.project.writeFile(path, "API_KEY=");
        for ([_][]const []const u8{ &.{ "add", "-f", "server/.env.example", "server/.env.dist" }, &.{ "commit", "-q", "-m", "an example" } }) |words| _ = try game.git(words);
        try testing.expectEqualStrings("", try game.said());
        for ([_][]const []const u8{ &.{ "add", "-f", key }, &.{ "commit", "-q", "-m", "by hand" } }) |words| _ = try game.git(words);
        try testing.expectEqualStrings(line, try game.said());
        for ([_][]const []const u8{ &.{ "rm", "-q", "--cached", key }, &.{ "commit", "-q", "-m", "out again" } }) |words| _ = try game.git(words);
        try testing.expectEqualStrings(line, try game.said());
    }
}

test "history_keys_check: of many .env files the one that the history holds is named" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    for ([_][]const u8{ ".env", "server/.env", "tools/.env.test" }) |path| try game.project.writeFile(path, "API_KEY=for this person alone");
    try testing.expectEqualStrings("", try game.said());
    for ([_][]const []const u8{ &.{ "add", "-f", "server/.env" }, &.{ "commit", "-q", "-m", "by hand" } }) |words| _ = try game.git(words);
    try testing.expectEqualStrings("server/.env\n", try game.said());
}

test "history_keys_check: a key that is gone from the disk comes back from the history, and only a project without one makes a new one" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    const arena = game.arena_state.allocator();
    const key = manifest_sign.secret_path;
    const root = game.project.root;
    try testing.expectEqualStrings("Run `zigame build \"my game\" --new-update-key` once", try history_keys_check.howToGetAKey(arena, root, "my game"));

    try game.project.writeFile(key, "for this computer alone");
    for ([_][]const []const u8{ &.{ "add", "-f", key }, &.{ "commit", "-q", "-m", "by hand" } }) |words| _ = try game.git(words);
    const commit = try game.git(&.{ "log", "-1", "--format=%h" });
    for ([_][]const []const u8{ &.{ "rm", "-q", key }, &.{ "commit", "-q", "-m", "out again" } }) |words| _ = try game.git(words);
    try testing.expect(!game.project.exists(key));
    const said = try history_keys_check.howToGetAKey(arena, root, ".");
    errdefer std.debug.print("{s}\n", .{said});
    try testing.expect(std.mem.indexOf(u8, said, "--new-update-key") == null);
    // The command it names does it.
    const source = try std.mem.concat(arena, u8, &.{ "--source=", commit });
    try testing.expect(std.mem.indexOf(u8, said, try std.mem.concat(arena, u8, &.{ "`git restore ", source, " -- ", key, "`" })) != null);
    _ = try game.git(&.{ "restore", source, "--", key });
    try testing.expect(game.project.exists(key));
}
