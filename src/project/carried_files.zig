//! **What a build takes from a project, and what it leaves behind**
//! (docs/PACKAGING.md → "What is copied, and what is not").
//!
//! One rule of names, `isSkipped`: the folder a build writes
//! (`package/bundle.zig`), the browser's `game.tar` (`package/web_archive.zig`)
//! and the download budget (`download_check.zig`) all ask here, so what is
//! counted is what is shipped. `list` counts it without copying or reading a
//! file.
const std = @import("std");
const builtin = @import("builtin");
const frame_history = @import("../harness/frame_history.zig");
const private_files = @import("private_files.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where builds go when `--out` is not given, project-relative.
pub const build_folder = "dist";

/// Top-level project entries the bundle never carries: engine cache, version
/// control, previous bundles, `.github/` (the "Publish from GitHub" workflow is
/// the workshop's too), and the agent files a shipped game has no use for: an
/// agent CLI's settings can hold a server's key. A `.env` can as well, at any
/// depth (`private_files.isEnv`).
pub const skipped_top_level: []const []const u8 = &[_][]const u8{
    ".zigame",
    ".git",
    build_folder,
    ".github",
    "AGENTS.md",
    ".mcp.json",
} ++ private_files.folders;

/// Entries skipped at every depth (a nested cache or repository is never game data).
pub const skipped_anywhere = [_][]const u8{ ".zigame", ".git" };

/// File kinds skipped at every depth: a signing certificate, which holds a
/// private key. Blender's `.blend` files are skipped too (`isSkipped`): the art
/// a game's GLBs were exported from, which the engine cannot read.
pub const skipped_extensions = [_][]const u8{ ".pfx", ".p12" };

/// Deepest directory nesting carried; a symlink loop stops here instead of
/// filling the disk.
pub const max_depth: usize = 32;

/// Whether a build leaves this project entry behind.
pub fn isSkipped(entry_name: []const u8, depth: usize) bool {
    const extension = std.fs.path.extension(entry_name);
    for (skipped_extensions) |skipped| {
        if (std.ascii.eqlIgnoreCase(extension, skipped)) return true;
    }
    // What a recording's frames took names the machine they were played on.
    if (std.ascii.endsWithIgnoreCase(entry_name, frame_history.beside_extension)) return true;
    if (isBlend(entry_name) or private_files.isEnv(entry_name)) return true;
    for (skipped_anywhere) |skipped| {
        if (sameName(entry_name, skipped)) return true;
    }
    if (depth != 0) return false;
    for (skipped_top_level) |skipped| {
        if (sameName(entry_name, skipped)) return true;
    }
    return false;
}

/// Whether this entry of `folder` is `tests/saves/`: players' saved games the
/// project is checked against (`save/sample.zig`). What one player's file says
/// goes to no other player.
pub fn isSampleSaves(folder: []const u8, entry_name: []const u8, depth: usize) bool {
    return depth == 1 and sameName(entry_name, "saves") and sameName(std.fs.path.basename(folder), "tests");
}

/// A Blender file, or one of its backups: `hero.blend1`, `hero.blend2`, …
pub fn isBlend(entry_name: []const u8) bool {
    const extension = std.fs.path.extension(entry_name);
    if (!std.ascii.startsWithIgnoreCase(extension, ".blend")) return false;
    for (extension[".blend".len..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// Case-insensitive where the file system is.
fn sameName(left: []const u8, right: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(left, right);
    return std.mem.eql(u8, left, right);
}

/// One file a build carries.
pub const File = struct {
    /// Project-relative, with `/`.
    path: []const u8,
    bytes: u64,

    /// The largest first; of two alike by name, for a folder is read in any
    /// order.
    fn before(_: void, one: File, other: File) bool {
        if (one.bytes != other.bytes) return one.bytes > other.bytes;
        return std.mem.lessThan(u8, one.path, other.path);
    }
};

/// Every file a build of the project at `root` (absolute) carries, the largest
/// first, all of it `arena`'s. What cannot be opened is not among them: the
/// build itself refuses that and says why.
pub fn list(arena: Allocator, io: std.Io, root: []const u8) error{OutOfMemory}![]const File {
    var found: std.ArrayList(File) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    try gather(arena, io, dir, "", 0, &found);
    std.mem.sort(File, found.items, {}, File.before);
    return found.items;
}

fn gather(arena: Allocator, io: std.Io, dir: Dir, folder: []const u8, depth: usize, found: *std.ArrayList(File)) error{OutOfMemory}!void {
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (isSkipped(entry.name, depth) or isSampleSaves(folder, entry.name, depth)) continue;
        const path = if (folder.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, entry.name });
        switch (entry.kind) {
            .directory => {
                if (depth + 1 >= max_depth) continue;
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer child.close(io);
                try gather(arena, io, child, path, depth + 1, found);
            },
            .file => {
                const stat = dir.statFile(io, entry.name, .{}) catch continue;
                try found.append(arena, .{ .path = path, .bytes = stat.size });
            },
            // A build follows no link and says so.
            else => {},
        }
    }
}

test {
    _ = @import("carried_files_tests.zig");
}
