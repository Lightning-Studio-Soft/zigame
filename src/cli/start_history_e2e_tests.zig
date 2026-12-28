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

    /// What `zigame aside` answers with `--json`, among the lines of the log.
    fn asideJson(self: *const Terminal, comptime Answer: type, words: []const []const u8) !Answer {
        const said = try self.saysOf("aside", try std.mem.concat(self.arena, []const u8, &.{ words, &.{"--json"} }), 0);
        errdefer std.debug.print("{s}\n", .{said});
        var lines = std.mem.tokenizeAny(u8, said, "\r\n");
        while (lines.next()) |line| {
            if (line[0] == '[' or line[0] == '{') return std.json.parseFromSliceLeaky(Answer, self.arena, line, .{ .ignore_unknown_fields = true });
        }
        return error.NoJson;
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

test "an undo and a rollback say what of a person's they kept, and the command that gives it back" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const terminal: Terminal = try .open(arena, tmp.dir);
    _ = try terminal.says("start-history", 0);
    const list = "game/list.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = "of the history\n" });
    _ = try terminal.saysOf("checkpoint", &.{"a list"}, 0);
    try tmp.dir.deleteFile(io, list);
    _ = try terminal.saysOf("checkpoint", &.{"no list"}, 0);
    const exclude = "game/.git/info/exclude";
    const lines = try tmp.dir.readFileAlloc(io, exclude, arena, .limited(1 << 16));
    try tmp.dir.writeFile(io, .{ .sub_path = exclude, .data = try std.mem.concat(arena, u8, &.{ lines, "\n/list.txt\n" }) });
    const mine = "for this person alone\n";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = mine });

    const kept = "list.txt was in no checkpoint, and the history has another one there (`zigame aside ";
    try expectHas(try terminal.says("undo", 0), kept);
    _ = try terminal.says("redo", 0);
    try testing.expectEqualStrings(mine, try tmp.dir.readFileAlloc(io, list, arena, .limited(100)));
    const back = try terminal.saysOf("rollback", &.{"HEAD~1"}, 0);
    try expectHas(back, "yours, in no checkpoint, and one comes back there: list.txt\n  kept aside: 1 file(s), 22 B\n");
    try expectHas(back, kept);
    try testing.expectEqualStrings("of the history\n", try tmp.dir.readFileAlloc(io, list, arena, .limited(100)));
    // The file of the checkpoint goes again, so the flag is asked for.
    _ = try terminal.saysOf("rollback", &.{ "--latest", "--delete" }, 0);
    try testing.expectEqualStrings(mine, try tmp.dir.readFileAlloc(io, list, arena, .limited(100)));

    try tmp.dir.writeFile(io, .{ .sub_path = "game/project.json", .data = "{\"name\":\"Game\",\"engine_version\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"extra\":1}\n" });
    const discarded = try terminal.saysOf("rollback", &.{ "HEAD", "--discard" }, 0);
    try expectHas(discarded, "--discard keeps the unsaved files aside: 86 B\n");
    try expectHas(discarded, "what you discarded of project.json (`zigame aside ");

    // What it takes is said, and the set goes when somebody names it.
    const sets = try terminal.saysOf("aside", &.{"list"}, 0);
    try expectHas(sets, "  1 file(s), 86 B\n    project.json  (86 bytes)\n1 set(s) kept aside, 86 B\n");
    const id = sets[0..std.mem.indexOfScalar(u8, sets, ' ').?];
    try expectHas(try terminal.saysOf("aside", &.{ "delete", id }, 0), "deleted 1 file(s), 86 B, that were kept aside as ");
    try expectHas(try terminal.saysOf("aside", &.{"list"}, 0), "0 set(s) kept aside");
    _ = try terminal.saysOf("aside", &.{ "delete", id }, 1);
}

test "aside answers in JSON for each of its three actions, as its line in --help says" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const terminal: Terminal = try .open(arena, tmp.dir);
    _ = try terminal.says("start-history", 0);
    const list = "game/list.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = "of the history\n" });
    _ = try terminal.saysOf("checkpoint", &.{"a list"}, 0);

    const Set = struct { id: []const u8, bytes: u64, file_count: usize };
    try testing.expectEqual(@as(usize, 0), (try terminal.asideJson([]Set, &.{"list"})).len);
    const mine = "for this person alone\n";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = mine });
    _ = try terminal.saysOf("rollback", &.{ "HEAD", "--discard" }, 0);
    const discarded = try terminal.asideJson([]Set, &.{"list"});
    try testing.expectEqual(@as(usize, 1), discarded.len);
    try testing.expectEqual(@as(usize, 1), discarded[0].file_count);
    try testing.expectEqual(@as(u64, mine.len), discarded[0].bytes);

    const restored = try terminal.asideJson(struct { restored: []const []const u8 }, &.{ "restore", discarded[0].id });
    try testing.expectEqual(@as(usize, 1), restored.restored.len);
    try testing.expectEqualStrings("list.txt", restored.restored[0]);
    try testing.expectEqualStrings(mine, try tmp.dir.readFileAlloc(io, list, arena, .limited(100)));

    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = "another one\n" });
    _ = try terminal.saysOf("rollback", &.{ "HEAD", "--discard" }, 0);
    const sets = try terminal.asideJson([]Set, &.{"list"});
    const last = sets[sets.len - 1].id;
    const deleted = try terminal.asideJson(struct { deleted: []const u8, files: usize }, &.{ "delete", last });
    try testing.expectEqualStrings(last, deleted.deleted);
    try testing.expectEqual(@as(usize, 1), deleted.files);
    try testing.expectEqual(sets.len - 1, (try terminal.asideJson([]Set, &.{"list"})).len);
}

test "an undo that stops at a new file names it, and says what to do" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const terminal: Terminal = try .open(arena, tmp.dir);
    _ = try terminal.says("start-history", 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "game/plan.txt", .data = "of the history\n" });
    _ = try terminal.saysOf("checkpoint", &.{"a plan"}, 0);
    try tmp.dir.deleteFile(io, "game/plan.txt");
    _ = try terminal.saysOf("checkpoint", &.{"no plan"}, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "game/plan.txt", .data = "a new one\n" });
    const stopped = try terminal.says("undo", 1);
    try expectHas(stopped, "a new file, in no checkpoint, is where one comes back: plan.txt");
    try expectHas(stopped, "zigame: a new file of yours is where one comes back (the log names it): move it away or make a checkpoint, then undo again\n");
    try tmp.dir.rename("game/plan.txt", tmp.dir, "game/my-plan.txt", io);
    _ = try terminal.says("undo", 0);
    try testing.expectEqualStrings("of the history\n", try tmp.dir.readFileAlloc(io, "game/plan.txt", arena, .limited(100)));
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

test "a zigame that is killed once a rollback has moved files aside: the next command puts them back and says so" {
    if (comptime zigame_exe == null) return error.SkipZigTest;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // a git that is a script, and a signal
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var terminal: Terminal = try .open(arena, tmp.dir);
    _ = try terminal.says("start-history", 0);
    const list = "game/list.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = "of the history\n" });
    _ = try terminal.saysOf("checkpoint", &.{"a list"}, 0);
    const mine = "for this person alone\n";
    try tmp.dir.writeFile(io, .{ .sub_path = list, .data = mine });

    // A git that ends whoever called it, where it is asked to write the files.
    const git = try git_process.gitExecutable(io);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/git",
        .data = try std.fmt.allocPrint(arena, "#!/bin/sh\nfor word; do case \"$word\" in checkout) kill -9 $PPID; exit 1;; esac; done\nexec '{s}' \"$@\"\n", .{git}),
        .flags = .{ .permissions = .executable_file },
    });
    const bin = try tmp.dir.realPathFileAlloc(io, "bin", arena);
    const path = terminal.environ.get("PATH") orelse "";
    var killing = terminal;
    killing.environ = try terminal.environ.clone(arena);
    try killing.environ.put("PATH", try std.mem.concat(arena, u8, &.{ bin, ":", path }));
    const argv = [_][]const u8{ zigame_exe.?, "rollback", terminal.game, "HEAD", "--discard" };
    const killed = try child_run.run(arena, io, .{ .argv = &argv, .environ_map = &killing.environ });
    errdefer std.debug.print("{s}{s}\n", .{ killed.stdout, killed.stderr });
    try testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, killed.term);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, list, .{}));

    try expectHas(try terminal.saysOf("aside", &.{"list"}, 0), "zigame was stopped while it wrote files of the history. Back where it was: list.txt.");
    try testing.expectEqualStrings(mine, try tmp.dir.readFileAlloc(io, list, arena, .limited(100)));
    try expectHas(try terminal.saysOf("aside", &.{"list"}, 0), "0 set(s) kept aside");
}
