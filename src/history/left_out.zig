//! **What no checkpoint of a project holds** (docs/PRIVACY.md → "What a
//! recording holds"): a measurement of one computer is not part of the game,
//! and a pushed project would send it.
//!
//! A new project's `.gitignore` has the line (`project.gitignore_contents`).
//! A project made before it, or whose `.gitignore` somebody wrote anew, has it
//! in its repository's `info/exclude`: git reads that too, and no file of the
//! project is changed for it.
//!
//! **A `.env` is kept out there, in every project**, by whatever name it has
//! (`private_files.isEnv`): it may hold somebody's keys, and a history is pushed
//! whole. One that the history holds already stays tracked, and `zigame check`
//! names it. A `!.env` in the
//! project's own `.gitignore` outranks these lines.
const std = @import("std");
const git = @import("git.zig");
const private_files = @import("../project/private_files.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;

pub const Error = git.Error || error{IoFailed};

/// What the frames of a recording took, and on which computer. The ending is
/// `harness/frame_history.zig`'s `beside_extension`.
pub const frames_line = "*.replay.perf.json";
const frames_comment = "# zigame: what a recording's frames took, and on which computer";
const env_comment = "# zigame: a .env may hold somebody's keys";

/// What a checkpoint says when `ensure` failed; it is made all the same.
pub const not_told = "git was not told what stays out of a checkpoint ({s}): this one may hold a .env, or what the frames of a recording took";

const max_bytes: std.Io.Limit = .limited(1 << 20);

/// Keep them out of what git adds in the project at `root`: before a
/// checkpoint takes every file there is, and as soon as one is written.
pub fn ensure(arena: Allocator, io: std.Io, root: []const u8) Error!void {
    const own = try readOrNothing(arena, io, try std.fs.path.join(arena, &.{ root, ".gitignore" }));
    const frames: []const []const u8 = if (hasLine(own, frames_line)) &.{} else &.{frames_line};
    var env: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, private_files.env_lines, '\n');
    while (lines.next()) |line| if (!hasLine(own, line)) try env.append(arena, line);
    // Above what somebody wrote there: git goes by the last line that fits.
    return excludeAll(arena, io, root, .above, &.{
        .{ .comment = frames_comment, .lines = frames },
        .{ .comment = env_comment, .lines = env.items },
    });
}

/// **Which `.env` of `paths` is on this disk and in no commit at hand**, named by
/// its topmost part of that name (`tools/.env`, for a file in a folder called so
/// too). An older commit or a fork may hold one under the same name, and git
/// writes that over an ignored file without a word: whoever has git write
/// `paths` leaves these alone (`isOneOf`). Asks git only when one is there.
pub fn onlyHere(arena: Allocator, io: std.Io, root: []const u8, paths: []const []const u8) Error![]const []const u8 {
    var there: std.ArrayList([]const u8) = .empty;
    for (paths) |path| {
        const file = envIn(path) orelse continue;
        if (isOneOf(there.items, file)) continue;
        const absolute = try std.fs.path.join(arena, &.{ root, file });
        if (std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false })) |_| {} else |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            // Something is there, and is asked about.
            else => {},
        }
        try there.append(arena, file);
    }
    if (there.items.len == 0) return &.{};
    // Git has to know of the lines: this may be the first that is asked of it.
    try ensure(arena, io, root);
    var runner: git.Runner = .{ .io = io, .root = root };
    var found: std.ArrayList([]const u8) = .empty;
    for (there.items) |file| {
        const spec = try std.mem.concat(arena, u8, &.{ ":(top,literal,icase)", file });
        const ignored = try runner.output(arena, &.{ "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--", spec });
        if (ignored.len > 0) try found.append(arena, file);
    }
    return found.items;
}

/// Whether `path` is one of `files` of `onlyHere`, or in one that is a folder.
pub fn isOneOf(files: []const []const u8, path: []const u8) bool {
    for (files) |file| {
        if (std.mem.startsWith(u8, path, file) and (path.len == file.len or path[file.len] == '/')) return true;
    }
    return false;
}

/// Those of `paths` that are none of `files`.
pub fn others(arena: Allocator, files: []const []const u8, paths: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var rest: std.ArrayList([]const u8) = .empty;
    for (paths) |path| if (!isOneOf(files, path)) try rest.append(arena, path);
    return rest.items;
}

/// `args`, and behind them every file of the project but `files`.
pub fn allBut(arena: Allocator, args: []const []const u8, files: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, args);
    try all.appendSlice(arena, &.{ "--", "." });
    for (files) |file| try all.append(arena, try std.mem.concat(arena, u8, &.{ ":(exclude,top,literal)", file }));
    return all.items;
}

/// `path` up to the first part of it that is called like a `.env`; null without one.
pub fn envIn(path: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
        if (private_files.isEnv(path[start..end])) return path[0..end];
        start = end + 1;
    }
    return null;
}

/// **Before a history begins in a folder of any age** (`beginning.zig`): each
/// pattern of `wanted`, the text of a `.gitignore`, that the project's own one
/// has not. The first checkpoint takes every file there is, and in `.zigame/`
/// are caches, logs and the key that signs the game's updates. `repository` is
/// the folder its `.git` is in: the project's own but while one is made.
pub fn ensureAll(arena: Allocator, io: std.Io, root: []const u8, repository: []const u8, wanted: []const u8) Error!void {
    const own = try readOrNothing(arena, io, try std.fs.path.join(arena, &.{ root, ".gitignore" }));
    var missing: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, wanted, "\r\n");
    while (lines.next()) |line| {
        if (line[0] != '#' and !hasLine(own, line)) try missing.append(arena, line);
    }
    return excludeAll(arena, io, repository, .below, &.{.{ .comment = "# zigame: not part of the game", .lines = missing.items }});
}

/// Keep `line` in the repository's `info/exclude`, under `comment`. Adds it
/// once; never touches a tracked file.
pub fn exclude(arena: Allocator, io: std.Io, root: []const u8, comment: []const u8, line: []const u8) Error!void {
    return excludeAll(arena, io, root, .below, &.{.{ .comment = comment, .lines = &.{line} }});
}

/// Lines for `info/exclude`, and what they are for.
const Group = struct { comment: []const u8, lines: []const []const u8 };

/// `exclude` for all of `wanted` at once: those that are not there yet, above or
/// below what is there.
fn excludeAll(arena: Allocator, io: std.Io, root: []const u8, where: enum { above, below }, wanted: []const Group) Error!void {
    const cwd = std.Io.Dir.cwd();
    // Where a repository of its own has them: no git is started for it.
    var path = try std.fs.path.join(arena, &.{ root, ".git", "info", "exclude" });
    const usual: ?[]const u8 = cwd.readFileAlloc(io, path, arena, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const old = usual orelse blk: {
        // A project that is itself a linked worktree has the common one's.
        var runner: git.Runner = .{ .io = io, .root = root };
        const given = (try runner.probe(arena, &.{ "rev-parse", "--git-path", "info/exclude" })) orelse return error.GitFailed;
        path = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(arena, &.{ root, given });
        break :blk cwd.readFileAlloc(io, path, arena, max_bytes) catch |err| switch (err) {
            error.FileNotFound => "",
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
    };
    if (hasEvery(old, wanted)) return;
    var text: std.ArrayList(u8) = .empty;
    if (where == .below) {
        try text.appendSlice(arena, old);
        if (old.len > 0 and old[old.len - 1] != '\n') try text.append(arena, '\n');
    }
    for (wanted) |group| {
        if (hasEvery(old, &.{group})) continue;
        try text.print(arena, "{s}\n", .{group.comment});
        for (group.lines) |line| if (!hasLine(old, line)) try text.print(arena, "{s}\n", .{line});
    }
    // Git passes over a byte order mark only where a file begins.
    if (where == .above) try text.appendSlice(arena, std.mem.cutPrefix(u8, old, &.{ 0xef, 0xbb, 0xbf }) orelse old);
    if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(io, parent) catch return error.IoFailed;
    whole_file.replace(io, path, text.items, .{ .in_place = true }) catch return error.IoFailed;
}

fn hasEvery(text: []const u8, wanted: []const Group) bool {
    for (wanted) |group| for (group.lines) |line| {
        if (!hasLine(text, line)) return false;
    };
    return true;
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
