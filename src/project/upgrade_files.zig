//! **The files an upgrade copies and compares** (`upgrade.zig`): a project's
//! folder as the upgrade sees it, copied to a place outside it, and each file
//! by its SHA-256, so what a step or a fix changed in the copy can be named,
//! and a project that changed since it was copied is noticed before anything
//! is written into it.
//!
//! Left out, in the project and in the copy alike: the history (`.git`), what
//! zigame keeps beside a project (`.zigame`: caches, test output, a kept
//! engine), build output (`.zig-cache`, `zig-out`), the packaged games
//! (`dist`) and the lanes' own copies (`.claude/worktrees`). A link to a file
//! is the file it leads to, in the
//! copy. A link to a folder is in no copy, as it may lead anywhere: whoever
//! plays one asks `linkedFolder` first.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("../util/copy_file.zig");
const upgrade = @import("upgrade.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// What is never copied or compared, by project-relative path with `/`.
pub const left_out = [_][]const u8{ ".git", ".zigame", ".zig-cache", "zig-out", "dist", ".claude/worktrees" };

/// One file by its contents.
pub const File = struct {
    /// Project-relative, with `/`.
    path: []const u8,
    /// SHA-256, lower-case hex; "" where nobody compares it.
    sha256: []const u8,
};

/// True from another thread: stop copying, with `error.IoFailed`.
pub const Stop = ?*const std.atomic.Value(bool);

pub const Error = error{ OutOfMemory, IoFailed };

/// Whether `path` (project-relative, `/`) is one the upgrade leaves out.
pub fn leftOut(path: []const u8) bool {
    for (left_out) |name| {
        if (std.mem.eql(u8, path, name)) return true;
    }
    return false;
}

/// Every file under `root` the upgrade looks at, sorted by path. Lives in
/// `arena`.
pub fn files(arena: Allocator, io: std.Io, root: []const u8) Error![]File {
    return listed(arena, io, root, .{});
}

/// What is asked of a listing.
const Asked = struct {
    /// A link to a file is the file it leads to, or it is left out.
    links: enum { followed, left_out } = .followed,
    /// Each file by its contents too, which reads all of it.
    contents: bool = true,
    stop: Stop = null,
};

fn listed(arena: Allocator, io: std.Io, root: []const u8, asked: Asked) Error![]File {
    var found: std.ArrayList(File) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer walker.deinit();
    while (walker.next(io) catch return error.IoFailed) |entry| {
        if (stopped(asked.stop)) return error.IoFailed;
        const path = try slashed(arena, entry.path);
        if (leftOut(path)) continue;
        const a_file = switch (entry.kind) {
            .directory => {
                walker.enter(io, entry) catch return error.IoFailed;
                continue;
            },
            .file => true,
            // No saved game is read through a link (`ops/save_ops.zig`).
            .sym_link => asked.links == .followed and !std.mem.startsWith(u8, path, saves_folder) and leadsTo(io, entry.dir, entry.basename) == .file,
            else => false,
        };
        if (!a_file) continue;
        try found.append(arena, .{ .path = path, .sha256 = if (asked.contents) try digestOf(arena, io, entry.dir, entry.basename) else "" });
    }
    std.mem.sort(File, found.items, {}, byPath);
    return found.items;
}

fn stopped(stop: Stop) bool {
    const flag = stop orelse return false;
    return flag.load(.acquire);
}

const saves_folder = @import("../save/save.zig").dir_name ++ "/";

/// What the link `name` of `dir` leads to; null when that is nowhere.
fn leadsTo(io: std.Io, dir: Dir, name: []const u8) ?std.Io.File.Kind {
    const stat = dir.statFile(io, name, .{}) catch return null;
    return stat.kind;
}

/// **The link to a folder that a copy of the project at `root` would be
/// without**, project-relative: the first by name, null when there is none.
/// What a tool keeps in a folder of its own (`.name`) is no part of the game.
pub fn linkedFolder(arena: Allocator, io: std.Io, root: []const u8) Error!?[]const u8 {
    var first: ?[]const u8 = null;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer walker.deinit();
    while (walker.next(io) catch return error.IoFailed) |entry| {
        if (entry.basename[0] == '.') continue;
        const path = try slashed(arena, entry.path);
        if (leftOut(path)) continue;
        switch (entry.kind) {
            .directory => walker.enter(io, entry) catch return error.IoFailed,
            .sym_link => if (leadsTo(io, entry.dir, entry.basename) == .directory) {
                if (first == null or std.mem.lessThan(u8, path, first.?)) first = path;
            },
            else => {},
        }
    }
    return first;
}

/// Whether the file at `root`/`path` (`/`) is a link.
pub fn isLink(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) Allocator.Error!bool {
    return kindAt(io, try std.fs.path.join(arena, &.{ root, try nativePath(arena, path) })) == .sym_link;
}

/// The SHA-256 of `name` in `dir`, as hex.
fn digestOf(arena: Allocator, io: std.Io, dir: Dir, name: []const u8) Error![]const u8 {
    const file = dir.openFile(io, name, .{}) catch return error.IoFailed;
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return error.IoFailed,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    const hex = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    return arena.dupe(u8, &hex);
}

/// The SHA-256 of the file at `root`/`path` (`/`), or null when there is none.
pub fn digestAt(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) Error!?[]const u8 {
    var dir = Dir.cwd().openDir(io, root, .{}) catch return error.IoFailed;
    defer dir.close(io);
    const native = try nativePath(arena, path);
    const stat = dir.statFile(io, native, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return error.IoFailed,
    };
    if (stat.kind != .file) return null;
    return try digestOf(arena, io, dir, native);
}

/// **Copy the project at `from` to `to`**, which must not exist yet: every
/// file `files` would list, with its folders. Answers what was copied, in
/// `arena`.
pub fn copyProject(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, stop: Stop) Error![]File {
    const copied = try listed(arena, io, from, .{ .stop = stop });
    try copyFiles(arena, io, from, to, copied, stop);
    return copied;
}

/// The same, only to be played: no file is read twice to be compared later.
pub fn copyToPlay(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, stop: Stop) Error!void {
    return copyFiles(arena, io, from, to, try listed(arena, io, from, .{ .contents = false, .stop = stop }), stop);
}

/// The same for a folder of a project, without the links in it.
pub fn copyTree(arena: Allocator, io: std.Io, from: []const u8, to: []const u8) Error!void {
    return copyFiles(arena, io, from, to, try listed(arena, io, from, .{ .links = .left_out, .contents = false }), null);
}

fn copyFiles(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, copied: []const File, stop: Stop) Error!void {
    Dir.cwd().createDirPath(io, to) catch return error.IoFailed;
    var source = Dir.cwd().openDir(io, from, .{}) catch return error.IoFailed;
    defer source.close(io);
    var target = Dir.cwd().openDir(io, to, .{}) catch return error.IoFailed;
    defer target.close(io);
    for (copied) |file| {
        if (stopped(stop)) return error.IoFailed;
        const native = try nativePath(arena, file.path);
        copy_file.copyFile(source, native, target, native, io, .{ .make_path = true, .replace = true }) catch return error.IoFailed;
    }
}

/// **Keep the files and folders `names` of `root` (`/`) as they are now** at
/// `aside`, for `putBack`. `aside` is there whole or not at all, so what a
/// program that was ended midway left can be trusted.
pub fn setAside(arena: Allocator, io: std.Io, root: []const u8, names: []const []const u8, aside: []const u8) Error!void {
    const part = try std.mem.concat(arena, u8, &.{ aside, ".part" });
    removeTree(io, part);
    Dir.cwd().createDirPath(io, part) catch return error.IoFailed;
    for (names) |name| try copyNamed(arena, io, root, part, name);
    Dir.cwd().rename(part, Dir.cwd(), aside, io) catch return error.IoFailed;
}

/// Make the files and folders `names` of `root` what `setAside` kept of them
/// at `aside`, whatever became of them since, and delete `aside`. Nothing
/// without one.
pub fn putBack(arena: Allocator, io: std.Io, root: []const u8, names: []const []const u8, aside: []const u8) Error!void {
    if (kindAt(io, aside) != .directory) return;
    for (names) |name| {
        const target = try std.fs.path.join(arena, &.{ root, try nativePath(arena, name) });
        if (kindAt(io, target)) |kind| {
            if (kind == .directory) {
                Dir.cwd().deleteTree(io, target) catch return error.IoFailed;
            } else Dir.cwd().deleteFile(io, target) catch return error.IoFailed;
        }
        try copyNamed(arena, io, aside, root, name);
    }
    removeTree(io, aside);
}

/// Copy the file or the folder `name` of `from` into `to`, when there is one.
fn copyNamed(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, name: []const u8) Error!void {
    const native = try nativePath(arena, name);
    const source = try std.fs.path.join(arena, &.{ from, native });
    const target = try std.fs.path.join(arena, &.{ to, native });
    switch (kindAt(io, source) orelse return) {
        .directory => try copyTree(arena, io, source, target),
        .file => copy_file.copyFile(Dir.cwd(), source, Dir.cwd(), target, io, .{ .make_path = true, .replace = true }) catch return error.IoFailed,
        else => {},
    }
}

/// What is at `path`, a link itself and not where it leads; null for nothing.
fn kindAt(io: std.Io, path: []const u8) ?std.Io.File.Kind {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return stat.kind;
}

/// How `after` differs from `before` (both sorted by path, as `files` lists
/// them), sorted by path. Lives in `arena`.
pub fn changes(arena: Allocator, before: []const File, after: []const File) Allocator.Error![]upgrade.Change {
    var found: std.ArrayList(upgrade.Change) = .empty;
    var old_index: usize = 0;
    var new_index: usize = 0;
    while (old_index < before.len or new_index < after.len) {
        if (new_index == after.len or (old_index < before.len and std.mem.lessThan(u8, before[old_index].path, after[new_index].path))) {
            try found.append(arena, .{ .path = before[old_index].path, .how = .removed });
            old_index += 1;
        } else if (old_index == before.len or std.mem.lessThan(u8, after[new_index].path, before[old_index].path)) {
            try found.append(arena, .{ .path = after[new_index].path, .how = .added });
            new_index += 1;
        } else {
            if (!std.mem.eql(u8, before[old_index].sha256, after[new_index].sha256)) {
                try found.append(arena, .{ .path = after[new_index].path, .how = .modified });
            }
            old_index += 1;
            new_index += 1;
        }
    }
    return found.items;
}

/// The digest `list` has for `path`, or null.
pub fn digestIn(list: []const File, path: []const u8) ?[]const u8 {
    for (list) |file| if (std.mem.eql(u8, file.path, path)) return file.sha256;
    return null;
}

/// Delete the folder at `path` and everything in it; one that is not there
/// is already gone.
pub fn removeTree(io: std.Io, path: []const u8) void {
    Dir.cwd().deleteTree(io, path) catch |err| {
        @import("../util/log.zig").scoped(.project).warn("could not delete {s}: {s}", .{ path, @errorName(err) });
    };
}

fn slashed(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const copy = try arena.dupe(u8, path);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

/// A project-relative `/` path as this system spells it.
pub fn nativePath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (builtin.os.tag != .windows) return path;
    const copy = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '/', '\\');
    return copy;
}

fn byPath(_: void, left: File, right: File) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}
