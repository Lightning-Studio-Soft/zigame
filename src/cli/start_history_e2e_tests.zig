//! `zigame start-history`, typed in a terminal: the zigame this build made, on a
//! project that was made while Git was not installed. Its home, settings and
//! trust files are the test's own folder.
const std = @import("std");
const child_run = @import("../util/child_run.zig");
const git_process = @import("../util/git_process.zig");
const program_path = @import("../util/program_path.zig");
const lane_paths = @import("lane_paths");
const ops_mod = @import("../ops/ops.zig");

const testing = std.testing;
const io = testing.io;

/// A build without a zigame (no GPU deps) skips the test.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;

const Terminal = struct {
    arena: std.mem.Allocator,
    environ: std.process.Environ.Map,
    game: []const u8,

    /// A project without a history in `dir`, which is the person's home too.
    fn open(arena: std.mem.Allocator, dir: std.Io.Dir) !Terminal {
        const base = try dir.realPathFileAlloc(io, ".", arena);
        const game = try std.fs.path.join(arena, &.{ base, "game" });
        var project = try ops_mod.Project.createWithOptions(testing.allocator, game, "empty", "Game", .{ .git = false });
        project.deinit();
        var terminal: Terminal = .{ .arena = arena, .environ = try testing.environ.createMap(arena), .game = game };
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| {
            try terminal.environ.put(name, base);
        }
        try terminal.environ.put("ZIGAME_TRUSTED_PROJECTS", try std.fs.path.join(arena, &.{ base, "trusted.json" }));
        return terminal;
    }

    /// Type `command` with the project's folder, and read what it said on the
    /// way to `code`.
    fn says(self: *const Terminal, command: []const u8, code: u8) ![]const u8 {
        return self.saysOf(command, &.{}, code);
    }

    /// The same with more words behind the folder.
    fn saysOf(self: *const Terminal, command: []const u8, words: []const []const u8, code: u8) ![]const u8 {
        const argv = try std.mem.concat(self.arena, []const u8, &.{ &.{ zigame_exe.?, command, self.game }, words });
        const result = try child_run.run(self.arena, io, .{ .argv = argv, .environ_map = &self.environ });
        errdefer std.debug.print("zigame {s}\n{s}{s}\n", .{ command, result.stdout, result.stderr });
        try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
        return std.mem.concat(self.arena, u8, &.{ result.stdout, result.stderr });
    }
};

test "start-history gives a project without a history its first checkpoint, and says what it did" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const terminal: Terminal = try .open(arena_state.allocator(), tmp.dir);

    try expectHas(try terminal.says("history", 1), "zigame start-history");
    try tmp.dir.createDirPath(io, "game/.codex");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/.codex/config.toml", .data = "[mcp_servers.mine.env]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/.env", .data = "API_KEY=for this person alone\n" });
    const begins = try terminal.says("start-history", 0);
    try expectHas(begins, "the history begins with ");
    try expectHas(begins, "Kept out: a .env file, .codex (they can hold keys)");
    try expectHas(try terminal.says("start-history", 0), "has a history already");
    try expectHas(try terminal.says("history", 0), "1 checkpoint(s)");
}

test "a checkpoint with nothing to save names the files that no checkpoint takes in for their name" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const terminal: Terminal = try .open(arena_state.allocator(), tmp.dir);
    _ = try terminal.says("start-history", 0);
    const nothing = "nothing to save: every change is in a checkpoint already";
    try expectHas(try terminal.saysOf("checkpoint", &.{"a"}, 0), nothing ++ "\n");
    try tmp.dir.createDirPath(io, "game/data");
    // Nobody is told to put their keys into the history.
    try tmp.dir.writeFile(io, .{ .sub_path = "game/.env", .data = "API_KEY=for this person alone\n" });
    try expectHas(try terminal.saysOf("checkpoint", &.{"a"}, 0), nothing ++ "\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/data/forest.env", .data = "light = 3\n" });
    try expectHas(try terminal.saysOf("checkpoint", &.{"a forest"}, 0), nothing ++ ", but data/forest.env. No checkpoint takes in a new file that is called like a .env");
}

test "start-history on a computer without Git begins nothing, and says what it needs" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var terminal: Terminal = try .open(arena, tmp.dir);
    // Whatever PATH says, zigame looks into the folder of Git's installer on Windows, and elsewhere
    // into those of a person's tools: a Git there can't be hidden.
    const tools = try std.mem.join(arena, ":", try program_path.launchDirs(arena, io, null));
    if (try git_process.locate(arena, io, .{ .path = tools, .program_files = terminal.environ.get("ProgramFiles"), .local_app_data = terminal.game })) |_| return error.SkipZigTest;
    try terminal.environ.put("PATH", terminal.game);
    try expectHas(try terminal.says("start-history", 1), "git-scm.com");
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "game/.git", .{}));
}

fn expectHas(text: []const u8, words: []const u8) !void {
    errdefer std.debug.print("\"{s}\" is not in: {s}\n", .{ words, text });
    try testing.expect(std.mem.indexOf(u8, text, words) != null);
}
