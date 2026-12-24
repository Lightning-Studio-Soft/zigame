//! **The files an upgrade copies and compares** (`upgrade.zig`): a project's
//! folder as the upgrade sees it, copied to a place outside it, and each file
//! by its SHA-256, so what a step or a fix changed in the copy can be named,
//! and a project that changed since it was copied is noticed before anything
//! is written into it.
//!
//! Left out, in the project and in the copy alike: the history (`.git`), what
//! zigame keeps beside a project (`.zigame`: caches, test output, a kept
//! engine), build output (`.zig-cache`, `zig-out`), the packaged games
//! (`dist`), the lanes' own copies (`.claude/worktrees`), where this computer's
//! zigame answers an agent (`.mcp.json`, another one for the copy) and what a
//! system's file browser writes into a folder that somebody looks at
//! (`.DS_Store`). A link to a file is the file it leads to, in the copy. A link
//! to a folder is in no copy, as it may lead anywhere: whoever plays one asks
//! `linkedFolder` first.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("../util/copy_file.zig");
const held_file = @import("../util/held_file.zig");
const folder_walk = @import("../util/folder_walk.zig");
const upgrade = @import("upgrade.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// What is never copied or compared, by project-relative path with `/`.
pub const left_out = [_][]const u8{ ".git", ".zigame", ".zig-cache", "zig-out", "dist", ".claude/worktrees", ".mcp.json" };
/// The same in any folder: macOS and Windows write these where somebody looks.
pub const left_by_looking = [_][]const u8{ ".DS_Store", "Thumbs.db", "desktop.ini" };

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

/// **What stopped a listing or a copy**, for the words of whoever asked: an
/// `error.IoFailed` names no file.
pub const Trouble = struct {
    /// Project-relative, with `/`; "" while nothing did.
    path: []const u8 = "",
    doing: Doing = .read,
    why: anyerror = error.IoFailed,

    pub const Doing = enum { read, written, deleted };

    /// `scenes/main.json could not be read: …`, in `arena`.
    pub fn words(self: Trouble, arena: Allocator) Allocator.Error![]const u8 {
        if (self.path.len == 0) return "a file of it could not be read or written (the log says why)";
        return std.fmt.allocPrint(arena, "{s} could not be {t}: {s}", .{ self.path, self.doing, inWords(self.why, self.doing) });
    }
};

/// Why a file could not be read, written or deleted, for a person.
pub fn inWords(err: anyerror, doing: Trouble.Doing) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => if (doing == .read)
            "it may not be read, or another program has it open"
        else
            "it may not be written to, or another program has it open",
        error.FileBusy => "another program has it open",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full",
        error.IsDir, error.DirNotEmpty, error.PathAlreadyExists => "there is a folder of that name",
        error.NotDir => "there is a file where its folder goes",
        error.FileNotFound => "it is not there any more",
        // `Project.replaceManifest`.
        error.ManifestWriteFailed => "it may not be written to, another program has it open, or the disk is full",
        error.InvalidManifest => "it does not parse",
        else => @errorName(err),
    };
}

/// Who watches a listing or a copy.
pub const Watch = struct {
    stop: Stop = null,
    /// Where it says which file it stopped at.
    trouble: ?*Trouble = null,

    pub fn failed(self: Watch, path: []const u8, doing: Trouble.Doing, why: anyerror) error{IoFailed} {
        if (self.trouble) |trouble| trouble.* = .{ .path = path, .doing = doing, .why = why };
        return error.IoFailed;
    }

    fn stopped(self: Watch) bool {
        const flag = self.stop orelse return false;
        return flag.load(.acquire);
    }
};

/// Whether `path` (project-relative, `/`) is one the upgrade leaves out.
pub fn leftOut(path: []const u8) bool {
    for (left_out) |name| {
        if (std.mem.eql(u8, path, name)) return true;
    }
    // Windows and macOS take a name in either case for the same.
    for (left_by_looking) |name| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(path), name)) return true;
    }
    return false;
}

/// Every file under `root` the upgrade looks at, sorted by path. Lives in
/// `arena`.
pub fn files(arena: Allocator, io: std.Io, root: []const u8) Error![]File {
    return filesWith(arena, io, root, .{});
}

/// `files`, for whoever says which one could not be read.
pub fn filesWith(arena: Allocator, io: std.Io, root: []const u8, watch: Watch) Error![]File {
    return listed(arena, io, root, .{ .watch = watch });
}

/// What is asked of a listing.
const Asked = struct {
    /// A link to a file is the file it leads to, or it is left out.
    links: enum { followed, left_out } = .followed,
    /// Each file by its contents too, which reads all of it.
    contents: bool = true,
    watch: Watch = .{},
};

fn listed(arena: Allocator, io: std.Io, root: []const u8, asked: Asked) Error![]File {
    const watch = asked.watch;
    var found: std.ArrayList(File) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| return watch.failed(root, .read, err);
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| return watch.failed(root, .read, err)) |entry| {
        if (watch.stopped()) return error.IoFailed;
        const path = try slashed(arena, entry.path);
        if (leftOut(path)) continue;
        const a_file = switch (entry.kind) {
            .directory => {
                walker.enter(io, entry) catch |err| return watch.failed(path, .read, err);
                continue;
            },
            .file => true,
            // No saved game is read through a link (`ops/save_ops.zig`).
            .sym_link => asked.links == .followed and !std.mem.startsWith(u8, path, saves_folder) and leadsTo(io, entry.dir, entry.basename) == .file,
            else => false,
        };
        if (!a_file) continue;
        const sha256 = if (asked.contents) digestOf(arena, io, entry.dir, entry.basename) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return watch.failed(path, .read, err),
        } else "";
        try found.append(arena, .{ .path = path, .sha256 = sha256 });
    }
    std.mem.sort(File, found.items, {}, byPath);
    return found.items;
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
    defer folder_walk.end(&walker, io);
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
fn digestOf(arena: Allocator, io: std.Io, dir: Dir, name: []const u8) ![]const u8 {
    var tries: held_file.Tries = .{};
    const file = while (true) {
        break dir.openFile(io, name, .{}) catch |err| if (tries.again(io, err)) continue else return err;
    };
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err orelse error.IoFailed,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    const hex = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    return arena.dupe(u8, &hex);
}

/// The SHA-256 of the file at `root`/`path` (`/`), or null when there is none.
pub fn digestAt(arena: Allocator, io: std.Io, root: []const u8, path: []const u8, watch: Watch) Error!?[]const u8 {
    var dir = Dir.cwd().openDir(io, root, .{}) catch |err| return watch.failed(root, .read, err);
    defer dir.close(io);
    const native = try nativePath(arena, path);
    const stat = dir.statFile(io, native, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return watch.failed(path, .read, err),
    };
    if (stat.kind != .file) return null;
    return digestOf(arena, io, dir, native) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else watch.failed(path, .read, err);
}

/// **Copy the project at `from` to `to`**, which must not exist yet: every
/// file `files` would list, with its folders. Answers what was copied, in
/// `arena`.
pub fn copyProject(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, watch: Watch) Error![]File {
    const copied = try listed(arena, io, from, .{ .watch = watch });
    try copyFiles(arena, io, from, to, copied, watch);
    return copied;
}

/// The same, only to be played: no file is read twice to be compared later.
pub fn copyToPlay(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, watch: Watch) Error!void {
    return copyFiles(arena, io, from, to, try listed(arena, io, from, .{ .contents = false, .watch = watch }), watch);
}

/// The same for a folder of a project, without the links in it.
pub fn copyTree(arena: Allocator, io: std.Io, from: []const u8, to: []const u8) Error!void {
    return copyFiles(arena, io, from, to, try listed(arena, io, from, .{ .links = .left_out, .contents = false }), .{});
}

fn copyFiles(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, copied: []const File, watch: Watch) Error!void {
    Dir.cwd().createDirPath(io, to) catch |err| return watch.failed(to, .written, err);
    var source = Dir.cwd().openDir(io, from, .{}) catch |err| return watch.failed(from, .read, err);
    defer source.close(io);
    var target = Dir.cwd().openDir(io, to, .{}) catch |err| return watch.failed(to, .written, err);
    defer target.close(io);
    for (copied) |file| {
        if (watch.stopped()) return error.IoFailed;
        const native = try nativePath(arena, file.path);
        copyOne(io, source, native, target, native) catch |err| return if (unreadable(io, source, native)) |why|
            watch.failed(file.path, .read, why)
        else
            watch.failed(try std.fs.path.join(arena, &.{ to, native }), .written, err);
    }
}

/// Copy one file, its folder with it. What another program has open is asked
/// for again.
pub fn copyOne(io: std.Io, from: Dir, from_path: []const u8, to: Dir, to_path: []const u8) copy_file.Error!void {
    var tries: held_file.Tries = .{};
    while (true) return copy_file.copyFile(from, from_path, to, to_path, io, .{ .make_path = true, .replace = true }) catch |err| {
        if (tries.again(io, err)) continue;
        return err;
    };
}

/// Why the file cannot be read; null when it can.
fn unreadable(io: std.Io, dir: Dir, path: []const u8) ?anyerror {
    const file = dir.openFile(io, path, .{}) catch |err| return err;
    file.close(io);
    return null;
}

/// Delete one file; none there is one deleted.
pub fn deleteOne(io: std.Io, path: []const u8) Dir.DeleteFileError!void {
    var tries: held_file.Tries = .{};
    while (true) return Dir.cwd().deleteFile(io, path) catch |err| {
        if (err == error.FileNotFound) return;
        if (tries.again(io, err)) continue;
        return err;
    };
}

/// **Keep the files and folders `names` of `root` (`/`) as they are now** at
/// `aside`, for `putBack`. `aside` is there whole or not at all, so what a
/// program that was ended midway left can be trusted.
pub fn setAside(arena: Allocator, io: std.Io, root: []const u8, names: []const []const u8, aside: []const u8, watch: Watch) Error!void {
    const part = try std.mem.concat(arena, u8, &.{ aside, ".part" });
    removeTree(io, part);
    Dir.cwd().createDirPath(io, part) catch |err| return watch.failed(part, .written, err);
    for (names) |name| try copyNamed(arena, io, root, part, name, watch);
    // A virus scanner may be at one of the files that were just written.
    var tries: held_file.Tries = .{};
    while (true) {
        Dir.cwd().rename(part, Dir.cwd(), aside, io) catch |err| if (tries.again(io, err)) continue else return watch.failed(aside, .written, err);
        return;
    }
}

/// Make the files and folders `names` of `root` what `setAside` kept of them
/// at `aside`, whatever became of them since, and delete `aside`. Nothing
/// without one.
pub fn putBack(arena: Allocator, io: std.Io, root: []const u8, names: []const []const u8, aside: []const u8, watch: Watch) Error!void {
    try restore(arena, io, root, names, aside, watch);
    removeTree(io, aside);
}

/// `putBack`, with `aside` kept for the next time.
pub fn restore(arena: Allocator, io: std.Io, root: []const u8, names: []const []const u8, aside: []const u8, watch: Watch) Error!void {
    if (kindAt(io, aside) != .directory) return;
    for (names) |name| {
        const target = try std.fs.path.join(arena, &.{ root, try nativePath(arena, name) });
        if (kindAt(io, target)) |kind| {
            if (kind == .directory) {
                deleteFolder(io, target) catch |err| return watch.failed(name, .deleted, err);
            } else deleteOne(io, target) catch |err| return watch.failed(name, .deleted, err);
        }
        try copyNamed(arena, io, aside, root, name, watch);
    }
}

/// Copy the file or the folder `name` of `from` into `to`, when there is one.
fn copyNamed(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, name: []const u8, watch: Watch) Error!void {
    const native = try nativePath(arena, name);
    const source = try std.fs.path.join(arena, &.{ from, native });
    const target = try std.fs.path.join(arena, &.{ to, native });
    switch (kindAt(io, source) orelse return) {
        .directory => copyTree(arena, io, source, target) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else watch.failed(name, .written, err),
        .file => copyOne(io, Dir.cwd(), source, Dir.cwd(), target) catch |err| return if (unreadable(io, Dir.cwd(), source)) |why|
            watch.failed(name, .read, why)
        else
            watch.failed(name, .written, err),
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
    deleteFolder(io, path) catch |err| {
        @import("../util/log.zig").scoped(.project).warn("could not delete {s}: {s}", .{ path, @errorName(err) });
    };
}

/// `removeTree`, for whoever cannot go on while something of it is left.
pub fn deleteFolder(io: std.Io, path: []const u8) Dir.DeleteTreeError!void {
    var tries: held_file.Tries = .{};
    while (true) return Dir.cwd().deleteTree(io, path) catch |err| {
        // Under a file there is no folder.
        if (err == error.NotDir) return;
        if (tries.again(io, err)) continue;
        return err;
    };
}

/// Whether anything is at `path`, a link too.
pub fn isThere(io: std.Io, path: []const u8) bool {
    return kindAt(io, path) != null;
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
