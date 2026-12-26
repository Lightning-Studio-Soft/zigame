//! **The folder a build fills** (docs/PACKAGING.md → "Rebuilding, and what is
//! never deleted"). A game's bundle (`bundle.zig`) and its web build
//! (`web.zig`) each go into a folder of their own, emptied first when an
//! earlier build is in it. How a build tells such a folder from somebody's
//! documents is here, and what it does with one it could not finish. By the same
//! marks the next build knows what it leaves behind (`project/carried_files.zig`).
const std = @import("std");
const launch = @import("launch.zig");
const packed_files = @import("../project/packed_files.zig");
const single_file = @import("single_file.zig");
const update = @import("update.zig");
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// The empty file a build puts in its folder first and takes away once the
/// folder is whole: it says whose a folder is that was left half-made (a full
/// disk, a process that was ended).
pub const unfinished_name = ".zigame-unfinished";

/// What an earlier build of a game's folder is known by, and of its web build
/// (`web_archive.file_name` and a script of the page's).
pub const bundle_marks = [_][]const u8{launch.file_name};
pub const web_marks = [_][]const u8{ "game.tar", "zigame.js" };

/// **Whether the folder `name` of `parent` is one that a build made**, by what is
/// in it: a game's folder or its web build, whole or half-made, and what a build
/// puts beside them, the one file (`<Name>-single/`), the update (`<Name>-update/`)
/// and the Mac app. No name alone says so: a game may have a `door-single/`, or
/// somebody else's Mac app.
pub fn isBuild(io: std.Io, parent: Dir, name: []const u8) bool {
    var folder = parent.openDir(io, name, .{}) catch return false;
    defer folder.close(io);
    if (holdsAll(io, folder, &bundle_marks) or holdsAll(io, folder, &web_marks) or holdsAll(io, folder, &.{unfinished_name})) return true;
    if (std.mem.endsWith(u8, name, update.dir_suffix)) {
        var head: [4096]u8 = undefined;
        const manifest = folder.readFile(io, update.manifest_name, &head) catch return false;
        return std.mem.indexOf(u8, manifest, "\"zigame_update\"") != null;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".app")) return holdsAll(io, folder, &.{"Contents/Resources/" ++ launch.file_name});
    const game = std.mem.cutSuffix(u8, name, single_file.dir_suffix) orelse return false;
    var buffer: [Dir.max_name_bytes + ".exe".len]u8 = undefined;
    const program = std.fmt.bufPrint(&buffer, "{s}.exe", .{game}) catch return false;
    return packed_files.isOneFileGame(io, folder, program) or packed_files.isOneFileGame(io, folder, game);
}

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
    return holdsAll(io, folder, names);
}

fn holdsAll(io: std.Io, folder: Dir, names: []const []const u8) bool {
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
