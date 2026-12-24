//! `beginning.zig` on a folder with files in it, without a Session: a start
//! that is stopped, or cut off, leaves the project as it was, and two never
//! begin one history. Git is held by a filter or a hook of the repository's own,
//! or by a file so big that it reads for seconds; nothing here waits for a clock.
const std = @import("std");
const builtin = @import("builtin");
const beginning = @import("beginning.zig");
const git = @import("git.zig");
const child_run = @import("../util/child_run.zig");
const shared_file = @import("../util/shared_file.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Dir = std.Io.Dir;
const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectError = testing.expectError;

/// `clean` of the filter: it marks that it holds git, and lets go when the
/// test's file is there or its own mark is gone with the test's folder.
const hold_script =
    \\: > "{0s}/held"
    \\while [ ! -e "{0s}/release" ] && [ -e "{0s}/held" ]; do sleep 0.01; done
    \\cat
    \\
;

const Game = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    /// The folder the project's is in.
    base: []const u8 = "",
    root: []const u8 = "",
    handle: child_run.Handle = .{},
    ended: beginning.Error!void = {},
    over: std.atomic.Value(bool) = .init(false),

    /// In place: its threads keep pointers into it.
    fn init(self: *Game) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        errdefer self.deinit();
        const arena = self.arena_state.allocator();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        self.base = try arena.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        self.root = try std.fs.path.join(arena, &.{ self.base, "game" });
        try self.write("game/project.json", "{}");
        try self.write("game/scripts/spin.lua", "-- mine\n");
        var runner: git.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(arena, &.{"version"}) catch false)) return error.SkipZigTest;
    }

    fn deinit(self: *Game) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Game, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn has(self: *Game, path: []const u8) bool {
        self.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }

    fn run(self: *Game, words: []const []const u8) ![]const u8 {
        var runner: git.Runner = .{ .io = io, .root = self.root };
        return runner.output(self.arena_state.allocator(), words);
    }

    /// A `git init` by hand, and the test's folder as its shell spells it.
    fn initByHand(self: *Game) ![]const u8 {
        _ = try self.run(&.{ "init", "-q" });
        const base = try self.arena_state.allocator().dupe(u8, self.base);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, base, '\\', '/');
        return base;
    }

    /// `initByHand`, whose `git add` stops at `zz.hold`.
    fn holdGit(self: *Game) !void {
        const arena = self.arena_state.allocator();
        const base = try self.initByHand();
        try self.tmp.dir.writeFile(io, .{ .sub_path = "hold.sh", .data = try std.fmt.allocPrint(arena, hold_script, .{base}) });
        try self.write("game/.gitattributes", "*.hold filter=hold\n");
        try self.write("game/zz.hold", "the last one\n");
        _ = try self.run(&.{ "config", "filter.hold.clean", try std.fmt.allocPrint(arena, "sh '{s}/hold.sh'", .{base}) });
    }

    /// `initByHand`, whose `git commit` stops at a hook, as at a signing program
    /// that asks for its password.
    fn holdCommit(self: *Game) !void {
        const arena = self.arena_state.allocator();
        const base = try self.initByHand();
        try self.write("game/.git/hooks/pre-commit", try std.fmt.allocPrint(arena, "#!/bin/sh\n" ++ hold_script, .{base}));
        if (builtin.os.tag == .windows) return;
        const hook = try self.tmp.dir.openFile(io, "game/.git/hooks/pre-commit", .{});
        defer hook.close(io);
        try hook.setPermissions(io, .fromMode(0o755));
    }

    fn request(self: *Game, has_repository: bool) beginning.Request {
        return .{
            .root = self.root,
            .has_repository = has_repository,
            .subject = "how it was",
            .leave_out = ".zigame/\n",
            .never = &.{".zigame"},
            .handle = &self.handle,
        };
    }

    fn begin(self: *Game, has_repository: bool) void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        self.ended = beginning.begin(arena_state.allocator(), io, self.request(has_repository));
        self.over.store(true, .release);
    }

    /// Begin on another thread, and stop it once `sign` is there. That alone
    /// has to end it: after half a minute the test lets the filter go, and fails.
    fn stopAt(self: *Game, has_repository: bool, sign: []const u8) !void {
        const thread = try std.Thread.spawn(.{}, begin, .{ self, has_repository });
        defer thread.join();
        var patience: Patience = .start(io, "git to read the project's files");
        while (!self.has(sign)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
        self.handle.end();
        for (0..15_000) |_| {
            if (self.over.load(.acquire)) return;
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
        self.tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" }) catch {};
        return error.NotStopped;
    }

    /// The history has one commit, and the game is in it.
    fn expectBegun(self: *Game) !void {
        try testing.expectEqualStrings("how it was", try self.run(&.{ "log", "--format=%s" }));
        const files = try self.run(&.{ "ls-tree", "-r", "--name-only", "HEAD" });
        errdefer std.debug.print("in it:\n{s}\n", .{files});
        try expect(std.mem.indexOf(u8, files, "scripts/spin.lua") != null);
        try expect(std.mem.indexOf(u8, files, ".zigame") == null);
        try testing.expectEqualStrings("", try self.run(&.{ "status", "--porcelain" }));
        try expect(!self.has("game/.zigame/beginning"));
    }
};

test "a history that is stopped while git reads the files leaves no .git, and the next one begins" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    // Nothing is written of it: the system answers zeros, and git reads them all.
    {
        const big = try game.tmp.dir.createFile(io, "game/big.bin", .{});
        defer big.close(io);
        try big.setLength(io, 1 << 30);
    }
    try game.stopAt(false, "game/.zigame/beginning/.git/index.lock");
    try expectError(error.Stopped, game.ended);
    try expect(!game.has("game/.git"));
    try expect(!game.has("game/.zigame/beginning"));

    try game.tmp.dir.deleteFile(io, "game/big.bin");
    game.handle = .{};
    game.begin(false);
    try game.ended;
    try game.expectBegun();
}

test "a history that is stopped in a repository made by hand leaves it without a commit, and ready for the next one" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.holdGit();
    try game.stopAt(true, "held");
    try expectError(error.Stopped, game.ended);
    try expect(!game.has("game/.git/index.lock"));
    try testing.expectEqualStrings("", try game.run(&.{ "for-each-ref", "refs/heads" }));

    try game.tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    game.handle = .{};
    game.begin(true);
    try game.ended;
    try game.expectBegun();
}

test "a history whose first commit waits for a program is stopped like one that reads files, and the next one begins" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.holdCommit();
    try game.stopAt(true, "held");
    try expectError(error.Stopped, game.ended);
    try expect(!game.has("game/.git/index.lock"));
    try testing.expectEqualStrings("", try game.run(&.{ "for-each-ref", "refs/heads" }));
    try expect(game.has("game/scripts/spin.lua"));

    try game.tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    game.handle = .{};
    game.begin(true);
    try game.ended;
    try game.expectBegun();
}

test "a file that is deleted while git takes the files in stops no history: it is begun without that file" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    const base = try game.initByHand();
    // Git has listed every file by then, and comes to this one first.
    try game.write("game/.gitattributes", "*.takes filter=takes\n");
    try game.write("game/a.takes", "the first one\n");
    try game.write("game/zz.lua", "-- gone in a moment\n");
    _ = try game.run(&.{ "config", "filter.takes.clean", try std.fmt.allocPrint(game.arena_state.allocator(), "rm -f '{s}/game/zz.lua'; cat", .{base}) });
    game.begin(true);
    try game.ended;
    try expect(!game.has("game/zz.lua"));
    try game.expectBegun();
    try testing.expectEqualStrings("", try game.run(&.{ "ls-tree", "-r", "--name-only", "HEAD", "--", "zz.lua" }));
}

test "what a history that was cut off left behind is cleared away, and two never begin together" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.write("game/.zigame/beginning/.git/HEAD", "half of one");
    {
        const lock = try shared_file.create(game.tmp.dir, io, "game/" ++ beginning.lock_file, .{ .lock = .exclusive });
        defer lock.close(io);
        game.begin(false);
        try expectError(error.GitFailed, game.ended);
        try expect(!game.has("game/.git"));
        try expect(game.has("game/.zigame/beginning/.git/HEAD"));
    }
    game.begin(false);
    try game.ended;
    try game.expectBegun();

    // One that did not hear of it adds no second beginning to it.
    game.begin(true);
    try expectError(error.GitFailed, game.ended);
    game.begin(false);
    try expectError(error.GitFailed, game.ended);
    try game.expectBegun();
}
