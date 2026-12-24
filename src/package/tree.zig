//! Copying and measuring a directory tree — the one piece every platform
//! packager needs and none of them should own. `bundle.zig` has its own
//! recursive copy because it also applies the skip rules (`.git/`, `.zigame/`
//! …); by the time `mac_app.zig`, `targz.zig` and `linux.zig` run, those
//! entries are already gone, so this is a plain, complete copy.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const copy_file = @import("../util/copy_file.zig");
const log = @import("../util/log.zig").scoped(.build);
const folder_walk = @import("../util/folder_walk.zig");

/// Files and bytes seen.
pub const Totals = struct {
    files: usize = 0,
    bytes: u64 = 0,
};

/// Copy every file under `source` into `destination`, creating it and its
/// sub-directories. Permissions come from the source, so an executable stays
/// one; anything that is not a file or a directory is reported and skipped
/// (following a symlink would need loop detection this does not do).
pub fn copyDir(allocator: Allocator, io: std.Io, source: []const u8, destination: []const u8) !Totals {
    var totals = Totals{};
    var source_dir = try Dir.cwd().openDir(io, source, .{ .iterate = true });
    defer source_dir.close(io);
    try Dir.cwd().createDirPath(io, destination);
    var target_dir = try Dir.cwd().openDir(io, destination, .{});
    defer target_dir.close(io);

    var walker = try source_dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    // The walk is pre-order, so a directory is created before anything in it.
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try target_dir.createDirPath(io, entry.path),
            .file => {
                const stat = try entry.dir.statFile(io, entry.basename, .{});
                try copy_file.copyFile(entry.dir, entry.basename, target_dir, entry.path, io, .{});
                totals.files += 1;
                totals.bytes += stat.size;
            },
            else => log.warn("skipped {s} ({s} is not a regular file)", .{ entry.path, @tagName(entry.kind) }),
        }
    }
    return totals;
}

/// Copy one file into `directory` under `file_name`, returning its size.
pub fn copyFileInto(allocator: Allocator, io: std.Io, source_path: []const u8, directory: []const u8, file_name: []const u8) !u64 {
    const destination = try std.fs.path.join(allocator, &.{ directory, file_name });
    defer allocator.free(destination);
    const stat = try Dir.cwd().statFile(io, source_path, .{});
    try copy_file.copyFile(Dir.cwd(), source_path, Dir.cwd(), destination, io, .{});
    return stat.size;
}

/// Write `contents` at `directory/file_name`. `executable` sets the executable
/// bit where the file system has one (the emitted shell scripts want it).
pub fn writeFileInto(
    allocator: Allocator,
    io: std.Io,
    directory: []const u8,
    file_name: []const u8,
    contents: []const u8,
    executable: bool,
) !void {
    const path = try std.fs.path.join(allocator, &.{ directory, file_name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = contents,
        .flags = .{ .permissions = if (executable) .executable_file else .default_file },
    });
}

/// True when `path` names something that exists.
pub fn exists(io: std.Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
