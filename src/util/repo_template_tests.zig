//! `repo_template`: a test repository made once, laid down again with no git.
const std = @import("std");
const git_process = @import("git_process.zig");
const repo_template = @import("repo_template.zig");
const folder_walk = @import("folder_walk.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `git <args>` at `root`: its trimmed stdout, in `arena`; a failure fails the test.
fn git(arena: std.mem.Allocator, root: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "git", "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" });
    try argv.appendSlice(arena, args);
    const result = try git_process.run(arena, io, root, argv.items);
    if (!result.term.success()) {
        std.debug.print("git {s} failed: {s}\n", .{ args[0], result.stderr });
        return error.GitFailed;
    }
    return std.mem.trim(u8, result.stdout, " \t\r\n");
}

const Made = struct {
    arena: std.mem.Allocator,
    root: []const u8,
};

/// A project with one commit, the slow way.
fn makeRepository(made: Made) anyerror!void {
    try std.Io.Dir.cwd().createDirPath(io, made.root);
    var dir = try std.Io.Dir.cwd().openDir(io, made.root, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "scenes");
    try dir.writeFile(io, .{ .sub_path = "project.json", .data = "{\"name\":\"proj\"}\n" });
    try dir.writeFile(io, .{ .sub_path = "scenes/main.json", .data = "{\"zigame_scene\":1,\"entities\":[]}\n" });
    _ = try git(made.arena, made.root, &.{ "init", "-q" });
    _ = try git(made.arena, made.root, &.{ "symbolic-ref", "HEAD", "refs/heads/master" });
    _ = try git(made.arena, made.root, &.{ "config", "core.autocrlf", "false" });
    _ = try git(made.arena, made.root, &.{ "add", "-A" });
    _ = try git(made.arena, made.root, &.{ "commit", "-q", "-m", "first" });
}

test "a repository made once is laid down again with no git: the same commit, clean, in its own folder" {
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const first = try std.fs.path.join(arena, &.{ base, "first" });
    const second = try std.fs.path.join(arena, &.{ base, "second" });

    var template: repo_template.Template = .{};
    try expect(!template.made());
    const before_first = git_process.spawnCount();
    try template.layOrMake(io, first, Made{ .arena = arena, .root = first }, makeRepository);
    try expect(git_process.spawnCount() - before_first >= 5);
    try expect(template.made());

    const before_second = git_process.spawnCount();
    try template.layOrMake(io, second, Made{ .arena = arena, .root = second }, makeRepository);
    try expectEqual(before_second, git_process.spawnCount());

    // The same repository: the same commit on the same branch, nothing changed,
    // and git's own setting kept.
    try expectEqualStrings(try git(arena, first, &.{ "rev-parse", "HEAD" }), try git(arena, second, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings("master", try git(arena, second, &.{ "symbolic-ref", "--short", "HEAD" }));
    try expectEqualStrings("", try git(arena, second, &.{ "status", "--porcelain", "--untracked-files=all" }));
    try expectEqualStrings("false", try git(arena, second, &.{ "config", "core.autocrlf" }));
    try expectEqualStrings("", try git(arena, second, &.{ "diff", "HEAD" }));

    // Its own folder: a commit in the copy leaves the first alone.
    var second_dir = try std.Io.Dir.cwd().openDir(io, second, .{});
    defer second_dir.close(io);
    try second_dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "only here\n" });
    _ = try git(arena, second, &.{ "add", "-A" });
    _ = try git(arena, second, &.{ "commit", "-q", "-m", "second" });
    try expectEqualStrings("1", try git(arena, first, &.{ "rev-list", "--count", "HEAD" }));
    try expectEqualStrings("2", try git(arena, second, &.{ "rev-list", "--count", "HEAD" }));
    try expectEqualStrings("", try git(arena, first, &.{ "status", "--porcelain", "--untracked-files=all" }));
}

test "a template keeps git's folders, even empty ones, and leaves out the sample hooks that never run" {
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const first = try std.fs.path.join(arena, &.{ base, "first" });
    const second = try std.fs.path.join(arena, &.{ base, "second" });

    var template: repo_template.Template = .{};
    try template.layOrMake(io, first, Made{ .arena = arena, .root = first }, makeRepository);
    try template.layOrMake(io, second, Made{ .arena = arena, .root = second }, makeRepository);
    var second_dir = try std.Io.Dir.cwd().openDir(io, second, .{});
    defer second_dir.close(io);
    for ([_][]const u8{ ".git/hooks", ".git/refs/tags", ".git/objects/info" }) |folder| {
        var opened = second_dir.openDir(io, folder, .{}) catch |err| {
            std.debug.print("{s}: {s}\n", .{ folder, @errorName(err) });
            return err;
        };
        opened.close(io);
    }
    for (template.entries.?) |entry| try expect(!std.mem.endsWith(u8, entry.path, ".sample"));
}

test "a project Project.create makes names its own folder in no file, so a template of it is the same project anywhere" {
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    const Project = @import("../project/project.zig").Project;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const root = try std.fs.path.join(arena, &.{ base, "proj" });
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
    project.deinit();
    _ = try git(arena, root, &.{ "rev-parse", "HEAD" });

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, io);
    var files: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        files += 1;
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .unlimited);
        if (std.mem.indexOf(u8, bytes, base) != null) {
            std.debug.print("{s} names the folder it was made in\n", .{entry.path});
            return error.TestUnexpectedResult;
        }
    }
    try expect(files > 10);
}

test "a project with git is made by Project.create once, then laid down with no git: the same commit, clean" {
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    const test_project = @import("../project/test_project.zig");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const first = try std.fs.path.join(arena, &.{ base, "first" });
    const second = try std.fs.path.join(arena, &.{ base, "second" });

    // A name no other test asks for, so this call is the one that makes it.
    try expect(!(try repo_template.keyed("project:empty/template-test")).made());
    const before_first = git_process.spawnCount();
    try test_project.createWithGit(first, "empty", "template-test");
    try expect(git_process.spawnCount() - before_first >= 4);
    const before_second = git_process.spawnCount();
    try test_project.createWithGit(second, "empty", "template-test");
    try expectEqual(before_second, git_process.spawnCount());

    try expectEqualStrings(try git(arena, first, &.{ "rev-parse", "HEAD" }), try git(arena, second, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings("", try git(arena, second, &.{ "status", "--porcelain", "--untracked-files=all" }));
    try expectEqualStrings("false", try git(arena, second, &.{ "config", "core.autocrlf" }));
    const Project = @import("../project/project.zig").Project;
    var project = try Project.open(allocator, second);
    defer project.deinit();
    try expectEqualStrings("template-test", project.manifest().name);
}

test "a make that fails keeps nothing, and the next call makes it again" {
    const Failing = struct {
        calls: *u32,
        fn make(self: @This()) anyerror!void {
            self.calls.* += 1;
            return error.SkipZigTest;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var calls: u32 = 0;
    var template: repo_template.Template = .{};
    try std.testing.expectError(error.SkipZigTest, template.layOrMake(io, base, Failing{ .calls = &calls }, Failing.make));
    try std.testing.expectError(error.SkipZigTest, template.layOrMake(io, base, Failing{ .calls = &calls }, Failing.make));
    try expectEqual(@as(u32, 2), calls);
    try expect(!template.made());
}

test "a lock file a git still running left in the folder is not kept: a copy of one would stop the next git" {
    const WithLocks = struct {
        root: []const u8,
        fn make(self: @This()) anyerror!void {
            try std.Io.Dir.cwd().createDirPath(io, self.root);
            var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
            defer dir.close(io);
            try dir.createDirPath(io, ".git/objects");
            try dir.writeFile(io, .{ .sub_path = "project.json", .data = "{}\n" });
            // What a detached `git maintenance run --auto` holds while it looks.
            try dir.writeFile(io, .{ .sub_path = ".git/objects/maintenance.lock", .data = "" });
            try dir.writeFile(io, .{ .sub_path = ".git/index.lock", .data = "" });
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const first = try std.fs.path.join(arena, &.{ base, "first" });
    const second = try std.fs.path.join(arena, &.{ base, "second" });

    var template: repo_template.Template = .{};
    try template.layOrMake(io, first, WithLocks{ .root = first }, WithLocks.make);
    try template.layOrMake(io, second, WithLocks{ .root = second }, WithLocks.make);
    for (template.entries.?) |entry| try expect(!std.mem.endsWith(u8, entry.path, ".lock"));
    var second_dir = try std.Io.Dir.cwd().openDir(io, second, .{});
    defer second_dir.close(io);
    try second_dir.access(io, "project.json", .{});
    try std.testing.expectError(error.FileNotFound, second_dir.access(io, ".git/index.lock", .{}));
}
