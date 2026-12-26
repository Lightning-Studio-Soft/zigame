//! For tests of `cut_off.zig`: **the project as a crash leaves it** once somebody's files
//! are in a set and git has not begun. A copy of the folder is taken at that place in the
//! code while the operation goes on, so nothing of what tidies up after it is in the copy.
//! `cli/start_history_e2e_tests.zig` ends a real zigame there.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("../util/copy_file.zig");
const cut_off = @import("cut_off.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const io = std.testing.io;

pub const Crash = struct {
    arena: Allocator,
    root: []const u8,
    /// Where the copy goes.
    copy: []const u8,
    /// After so many sets of the operation.
    after: usize,
    sets: usize = 0,
    failed: ?anyerror = null,

    var current: ?*Crash = null;

    /// Watch the next operation in the project `root`. `end` it.
    pub fn begin(self: *Crash) void {
        current = self;
        cut_off.on_moved = look;
    }

    /// What went wrong at that place, or that nothing came to it.
    pub fn end(self: *Crash) !void {
        cut_off.on_moved = null;
        current = null;
        if (self.failed) |err| return err;
        if (self.sets < self.after) {
            std.debug.print("{d} set(s), and the crash is after {d}\n", .{ self.sets, self.after });
            return error.NeverThere;
        }
    }

    fn look() void {
        const self = current.?;
        self.sets += 1;
        // Another window opens the project meanwhile, and lets it be.
        if (cut_off.mend(self.arena, io, self.root) != null) self.failed = error.MendedWhileAtIt;
        if (self.sets == self.after) copyFolder(self.arena, self.root, self.copy) catch |err| {
            self.failed = err;
        };
    }
};

/// **What was on the disk while a file was still where it was**: after a power cut a disk
/// has a name that was changed later, and not always what was written before it.
pub const Flushes = struct {
    var place: []const u8 = "";
    var before: [16]std.Io.File.INode = undefined;
    var count: usize = 0;
    var asked: usize = 0;
    var table: std.Io.VTable = undefined;

    /// To write with, until the file at `path` leaves.
    pub fn watch(path: []const u8) std.Io {
        place = path;
        count = 0;
        asked = 0;
        table = io.vtable.*;
        table.fileSync = flushed;
        return .{ .userdata = io.userdata, .vtable = &table };
    }

    /// Whether it had `path`. Ask once for each file.
    pub fn had(path: []const u8) !bool {
        asked += 1;
        // A file that is open to be written says nothing of itself there: they are counted.
        if (builtin.os.tag == .windows) return count >= asked;
        const inode = (try Dir.cwd().statFile(io, path, .{})).inode;
        return std.mem.indexOfScalar(std.Io.File.INode, before[0..count], inode) != null;
    }

    fn flushed(context: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        if (Dir.cwd().access(io, place, .{})) |_| {
            if (builtin.os.tag != .windows) before[count] = (file.stat(io) catch return error.Unexpected).inode;
            count += 1;
        } else |_| {}
        return io.vtable.fileSync(context, file);
    }
};

fn copyFolder(arena: Allocator, from: []const u8, to: []const u8) !void {
    var dir = try Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, io);
    try Dir.cwd().createDirPath(io, to);
    while (try walker.next(io)) |entry| {
        const target = try std.fs.path.join(arena, &.{ to, entry.path });
        switch (entry.kind) {
            .directory => try Dir.cwd().createDirPath(io, target),
            .file => try copy_file.copyFile(dir, entry.path, .cwd(), target, io, .{ .make_path = true, .replace = true }),
            else => return error.NotAFile,
        }
    }
}
