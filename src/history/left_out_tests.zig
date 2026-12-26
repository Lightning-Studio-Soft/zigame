//! `left_out.zig`: a checkpoint has the recording and not what its frames took
//! on this computer, in a project of today and in one made before the line was
//! in `.gitignore`. Nor has it a new `.env`, in either.
const std = @import("std");
const left_out = @import("left_out.zig");
const git = @import("git.zig");
const private_files = @import("../project/private_files.zig");
const ops_mod = @import("../ops/ops.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const Session = ops_mod.Session;

/// A project with a repository of its own, and a recording in it.
const Game = struct {
    tmp: testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,

    fn init() !Game {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(testing.io, &buffer)], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{});
        project.deinit();
        var self: Game = .{ .tmp = tmp, .root = root, .arena = .init(allocator) };
        errdefer self.arena.deinit();
        if ((try self.ask(&.{ "rev-parse", "--git-dir" })) == null) return error.SkipZigTest;
        return self;
    }

    fn deinit(self: *Game) void {
        self.arena.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Game, relative: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
    }

    fn read(self: *Game, relative: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, self.arena.allocator(), .limited(1 << 20));
    }

    fn record(self: *Game) !void {
        try self.write("replays/bug.replay", "zigame_replay 1\n");
        try self.write("replays/bug.replay.perf.json", "{\"machine\":{\"cpu\":\"this one\"}}\n");
    }

    fn ask(self: *Game, args: []const []const u8) !?[]const u8 {
        var runner: git.Runner = .{ .io = testing.io, .root = self.root };
        return runner.probe(self.arena.allocator(), args);
    }
};

/// The ignore file of a project made with 1.0.
const older_ignore = "# zigame engine cache, exported schema, logs, screenshots\n.zigame/\n__pycache__/\n*.pyc\n";

test "left out: a checkpoint has the recording, and not what its frames took on this computer" {
    for ([_]?[]const u8{ null, older_ignore, "" }) |ignore| {
        var game = try Game.init();
        defer game.deinit();
        if (ignore) |text| try game.write(".gitignore", text);
        try game.record();
        const session = try Session.open(allocator, testing.io, game.root);
        defer session.deinit();
        try session.loadDefaultScene();
        const made = try session.ops().checkpoint(allocator, .{ .summary = "a recording of the bug" });
        defer Session.freeCheckpointResult(allocator, made);
        const files = (try game.ask(&.{ "ls-tree", "-r", "--name-only", "HEAD" })).?;
        errdefer std.debug.print("in the checkpoint:\n{s}\n", .{files});
        try testing.expect(left_out.hasLine(files, "replays/bug.replay"));
        try testing.expect(std.mem.indexOf(u8, files, "perf.json") == null);
        // Git has no more to say of it, whoever asks.
        try testing.expect(std.mem.indexOf(u8, (try game.ask(&.{ "status", "--porcelain" })).?, "perf.json") == null);
    }
}

test "left out: a project of today says so itself, and an older one is not changed for it" {
    var game = try Game.init();
    defer game.deinit();
    const arena = game.arena.allocator();
    try left_out.ensure(arena, testing.io, game.root);
    try testing.expectEqual(0, std.mem.count(u8, try game.read(".git/info/exclude"), left_out.frames_line));

    try game.write(".gitignore", older_ignore);
    try game.write(".git/info/exclude", "*.log");
    for (0..2) |_| try left_out.ensure(arena, testing.io, game.root);
    try testing.expectEqualStrings(older_ignore, try game.read(".gitignore"));
    const after = try game.read(".git/info/exclude");
    try testing.expect(std.mem.endsWith(u8, after, "\n*.log"));
    try testing.expectEqual(1, std.mem.count(u8, after, left_out.frames_line));
}

test "left out: the next checkpoint of a project that has a history takes no new .env, and the lines for it are written once" {
    const mine = "# mine\n*.log\n!.env.shared";
    for ([_]?[]const u8{ null, older_ignore, "" }) |ignore| {
        var game = try Game.init();
        defer game.deinit();
        if (ignore) |text| try game.write(".gitignore", text);
        try game.write(".git/info/exclude", mine);
        const shared = [_][]const u8{ "sub/.env.example", ".env.sample", "sub/.env.defaults", ".env.shared" };
        for ([_][]const u8{ ".env", "sub/.env.local" } ++ shared) |path| try game.write(path, "API_KEY=\n");
        const session = try Session.open(allocator, testing.io, game.root);
        defer session.deinit();
        var told: []const u8 = "";
        for (0..2) |time| {
            try game.write("scripts/server.lua", if (time == 0) "return 1\n" else "return 2\n");
            const made = try session.ops().checkpoint(allocator, .{ .summary = "a server" });
            defer Session.freeCheckpointResult(allocator, made);
            const files = (try game.ask(&.{ "ls-tree", "-r", "--name-only", "HEAD" })).?;
            errdefer std.debug.print("in the checkpoint:\n{s}\n", .{files});
            for ([_][]const u8{"scripts/server.lua"} ++ shared) |path| try testing.expect(left_out.hasLine(files, path));
            for ([_][]const u8{ ".env", "sub/.env.local" }) |path| {
                try testing.expect(!left_out.hasLine(files, path));
                try testing.expectEqualStrings("API_KEY=\n", try game.read(path));
            }
            // What somebody wrote there stands as they wrote it, and has the last word.
            const now = try game.read(".git/info/exclude");
            try testing.expect(std.mem.endsWith(u8, now, "\n" ++ mine));
            if (time == 1) try testing.expectEqualStrings(told, now);
            told = now;
        }
        if (ignore) |text| try testing.expectEqualStrings(text, try game.read(".gitignore"));
    }
}

/// Names on both sides of `private_files.isEnv`, and of its first rule, which an
/// older zigame has told the repository of a project.
const env_names = [_][]const u8{
    ".env",         ".env.local",      ".env-local",    ".env_prod",     ".envrc",        ".envrc.local", ".envs",          "prod.env",
    "game.env",     ".env.x.example",  ".env.example",  ".env-example",  ".env_template", ".envrc.dist",  "sample.env",     "my.sample.env",
    "env",          "prod.env.lua",    "environment",   ".environment",  ".env.defaults", "defaults.env", ".env.defaults2", "a.envx",
    "x.env.local",  "x.env.bak",       "x.env.old",     "x.env.orig",    ".x.env.swp",    "x.env~",       "#x.env#",        "#.env#",
    "#.env.local#", "example.env.bak", ".env.example~", "#example.env#", "x.env.hdr",     "#x.env",       "x.env.bak.png",  "#env#",
    "x.bak",
};

test "left out: git leaves out exactly what a build does, also where an older zigame told it of a .env" {
    const older_lines = ".env\n.env.*\n!.env.example\n!.env.sample\n!.env.template\n!.env.dist\n!.env.defaults\n";
    for ([_][]const u8{ "", older_lines }) |lines| {
        var game = try Game.init();
        defer game.deinit();
        const arena = game.arena.allocator();
        try game.write(".git/info/exclude", lines);
        for (env_names) |name| try game.write(try std.mem.concat(arena, u8, &.{ "sub/", name }), "API_KEY=\n");
        try left_out.ensure(arena, testing.io, game.root);
        const new = (try game.ask(&.{ "ls-files", "--others", "--exclude-standard" })).?;
        const ask = [_][]const u8{ "ls-files", "--others", "--" };
        const named = (try game.ask(try std.mem.concat(arena, []const u8, &.{ &ask, private_files.env_pathspecs }))).?;
        for (env_names) |name| {
            errdefer std.debug.print("{s}\n", .{name});
            const path = try std.mem.concat(arena, u8, &.{ "sub/", name });
            try testing.expectEqual(!private_files.isEnv(name), left_out.hasLine(new, path));
            try testing.expectEqual(private_files.isEnv(name), left_out.hasLine(named, path));
        }
    }
}

test "left out: a project made in a folder that has a .env begins without it" {
    var game = try Game.init();
    defer game.deinit();
    const arena = game.arena.allocator();
    var second: Game = .{ .tmp = game.tmp, .root = try std.fmt.allocPrint(arena, "{s}-two", .{game.root}), .arena = .init(arena) };
    try second.write("server/.env", "API_KEY=for this person alone\n");
    var project = try ops_mod.Project.createWithOptions(allocator, second.root, "empty", "Second", .{});
    project.deinit();
    const files = (try second.ask(&.{ "ls-tree", "-r", "--name-only", "HEAD" })).?;
    errdefer std.debug.print("in the first checkpoint:\n{s}\n", .{files});
    try testing.expect(left_out.hasLine(files, "project.json"));
    try testing.expect(std.mem.indexOf(u8, files, ".env") == null);
    try testing.expectEqualStrings("API_KEY=for this person alone\n", try second.read("server/.env"));
}

test "left out: a .env goes in where the project's own .gitignore asks for it, and one that the history holds stays in it" {
    var game = try Game.init();
    defer game.deinit();
    try game.write(".gitignore", older_ignore ++ "!.env\n");
    try game.write("held/.env.old", "API_KEY=1\n");
    for ([_][]const []const u8{ &.{ "add", "-f", "--", "held" }, &.{ "-c", "user.name=zigame", "-c", "user.email=zigame@localhost", "commit", "-q", "-m", "by hand" } }) |words| try testing.expect(try game.ask(words) != null);
    for ([_][]const u8{ ".env", ".env.local", "held/.env.old" }) |path| try game.write(path, "API_KEY=2\n");
    const session = try Session.open(allocator, testing.io, game.root);
    defer session.deinit();
    Session.freeCheckpointResult(allocator, try session.ops().checkpoint(allocator, .{ .summary = "a server" }));
    const files = (try game.ask(&.{ "ls-tree", "-r", "--name-only", "HEAD" })).?;
    errdefer std.debug.print("in the checkpoint:\n{s}\n", .{files});
    try testing.expect(left_out.hasLine(files, ".env"));
    try testing.expect(!left_out.hasLine(files, ".env.local"));
    try testing.expectEqualStrings("API_KEY=2", (try game.ask(&.{ "show", "HEAD:held/.env.old" })).?);
}

test "left out: a .env that is here alone is known by its topmost name, and only then" {
    var game = try Game.init();
    defer game.deinit();
    const arena = game.arena.allocator();
    // As a project made before this: git has been told nothing, and is asked.
    try game.write(".git/info/exclude", "");
    for ([_][]const u8{ ".env", "tools/.env/lib/site.py", "sub/.env.example", "a.lua" }) |path| try game.write(path, "mine\n");
    const asked = [_][]const u8{ "a.lua", "tools/.env/lib/site.py", ".env", "tools/.env/lib/other.py", "sub/.env.example", "sub/.env", ".env/lib.py" };
    const found = try left_out.onlyHere(arena, testing.io, game.root, &asked);
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("tools/.env", found[0]);
    try testing.expectEqualStrings(".env", found[1]);
    const rest = try left_out.others(arena, found, &asked);
    try testing.expectEqualStrings("a.lua sub/.env.example sub/.env", try std.mem.join(arena, " ", rest));
    // One that the history holds is no such file.
    try testing.expect(try game.ask(&.{ "add", "-f", "--", ".env" }) != null);
    try testing.expectEqual(0, (try left_out.onlyHere(arena, testing.io, game.root, &.{ ".env", "a.lua" })).len);
}

test "left out: a history that begins leaves out what the project's own list does not name, once" {
    var game = try Game.init();
    defer game.deinit();
    const arena = game.arena.allocator();
    const own = "# mine\n.zigame/\r\n*.log\n";
    try game.write(".gitignore", own);
    try game.write(".git/info/exclude", "*.pyc");
    for (0..2) |_| try left_out.ensureAll(arena, testing.io, game.root, game.root, "# what it is\n.zigame/\n\n__pycache__/\n*.pyc\n/dist/\n");
    try testing.expectEqualStrings("*.pyc\n# zigame: not part of the game\n__pycache__/\n/dist/\n", try game.read(".git/info/exclude"));
    try testing.expectEqualStrings(own, try game.read(".gitignore"));
}

test "left out: without a repository there is nothing to keep it out of" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    // Inside no other one: the test's folder is in this checkout's.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = "gitdir: nowhere\n" });
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    try testing.expectError(error.GitFailed, left_out.ensure(arena.allocator(), testing.io, root));
}

/// The computer's own `Io` on a disk with no room left.
const FullDisk = struct {
    var vtable: std.Io.VTable = undefined;

    fn io() std.Io {
        vtable = testing.io.vtable.*;
        vtable.operate = operate;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        return switch (operation) {
            .file_write_streaming => .{ .file_write_streaming = error.NoSpaceLeft },
            else => testing.io.vtable.operate(userdata, operation),
        };
    }
};

test "left out: on a full disk what somebody wrote into the exclude file stays" {
    var game = try Game.init();
    defer game.deinit();
    const mine = "# mine\n*.mine\n";
    try game.write(".git/info/exclude", mine);
    try testing.expectError(error.IoFailed, left_out.ensure(game.arena.allocator(), FullDisk.io(), game.root));
    try testing.expectEqualStrings(mine, try game.read(".git/info/exclude"));
}

test "left out: an exclude file that begins with a byte order mark keeps its first line" {
    var game = try Game.init();
    defer game.deinit();
    try game.write(".git/info/exclude", "\xEF\xBB\xBF*.mine\n");
    try game.write("a.mine", "x");
    try testing.expect(try game.ask(&.{ "check-ignore", "a.mine" }) != null);
    try left_out.ensure(game.arena.allocator(), testing.io, game.root);
    try testing.expect(try game.ask(&.{ "check-ignore", "a.mine" }) != null);
    try testing.expect(try game.ask(&.{ "check-ignore", ".env" }) != null);
}
