//! **Putting a package's files in place, and taking them away** — the only
//! code that writes under `packages/` (docs/PROJECT_FORMAT.md → "Packages").
//!
//! A package is laid down in two steps so a half-copied folder can never be
//! mistaken for a package: the files are copied into a staging folder under
//! `.zigame/packages/` first, and only when that copy is whole is the old
//! `packages/<name>/` (if any) deleted and the staged one renamed into its
//! place. `.git` and anything that is not a regular file (a symlink, a pipe)
//! are never copied. Nothing outside `packages/<name>/` and the staging folder
//! is ever written or deleted.
const std = @import("std");
const copy_file = @import("../util/copy_file.zig");
const content_hash = @import("content_hash.zig");
const package_json = @import("package_json.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where packages live, project-relative.
pub const folder = "packages";
/// Where fetches and staging copies happen, project-relative (git-ignored:
/// `.zigame/` is the engine's cache).
pub const scratch_folder = ".zigame/packages";

/// Why a package could not be laid down or removed.
pub const Error = error{
    /// A file could not be copied, the old folder could not be removed, or the
    /// staged one could not be moved into place.
    IoFailed,
    /// More than `content_hash.max_files` files, one over the size limit, or
    /// folders nested too deep.
    TooLarge,
    OutOfMemory,
};

/// Where a package's files come from.
pub const Source = union(enum) {
    /// A folder on disk (a fetched checkout); its `.git` is left behind.
    dir: []const u8,
    /// Files in memory (a package this engine carries).
    files: []const content_hash.File,
};

/// `packages/<name>` (project-relative, `/`-separated). Caller frees.
pub fn relativeFolder(allocator: Allocator, name: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, name });
}

/// `<root>/packages/<name>` with native separators. Caller frees.
pub fn absoluteFolder(allocator: Allocator, root: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ root, folder, name });
}

/// A fresh, unused folder under `<root>/.zigame/packages/` named after
/// `purpose` (it is not created). Caller frees.
pub fn scratchPath(allocator: Allocator, io: std.Io, root: []const u8, purpose: []const u8) error{OutOfMemory}![]u8 {
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const stamp = std.Io.Timestamp.now(io, .real).nanoseconds;
        var name_buffer: [96]u8 = undefined;
        const low_bits: u64 = @truncate(@as(u96, @bitCast(stamp)));
        const name = std.fmt.bufPrint(&name_buffer, "{s}-{x}-{d}", .{ purpose, low_bits, attempt }) catch unreachable;
        const path = try std.fs.path.join(allocator, &.{ root, ".zigame", "packages", name });
        Dir.cwd().access(io, path, .{}) catch return path;
        allocator.free(path);
    }
}

/// Lay `source` down as `<root>/packages/<name>/`, replacing what is there,
/// and answer the content hash of what landed.
pub fn layDown(allocator: Allocator, io: std.Io, root: []const u8, name: []const u8, source: Source) Error!content_hash.Hash {
    std.debug.assert(package_json.validName(name));
    const stage = try scratchPath(allocator, io, root, "stage");
    defer allocator.free(stage);
    errdefer Dir.cwd().deleteTree(io, stage) catch {};
    Dir.cwd().createDirPath(io, stage) catch return error.IoFailed;
    switch (source) {
        .dir => |dir| try copyTree(allocator, io, dir, stage),
        .files => |files| for (files) |file| {
            const path = try std.fs.path.join(allocator, &.{ stage, file.path });
            defer allocator.free(path);
            if (std.fs.path.dirname(path)) |parent| Dir.cwd().createDirPath(io, parent) catch return error.IoFailed;
            Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file.contents }) catch return error.IoFailed;
        },
    }
    const target = try absoluteFolder(allocator, root, name);
    defer allocator.free(target);
    const parent = std.fs.path.dirname(target).?;
    Dir.cwd().createDirPath(io, parent) catch return error.IoFailed;
    Dir.cwd().deleteTree(io, target) catch return error.IoFailed;
    Dir.cwd().rename(stage, Dir.cwd(), target, io) catch return error.IoFailed;
    return content_hash.ofDir(allocator, io, target) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyFiles, error.FileTooLarge, error.TooDeep => error.TooLarge,
        error.ReadFailed => error.IoFailed,
    };
}

/// Delete `<root>/packages/<name>/` (nothing when it is not there), and the
/// `packages/` folder itself once it is empty.
pub fn remove(allocator: Allocator, io: std.Io, root: []const u8, name: []const u8) Error!void {
    std.debug.assert(package_json.validName(name));
    const target = try absoluteFolder(allocator, root, name);
    defer allocator.free(target);
    Dir.cwd().deleteTree(io, target) catch return error.IoFailed;
    const packages_dir = try std.fs.path.join(allocator, &.{ root, folder });
    defer allocator.free(packages_dir);
    // Only an empty folder goes; anything else in it is left alone.
    Dir.cwd().deleteDir(io, packages_dir) catch {};
}

/// Delete a scratch folder (a fetch or a stage), whatever is in it.
pub fn discard(io: std.Io, path: []const u8) void {
    Dir.cwd().deleteTree(io, path) catch {};
}

/// Copy every regular file under `source` into `destination` (which exists),
/// leaving `.git` behind.
fn copyTree(allocator: Allocator, io: std.Io, source: []const u8, destination: []const u8) Error!void {
    const files = content_hash.listFiles(allocator, io, source) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyFiles, error.FileTooLarge, error.TooDeep => error.TooLarge,
        error.ReadFailed => error.IoFailed,
    };
    defer content_hash.freeList(allocator, files);
    var from = Dir.cwd().openDir(io, source, .{}) catch return error.IoFailed;
    defer from.close(io);
    var to = Dir.cwd().openDir(io, destination, .{}) catch return error.IoFailed;
    defer to.close(io);
    for (files) |rel| {
        if (std.fs.path.dirname(rel)) |parent| to.createDirPath(io, parent) catch return error.IoFailed;
        copy_file.copyFile(from, rel, to, rel, io, .{}) catch return error.IoFailed;
    }
}

test {
    _ = @import("install_tests.zig");
}
