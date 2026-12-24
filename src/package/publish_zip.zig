//! **A `.zip` of a folder bundle, for a share**: the file a
//! person drops into a chat or an email, which every desktop opens without
//! installing anything. The folder bundle goes in under one `<Name>/` folder,
//! so unzipping never sprays files into the Downloads folder:
//!
//! ```
//! <Name>-<version>-<target>.zip
//!   <Name>/<Name>.exe          mode 0755 in the Unix attributes
//!   <Name>/zigame-launch.json
//!   <Name>/game/**
//! ```
//!
//! PKWARE's format (APPNOTE 6.3), the classic subset every unzipper reads: one
//! local header + data per file, a central directory, the end record. Entries
//! are **deflated** (`std.compress.flate`, raw container) or **stored**;
//! sorted by path, every timestamp 1980-01-01 00:00 and names flagged UTF-8,
//! so the same bundle always zips to the same bytes. The launcher carries mode
//! 0755 (the Unix "made by" attributes), set BY NAME because a Windows file
//! system has no executable bit to copy — the same rule `targz.zig` follows.
//!
//! No zip64: a file or an archive past 4 GiB is refused (`TooLarge`). The local
//! header is written first with zero sizes and patched once the entry's data
//! (and so its CRC-32 and compressed size) is known, then the writer goes back
//! to the end — `File.Writer.end` truncates at the current position.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;
const log = @import("../util/log.zig").scoped(.build);
const folder_walk = @import("../util/folder_walk.zig");

/// How the entries' data is stored.
pub const Level = enum {
    /// Deflate at the fastest level: a Debug build of the engine inflates the
    /// launcher in seconds, and the next level buys a few percent.
    deflate,
    /// As is: no compression.
    store,
};

pub const Options = struct {
    /// Folder every entry sits under (`<Name>`); empty puts them at the root.
    prefix: []const u8 = "",
    /// A file at the root of the source folder always marked executable.
    executable_name: ?[]const u8 = null,
    level: Level = .deflate,
};

pub const Result = struct {
    files: usize,
    /// Every file's own bytes, before compression.
    content_bytes: u64,
    /// The `.zip` on disk.
    file_bytes: u64,
};

pub const Error = error{
    /// A file or the archive is past what a classic (non-zip64) zip can say.
    TooLarge,
    /// A path is longer than a zip name may be (65535 bytes).
    PathTooLong,
};

const local_signature = [4]u8{ 'P', 'K', 3, 4 };
const central_signature = [4]u8{ 'P', 'K', 1, 2 };
const end_signature = [4]u8{ 'P', 'K', 5, 6 };
/// 2.0: deflate and folders.
const version_needed: u16 = 20;
/// Unix (3) in the high byte, so the external attributes carry a mode.
const version_made_by: u16 = (3 << 8) | 30;
/// Bit 11: the names are UTF-8.
const flags_utf8: u16 = 1 << 11;
/// 1980-01-01 00:00, the zero of DOS time.
const dos_date: u16 = (0 << 9) | (1 << 5) | 1;
const dos_time: u16 = 0;
const local_header_len = 30;
const central_header_len = 46;
const end_record_len = 22;

const buffer_len = @max(64 * 1024, flate.max_window_len);

/// One file, planned before anything is written so the order does not depend
/// on the file system.
const Planned = struct {
    /// Archive path, `/`-separated, prefixed.
    path: []u8,
    /// The same file relative to the source, in the OS's spelling.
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

/// What the central directory needs to know about one written entry.
const Written = struct {
    crc: u32,
    compressed: u32,
    size: u32,
    offset: u32,
    method: u16,
    executable: bool,
};

/// Zip every file under `source_dir` into `out_path`.
pub fn write(allocator: Allocator, io: std.Io, source_dir: []const u8, out_path: []const u8, options: Options) !Result {
    var planned = try plan(allocator, io, source_dir, options);
    defer {
        for (planned.items) |entry| entry.free(allocator);
        planned.deinit(allocator);
    }
    if (planned.items.len >= std.math.maxInt(u16)) return Error.TooLarge;

    const out_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(out_buffer);
    var out_file = try Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out = out_file.writer(io, out_buffer);

    const window = try allocator.alloc(u8, buffer_len);
    defer allocator.free(window);
    const entry_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(entry_buffer);
    // ~224 KB inside the struct: on the heap, like `targz.zig` does.
    const compressor = try allocator.create(flate.Compress);
    defer allocator.destroy(compressor);

    const written = try allocator.alloc(Written, planned.items.len);
    defer allocator.free(written);

    var source = try Dir.cwd().openDir(io, source_dir, .{ .iterate = true });
    defer source.close(io);

    var content: u64 = 0;
    for (planned.items, written) |entry, *record| {
        const offset = out.logicalPos();
        if (offset > std.math.maxInt(u32)) return Error.TooLarge;
        if (entry.size > std.math.maxInt(u32)) return Error.TooLarge;
        const method: u16 = if (options.level == .deflate and entry.size > 0) 8 else 0;
        try writeLocalHeader(&out.interface, entry.path, method, 0, 0, 0);
        const data_start = out.logicalPos();

        var file = try source.openFile(io, entry.relative, .{});
        defer file.close(io);
        var reader = file.reader(io, entry_buffer);
        var crc = Crc32.init();
        var read_bytes: u64 = 0;
        if (method == 8) {
            compressor.* = try flate.Compress.init(&out.interface, window, .raw, .fastest);
            try pump(&reader.interface, &compressor.writer, &crc, &read_bytes);
            try compressor.finish();
        } else {
            try pump(&reader.interface, &out.interface, &crc, &read_bytes);
        }
        if (read_bytes != entry.size) return error.FileChangedWhileZipping;
        const end = out.logicalPos();
        const compressed = end - data_start;
        if (compressed > std.math.maxInt(u32)) return Error.TooLarge;
        record.* = .{
            .crc = crc.final(),
            .compressed = @intCast(compressed),
            .size = @intCast(entry.size),
            .offset = @intCast(offset),
            .method = method,
            .executable = entry.executable,
        };
        // Back to the header with the numbers, then back to the end.
        try out.seekTo(offset);
        try writeLocalHeader(&out.interface, entry.path, method, record.crc, record.compressed, record.size);
        try out.seekTo(end);
        content += entry.size;
    }

    const directory_start = out.logicalPos();
    for (planned.items, written) |entry, record| try writeCentralHeader(&out.interface, entry.path, record);
    const directory_end = out.logicalPos();
    if (directory_end > std.math.maxInt(u32)) return Error.TooLarge;
    var end_record: [end_record_len]u8 = undefined;
    @memcpy(end_record[0..4], &end_signature);
    std.mem.writeInt(u16, end_record[4..6], 0, .little);
    std.mem.writeInt(u16, end_record[6..8], 0, .little);
    std.mem.writeInt(u16, end_record[8..10], @intCast(planned.items.len), .little);
    std.mem.writeInt(u16, end_record[10..12], @intCast(planned.items.len), .little);
    std.mem.writeInt(u32, end_record[12..16], @intCast(directory_end - directory_start), .little);
    std.mem.writeInt(u32, end_record[16..20], @intCast(directory_start), .little);
    std.mem.writeInt(u16, end_record[20..22], 0, .little);
    try out.interface.writeAll(&end_record);
    try out.end();

    const stat = try Dir.cwd().statFile(io, out_path, .{});
    return .{ .files = planned.items.len, .content_bytes = content, .file_bytes = stat.size };
}

/// Copy everything `reader` has into `writer`, CRC-ing it on the way.
fn pump(reader: *std.Io.Reader, writer: *std.Io.Writer, crc: *Crc32, total: *u64) !void {
    while (true) {
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        crc.update(chunk);
        try writer.writeAll(chunk);
        total.* += chunk.len;
        reader.toss(chunk.len);
    }
}

fn writeLocalHeader(writer: *std.Io.Writer, path: []const u8, method: u16, crc: u32, compressed: u32, size: u32) !void {
    var header: [local_header_len]u8 = undefined;
    @memcpy(header[0..4], &local_signature);
    std.mem.writeInt(u16, header[4..6], version_needed, .little);
    std.mem.writeInt(u16, header[6..8], flags_utf8, .little);
    std.mem.writeInt(u16, header[8..10], method, .little);
    std.mem.writeInt(u16, header[10..12], dos_time, .little);
    std.mem.writeInt(u16, header[12..14], dos_date, .little);
    std.mem.writeInt(u32, header[14..18], crc, .little);
    std.mem.writeInt(u32, header[18..22], compressed, .little);
    std.mem.writeInt(u32, header[22..26], size, .little);
    std.mem.writeInt(u16, header[26..28], @intCast(path.len), .little);
    std.mem.writeInt(u16, header[28..30], 0, .little);
    try writer.writeAll(&header);
    try writer.writeAll(path);
}

fn writeCentralHeader(writer: *std.Io.Writer, path: []const u8, record: Written) !void {
    var header: [central_header_len]u8 = undefined;
    @memcpy(header[0..4], &central_signature);
    std.mem.writeInt(u16, header[4..6], version_made_by, .little);
    std.mem.writeInt(u16, header[6..8], version_needed, .little);
    std.mem.writeInt(u16, header[8..10], flags_utf8, .little);
    std.mem.writeInt(u16, header[10..12], record.method, .little);
    std.mem.writeInt(u16, header[12..14], dos_time, .little);
    std.mem.writeInt(u16, header[14..16], dos_date, .little);
    std.mem.writeInt(u32, header[16..20], record.crc, .little);
    std.mem.writeInt(u32, header[20..24], record.compressed, .little);
    std.mem.writeInt(u32, header[24..28], record.size, .little);
    std.mem.writeInt(u16, header[28..30], @intCast(path.len), .little);
    std.mem.writeInt(u16, header[30..32], 0, .little);
    std.mem.writeInt(u16, header[32..34], 0, .little);
    std.mem.writeInt(u16, header[34..36], 0, .little);
    std.mem.writeInt(u16, header[36..38], 0, .little);
    const mode: u32 = if (record.executable) 0o100755 else 0o100644;
    std.mem.writeInt(u32, header[38..42], mode << 16, .little);
    std.mem.writeInt(u32, header[42..46], record.offset, .little);
    try writer.writeAll(&header);
    try writer.writeAll(path);
}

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
        const path = if (options.prefix.len > 0)
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ options.prefix, entry.path })
        else
            try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path);
        for (path) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        if (path.len > std.math.maxInt(u16)) {
            log.err("{s}: too long a path for a zip", .{path});
            return Error.PathTooLong;
        }
        const named = if (options.executable_name) |name| std.mem.eql(u8, relative, name) else false;
        try planned.append(allocator, .{
            .path = path,
            .relative = relative,
            .size = stat.size,
            .executable = named or isExecutable(stat.permissions),
        });
    }
    std.mem.sort(Planned, planned.items, {}, Planned.lessThan);
    return planned;
}

fn isExecutable(permissions: std.Io.File.Permissions) bool {
    return if (comptime std.Io.File.Permissions.has_executable_bit)
        permissions.toMode() & 0o111 != 0
    else
        false;
}
