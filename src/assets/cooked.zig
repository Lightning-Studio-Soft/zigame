//! **What the engine made of a project's files, kept** (docs/ASSETS.md →
//! "Kept between runs"): detail levels and compressed textures take time to
//! make, so each is written once to `.zigame/cooked/` and read from there.
//!
//! - A file is named after a hash of what it was made FROM (and the maker's
//!   version), so it is never out of date: another model is another name. The
//!   project's own files are never touched, and the folder may go at any time.
//! - It may come from a stranger like any project file: the length, a checksum
//!   and, by whoever reads it, every number inside are checked. A file that
//!   does not fit is made again.
//! - Nothing here fails a load: a folder that cannot be written keeps nothing.
//! - A file somebody uses is kept, however many there are (`Rules`): each is
//!   marked with the day it was last read.
//!
//! Core tier: no GPU.
const std = @import("std");
const decode = @import("decode.zig");
const span = @import("../util/span.zig");
const log = @import("../util/log.zig").scoped(.assets);
const is_windows = @import("builtin").os.tag == .windows;

const Allocator = std.mem.Allocator;

/// Under the project's root. Git-ignored with the rest of `.zigame/`.
pub const folder = ".zigame/cooked";

/// The most a cooked file may hold.
const max_bytes = 512 * 1024 * 1024;

const day = 24 * std.time.ns_per_hour;

/// What the folder may hold.
pub const Rules = struct {
    /// Under this nothing goes.
    room: u64 = 2 << 30,
    /// Over it, what was not read for this long goes, oldest first. Counted
    /// back from the last day before today the project was used, so one opened
    /// after half a year still finds everything.
    unused: i96 = 30 * day,
    /// Over this even what was read goes, oldest first.
    most: u64 = 32 << 30,
};

const magic = "zgck";
const header_size = 16;

/// The name of one made thing.
pub const Key = [32]u8;

/// The key in `name`, which was read from a file, or null when it is none: a
/// file may come from a stranger, and a name with a path in it would lead out
/// of the folder.
pub fn keyOf(name: [32]u8) ?Key {
    for (name) |digit| switch (digit) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return name;
}

/// A key from everything the thing is made of. `kind` says what and which
/// version of its maker ("levels 1").
pub const KeyMaker = struct {
    low: std.hash.Wyhash,
    high: std.hash.Wyhash,

    pub fn init(kind: []const u8) KeyMaker {
        var self = KeyMaker{ .low = .init(0x7a67), .high = .init(0x636b) };
        self.add(kind);
        return self;
    }

    /// The length goes in too: two parts never read as one other.
    pub fn add(self: *KeyMaker, bytes: []const u8) void {
        const length: u64 = bytes.len;
        for ([_]*std.hash.Wyhash{ &self.low, &self.high }) |hash| {
            hash.update(std.mem.asBytes(&length));
            hash.update(bytes);
        }
    }

    pub fn key(self: *KeyMaker) Key {
        const sum = [2]u64{ self.low.final(), self.high.final() };
        return std.fmt.bytesToHex(std.mem.asBytes(&sum)[0..16].*, .lower);
    }
};

/// Where one load keeps what it makes.
pub const Store = struct {
    source: decode.Source,
    /// The project's root, absolute, with its separator at the end.
    root: []const u8,

    /// The store of the project `absolute` is in, when `key` is its path in
    /// that project; null for any other file.
    pub fn of(source: decode.Source, key: []const u8, absolute: []const u8) ?Store {
        return .{ .source = source, .root = rootOf(key, absolute, is_windows) orelse return null };
    }

    /// `absolute` without `key` at its end, or null when it isn't there. A key
    /// has `/` on every system, and a path on Windows has either separator.
    pub fn rootOf(key: []const u8, absolute: []const u8, windows: bool) ?[]const u8 {
        if (key.len == 0 or absolute.len <= key.len) return null;
        const root = absolute[0 .. absolute.len - key.len];
        for (key, absolute[root.len..]) |wanted, found| {
            if (wanted != found and !(windows and wanted == '/' and found == '\\')) return null;
        }
        const last = root[root.len - 1];
        return if (last == '/' or (windows and last == '\\')) root else null;
    }

    fn pathOf(root: []const u8, allocator: Allocator, key: Key) error{OutOfMemory}![]u8 {
        return std.mem.concat(allocator, u8, &.{ root, folder, "/", &key });
    }

    /// What was kept under `key`, or null. Caller frees with `allocator`.
    pub fn read(self: Store, allocator: Allocator, key: Key) ?[]u8 {
        const path = pathOf(self.root, allocator, key) catch return null;
        defer allocator.free(path);
        const bytes = self.source.reader.read(self.source.io, allocator, path, max_bytes) catch return null;
        defer allocator.free(bytes);
        const body = unwrap(bytes) orelse return null;
        self.used(path);
        self.carry(allocator, key, &.{bytes});
        return allocator.dupe(u8, body) catch null;
    }

    /// Keep `body` under `key`.
    pub fn keep(self: Store, allocator: Allocator, key: Key, body: []const u8) void {
        var header: [header_size]u8 = @splat(0);
        header[0..4].* = magic.*;
        std.mem.writeInt(u64, header[8..16], std.hash.Wyhash.hash(0, body), .little);
        _ = self.keepParts(allocator, key, &.{ &header, body });
    }

    /// Keep a file of `parts`, one after the other, as they are: its reader
    /// asks for a part of it at a time (`readAt`) and checks each itself.
    /// False when it could not be written.
    pub fn keepParts(self: Store, allocator: Allocator, key: Key, parts: []const []const u8) bool {
        var total: usize = 0;
        for (parts) |part| total += part.len;
        if (total > max_bytes or self.source.prepare.read_only) return false;
        write(self.source.io, self.root, allocator, key, parts) catch return false;
        self.carry(allocator, key, parts);
        return true;
    }

    /// Part of what `keepParts` kept under `key`: `buffer` from `offset` on.
    /// Says how much of it there was; null without such a file.
    pub fn readAt(self: Store, allocator: Allocator, key: Key, buffer: []u8, offset: u64) ?usize {
        const path = pathOf(self.root, allocator, key) catch return null;
        defer allocator.free(path);
        const length = self.source.reader.range(self.source.io, allocator, path, buffer, offset, max_bytes) catch return null;
        if (offset == 0) self.used(path);
        return length;
    }

    /// Where the file under `key` is. Caller frees with `allocator`.
    pub fn pathFor(self: Store, allocator: Allocator, key: Key) ?[]u8 {
        return pathOf(self.root, allocator, key) catch null;
    }

    /// Put what is kept under `key` into the game `Source.carry` packages too.
    pub fn carryWhole(self: Store, allocator: Allocator, key: Key) void {
        if (self.source.carry == null) return;
        const path = pathOf(self.root, allocator, key) catch return;
        defer allocator.free(path);
        const bytes = self.source.reader.read(self.source.io, allocator, path, max_bytes) catch return;
        defer allocator.free(bytes);
        self.carry(allocator, key, &.{bytes});
    }

    /// For the game `Source.carry` packages too.
    fn carry(self: Store, allocator: Allocator, key: Key, parts: []const []const u8) void {
        const game = self.source.carry orelse return;
        write(self.source.io, game, allocator, key, parts) catch |err| log.warn("{s}: not packaged ({t})", .{ &key, err });
    }

    /// Mark a file as read today, once a day.
    fn used(self: Store, path: []const u8) void {
        if (self.source.prepare.read_only) return;
        const io = self.source.io;
        const cwd = std.Io.Dir.cwd();
        const now = std.Io.Timestamp.now(io, .real);
        const stat = cwd.statFile(io, path, .{}) catch return;
        if (now.nanoseconds - stat.mtime.nanoseconds < day) return;
        const file = cwd.openFile(io, path, .{ .mode = .read_write }) catch return;
        defer file.close(io);
        file.setTimestamps(io, .{ .modify_timestamp = .{ .new = now } }) catch {};
    }

    fn write(io: std.Io, root: []const u8, allocator: Allocator, key: Key, parts: []const []const u8) !void {
        const path = try pathOf(root, allocator, key);
        defer allocator.free(path);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        // Two threads can make the same thing: each writes its own file, and
        // whichever is renamed last is as good as the other.
        const temp = try std.fmt.allocPrint(allocator, "{s}.{x}.tmp", .{ path, @intFromPtr(path.ptr) });
        defer allocator.free(temp);
        errdefer cwd.deleteFile(io, temp) catch {};
        {
            const file = try cwd.createFile(io, temp, .{});
            defer file.close(io);
            var at: u64 = 0;
            for (parts) |part| {
                try file.writePositionalAll(io, part, at);
                at += part.len;
            }
        }
        try cwd.rename(temp, cwd, path, io);
        if (writes.fetchAdd(1, .monotonic) % 32 == 0) trim(allocator, io, std.fs.path.dirname(path).?, .{});
    }
};

var writes: std.atomic.Value(u32) = .init(0);

fn unwrap(bytes: []const u8) ?[]const u8 {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], magic)) return null;
    const body = bytes[header_size..];
    if (std.mem.readInt(u64, bytes[8..16], .little) != std.hash.Wyhash.hash(0, body)) return null;
    return body;
}

/// Throw away what is kept under `key` in the project at `root` (no separator
/// at its end). False when it is still there.
pub fn remove(allocator: Allocator, io: std.Io, root: []const u8, key: Key) bool {
    const path = std.mem.concat(allocator, u8, &.{ root, "/", folder, "/", &key }) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| return err == error.FileNotFound;
    return true;
}

/// Hold the folder at `path` to `rules`, down to three quarters of what they
/// allow so the next file does not ask again.
pub fn trim(allocator: Allocator, io: std.Io, path: []const u8, rules: Rules) void {
    const File = struct { name: []const u8, size: u64, written: i96 };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var files: std.ArrayList(File) = .empty;
    var total: u64 = 0;
    var entries = dir.iterate();
    while (entries.next(io) catch return) |entry| {
        if (entry.kind != .file) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        total += stat.size;
        files.append(arena.allocator(), .{
            .name = arena.allocator().dupe(u8, entry.name) catch return,
            .size = stat.size,
            .written = stat.mtime.nanoseconds,
        }) catch return;
    }
    if (total <= rules.room) return;
    std.mem.sort(File, files.items, {}, struct {
        fn older(_: void, left: File, right: File) bool {
            return left.written < right.written;
        }
    }.older);
    // The last day before today anything was used.
    const today = std.Io.Timestamp.now(io, .real).nanoseconds - day;
    var last: i96 = today;
    for (files.items) |file| if (file.written < today) {
        last = file.written;
    };
    const over = total > rules.most;
    for (files.items) |file| {
        const old = file.written < last - rules.unused;
        const allowed = if (old) rules.room else if (over) rules.most else return;
        if (total <= allowed / 4 * 3) return;
        dir.deleteFile(io, file.name) catch continue;
        total -= file.size;
    }
}

/// Reads numbers and lists out of a cooked body; null when they are not there.
pub const Walk = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn number(self: *Walk, comptime T: type) ?T {
        const list = self.slice(@sizeOf(T)) orelse return null;
        return std.mem.bytesToValue(T, list[0..@sizeOf(T)]);
    }

    pub fn slice(self: *Walk, length: usize) ?[]const u8 {
        if (!span.fits(usize, self.at, length, self.bytes.len)) return null;
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }

    pub fn done(self: *const Walk) bool {
        return self.at == self.bytes.len;
    }
};

comptime {
    // Numbers are kept as they lie in memory.
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

test {
    _ = @import("cooked_tests.zig");
}
