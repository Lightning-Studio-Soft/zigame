//! **The folder a build fills** (docs/PACKAGING.md → "Rebuilding, and what is
//! never deleted"). A game's bundle (`bundle.zig`) and its web build
//! (`web.zig`) each go into a folder of their own, emptied first when an
//! earlier build is in it. How a build tells such a folder from somebody's
//! documents is here, and what it does with one it could not finish.
const std = @import("std");
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// The empty file a build puts in its folder first and takes away once the
/// folder is whole: it says whose a folder is that was left half-made (a full
/// disk, a process that was ended).
pub const unfinished_name = ".zigame-unfinished";

/// Make `root`, empty but for the unfinished mark. One that is there already
/// is emptied when `made` are all in it, the files an earlier build is known
/// by, or when a build never finished it. Any other that is not empty is
/// refused.
pub fn begin(io: std.Io, root: []const u8, made: []const []const u8) !void {
    const cwd = Dir.cwd();
    if (cwd.access(io, root, .{})) |_| {
        if (holds(io, root, made) or holds(io, root, &.{unfinished_name})) {
            try cwd.deleteTree(io, root);
        } else if (!try isEmpty(io, root)) {
            return error.OutputNotEmpty;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    }
    try cwd.createDirPath(io, root);
    var folder = try cwd.openDir(io, root, .{});
    defer folder.close(io);
    try folder.writeFile(io, .{ .sub_path = unfinished_name, .data = "" });
}

/// The folder is whole: from here on `made` say whose it is.
pub fn finish(io: std.Io, root: []const u8) !void {
    var folder = try Dir.cwd().openDir(io, root, .{});
    defer folder.close(io);
    try folder.deleteFile(io, unfinished_name);
}

/// The build failed after `begin`: half a game is no use to anybody.
pub fn abandon(io: std.Io, root: []const u8) void {
    Dir.cwd().deleteTree(io, root) catch |err| log.warn("the unfinished {s} could not be removed ({s})", .{ root, @errorName(err) });
}

fn holds(io: std.Io, root: []const u8, names: []const []const u8) bool {
    var folder = Dir.cwd().openDir(io, root, .{}) catch return false;
    defer folder.close(io);
    for (names) |name| folder.access(io, name, .{}) catch return false;
    return true;
}

fn isEmpty(io: std.Io, root: []const u8) !bool {
    var folder = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        // Not a directory at all: refuse rather than delete a file.
        error.NotDir => return false,
        else => |other| return other,
    };
    defer folder.close(io);
    var iterator = folder.iterate();
    return (try iterator.next(io)) == null;
}
