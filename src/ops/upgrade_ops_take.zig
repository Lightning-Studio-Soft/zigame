//! **An upgrade's files, written into the project whole or not at all**
//! (`upgrade_ops.zig`, take). What they replace is kept beside the copy until
//! the checkpoint is made. When a file cannot be written, when git refuses, or
//! when zigame is ended midway, the project gets its own files back
//! (`upgrade_ops_end.zig`), and the try can be taken again once the cause is
//! gone.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("ops.zig");
const git_words = @import("upgrade_ops_git.zig");
const upgrade = @import("../project/upgrade.zig");
const files_mod = @import("../project/upgrade_files.zig");
const manifest_mod = @import("../project/manifest.zig");
const shared_file = @import("../util/shared_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where the try's folder has what the project's files were.
pub const kept_dir = "kept";

/// **One zigame at a time** plays a project's try, writes it into the project,
/// puts it back or deletes it: the editor may be at it while a command line
/// asks. The system lets go of the file when the zigame that holds it ends,
/// however it ends. It lies beside the try's folder, which comes and goes, and
/// stays, empty.
pub const Turn = struct {
    file: ?std.Io.File = null,

    /// `<the try's folder>.lock`.
    pub const lock_suffix = ".lock";
    /// Another zigame that only looks has it for a moment.
    const patience_ms = if (builtin.is_test) 40 else 400;

    /// Null while another zigame has its turn.
    pub fn begin(io: std.Io, arena: Allocator, folder: []const u8, patience: git_words.Patience) Allocator.Error!?Turn {
        const path = try std.mem.concat(arena, u8, &.{ folder, lock_suffix });
        if (std.fs.path.dirname(folder)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
        var waited: u32 = 0;
        while (true) : (waited += 10) {
            const file = shared_file.create(.cwd(), io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
                error.WouldBlock => {
                    if (patience == .none or waited >= patience_ms) return null;
                    std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
                    continue;
                },
                // A disk without such locks, or a folder that takes no file.
                else => return .{},
            };
            return .{ .file = file };
        }
    }

    pub fn end(self: *Turn, io: std.Io) void {
        if (self.file) |file| file.close(io);
        self.file = null;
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
    /// Those of `changes` as they are written (`beginTaking`).
    wrote: []const files_mod.File = &.{},

    /// Keep what the project has of them now: all of it, or an error.
    pub fn keep(self: *const Files, watch: files_mod.Watch) files_mod.Error!void {
        var there: std.ArrayList([]const u8) = .empty;
        for (self.changes) |change| if (change.how != .added) try there.append(self.arena, change.path);
        const kept = try self.keptPath();
        files_mod.removeTree(self.session.io, kept);
        try files_mod.setAside(self.arena, self.session.io, self.session.project.root, there.items, kept, watch);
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
            const doing: files_mod.Trouble.Doing = if (change.how == .removed) .deleted else .written;
            const done = if (change.how == .removed) self.delete(change.path) else self.put(self.copy, change.path);
            done catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return try (files_mod.Trouble{ .path = change.path, .doing = doing, .why = err }).words(self.arena),
            };
        }
        return null;
    }

    /// What `putBack` did.
    pub const Left = struct {
        /// These are as they were before the upgrade again.
        back: []const []const u8 = &.{},
        /// Somebody changed them since they were written: they stay.
        changed: []const []const u8 = &.{},
        /// A checkpoint made since has them: they stay.
        saved: []const []const u8 = &.{},
        /// These could not be read or written yet.
        stuck: []const []const u8 = &.{},
    };

    /// **The project's own files again**, for as many of them as were written:
    /// but for those of `saved`, which a checkpoint made since has.
    pub fn putBack(self: *const Files, saved: []const []const u8) Allocator.Error!Left {
        const kept = try self.keptPath();
        var back: std.ArrayList([]const u8) = .empty;
        var changed: std.ArrayList([]const u8) = .empty;
        var stays: std.ArrayList([]const u8) = .empty;
        var stuck: std.ArrayList([]const u8) = .empty;
        for (self.changes) |change| {
            const now = try self.stands(change);
            if (now == .as_it_was) continue;
            if (isIn(saved, change.path)) {
                try stays.append(self.arena, change.path);
                continue;
            }
            if (now == .other) {
                try changed.append(self.arena, change.path);
                continue;
            }
            // Somebody's own words may be in it.
            if (now == .unread) {
                try stuck.append(self.arena, change.path);
                continue;
            }
            const done = if (change.how == .added) self.delete(change.path) else self.put(kept, change.path);
            if (done) |_| try back.append(self.arena, change.path) else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try stuck.append(self.arena, change.path);
            }
        }
        return .{ .back = back.items, .changed = changed.items, .saved = stays.items, .stuck = stuck.items };
    }

    /// Those of `paths` that are not as they were before the upgrade.
    pub fn moved(self: *const Files, paths: []const []const u8) Allocator.Error![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (self.changes) |change| {
            if (isIn(paths, change.path) and try self.stands(change) != .as_it_was) try found.append(self.arena, change.path);
        }
        return found.items;
    }

    const Stands = enum { as_it_was, written, other, unread };

    /// What the project has at `change` now.
    fn stands(self: *const Files, change: upgrade.Change) Allocator.Error!Stands {
        const now = files_mod.digestAt(self.arena, self.session.io, self.session.project.root, change.path, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unread;
        if (same(now, files_mod.digestIn(self.before, change.path))) return .as_it_was;
        return if (same(now, files_mod.digestIn(self.wrote, change.path))) .written else .other;
    }

    /// `path` of the folder `from`, into the project, with its permissions. On
    /// Windows no copy has a file's read-only mark, so it is the one that the
    /// project's own file has.
    fn put(self: *const Files, from: []const u8, path: []const u8) !void {
        const io = self.session.io;
        const native = try files_mod.nativePath(self.arena, path);
        const target = try std.fs.path.join(self.arena, &.{ self.session.project.root, native });
        const marked = isReadOnly(io, target);
        try self.writeIn(from, path, native);
        // The file is there; a mark that cannot be set is no reason to take it back.
        if (marked) markReadOnly(io, target) catch {};
    }

    fn writeIn(self: *const Files, from: []const u8, path: []const u8, native: []const u8) !void {
        const io = self.session.io;
        if (std.mem.eql(u8, path, manifest_mod.file_name)) {
            const bytes = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(self.arena, &.{ from, native }), self.arena, .unlimited);
            // Through the project, so the watcher does not apply it twice.
            return self.session.project.replaceManifest(bytes);
        }
        var source = try Dir.cwd().openDir(io, from, .{});
        defer source.close(io);
        var target = try Dir.cwd().openDir(io, self.session.project.root, .{});
        defer target.close(io);
        try files_mod.copyOne(io, source, native, target, native);
    }

    fn delete(self: *const Files, path: []const u8) !void {
        try files_mod.deleteOne(self.session.io, try std.fs.path.join(self.arena, &.{ self.session.project.root, try files_mod.nativePath(self.arena, path) }));
    }
};

/// Whether Windows has the file at `path` marked as read-only, which the pinned
/// std's `stat` does not say. Elsewhere that is one of its permissions: false.
pub fn isReadOnly(io: std.Io, path: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return false;
    const windows = std.os.windows;
    const file = Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.BASIC_INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationFile(file.handle, &status, &info, @sizeOf(@TypeOf(info)), .Basic) != .SUCCESS) return false;
    return info.FileAttributes.READONLY;
}

/// Mark the file at `path` as read-only, on Windows.
pub fn markReadOnly(io: std.Io, path: []const u8) !void {
    if (comptime builtin.os.tag != .windows) return;
    const file = try Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const marked: std.os.windows.FILE.ATTRIBUTE = .{ .READONLY = true, .ARCHIVE = true };
    try file.setPermissions(io, @fromBackingInt(@bitCast(marked)));
}

/// Whether two digests are one; no file is as no file.
pub fn same(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn isIn(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}
