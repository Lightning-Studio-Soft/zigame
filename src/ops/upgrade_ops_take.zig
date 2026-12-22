//! **An upgrade's files, written into the project whole or not at all**
//! (`upgrade_ops.zig`, take). What they replace is kept beside the copy until
//! the checkpoint is made. When a file cannot be written, when git refuses, or
//! when zigame is ended midway, the project gets its own files back, and the
//! try can be taken again once the cause is gone.
const std = @import("std");
const ops_mod = @import("ops.zig");
const upgrade = @import("../project/upgrade.zig");
const files_mod = @import("../project/upgrade_files.zig");
const manifest_mod = @import("../project/manifest.zig");
const copy_file = @import("../util/copy_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where the try's folder has what the project's files were.
pub const kept_dir = "kept";

/// **One zigame at a time** writes a take or puts one back: the editor may be
/// at it while a command line asks. The system lets go of the file when the
/// zigame that holds it ends, however it ends.
pub const Turn = struct {
    file: ?std.Io.File = null,

    pub const lock_file = "taking.lock";

    /// Null while another zigame has its turn.
    pub fn begin(io: std.Io, arena: Allocator, folder: []const u8) Allocator.Error!?Turn {
        const path = try std.fs.path.join(arena, &.{ folder, lock_file });
        const file = Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| return switch (err) {
            error.WouldBlock => null,
            // No try yet, or a disk without such locks.
            else => .{},
        };
        return .{ .file = file };
    }

    pub fn end(self: Turn, io: std.Io) void {
        if (self.file) |file| file.close(io);
    }
};

/// The files one take writes.
pub const Files = struct {
    session: *ops_mod.Session,
    arena: Allocator,
    /// The try's folder.
    folder: []const u8,
    /// The copy in it.
    copy: []const u8,
    /// What is written, added and deleted.
    changes: []const upgrade.Change,
    /// The project's files when the copy was made.
    before: []const files_mod.File,

    /// Keep what the project has of them now: all of it, or an error.
    pub fn keep(self: *const Files) files_mod.Error!void {
        var there: std.ArrayList([]const u8) = .empty;
        for (self.changes) |change| if (change.how != .added) try there.append(self.arena, change.path);
        const kept = try self.keptPath();
        files_mod.removeTree(self.session.io, kept);
        try files_mod.setAside(self.arena, self.session.io, self.session.project.root, there.items, kept);
    }

    /// What was kept is needed no more.
    pub fn forget(self: *const Files) Allocator.Error!void {
        files_mod.removeTree(self.session.io, try self.keptPath());
    }

    pub fn keptPath(self: *const Files) Allocator.Error![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.folder, kept_dir });
    }

    /// Write them all. When one cannot be, why, in words: those before it are
    /// written, and `putBack` undoes them.
    pub fn write(self: *const Files) Allocator.Error!?[]const u8 {
        for (self.changes) |change| {
            const done = if (change.how == .removed) self.delete(change.path) else self.put(self.copy, change.path);
            done catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return try std.fmt.allocPrint(self.arena, "{s} could not be {s}: {s}", .{ change.path, if (change.how == .removed) "deleted" else "written", inWords(err) }),
            };
        }
        return null;
    }

    /// What `putBack` left.
    pub const Left = struct {
        /// Somebody changed them since they were written: they stay.
        changed: []const []const u8,
        /// They still are what the upgrade wrote, as they could not be written.
        stuck: []const []const u8,
    };

    /// **The project's own files again**, for as many of them as were written.
    pub fn putBack(self: *const Files) Allocator.Error!Left {
        const kept = try self.keptPath();
        var changed: std.ArrayList([]const u8) = .empty;
        var stuck: std.ArrayList([]const u8) = .empty;
        for (self.changes) |change| switch (try self.stands(change)) {
            .as_it_was => {},
            .other => try changed.append(self.arena, change.path),
            .written, .unread => {
                const done = if (change.how == .added) self.delete(change.path) else self.put(kept, change.path);
                done catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else try stuck.append(self.arena, change.path);
            },
        };
        return .{ .changed = changed.items, .stuck = stuck.items };
    }

    /// Whether every one is what the upgrade writes.
    pub fn allWritten(self: *const Files) Allocator.Error!bool {
        for (self.changes) |change| if (try self.stands(change) != .written) return false;
        return true;
    }

    const Stands = enum { as_it_was, written, other, unread };

    /// What the project has at `change` now.
    fn stands(self: *const Files, change: upgrade.Change) Allocator.Error!Stands {
        const io = self.session.io;
        const now = files_mod.digestAt(self.arena, io, self.session.project.root, change.path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unread;
        if (same(now, files_mod.digestIn(self.before, change.path))) return .as_it_was;
        const wrote = files_mod.digestAt(self.arena, io, self.copy, change.path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unread;
        return if (same(now, wrote)) .written else .other;
    }

    /// `path` of the folder `from`, into the project, with its permissions.
    fn put(self: *const Files, from: []const u8, path: []const u8) !void {
        const io = self.session.io;
        const native = try files_mod.nativePath(self.arena, path);
        if (std.mem.eql(u8, path, manifest_mod.file_name)) {
            const bytes = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(self.arena, &.{ from, native }), self.arena, .unlimited);
            // Through the project, so the watcher does not apply it twice.
            return self.session.project.replaceManifest(bytes);
        }
        var source = try Dir.cwd().openDir(io, from, .{});
        defer source.close(io);
        var target = try Dir.cwd().openDir(io, self.session.project.root, .{});
        defer target.close(io);
        try copy_file.copyFile(source, native, target, native, io, .{ .make_path = true, .replace = true });
    }

    fn delete(self: *const Files, path: []const u8) !void {
        const target = try std.fs.path.join(self.arena, &.{ self.session.project.root, try files_mod.nativePath(self.arena, path) });
        Dir.cwd().deleteFile(self.session.io, target) catch |err| if (err != error.FileNotFound) return err;
    }
};

fn same(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

/// Why a file could not be written, for a person.
fn inWords(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "it may not be written to, or another program has it open",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full",
        error.IsDir, error.DirNotEmpty, error.PathAlreadyExists => "there is a folder of that name",
        error.NotDir => "there is a file where its folder goes",
        else => @errorName(err),
    };
}
