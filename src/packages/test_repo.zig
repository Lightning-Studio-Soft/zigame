//! **A package repository for tests** — a local bare repository standing in
//! for a URL (tests never touch the network), plus the working copy commits
//! are made in and pushed from. Every git call pins its own identity and line
//! endings, so a test reads the same on a machine with a global
//! `core.autocrlf=true` as on CI. `init` skips the test when git is missing.
//! The two empty repositories are made once per test binary and laid down
//! again for every later test (`util/repo_template.zig`).
const std = @import("std");
const child_run = @import("../util/child_run.zig");
const repo_template = @import("../util/repo_template.zig");

const Allocator = std.mem.Allocator;

/// One file to commit: a `/`-separated path in the package and its bytes.
pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

/// A bare repository at `bare` (its path is the "URL") and a working copy.
pub const Repo = struct {
    allocator: Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    /// The sandbox folder everything lives in.
    root: []u8,
    /// The bare repository: what `zigame add` is given.
    bare: []u8,
    /// Where commits are made.
    work: []u8,

    /// A fresh sandbox with an empty bare repository whose default branch is
    /// `main`. `error.SkipZigTest` when git cannot be run.
    pub fn init(allocator: Allocator, io: std.Io) !Repo {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const bare = try std.fs.path.join(allocator, &.{ root, "remote.git" });
        errdefer allocator.free(bare);
        const work = try std.fs.path.join(allocator, &.{ root, "work" });
        errdefer allocator.free(work);
        var repo: Repo = .{ .allocator = allocator, .io = io, .tmp = tmp, .root = root, .bare = bare, .work = work };
        // Made with git by the first test of a run, laid down again after.
        const template = try repo_template.keyed("packages:bare-and-work");
        try template.layOrMake(io, root, &repo, makeEmpty);
        return repo;
    }

    /// The two empty repositories `init` lays down: three `git` processes.
    fn makeEmpty(repo: *Repo) anyerror!void {
        repo.git(repo.root, &.{ "init", "-q", "--bare", "remote.git" }) catch {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        };
        try repo.git(repo.root, &.{ "--git-dir=remote.git", "symbolic-ref", "HEAD", "refs/heads/main" });
        try repo.git(repo.root, &.{ "init", "-q", "work" });
    }

    /// Delete both repositories and their folder.
    pub fn deinit(self: *Repo) void {
        self.allocator.free(self.work);
        self.allocator.free(self.bare);
        self.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Write `files` into the working copy (`deleted` paths are removed), commit
    /// them and push to `branch` of the bare repository. Answers the commit id.
    pub fn commit(self: *Repo, files: []const File, deleted: []const []const u8, branch: []const u8) ![40]u8 {
        var work_dir = try std.Io.Dir.cwd().openDir(self.io, self.work, .{});
        defer work_dir.close(self.io);
        for (files) |file| {
            if (std.fs.path.dirname(file.path)) |parent| try work_dir.createDirPath(self.io, parent);
            try work_dir.writeFile(self.io, .{ .sub_path = file.path, .data = file.contents });
        }
        for (deleted) |path| try work_dir.deleteFile(self.io, path);
        try self.git(self.work, &.{ "add", "-A" });
        try self.git(self.work, &.{ "commit", "-q", "--allow-empty", "-m", "package change" });
        var refspec_buffer: [128]u8 = undefined;
        const refspec = try std.fmt.bufPrint(&refspec_buffer, "HEAD:refs/heads/{s}", .{branch});
        try self.git(self.work, &.{ "push", "-q", "--force", self.bare, refspec });
        const head = try self.output(self.work, &.{ "rev-parse", "HEAD" });
        defer self.allocator.free(head);
        var id: [40]u8 = undefined;
        @memcpy(&id, std.mem.trim(u8, head, " \r\n")[0..40]);
        return id;
    }

    /// Tag the working copy's HEAD and push the tag.
    pub fn tag(self: *Repo, name: []const u8) !void {
        try self.git(self.work, &.{ "tag", name });
        var refspec_buffer: [128]u8 = undefined;
        const refspec = try std.fmt.bufPrint(&refspec_buffer, "refs/tags/{s}", .{name});
        try self.git(self.work, &.{ "push", "-q", self.bare, refspec });
    }

    fn git(self: *Repo, cwd: []const u8, args: []const []const u8) !void {
        const text = try self.output(cwd, args);
        self.allocator.free(text);
    }

    fn output(self: *Repo, cwd: []const u8, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &.{
            "git", "-c",                  "user.name=zigame-test", "-c",                      "user.email=test@localhost",
            "-c",  "core.autocrlf=false", "-c",                    "init.defaultBranch=main",
        });
        try argv.appendSlice(self.allocator, args);
        const result = try child_run.runUnheld(self.allocator, self.io, .{ .argv = argv.items, .cwd = .{ .path = cwd } });
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            std.debug.print("test git {s} failed: {s}\n", .{ args[0], result.stderr });
            self.allocator.free(result.stdout);
            return error.GitFailed;
        }
        return result.stdout;
    }
};
