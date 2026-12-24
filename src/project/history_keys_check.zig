//! **`zigame check`'s lines for keys that the project's history holds.** What a
//! history holds, everybody has who gets a copy of it.
//!
//! - **The key that signs updates** (docs/PACKAGING.md → "Publishing"). zigame puts
//!   it into no checkpoint; a `git add -f` does, and an older zigame did where the
//!   project's `.gitignore` asks for `.zigame/`.
//! - **A `.env`** (`private_files.isEnv`). No checkpoint takes a new one
//!   (`history/left_out.zig`), but an older zigame's did, and so does a `git add -f`.
//!
//! Git is asked only where such a file is on the disk: the check of any other
//! project starts no program for it.
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");
const history_git = @import("../history/git.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const private_files = @import("private_files.zig");
const Project = @import("project.zig").Project;

const Allocator = std.mem.Allocator;

pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = manifest_sign.secret_path;
    if (project.exists(key)) {
        if (try lastWith(arena, project, &.{key})) |held| {
            try collector.add(.warn, key, null, "the project's history holds this key (commit {s}): who has the history can sign an update that every copy of the game takes, and a rollback can take the file from the disk. Keep a copy of it outside the project, and push this history nowhere that others can read", .{held.commit});
        }
    }
    if (try lastWith(arena, project, try private_files.envFiles(arena, blocking_io.io(), project.root))) |held| {
        try collector.add(.warn, held.file, null, "the project's history holds this file (commit {s}), and many tools keep their keys in one of this name: who has the history has them. `git rm --cached` keeps it out of the next checkpoints, which take no new one. A key that was in it needs a new one before anybody else gets this history", .{held.commit});
    }
}

const Held = struct { commit: []const u8, file: []const u8 };

/// How many files git is asked for at once: a command may only be so long.
const most_files = 64;

/// The last commit that put one of `files` into the history, on any branch and
/// also when a later one took it out again. Null: none did, or there is no history.
fn lastWith(arena: Allocator, project: *const Project, files: []const []const u8) error{OutOfMemory}!?Held {
    if (files.len == 0) return null;
    var runner: history_git.Runner = .{ .io = blocking_io.io(), .root = project.root };
    const ask = [_][]const u8{ "--literal-pathspecs", "log", "--all", "-1", "--diff-filter=AM", "--format=%h", "--name-only", "--relative", "--" };
    const said = runner.probe(arena, try std.mem.concat(arena, []const u8, &.{ &ask, files[0..@min(files.len, most_files)] })) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return null,
    };
    var lines = std.mem.tokenizeAny(u8, said orelse return null, "\r\n");
    const commit = lines.next() orelse return null;
    return .{ .commit = commit, .file = lines.next() orelse files[0] };
}

test {
    _ = @import("history_keys_check_tests.zig");
}
