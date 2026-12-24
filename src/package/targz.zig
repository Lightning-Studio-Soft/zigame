//! **`.tar.gz`** — the Linux artefact of the rule, and the thing itch.io
//! and Steam actually hand out. A folder bundle becomes one file that unpacks
//! to the same folder:
//!
//! ```
//! <Name>-linux-x86_64.tar.gz
//!   <Name>/<Name>                 mode 0755 — the launcher
//!   <Name>/zigame-launch.json
//!   <Name>/game/**
//! ```
//!
//! The tar half is `archive.zig`, the same ustar writer `--single-file` uses:
//! sorted entries, zeroed `mtime`/`uid`/`gid`, only the executable bit carried,
//! so the same bundle always produces the same bytes. The gzip half is
//! `std.compress.flate.Compress` in `.gzip` container mode — **present in the
//! pinned Zig** (`lib/std/compress/flate/Compress.zig`, RFC 1952 header and
//! footer), so nothing is vendored for it. `Compression.none` writes a plain
//! `.tar` and is what a pin without a compressor would fall back to.
//!
//! One knob worth knowing: `Compress` allocates ~224 KB *inside the struct*, so
//! it is created on the heap here rather than on a stack frame.
const std = @import("std");
const archive = @import("archive.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const flate = std.compress.flate;
const log = @import("../util/log.zig").scoped(.build);
const folder_walk = @import("../util/folder_walk.zig");

/// Streaming buffer for the output file, each entry, and the deflate window.
/// The window must be at least `flate.max_window_len`.
const buffer_len = @max(64 * 1024, flate.max_window_len);

/// What ends up around the tar stream.
pub const Compression = enum {
    /// RFC 1952 gzip, i.e. a real `.tar.gz`.
    gzip,
    /// No container: a plain `.tar`.
    none,

    /// The extension the artefact should carry.
    pub fn extension(self: Compression) []const u8 {
        return switch (self) {
            .gzip => ".tar.gz",
            .none => ".tar",
        };
    }
};

pub const Options = struct {
    /// Directory every entry sits under inside the archive, so unpacking makes
    /// a folder instead of spraying files into the current directory. Empty
    /// puts the bundle's own entries at the root.
    prefix: []const u8 = "",
    /// A file at the root of `source_dir` that is always written mode 0755 —
    /// the launcher, whose executable bit a Windows file system cannot carry.
    executable_name: ?[]const u8 = null,
    /// A folder of the archive for the files at the root of `source_dir` that are not in `kept_at_root`.
    /// Empty leaves every file where it is.
    others_in: []const u8 = "",
    /// The files at the root of `source_dir` that stay at the root when `others_in` takes the rest.
    kept_at_root: []const []const u8 = &.{},
    compression: Compression = .gzip,
};

/// What `write` produced.
pub const Result = struct {
    files: usize,
    /// File content, headers and padding excluded.
    content_bytes: u64,
    /// The tar stream: headers, content, padding and the two end blocks.
    archive_bytes: u64,
    /// The artefact on disk (equal to `archive_bytes` when uncompressed).
    file_bytes: u64,
    compression: Compression,
};

pub const Error = error{
    /// A file inside the bundle has a path ustar cannot carry; the file is
    /// named in the log.
    PathTooLong,
};

/// Write every file under `source_dir` into `out_path` as a (optionally
/// gzipped) tar. Entries are sorted, so the same tree always produces the same
/// archive.
pub fn write(allocator: Allocator, io: std.Io, source_dir: []const u8, out_path: []const u8, options: Options) !Result {
    var planned = try plan(allocator, io, source_dir, options);
    defer {
        for (planned.items) |entry| entry.free(allocator);
        planned.deinit(allocator);
    }

    const out_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(out_buffer);
    var out_file = try Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_writer = out_file.writer(io, out_buffer);

    // The gzip layer, when there is one: the tar writer's sink becomes the
    // compressor's writer instead of the file's.
    var compressor: ?*flate.Compress = null;
    var window: []u8 = &.{};
    defer if (compressor) |handle| {
        allocator.destroy(handle);
        allocator.free(window);
    };
    if (options.compression == .gzip) {
        window = try allocator.alloc(u8, buffer_len);
        const handle = try allocator.create(flate.Compress);
        errdefer allocator.destroy(handle);
        handle.* = try flate.Compress.init(&out_writer.interface, window, .gzip, .default);
        compressor = handle;
    }
    const sink = if (compressor) |handle| &handle.writer else &out_writer.interface;

    var tar = archive.Writer{ .out = sink };
    var source = try Dir.cwd().openDir(io, source_dir, .{ .iterate = true });
    defer source.close(io);
    const entry_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(entry_buffer);
    for (planned.items) |entry| {
        var file = try source.openFile(io, entry.relative, .{});
        defer file.close(io);
        var reader = file.reader(io, entry_buffer);
        try tar.writeStream(entry.path, entry.size, &reader.interface, entry.executable);
    }
    try tar.finish();

    if (compressor) |handle| try handle.finish();
    try out_writer.end();

    const stat = try Dir.cwd().statFile(io, out_path, .{});
    return .{
        .files = tar.files,
        .content_bytes = tar.content_bytes,
        .archive_bytes = archiveBytes(planned.items),
        .file_bytes = stat.size,
        .compression = options.compression,
    };
}

/// One entry, collected before anything is written so the order — and therefore
/// the archive's bytes — does not depend on the file system.
const Planned = struct {
    /// Archive path, always `/`-separated and prefixed.
    path: []u8,
    /// The same file relative to `source_dir`, in the OS's own spelling — which
    /// is what re-opening it wants, since the archive path had any backslash
    /// separators rewritten.
    relative: []u8,
    size: u64,
    executable: bool,

    fn free(self: Planned, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.relative);
    }

    fn lessThan(_: void, left: Planned, right: Planned) bool {
        return std.mem.lessThan(u8, left.path, right.path);
    }
};

fn plan(allocator: Allocator, io: std.Io, source_dir: []const u8, options: Options) !std.ArrayList(Planned) {
    var planned: std.ArrayList(Planned) = .empty;
    errdefer {
        for (planned.items) |entry| entry.free(allocator);
        planned.deinit(allocator);
    }

    var source = try Dir.cwd().openDir(io, source_dir, .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try entry.dir.statFile(io, entry.basename, .{});
        const relative = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(relative);
        const folder = if (movesFromRoot(entry.path, options)) options.others_in else "";
        const path = try std.fs.path.join(allocator, &.{ options.prefix, folder, entry.path });
        errdefer allocator.free(path);
        for (path) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        // The archive's own limit, reported here where the file has a name.
        archive.checkPath(path) catch |err| {
            log.err("{s}: this path cannot go into a tar ({s}); at most {d} bytes, with a `/` no more than {d} bytes from the end", .{
                path,
                @errorName(err),
                archive.max_path_len,
                archive.max_name_len,
            });
            return Error.PathTooLong;
        };
        try planned.append(allocator, .{
            .path = path,
            .relative = relative,
            .size = stat.size,
            .executable = isExecutable(stat.permissions) or isNamedExecutable(relative, options),
        });
    }
    std.mem.sort(Planned, planned.items, {}, Planned.lessThan);
    return planned;
}

/// True for a file at the root of `source_dir` that goes into `others_in`.
fn movesFromRoot(relative: []const u8, options: Options) bool {
    if (options.others_in.len == 0 or std.fs.path.dirname(relative) != null) return false;
    for (options.kept_at_root) |kept| {
        if (std.mem.eql(u8, relative, kept)) return false;
    }
    return true;
}

/// The launcher, named because a Windows file system has no bit to carry.
fn isNamedExecutable(relative: []const u8, options: Options) bool {
    const named = options.executable_name orelse return false;
    return std.mem.eql(u8, relative, named);
}

fn isExecutable(permissions: std.Io.File.Permissions) bool {
    return if (comptime std.Io.File.Permissions.has_executable_bit)
        permissions.toMode() & 0o111 != 0
    else
        false;
}

/// The size of the tar stream the entries make: a header block each, the
/// content padded to a block, and the two zero blocks that end an archive.
fn archiveBytes(entries: []const Planned) u64 {
    var total: u64 = archive.block_size * 2;
    for (entries) |entry| {
        total += archive.block_size;
        total += std.mem.alignForward(u64, entry.size, archive.block_size);
    }
    return total;
}
