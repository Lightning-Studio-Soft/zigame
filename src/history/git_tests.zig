//! The `git` runner: what a failed run says in the log, and the rule that
//! keeps a silent refusal from being reported as a fault.
//!
//! The bug these pin: `git config --get <unset key>` exits 1 and prints
//! NOTHING, so the strict path logged `error(history): git config:` — a red
//! status light at editor startup naming neither the setting nor the reason
//! (2026-09-04). Reads go through `configValue` / `configMatching`, where
//! "unset" is an answer; and no failure line can be empty any more.
const std = @import("std");
const git = @import("git.zig");
const git_process = @import("../util/git_process.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "commandText joins the whole command" {
    var buffer: [git.max_command_len]u8 = undefined;
    try expectEqualStrings(
        "git config --get zigame.mainline",
        git.commandText(&buffer, &.{ "git", "config", "--get", "zigame.mainline" }),
    );
}

test "commandText of one argument, and of none" {
    var buffer: [git.max_command_len]u8 = undefined;
    try expectEqualStrings("status", git.commandText(&buffer, &.{"status"}));
    try expectEqualStrings("", git.commandText(&buffer, &.{}));
}

test "commandText cuts a long commit message instead of overflowing" {
    var buffer: [git.max_command_len]u8 = undefined;
    // `**` is gone from the language on this master: `@splat` builds the
    // long argument instead.
    const long: [400]u8 = @splat('x');
    const text = git.commandText(&buffer, &.{ "commit", "-m", &long });
    try expect(text.len <= git.max_command_len);
    try expect(std.mem.startsWith(u8, text, "commit -m xxx"));
    try expect(std.mem.endsWith(u8, text, "…"));
}

test "commandText cuts between arguments too" {
    var buffer: [git.max_command_len]u8 = undefined;
    const wide: [git.max_command_len - 4]u8 = @splat('y');
    const text = git.commandText(&buffer, &.{ &wide, "second", "third" });
    try expect(text.len <= git.max_command_len);
    try expect(std.mem.endsWith(u8, text, "…"));
}

test "exitText names the code" {
    const output: git.Output = .{ .ok = false, .term = .{ .exited = 128 }, .stdout = &.{}, .stderr = &.{} };
    var buffer: [48]u8 = undefined;
    try expectEqualStrings("exited 128", output.exitText(&buffer));
}

test "exitText names an unknown end without a signal payload" {
    const output: git.Output = .{ .ok = false, .term = .{ .unknown = 3 }, .stdout = &.{}, .stderr = &.{} };
    var buffer: [48]u8 = undefined;
    try expectEqualStrings("ended in an unknown way (3)", output.exitText(&buffer));
}

/// An empty git repository in a throwaway directory.
const Repo = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Repo {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        var repo: Repo = .{ .tmp = tmp, .root = root };
        try repo.exec(&.{ "init", "-q" });
        return repo;
    }

    fn deinit(self: *Repo) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// `git <args>` in the repository, ignoring its output; fails the test when
    /// git itself could not run. Not called `git`: a method of that name would
    /// shadow the module under test inside this struct.
    fn exec(self: *Repo, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "git");
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
        });
        allocator.free(result.stdout);
        allocator.free(result.stderr);
        if (!result.term.success()) return error.GitFailed;
    }

    fn runner(self: *Repo) git.Runner {
        return .{ .io = std.testing.io, .root = self.root };
    }
};

test "configValue answers null for a key nobody set" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();
    // The exact read that lit the status light red: a project that has never
    // been forked has no `zigame.mainline`.
    try expectEqual(@as(?[]u8, null), try runner.configValue(allocator, "zigame.mainline"));
}

test "configValue answers the value when it is set, and null when it is empty" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();
    try repo.exec(&.{ "config", "zigame.mainline", "trunk" });
    const value = (try runner.configValue(allocator, "zigame.mainline")).?;
    defer allocator.free(value);
    try expectEqualStrings("trunk", value);

    try repo.exec(&.{ "config", "zigame.blank", "" });
    try expectEqual(@as(?[]u8, null), try runner.configValue(allocator, "zigame.blank"));
}

test "configMatching answers an empty string when nothing matches" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();
    const settings = try runner.configMatching(allocator, "^branch\\.");
    defer allocator.free(settings);
    try expectEqualStrings("", settings);
}

test "configMatching answers the lines that match" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();
    try repo.exec(&.{ "config", "branch.fork/try.description", "a try" });
    const settings = try runner.configMatching(allocator, "^branch\\.");
    defer allocator.free(settings);
    try expect(std.mem.indexOf(u8, settings, "branch.fork/try.description a try") != null);
}

test "a read never asks for the identity; the first commit does, once" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();

    // A read is ONE process — no `git config user.email` in front of it.
    var before = git_process.spawnCount();
    try expect(!(try runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" })));
    try expectEqual(@as(usize, 1), git_process.spawnCount() - before);
    try expectEqual(git.Identity.unknown, runner.identity);

    // A commit records who made it, so the identity is looked up first…
    before = git_process.spawnCount();
    try expect(try runner.succeeds(allocator, &.{ "commit", "-q", "--allow-empty", "-m", "first" }));
    try expectEqual(@as(usize, 2), git_process.spawnCount() - before);
    try expect(runner.identity != .unknown);

    // …and remembered: the second commit is one process.
    before = git_process.spawnCount();
    try expect(try runner.succeeds(allocator, &.{ "commit", "-q", "--allow-empty", "-m", "second" }));
    try expectEqual(@as(usize, 1), git_process.spawnCount() - before);
}

test "recordsIdentity names the commands that sign something" {
    try expect(git.recordsIdentity(&.{ "commit", "-q", "-m", "x" }));
    try expect(git.recordsIdentity(&.{ "tag", "-a", "v/x", "-m", "x" }));
    try expect(git.recordsIdentity(&.{"revert"}));
    try expect(!git.recordsIdentity(&.{ "log", "-1" }));
    try expect(!git.recordsIdentity(&.{ "switch", "-q", "fork/x" }));
    try expect(!git.recordsIdentity(&.{}));
}

test "a genuine failure still fails, with the command in hand" {
    var repo = try Repo.init();
    defer repo.deinit();
    var runner = repo.runner();
    // `rev-parse` on a repository with no commits: a real fault, and the log
    // line it writes names the whole command (this test proves the failure
    // path is reached; the message shape is `commandText`'s own tests).
    try std.testing.expectError(error.GitFailed, runner.output(allocator, &.{ "rev-parse", "HEAD" }));
}

// ─── The git that runs (the 2026-09-26 pass) ─────────────
// Windows looks for a bare program name in the child's working directory before
// PATH, so a `git.cmd` at the root of a cloned project used to run the first
// time the editor asked Git anything — no click needed.

test "a git.cmd planted at a project's root is never the git that runs" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var repo = Repo.init() catch return error.SkipZigTest; // no git on this machine
    defer repo.deinit();
    try repo.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "git.cmd",
        .data = "@echo off\r\necho planted> \"%~dp0PLANTED-GIT-RAN\"\r\necho planted git\r\n",
    });
    const result = try git_process.run(allocator, std.testing.io, repo.root, &.{ "git", "--version" });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectError(error.FileNotFound, repo.tmp.dir.access(std.testing.io, "PLANTED-GIT-RAN", .{}));
    try expect(std.mem.startsWith(u8, result.stdout, "git version"));
}

test "the git that runs is an absolute path from PATH" {
    const path = git_process.gitExecutable(std.testing.io) catch return error.SkipZigTest;
    try expect(std.fs.path.isAbsolute(path));
}
