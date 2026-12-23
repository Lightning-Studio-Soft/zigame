//! **What no checkpoint of a project holds** (docs/PRIVACY.md → "What a
//! recording holds"): a measurement of one computer is not part of the game,
//! and a pushed project would send it.
//!
//! A new project's `.gitignore` has the line (`project.gitignore_contents`).
//! A project made before it, or whose `.gitignore` somebody wrote anew, has it
//! in its repository's `info/exclude`: git reads that too, and no file of the
//! project is changed for it.
const std = @import("std");
const git = @import("git.zig");

const Allocator = std.mem.Allocator;

pub const Error = git.Error || error{IoFailed};

/// What the frames of a recording took, and on which computer. The ending is
/// `harness/frame_history.zig`'s `beside_extension`.
pub const frames_line = "*.replay.perf.json";
const frames_comment = "# zigame: what a recording's frames took, and on which computer";

const max_bytes: std.Io.Limit = .limited(1 << 20);

/// Keep them out of what git adds in the project at `root`: before a
/// checkpoint takes every file there is, and as soon as one is written.
pub fn ensure(arena: Allocator, io: std.Io, root: []const u8) Error!void {
    const path = try std.fs.path.join(arena, &.{ root, ".gitignore" });
    if (hasLine(try readOrNothing(arena, io, path), frames_line)) return;
    return exclude(arena, io, root, frames_comment, frames_line);
}

/// Keep `line` in the repository's `info/exclude`, under `comment`. Adds it
/// once; never touches a tracked file.
pub fn exclude(arena: Allocator, io: std.Io, root: []const u8, comment: []const u8, line: []const u8) Error!void {
    // Where a repository of its own has it: read, and no git is started.
    const usual = try std.fs.path.join(arena, &.{ root, ".git", "info", "exclude" });
    if (hasLine(try readOrNothing(arena, io, usual), line)) return;
    // A project that is itself a linked worktree has the common one's.
    var runner: git.Runner = .{ .io = io, .root = root };
    const given = (try runner.probe(arena, &.{ "rev-parse", "--git-path", "info/exclude" })) orelse return error.GitFailed;
    const path = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(arena, &.{ root, given });
    const cwd = std.Io.Dir.cwd();
    const old = cwd.readFileAlloc(io, path, arena, max_bytes) catch |err| switch (err) {
        error.FileNotFound => "",
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    if (hasLine(old, line)) return;
    const separator: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    const text = try std.fmt.allocPrint(arena, "{s}{s}{s}\n{s}\n", .{ old, separator, comment, line });
    if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(io, parent) catch return error.IoFailed;
    cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch return error.IoFailed;
}

fn readOrNothing(arena: Allocator, io: std.Io, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

/// Whether one of `text`'s lines is `line`.
pub fn hasLine(text: []const u8, line: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), line)) return true;
    }
    return false;
}

test {
    _ = @import("left_out_tests.zig");
}
