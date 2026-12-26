//! **What a build takes from a project, and what it leaves behind**
//! (docs/PACKAGING.md → "What is copied, and what is not").
//!
//! One rule, `Rule`: the folder a build writes (`package/bundle.zig`), the
//! browser's `game.tar` (`package/web_archive.zig`) and the download budget
//! (`download_check.zig`) all ask here, so what is counted is what is shipped.
//! `list` counts it without copying or reading a file.
//!
//! Three things stay behind: the workshop, always; what may hold somebody's keys
//! (`private_files.zig`); and older builds of the game, which may have such a file
//! in them, as folders (`out_folder.isBuild`) or packed (`packed_files.zig`). Of the last two `project.json` can name what the game needs all the
//! same (`publish.include`).
const std = @import("std");
const builtin = @import("builtin");
const frame_history = @import("../harness/frame_history.zig");
const out_folder = @import("../package/out_folder.zig");
const packed_files = @import("packed_files.zig");
const private_files = @import("private_files.zig");
const Project = @import("project.zig").Project;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where builds go when `--out` is not given, project-relative.
pub const build_folder = "dist";

/// Top-level project entries the bundle never carries: engine cache, version
/// control, previous bundles, `.github/` (the "Publish from GitHub" workflow is
/// the workshop's too), and the agent's instructions, which a shipped game has no
/// use for. What an agent CLI keeps for itself is `private_files.isAgents`.
pub const skipped_top_level = [_][]const u8{
    ".zigame",
    ".git",
    build_folder,
    ".github",
    "AGENTS.md",
};

/// Entries skipped at every depth (a nested cache or repository is never game data).
pub const skipped_anywhere = [_][]const u8{ ".zigame", ".git" };

/// Deepest directory nesting carried; a symlink loop stops here instead of
/// filling the disk.
pub const max_depth: usize = 32;

/// Why a build leaves an entry behind.
pub const Why = enum {
    /// The workshop's, or what no game may carry: nothing brings it back.
    workshop,
    /// It may hold somebody's keys.
    private,
    /// An older build of a game.
    build,
};

/// What a build of one project leaves behind.
pub const Rule = struct {
    /// `publish.include` of its `project.json`: what goes along whatever it is
    /// called, project-relative with `/`.
    include: []const []const u8 = &.{},
    /// How long the looks into archives may take, for a check alone: a build has to know.
    patience: ?*packed_files.Patience = null,
    /// Whether a file that `patience` was over for counts as left behind: for a check that
    /// adds up what a build carries, and must not count an older build it could not look into.
    unlooked_stays: bool = false,

    pub fn of(project: *const Project) Rule {
        return .{ .include = if (project.manifest().publish) |publish| publish.include else &.{} };
    }

    /// Why a build leaves the entry `name` of `dir` behind; null when it goes
    /// along. `folder` is where `dir` is, project-relative with either separator
    /// ("" at the top), and `depth` how deep that is.
    pub fn leaves(self: Rule, io: std.Io, dir: Dir, folder: []const u8, name: []const u8, kind: std.Io.File.Kind, depth: usize) ?Why {
        if (isSampleSaves(folder, name, depth)) return .workshop;
        const by_name = whyByName(name, depth);
        if (by_name == .workshop) return .workshop;
        if (self.includes(folder, name)) return null;
        if (by_name) |why| return why;
        if (kind == .file and private_files.hasKey(io, dir, name)) return .private;
        var buffer: [packed_files.max_path]u8 = undefined;
        return if (switch (kind) {
            .directory => out_folder.isBuild(io, dir, name),
            .file => switch (packed_files.look(io, dir, name, &buffer, self.patience)) {
                .build => true,
                .unlooked => self.unlooked_stays,
                .nothing, .private, .sealed => false,
            },
            else => false,
        }) .build else null;
    }

    /// `path` as far as its first part that stays behind; null when it goes along.
    /// `root` is the project, and there is something at `path`.
    pub fn stopsAt(self: Rule, io: std.Io, root: []const u8, path: []const u8) ?[]const u8 {
        var project = Dir.cwd().openDir(io, root, .{}) catch return null;
        defer project.close(io);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var depth: usize = 0;
        while (nextPart(&parts)) |name| : (depth += 1) {
            const until = path[0..parts.index];
            const folder = std.mem.trimEnd(u8, until[0 .. until.len - name.len], "/");
            var dir = project.openDir(io, if (folder.len == 0) "." else folder, .{}) catch return null;
            defer dir.close(io);
            const kind = (dir.statFile(io, name, .{}) catch return null).kind;
            if (self.leaves(io, dir, folder, name, kind, depth) != null) return until;
        }
        return null;
    }

    /// Whether `include` names this very entry. What is inside a folder it names
    /// is looked at as anywhere else: a `.env` in there stays behind.
    pub fn includes(self: Rule, folder: []const u8, name: []const u8) bool {
        for (self.include) |given| {
            const path = std.mem.trimEnd(u8, given, "/");
            const at = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[0..slash] else "";
            const last = if (at.len == 0) path else path[at.len + 1 ..];
            if (sameName(last, name) and samePlace(at, folder)) return true;
        }
        return false;
    }
};

/// Whether two project-relative folders are one, with either separator.
fn samePlace(one: []const u8, other: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, one, std.fs.path.sep_str ++ "/");
    var others = std.mem.tokenizeAny(u8, other, std.fs.path.sep_str ++ "/");
    while (nextPart(&parts)) |part| if (!sameName(part, nextPart(&others) orelse return false)) return false;
    return nextPart(&others) == null;
}

/// The next part of a path that leads anywhere: a person may write `./server/prod.env`.
fn nextPart(parts: anytype) ?[]const u8 {
    while (parts.next()) |part| if (!std.mem.eql(u8, part, ".")) return part;
    return null;
}

/// Whether a build leaves this project entry behind for its name alone.
pub fn isSkipped(entry_name: []const u8, depth: usize) bool {
    return whyByName(entry_name, depth) != null;
}

fn whyByName(entry_name: []const u8, depth: usize) ?Why {
    // What a recording's frames took names the machine they were played on.
    if (std.ascii.endsWithIgnoreCase(entry_name, frame_history.beside_extension)) return .workshop;
    // The art that a game's GLBs were exported from, which the engine cannot read.
    if (isBlend(entry_name)) return .workshop;
    for (skipped_anywhere) |skipped| {
        if (sameName(entry_name, skipped)) return .workshop;
    }
    if (depth == 0) for (skipped_top_level) |skipped| {
        if (sameName(entry_name, skipped)) return .workshop;
    };
    return if (private_files.isEnv(entry_name) or private_files.isKey(entry_name) or private_files.isAgents(entry_name, depth)) .private else null;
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
pub fn sameName(left: []const u8, right: []const u8) bool {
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
pub fn list(arena: Allocator, io: std.Io, root: []const u8, rule: Rule) error{OutOfMemory}![]const File {
    var found: std.ArrayList(File) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    try gather(arena, io, rule, dir, "", 0, &found);
    std.mem.sort(File, found.items, {}, File.before);
    return found.items;
}

fn gather(arena: Allocator, io: std.Io, rule: Rule, dir: Dir, folder: []const u8, depth: usize, found: *std.ArrayList(File)) error{OutOfMemory}!void {
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (rule.leaves(io, dir, folder, entry.name, entry.kind, depth) != null) continue;
        const path = if (folder.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, entry.name });
        switch (entry.kind) {
            .directory => {
                if (depth + 1 >= max_depth) continue;
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer child.close(io);
                try gather(arena, io, rule, child, path, depth + 1, found);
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
