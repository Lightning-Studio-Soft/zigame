//! **`game.tar` — the web build's copy of the game** (docs/PACKAGING.md → "Web").
//!
//! A page has no file system, so `zigame build --web` hands it the game as ONE archive fetched
//! next to `index.html`; `web/zigame.js` unpacks it into the in-memory file system it preopens
//! at `/game`. The archive is the single-file payload's format and layout, not a new one
//! (`single_file.zig`, `archive.zig`):
//!
//! ```
//! zigame-launch.json     first, so a reader learns what it holds from its first entry
//! game/project.json      then the project, every path `/`-separated and sorted
//! game/scenes/main.json
//! …
//! ```
//!
//! ustar, regular files only, `mtime`/`uid`/`gid` zeroed and the entries sorted — the same
//! project always writes the same bytes. What is carried is exactly what a folder bundle's
//! `game/` holds (`project/carried_files.zig`, `Rule`): the workshop entries (`.zigame/`, `.git/`,
//! `dist/`, `.claude/`, the agent files), signing certificates, `.blend` sources, players' sample
//! saves (`tests/saves/`), what may hold somebody's keys and older builds stay behind, and a nested
//! `.zigame/` or `.git/` is never even entered.
//! Added to it are the pictures the browser's engine leaves to the game (`web_pictures.zig`).
const std = @import("std");
const archive = @import("archive.zig");
const bundle = @import("bundle.zig");
const carried_files = @import("../project/carried_files.zig");
const launch_mod = @import("launch.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// The archive's name beside the page.
pub const file_name = "game.tar";

/// Where the project sits inside the archive (the page mounts it at `/game`).
pub const game_prefix = launch_mod.default_project_dir;

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// The project folder (absolute or cwd-relative).
    project_dir: []const u8,
    /// The bytes of `zigame-launch.json` (`launch.render`): the archive's first entry.
    launch_json: []const u8,
    /// Where the archive is written; its folder must exist. Replaced if it is there.
    out_path: []const u8,
    /// Folders or files inside the project that are never archived: the build's own output
    /// (the web folder and its zip) when `--out` points inside the project somewhere other
    /// than `dist/`. A path that does not exist yet is simply never met.
    exclude: []const []const u8 = &.{},
    /// What stays behind for what it is. No default: a build that forgot it would leave
    /// out what `project.json` asks for.
    rule: carried_files.Rule,
    /// What the game gets that its project does not hold.
    added: []const Added = &.{},
};

/// A file of the engine's for the game: where it goes in the project, and its bytes.
pub const Added = struct { path: []const u8, bytes: []const u8 };

/// What `write` produced.
pub const Result = struct {
    /// Files in the archive, the launch file included.
    files: usize,
    /// Their bytes, headers and padding excluded.
    content_bytes: u64,
    /// The archive's size on disk.
    archive_bytes: u64,
};

pub const Error = error{
    /// A path is longer than the archive can carry (`archive.max_path_len`, with a `/` no
    /// more than `archive.max_name_len` bytes from its end). The log names the file.
    PathTooLong,
    /// The project is nested deeper than `bundle.max_depth` (or a folder loops).
    TooDeep,
};

/// One file to archive, collected before anything is written so the order — and so the
/// bytes — does not depend on the file system.
const Planned = struct {
    /// `game/<relative path>`, `/`-separated.
    path: []u8,
    size: u64,
    /// The engine's, not a file of the project.
    bytes: ?[]const u8 = null,

    fn lessThan(_: void, left: Planned, right: Planned) bool {
        return std.mem.lessThan(u8, left.path, right.path);
    }
};

/// Write `options.project_dir` as `game.tar` at `options.out_path`. A failure removes the
/// half-written archive.
pub fn write(options: Options) !Result {
    const allocator = options.allocator;
    const io = options.io;

    var planned: std.ArrayList(Planned) = .empty;
    defer {
        for (planned.items) |entry| allocator.free(entry.path);
        planned.deinit(allocator);
    }
    var project = try Dir.cwd().openDir(io, options.project_dir, .{ .iterate = true });
    defer project.close(io);
    // Compared as absolute paths: the walk builds them from the project's real path.
    const exclude_abs = try absolutePaths(allocator, io, options.exclude);
    defer {
        for (exclude_abs) |path| allocator.free(path);
        allocator.free(exclude_abs);
    }
    const project_abs = try Dir.cwd().realPathFileAlloc(io, options.project_dir, allocator);
    defer allocator.free(project_abs);

    var walk: Walk = .{ .allocator = allocator, .io = io, .planned = &planned, .exclude = exclude_abs, .rule = options.rule };
    try walk.appendPath(game_prefix);
    try walk.appendSource(project_abs);
    try walk.collect(project, 0);
    for (options.added) |file| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ game_prefix, file.path });
        errdefer allocator.free(path);
        try planned.append(allocator, .{ .path = path, .size = file.bytes.len, .bytes = file.bytes });
    }
    std.mem.sort(Planned, planned.items, {}, Planned.lessThan);

    var out_file = try Dir.cwd().createFile(io, options.out_path, .{});
    var finished = false;
    defer {
        out_file.close(io);
        if (!finished) Dir.cwd().deleteFile(io, options.out_path) catch {};
    }
    const buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(buffer);
    var out_writer = out_file.writer(io, buffer);
    var tar = archive.Writer{ .out = &out_writer.interface };

    try tar.writeBytes(launch_mod.file_name, options.launch_json, false);
    const read_buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(read_buffer);
    for (planned.items) |entry| {
        if (entry.bytes) |bytes| {
            try tar.writeBytes(entry.path, bytes, false);
            continue;
        }
        var file = try project.openFile(io, entry.path[game_prefix.len + 1 ..], .{});
        defer file.close(io);
        var reader = file.reader(io, read_buffer);
        try tar.writeStream(entry.path, entry.size, &reader.interface, false);
    }
    try tar.finish();
    try out_writer.end();
    finished = true;
    return .{
        .files = tar.files,
        .content_bytes = tar.content_bytes,
        .archive_bytes = out_writer.logicalPos(),
    };
}

/// The recursive collection: an archive path (`game/…`) and a source path (absolute, for the
/// exclusion) grown and shrunk together as it descends.
const Walk = struct {
    allocator: Allocator,
    io: std.Io,
    planned: *std.ArrayList(Planned),
    exclude: []const []const u8,
    rule: carried_files.Rule,
    archive_path: [archive.max_path_len + 1]u8 = undefined,
    archive_len: usize = 0,
    source_path: [Dir.max_path_bytes]u8 = undefined,
    source_len: usize = 0,

    fn appendPath(self: *Walk, part: []const u8) !void {
        const separator: usize = if (self.archive_len == 0) 0 else 1;
        // Past the archive's own limit the path cannot be carried.
        if (self.archive_len + separator + part.len > self.archive_path.len) return refuseLong(self.archive_path[0..self.archive_len], part);
        if (separator == 1) self.archive_path[self.archive_len] = '/';
        @memcpy(self.archive_path[self.archive_len + separator ..][0..part.len], part);
        self.archive_len += separator + part.len;
    }

    fn appendSource(self: *Walk, part: []const u8) !void {
        const separator: usize = if (self.source_len == 0) 0 else 1;
        if (self.source_len + separator + part.len > self.source_path.len) return error.NameTooLong;
        if (separator == 1) self.source_path[self.source_len] = std.fs.path.sep;
        @memcpy(self.source_path[self.source_len + separator ..][0..part.len], part);
        self.source_len += separator + part.len;
    }

    fn isExcluded(self: *const Walk) bool {
        for (self.exclude) |excluded| {
            if (pathEql(self.source_path[0..self.source_len], excluded)) return true;
        }
        return false;
    }

    fn collect(self: *Walk, dir: Dir, depth: usize) !void {
        const io = self.io;
        const folder = std.mem.trimStart(u8, self.archive_path[game_prefix.len..self.archive_len], "/");
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (self.rule.leaves(io, dir, folder, entry.name, entry.kind, depth) != null) continue;
            const archive_restore = self.archive_len;
            const source_restore = self.source_len;
            defer {
                self.archive_len = archive_restore;
                self.source_len = source_restore;
            }
            try self.appendPath(entry.name);
            try self.appendSource(entry.name);
            if (self.isExcluded()) continue;
            switch (entry.kind) {
                .directory => {
                    if (depth + 1 >= bundle.max_depth) return Error.TooDeep;
                    var child = try dir.openDir(io, entry.name, .{ .iterate = true });
                    defer child.close(io);
                    try self.collect(child, depth + 1);
                },
                .file => {
                    const path = self.archive_path[0..self.archive_len];
                    archive.checkPath(path) catch return refuseLong(path, "");
                    const stat = try dir.statFile(io, entry.name, .{});
                    const owned = try self.allocator.dupe(u8, path);
                    errdefer self.allocator.free(owned);
                    try self.planned.append(self.allocator, .{ .path = owned, .size = stat.size });
                },
                else => log.warn("{s}: skipped, not a regular file ({s})", .{ self.source_path[0..self.source_len], @tagName(entry.kind) }),
            }
        }
    }
};

/// `paths` made absolute: a path that exists is resolved (`realPathFileAlloc`), one that does
/// not yet — a zip the build writes after the archive — keeps its parent's resolution and its
/// own name. Caller frees each and the slice.
fn absolutePaths(allocator: Allocator, io: std.Io, paths: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, paths.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |path| allocator.free(path);
        allocator.free(out);
    }
    for (paths) |path| {
        out[made] = try absolute(allocator, io, path);
        made += 1;
    }
    return out;
}

fn absolute(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    // `realPathFileAlloc` answers `[:0]u8`: freed as a plain `[]u8` it is one byte short, so
    // it is copied into an ordinary slice here.
    if (Dir.cwd().realPathFileAlloc(io, path, allocator)) |real| {
        defer allocator.free(real);
        return allocator.dupe(u8, real);
    } else |_| {}
    const parent = std.fs.path.dirname(path) orelse return allocator.dupe(u8, path);
    const real_parent = Dir.cwd().realPathFileAlloc(io, parent, allocator) catch return allocator.dupe(u8, path);
    defer allocator.free(real_parent);
    return std.fs.path.join(allocator, &.{ real_parent, std.fs.path.basename(path) });
}

/// Say which path the archive cannot carry (`head` + `/` + `part`, or `head` alone).
fn refuseLong(head: []const u8, part: []const u8) Error {
    log.err("{s}{s}{s}: this path cannot go into game.tar; at most {d} bytes, with a `/` no more than {d} bytes from the end", .{
        head,
        if (part.len > 0) "/" else "",
        part,
        archive.max_path_len,
        archive.max_name_len,
    });
    return Error.PathTooLong;
}

fn pathEql(left: []const u8, right: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.ascii.eqlIgnoreCase(left, right);
    return std.mem.eql(u8, left, right);
}
