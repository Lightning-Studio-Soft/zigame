//! `left_out.zig`: a checkpoint has the recording and not what its frames took
//! on this computer, in a project of today and in one made before the line was
//! in `.gitignore`.
const std = @import("std");
const left_out = @import("left_out.zig");
const git = @import("git.zig");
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
    const before = game.read(".git/info/exclude") catch "";
    try left_out.ensure(arena, testing.io, game.root);
    try testing.expectEqualStrings(before, game.read(".git/info/exclude") catch "");

    try game.write(".gitignore", older_ignore);
    try game.write(".git/info/exclude", "*.log");
    for (0..2) |_| try left_out.ensure(arena, testing.io, game.root);
    try testing.expectEqualStrings(older_ignore, try game.read(".gitignore"));
    const after = try game.read(".git/info/exclude");
    try testing.expect(std.mem.startsWith(u8, after, "*.log\n"));
    try testing.expectEqual(1, std.mem.count(u8, after, left_out.frames_line));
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
