//! **A ZIP archive read from memory, as a stranger's file** (docs/ASSETS.md →
//! "Importing a kit"): the kit a person downloaded, or the one `fetch_asset`
//! just fetched. Every name, size and offset in it is the archive's claim, so
//! each is checked before it is used:
//!
//! - **Names stay inside.** A name is `/`-separated (a `\` is read as one), and
//!   one that is absolute, names a drive or a scheme (`:`), climbs out with
//!   `..`, holds a `.` segment, an empty segment, a control byte, a segment
//!   ending in a dot or a space (Windows drops them, so `.. ` is the parent),
//!   or is not UTF-8 refuses the WHOLE archive with the entry named — the same
//!   rule `gltf.externalPath` holds a model's URIs to. Two entries with one
//!   name refuse it too: which one wins would depend on the unzipper.
//! - **Sizes are bounded and true.** At most `Limits.max_entries` entries, the
//!   declared sizes adding up to at most `max_total_bytes`, one entry at most
//!   `max_entry_bytes`; an entry inflates into exactly the size it declared
//!   (one byte more, or less, is a corrupt archive — a zip bomb lies here) and
//!   must match its CRC-32.
//! - **Offsets are checked as "does it fit in what is left"** (`util/span.zig`),
//!   never as a sum that wraps at wasm32's 32-bit `usize`.
//!
//! The classic subset: stored and deflated entries; no ZIP64, no encryption,
//! no multi-disk archive (each answers `Unsupported` with a sentence).
//! Directory entries (a name ending in `/`) carry no file and are skipped.
//!
//! Core layer: pure `std`, from memory — so the fuzz harness reads it exactly
//! as an import does (`src/fuzz/targets/zip.zig`).
const std = @import("std");
const span = @import("../util/span.zig");
const gltf = @import("gltf.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// What an archive may claim before it is refused.
pub const Limits = struct {
    /// Entries in the central directory (directories included).
    max_entries: u32 = 20_000,
    /// The most one entry may inflate to: the importer's own per-file limit.
    max_entry_bytes: u64 = gltf.max_file_bytes,
    /// The most every entry together may inflate to.
    max_total_bytes: u64 = 2 * 1024 * 1024 * 1024,
};

pub const Error = error{
    /// No end-of-central-directory record: not a ZIP at all.
    NotZip,
    /// A ZIP feature this reader does not take (ZIP64, encryption, several
    /// disks, a compression method other than store and deflate).
    Unsupported,
    /// A header, an offset, a size or a CRC that does not add up.
    Corrupt,
    /// An entry's name could leave the folder it is unpacked into, or names
    /// the same file as another (`Diag` names it).
    RefusedName,
    /// More entries, or more bytes, than `Limits` allows.
    TooLarge,
    OutOfMemory,
};

/// Why an archive was refused, in words.
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    length: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// How an entry's bytes are stored.
pub const Method = enum { store, deflate, unsupported };

/// One file in the archive.
pub const Entry = struct {
    /// `/`-separated, inside the archive, never ending in `/` (owned by the
    /// archive).
    name: []const u8,
    method: Method,
    /// The entry is encrypted: listed, never read.
    encrypted: bool,
    crc32: u32,
    compressed_size: u64,
    uncompressed_size: u64,
    /// Where the stored bytes start in the archive (checked to fit).
    data_offset: usize,
};

const end_signature: u32 = 0x06054b50;
const central_signature: u32 = 0x02014b50;
const local_signature: u32 = 0x04034b50;
const end_record_len: usize = 22;
const central_header_len: usize = 46;
const local_header_len: usize = 30;
/// The end record's comment is at most this long, so the record is in the
/// archive's last 22 + 65 535 bytes.
const max_comment_len: usize = 0xffff;

/// An archive held in memory and listed. `bytes` is borrowed and must outlive
/// it; everything else it owns.
pub const Archive = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    entries: []Entry,

    /// List `bytes`: find the end record, walk the central directory, check
    /// every entry's name, sizes and local header. Nothing is inflated yet.
    pub fn open(allocator: Allocator, bytes: []const u8, limits: Limits, diag: *Diag) Error!Archive {
        var archive = Archive{ .arena = .init(allocator), .bytes = bytes, .entries = &.{} };
        errdefer archive.arena.deinit();
        const arena = archive.arena.allocator();

        const end_at = findEndRecord(bytes) orelse {
            diag.set("not a ZIP archive (no end record)", .{});
            return error.NotZip;
        };
        const end = bytes[end_at..][0..end_record_len];
        const disk = readU16(end, 4);
        const directory_disk = readU16(end, 6);
        const disk_entries = readU16(end, 8);
        const total_entries = readU16(end, 10);
        const directory_size = readU32(end, 12);
        const directory_offset = readU32(end, 16);
        if (total_entries == 0xffff or directory_size == 0xffffffff or directory_offset == 0xffffffff) {
            diag.set("a ZIP64 archive (over 4 GiB or 65 535 entries) is not read", .{});
            return error.Unsupported;
        }
        if (disk != 0 or directory_disk != 0 or disk_entries != total_entries) {
            diag.set("an archive split over several disks is not read", .{});
            return error.Unsupported;
        }
        if (total_entries > limits.max_entries) {
            diag.set("{d} entries; at most {d} are read", .{ total_entries, limits.max_entries });
            return error.TooLarge;
        }
        if (!span.fits(usize, directory_offset, directory_size, end_at)) {
            diag.set("the central directory runs past the end record", .{});
            return error.Corrupt;
        }
        const directory = bytes[directory_offset..][0..directory_size];

        var entries: std.ArrayList(Entry) = .empty;
        try entries.ensureTotalCapacity(arena, total_entries);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var total: u64 = 0;
        var at: usize = 0;
        var index: usize = 0;
        while (index < total_entries) : (index += 1) {
            if (!span.fits(usize, at, central_header_len, directory.len) or readU32(directory, at) != central_signature) {
                diag.set("central directory entry {d} is not where the directory says", .{index});
                return error.Corrupt;
            }
            const header = directory[at..][0..central_header_len];
            const flags = readU16(header, 8);
            const method_code = readU16(header, 10);
            const crc = readU32(header, 16);
            const compressed_size = readU32(header, 20);
            const uncompressed_size = readU32(header, 24);
            const name_len = readU16(header, 28);
            const extra_len = readU16(header, 30);
            const comment_len = readU16(header, 32);
            const start_disk = readU16(header, 34);
            const local_offset = readU32(header, 42);
            const variable_len = @as(usize, name_len) + extra_len + comment_len;
            if (!span.fits(usize, at + central_header_len, variable_len, directory.len)) {
                diag.set("central directory entry {d} runs past the directory", .{index});
                return error.Corrupt;
            }
            const raw_name = directory[at + central_header_len ..][0..name_len];
            at += central_header_len + variable_len;
            if (start_disk != 0) {
                diag.set("an archive split over several disks is not read", .{});
                return error.Unsupported;
            }
            if (compressed_size == 0xffffffff or uncompressed_size == 0xffffffff or local_offset == 0xffffffff) {
                diag.set("a ZIP64 entry is not read", .{});
                return error.Unsupported;
            }

            // A directory entry carries no file.
            if (raw_name.len > 0 and (raw_name[raw_name.len - 1] == '/' or raw_name[raw_name.len - 1] == '\\')) {
                if (uncompressed_size != 0) {
                    diag.set("directory entry {d} claims {d} bytes", .{ index, uncompressed_size });
                    return error.Corrupt;
                }
                continue;
            }
            const name = try arena.dupe(u8, raw_name);
            std.mem.replaceScalar(u8, name, '\\', '/');
            if (refusedName(name)) |why| {
                diag.set("entry \"{f}\" {s}", .{ std.zig.fmtString(raw_name[0..@min(raw_name.len, 96)]), why });
                return error.RefusedName;
            }
            const seen = try names.getOrPut(arena, name);
            if (seen.found_existing) {
                diag.set("two entries are named \"{s}\"", .{name[0..@min(name.len, 96)]});
                return error.RefusedName;
            }

            total += uncompressed_size;
            if (total > limits.max_total_bytes) {
                diag.set("the entries inflate to more than {d} MB", .{limits.max_total_bytes >> 20});
                return error.TooLarge;
            }

            if (!span.fits(usize, local_offset, local_header_len, directory_offset) or readU32(bytes, local_offset) != local_signature) {
                diag.set("entry \"{s}\" has no local header where the directory says", .{name});
                return error.Corrupt;
            }
            const local = bytes[local_offset..][0..local_header_len];
            const local_variable = @as(usize, readU16(local, 26)) + readU16(local, 28);
            if (!span.fits(usize, local_offset + local_header_len, local_variable, directory_offset)) {
                diag.set("entry \"{s}\"'s local header runs past the data", .{name});
                return error.Corrupt;
            }
            const data_offset = local_offset + local_header_len + local_variable;
            if (!span.fits(usize, data_offset, compressed_size, directory_offset)) {
                diag.set("entry \"{s}\"'s data runs past the archive", .{name});
                return error.Corrupt;
            }
            const method: Method = switch (method_code) {
                0 => .store,
                8 => .deflate,
                else => .unsupported,
            };
            if (method == .store and compressed_size != uncompressed_size) {
                diag.set("stored entry \"{s}\" claims {d} bytes in {d}", .{ name, uncompressed_size, compressed_size });
                return error.Corrupt;
            }
            entries.appendAssumeCapacity(.{
                .name = name,
                .method = method,
                .encrypted = flags & 1 != 0,
                .crc32 = crc,
                .compressed_size = compressed_size,
                .uncompressed_size = uncompressed_size,
                .data_offset = data_offset,
            });
        }
        archive.entries = entries.items;
        return archive;
    }

    pub fn deinit(self: *Archive) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The entry named exactly `name`, or null.
    pub fn find(self: *const Archive, name: []const u8) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) return index;
        }
        return null;
    }

    /// Inflate entry `index` into a new buffer of exactly its size, checked
    /// against its CRC-32. Caller frees.
    pub fn read(self: *const Archive, allocator: Allocator, index: usize, limits: Limits) Error![]u8 {
        const entry = self.entries[index];
        if (entry.encrypted or entry.method == .unsupported) return error.Unsupported;
        if (entry.uncompressed_size > limits.max_entry_bytes) return error.TooLarge;
        const size: usize = @intCast(entry.uncompressed_size);
        const compressed = self.bytes[entry.data_offset..][0..@intCast(entry.compressed_size)];
        const out = try allocator.alloc(u8, size);
        errdefer allocator.free(out);
        switch (entry.method) {
            .store => @memcpy(out, compressed),
            .deflate => try inflate(allocator, compressed, out),
            .unsupported => unreachable,
        }
        if (std.hash.Crc32.hash(out) != entry.crc32) return error.Corrupt;
        return out;
    }
};

/// Inflate a raw deflate stream into exactly `out.len` bytes: fewer, or one
/// more, is a corrupt entry.
fn inflate(allocator: Allocator, compressed: []const u8, out: []u8) Error!void {
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var input = std.Io.Reader.fixed(compressed);
    var decompress: flate.Decompress = .init(&input, .raw, window);
    decompress.reader.readSliceAll(out) catch return error.Corrupt;
    // The stream must end exactly here: a byte more is a size that lied.
    _ = decompress.reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        error.ReadFailed => return error.Corrupt,
    };
    return error.Corrupt;
}

/// Why `name` (already `/`-separated) may not be unpacked, or null when it may.
pub fn refusedName(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "has no name";
    if (name[0] == '/') return "is an absolute path";
    if (!std.unicode.utf8ValidateSlice(name)) return "is not UTF-8";
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return "holds a control byte";
        if (byte == ':') return "names a drive or a scheme";
    }
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return "has an empty folder name";
        if (std.mem.eql(u8, part, "..")) return "climbs out of the archive";
        if (std.mem.eql(u8, part, ".")) return "names a folder as \".\"";
        const last = part[part.len - 1];
        if (last == '.' or last == ' ') return "has a name ending in a dot or a space";
    }
    return null;
}

fn findEndRecord(bytes: []const u8) ?usize {
    if (bytes.len < end_record_len) return null;
    const lowest = bytes.len -| (end_record_len + max_comment_len);
    var at = bytes.len - end_record_len;
    while (true) {
        if (readU32(bytes, at) == end_signature) {
            const comment_len = readU16(bytes, at + 20);
            if (span.fits(usize, at + end_record_len, comment_len, bytes.len)) return at;
        }
        if (at == lowest) return null;
        at -= 1;
    }
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

test {
    _ = @import("zip_reader_tests.zig");
}
