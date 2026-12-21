//! **The files an upgrade copies and compares** (`upgrade.zig`): a project's
//! folder as the upgrade sees it, copied to a place outside it, and each file
//! by its SHA-256, so what a step or a fix changed in the copy can be named,
//! and a project that changed since it was copied is noticed before anything
//! is written into it.
//!
//! Left out, in the project and in the copy alike: the history (`.git`), what
//! zigame keeps beside a project (`.zigame`: caches, test output, a kept
//! engine), build output (`.zig-cache`, `zig-out`), the lanes' own copies
//! (`.claude/worktrees`) and every link, which may point anywhere.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("../util/copy_file.zig");
const upgrade = @import("upgrade.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// What is never copied or compared, by project-relative path with `/`.
pub const left_out = [_][]const u8{ ".git", ".zigame", ".zig-cache", "zig-out", ".claude/worktrees" };

/// One file by its contents.
pub const File = struct {
    /// Project-relative, with `/`.
    path: []const u8,
    /// SHA-256, lower-case hex.
    sha256: []const u8,
};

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
    var found: std.ArrayList(File) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer walker.deinit();
    while (walker.next(io) catch return error.IoFailed) |entry| {
        const path = try slashed(arena, entry.path);
        if (leftOut(path)) continue;
        switch (entry.kind) {
            .directory => walker.enter(io, entry) catch return error.IoFailed,
            .file => try found.append(arena, .{ .path = path, .sha256 = try digestOf(arena, io, entry.dir, entry.basename) }),
            else => {},
        }
    }
    std.mem.sort(File, found.items, {}, byPath);
    return found.items;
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
pub fn copyTree(arena: Allocator, io: std.Io, from: []const u8, to: []const u8) Error![]File {
    const listed = try files(arena, io, from);
    Dir.cwd().createDirPath(io, to) catch return error.IoFailed;
    var source = Dir.cwd().openDir(io, from, .{}) catch return error.IoFailed;
    defer source.close(io);
    var target = Dir.cwd().openDir(io, to, .{}) catch return error.IoFailed;
    defer target.close(io);
    for (listed) |file| {
        const native = try nativePath(arena, file.path);
        copy_file.copyFile(source, native, target, native, io, .{ .make_path = true, .replace = true }) catch return error.IoFailed;
    }
    return listed;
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

/// The digest `listed` has for `path`, or null.
pub fn digestIn(listed: []const File, path: []const u8) ?[]const u8 {
    for (listed) |file| if (std.mem.eql(u8, file.path, path)) return file.sha256;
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
