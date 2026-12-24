//! **One file, double-click** — `zigame build --single-file`.
//!
//! The folder bundle (`bundle.zig`) is appended to the launcher executable as a
//! tar archive followed by the payload's SHA-256 and a 32-byte trailer:
//!
//! ```
//! [ launcher image ][ tar payload ][ SHA-256 (32) ][ trailer (32) ]( [ pad ][ Authenticode ] )
//!                   ^ offset       ^ offset + length                 ^ added by signtool, if signed
//! trailer = "ZIGAMEPK" | u64 offset | u64 length | u32 version | u32 reserved  (LE)
//! ```
//!
//! Version 2 (this one) puts the payload's digest right before the trailer, so
//! the last 32 bytes have the same shape in every version and one read tells
//! the reader which it is; version 1 files (no digest) still play.
//!
//! Nothing about the executable image changes, so the OS loader, the PE
//! sections and Defender see the same binary they saw before; only the file got
//! longer. **Sign after appending, never before** — Authenticode hashes
//! trailing data, so a signature applied first is void the moment the payload
//! lands. A signature applied AFTER is found and stepped over: `signtool`
//! pads the file to 8 bytes and appends its certificate table, and the PE's
//! security data directory says where that table starts (`locate`). `pack`
//! drops a certificate table the launcher itself carried (it is void anyway).
//!
//! Starting it (`prepareSelf`, called from `cli/commands.zig` before every
//! other launcher rule):
//!
//!   1. find the trailer at the end of the running executable (before any
//!      certificate table) — no trailer, no payload, and the binary is the
//!      plain engine again, unless the bytes after its image are the start of
//!      a payload: then it is a truncated download and says so (`Damage`);
//!   2. the payload's **id** is the first `id_hex_len` hex characters of its
//!      SHA-256 (read from the trailer; a version 1 file is hashed): two builds
//!      of the same bundle share a folder, any change gets a new one;
//!   3. extract into `<data dir>/zigame/games/<Name>-<id>/` **once** — the
//!      payload is hashed and checked against the trailer's digest FIRST, so a
//!      damaged file never writes a folder; the marker file `.zigame-extracted`
//!      holds the full digest, so a second run reads 64 bytes and starts. Of
//!      several first starts one unpacks and the others wait for it (`Turn`);
//!   4. hold the folder (a shared lock on `<Name>-<id>.lock`) for as long as
//!      the game plays, and remove the game's older unpacked versions
//!      (`prune.zig`: the running one and the newest two stay);
//!   5. hand that folder to the ordinary launch-file path: what was extracted
//!      is exactly a folder bundle (`zigame-launch.json` + `game/`), so
//!      `launch.findIn` and `runtime.runLaunched` need no single-file case.
//!
//! The extraction folder is per user and outside the executable: a game
//! installed under `C:\Program Files` still runs, and the shipped file itself
//! is never written to (docs/PACKAGING.md → "A shipped game is read-only").
const std = @import("std");
const builtin = @import("builtin");
const archive = @import("archive.zig");
const name_mod = @import("name.zig");
const prune_mod = @import("prune.zig");
const shared_file = @import("../util/shared_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const log = @import("../util/log.zig").scoped(.launch);
const folder_walk = @import("../util/folder_walk.zig");
const is_windows = builtin.os.tag == .windows;

/// Marks the last bytes of a single-file game.
pub const magic = "ZIGAMEPK";

/// Size of the trailer, in bytes: the last 32 bytes of an unsigned file.
pub const trailer_len = 32;

/// Size of the payload digest a version 2 file keeps right before its trailer.
pub const digest_len = Sha256.digest_length;

/// Value of the trailer's version field that `pack` writes.
pub const format_version: u32 = 2;

/// The first version, with no digest before the trailer; still read.
pub const legacy_version: u32 = 1;

/// Everything after the payload in a file `pack` writes: digest + trailer.
pub const tail_len = digest_len + trailer_len;

/// `signtool` pads a file to this many bytes before its certificate table.
pub const signature_alignment = 8;

/// Directory holding every extracted game, under the per-user data root.
pub const app_dir_name = "zigame";
pub const games_dir_name = "games";

/// Written in an extraction folder once it is complete: the payload's full
/// digest in hex. Its absence means "half extracted, do it again".
pub const marker_name = ".zigame-extracted";

/// How many hex characters of the digest name the folder. 16 hex characters =
/// 64 bits: a collision needs 4 billion different builds of the same game.
pub const id_hex_len = 16;

/// Suffix of the folder `zigame build --single-file` writes into, beside the
/// ordinary `<out>/<Name>/` bundle.
pub const dir_suffix = "-single";

/// Copy buffer for the executable, the payload and each extracted file.
const copy_buffer_len = 64 * 1024;

/// Where the payload sits inside the file.
pub const Trailer = struct {
    /// Byte offset of the first payload byte (= the launcher image's size).
    offset: u64,
    /// Payload length in bytes; the digest (version 2) and the trailer follow.
    length: u64,
    version: u32,
    /// The payload's SHA-256 as `pack` computed it (version 2); null for a
    /// version 1 file, which carries none.
    digest: ?[digest_len]u8 = null,

    /// Bytes between the payload's end and the trailer's end.
    pub fn tailBytes(self: Trailer) u64 {
        return tailLenOf(self.version) orelse trailer_len;
    }
};

/// Digest + trailer for a version, or null for a version this reader does not
/// know.
pub fn tailLenOf(version: u32) ?u64 {
    return switch (version) {
        legacy_version => trailer_len,
        format_version => tail_len,
        else => null,
    };
}

/// The trailer as it is written, little-endian, with four reserved bytes.
pub fn encodeTrailer(trailer: Trailer) [trailer_len]u8 {
    var bytes: [trailer_len]u8 = @splat(0);
    @memcpy(bytes[0..magic.len], magic);
    std.mem.writeInt(u64, bytes[8..16], trailer.offset, .little);
    std.mem.writeInt(u64, bytes[16..24], trailer.length, .little);
    std.mem.writeInt(u32, bytes[24..28], trailer.version, .little);
    return bytes;
}

/// Everything `pack` writes after the payload: the digest, then the trailer.
pub fn encodeTail(offset: u64, length: u64, digest: [digest_len]u8) [tail_len]u8 {
    var bytes: [tail_len]u8 = undefined;
    @memcpy(bytes[0..digest_len], &digest);
    bytes[digest_len..].* = encodeTrailer(.{ .offset = offset, .length = length, .version = format_version });
    return bytes;
}

/// Read a trailer, or null when these are not our 32 bytes. `end` is where
/// the trailer ends — the file's size, or the start of a signature's padding:
/// a trailer whose payload does not end exactly where its own tail begins is a
/// forgery (or a damaged file), not a payload. The digest of a version 2 file
/// is not in these 32 bytes; `locate` reads it.
pub fn parseTrailer(bytes: *const [trailer_len]u8, end: u64) ?Trailer {
    const trailer = parseFields(bytes) orelse return null;
    return if (fits(trailer, end)) trailer else null;
}

/// The fields of 32 bytes that start with the magic, unchecked.
fn parseFields(bytes: *const [trailer_len]u8) ?Trailer {
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return null;
    return .{
        .offset = std.mem.readInt(u64, bytes[8..16], .little),
        .length = std.mem.readInt(u64, bytes[16..24], .little),
        .version = std.mem.readInt(u32, bytes[24..28], .little),
    };
}

/// A known version whose payload and tail end exactly at `end`.
fn fits(trailer: Trailer, end: u64) bool {
    const tail = tailLenOf(trailer.version) orelse return false;
    if (trailer.length == 0) return false;
    const payload_end = std.math.add(u64, trailer.offset, trailer.length) catch return false;
    const total = std.math.add(u64, payload_end, tail) catch return false;
    return total == end;
}

/// The trailer of an open file, or null when it carries no payload (a damaged
/// one included — `locate` says which it is).
pub fn readTrailer(reader: *std.Io.File.Reader) !?Trailer {
    return switch (try locate(reader)) {
        .payload => |trailer| trailer,
        .none, .damaged => null,
    };
}

// ─── Finding the payload: signatures, truncation, damage ─────────────────────

/// What the end of an executable says about a payload.
pub const Located = union(enum) {
    /// No payload: the plain engine, or a folder bundle's launcher.
    none,
    /// A payload, where the trailer says (its digest read, for version 2).
    payload: Trailer,
    /// A single-file game that cannot be played as it is.
    damaged: Damage,
};

/// Why a single-file game refuses to start. `describe` is what the player
/// reads; every one of them ends in the same advice, because the file itself
/// is the only thing that can be fixed.
pub const Damage = enum {
    /// The file stops before its game does: bytes follow the launcher image
    /// and they begin the way a payload begins, but no trailer ends the file.
    truncated,
    /// A trailer is there, but its numbers do not describe this file (bytes
    /// were added or removed), or it names a version this engine never wrote.
    inconsistent,
    /// The payload does not hash to the digest `pack` wrote.
    digest_mismatch,

    /// One or two sentences a person who has never heard of a trailer can act on.
    pub fn describe(self: Damage) []const u8 {
        return switch (self) {
            .truncated => "This game file is incomplete: it ends before the game inside it does, which usually means the download was cut short. Download it again.",
            .inconsistent => "This game file is damaged: the record at its end that says where the game is does not match the file. Download it again.",
            .digest_mismatch => "This game file is damaged: the game inside it does not match the checksum written when it was built, so it changed after that. Download it again.",
        };
    }
};

/// Find the payload of an open executable, stepping over an Authenticode
/// signature appended after it and telling a damaged file from a plain one.
///
///   1. A PE whose certificate table ends the file has been signed: the
///      payload's tail ends where that table begins, less up to 7 bytes of
///      zero padding (`signature_alignment`).
///   2. The last 32 bytes before that point are the trailer when they start
///      with the magic. A trailer whose numbers do not add up to this file,
///      or with a version this engine does not know, is `inconsistent`.
///   3. No trailer: when the launcher's image (the end of its sections) is
///      followed by bytes that begin with the payload's first entry
///      (`zigame-launch.json`), the file is a `truncated` single-file game.
///      Anything else is the plain engine.
pub fn locate(reader: *std.Io.File.Reader) !Located {
    const size = try reader.getSize();
    const image = try readImage(reader, size);
    const end = logicalEnd(image, size);

    // The last bytes before `end`: the trailer plus up to 7 bytes of padding.
    var window: [trailer_len + signature_alignment - 1]u8 = undefined;
    const window_len: usize = @intCast(@min(end, window.len));
    const window_start = end - window_len;
    try readAt(reader, window[0..window_len], window_start);

    var padding: usize = 0;
    while (padding < signature_alignment and padding + trailer_len <= window_len) : (padding += 1) {
        // Only zero bytes may sit between the trailer and a signature.
        if (padding > 0 and window[window_len - padding] != 0) break;
        const trailer_end = end - padding;
        const at = window_len - padding - trailer_len;
        const found = parseFields(window[at..][0..trailer_len]) orelse continue;
        if (!fits(found, trailer_end)) return .{ .damaged = .inconsistent };
        var trailer = found;
        if (trailer.version == format_version) {
            var digest: [digest_len]u8 = undefined;
            try readAt(reader, &digest, trailer_end - tail_len);
            trailer.digest = digest;
        }
        return .{ .payload = trailer };
    }

    if (try startsLikePayload(reader, image, end)) return .{ .damaged = .truncated };
    return .none;
}

/// What the launcher's own headers say about the file around it.
pub const Image = struct {
    /// Where the launcher's image ends: the end of its last section (PE) or of
    /// the furthest segment, section or header table (ELF). Null for a format
    /// this reader does not parse (Mach-O, or no executable at all).
    end: ?u64 = null,
    /// PE only: the file offset of the security data-directory entry.
    security_entry: ?u64 = null,
    /// PE only: the certificate table (an Authenticode signature), when the
    /// security directory names one.
    certificates: ?Range = null,
    /// PE only: the file offset of the optional header's `CheckSum`, which
    /// signing sets.
    checksum: ?u64 = null,
    /// What the image's end is padded to (a PE's `FileAlignment`), so a
    /// payload appended after that padding is still found.
    alignment: u64 = 1,

    pub const Range = struct { offset: u64, size: u64 };
};

/// Where the payload's tail must end: before a certificate table that ends
/// the file, else at the end of the file.
fn logicalEnd(image: Image, size: u64) u64 {
    const table = image.certificates orelse return size;
    const table_end = std.math.add(u64, table.offset, table.size) catch return size;
    if (table_end != size or table.offset > size) return size;
    return table.offset;
}

/// Parse the launcher's headers: PE or ELF64 little-endian. Anything else (a
/// Mach-O, a test's stand-in bytes) answers an empty `Image` — no truncation
/// detection, and no signature to step over.
pub fn readImage(reader: *std.Io.File.Reader, size: u64) !Image {
    var head: [64]u8 = undefined;
    if (size < head.len) return .{};
    try readAt(reader, &head, 0);
    if (head[0] == 'M' and head[1] == 'Z') return readPe(reader, size, &head);
    if (std.mem.eql(u8, head[0..4], "\x7fELF")) return readElf(reader, size, &head);
    return .{};
}

/// PE: the section table gives the image's end, data directory 4 the
/// certificate table (whose "address" is a file offset, unlike every other
/// directory's).
fn readPe(reader: *std.Io.File.Reader, size: u64, head: *const [64]u8) !Image {
    const pe = std.mem.readInt(u32, head[0x3C..0x40], .little);
    var headers: [24 + 2]u8 = undefined;
    if (@as(u64, pe) + headers.len > size) return .{};
    try readAt(reader, &headers, pe);
    if (!std.mem.eql(u8, headers[0..4], "PE\x00\x00")) return .{};
    const section_count = std.mem.readInt(u16, headers[6..8], .little);
    const symbols_at = std.mem.readInt(u32, headers[12..16], .little);
    const symbol_count = std.mem.readInt(u32, headers[16..20], .little);
    const optional_size = std.mem.readInt(u16, headers[20..22], .little);
    const optional: u64 = @as(u64, pe) + 24;
    const directories_at: u64, const count_at: u64 = switch (std.mem.readInt(u16, headers[24..26], .little)) {
        0x10B => .{ 96, 92 },
        0x20B => .{ 112, 108 },
        else => return .{},
    };
    if (optional + optional_size > size or directories_at > optional_size) return .{};

    var image = Image{};
    var header_bytes: [4]u8 = undefined;
    try readAt(reader, &header_bytes, optional + 60);
    var end: u64 = std.mem.readInt(u32, &header_bytes, .little); // SizeOfHeaders
    var alignment_bytes: [4]u8 = undefined;
    try readAt(reader, &alignment_bytes, optional + 36);
    const file_alignment = std.mem.readInt(u32, &alignment_bytes, .little);
    if (std.math.isPowerOfTwo(file_alignment) and file_alignment >= 512 and file_alignment <= 64 * 1024) image.alignment = file_alignment;

    var count_bytes: [4]u8 = undefined;
    try readAt(reader, &count_bytes, optional + count_at);
    const directory_count = std.mem.readInt(u32, &count_bytes, .little);
    const security_at = optional + directories_at + 4 * 8;
    if (directory_count > 4 and security_at + 8 <= optional + optional_size) {
        image.security_entry = security_at;
        image.checksum = optional + 64;
        var entry: [8]u8 = undefined;
        try readAt(reader, &entry, security_at);
        const table_offset = std.mem.readInt(u32, entry[0..4], .little);
        const table_size = std.mem.readInt(u32, entry[4..8], .little);
        if (table_offset != 0 and table_size != 0) image.certificates = .{ .offset = table_offset, .size = table_size };
    }

    // The section table follows the optional header; 96 sections is the PE
    // format's own limit.
    const sections_at = optional + optional_size;
    var index: u16 = 0;
    while (index < @min(section_count, 96)) : (index += 1) {
        var section: [40]u8 = undefined;
        const at = sections_at + @as(u64, index) * section.len;
        if (at + section.len > size) break;
        try readAt(reader, &section, at);
        const raw_size = std.mem.readInt(u32, section[16..20], .little);
        const raw_at = std.mem.readInt(u32, section[20..24], .little);
        if (raw_size != 0) end = @max(end, @as(u64, raw_at) + raw_size);
    }

    // A COFF symbol table after the sections, and the string table after it
    // (what a long section name such as `/4` indexes): part of the image,
    // though no loader reads it. Zig's linker writes one for its DWARF
    // sections; `UpdateResource` drops it from the stamped copy.
    if (symbols_at != 0 and symbols_at >= end) {
        const table_end = @as(u64, symbols_at) + @as(u64, symbol_count) * 18;
        if (table_end + 4 <= size) {
            var length_bytes: [4]u8 = undefined;
            try readAt(reader, &length_bytes, table_end);
            const strings = std.mem.readInt(u32, &length_bytes, .little);
            end = if (strings >= 4 and table_end + strings <= size) table_end + strings else table_end;
        }
    }
    image.end = end;
    return image;
}

/// Most program or section headers `readElf` reads; a real executable has a
/// few dozen, and a malformed one must not cost 65535 reads.
const max_elf_headers = 4096;

/// ELF64 little-endian: the furthest of the program headers' segments, the
/// sections' contents and both header tables.
fn readElf(reader: *std.Io.File.Reader, size: u64, head: *const [64]u8) !Image {
    if (head[4] != 2 or head[5] != 1) return .{}; // ELFCLASS64, ELFDATA2LSB
    const program_at = std.mem.readInt(u64, head[0x20..0x28], .little);
    const section_at = std.mem.readInt(u64, head[0x28..0x30], .little);
    const program_size = std.mem.readInt(u16, head[0x36..0x38], .little);
    const program_count = std.mem.readInt(u16, head[0x38..0x3A], .little);
    const section_size = std.mem.readInt(u16, head[0x3A..0x3C], .little);
    const section_count = std.mem.readInt(u16, head[0x3C..0x3E], .little);
    if (program_count > 0 and program_size < 56) return .{};
    if (section_count > 0 and section_size < 64) return .{};

    // Saturating: a malformed header must not wrap around into a small end.
    var end: u64 = head.len;
    end = @max(end, program_at +| @as(u64, program_count) *| @as(u64, program_size));
    end = @max(end, section_at +| @as(u64, section_count) *| @as(u64, section_size));
    var index: u16 = 0;
    while (index < @min(program_count, max_elf_headers)) : (index += 1) {
        var entry: [56]u8 = undefined;
        const at = program_at + @as(u64, index) * program_size;
        if (at + entry.len > size) break;
        try readAt(reader, &entry, at);
        end = @max(end, std.mem.readInt(u64, entry[8..16], .little) +| std.mem.readInt(u64, entry[32..40], .little));
    }
    index = 0;
    while (index < @min(section_count, max_elf_headers)) : (index += 1) {
        var entry: [64]u8 = undefined;
        const at = section_at + @as(u64, index) * section_size;
        if (at + entry.len > size) break;
        try readAt(reader, &entry, at);
        const nobits = 8; // SHT_NOBITS: .bss takes no file space
        if (std.mem.readInt(u32, entry[4..8], .little) == nobits) continue;
        end = @max(end, std.mem.readInt(u64, entry[24..32], .little) +| std.mem.readInt(u64, entry[32..40], .little));
    }
    return .{ .end = end };
}

/// Whether bytes after the launcher's image begin like a payload: a tar
/// header naming `zigame-launch.json`, the first entry `pack` writes. Checked
/// at the image's end, at the next 8-byte boundary (a signed launcher's
/// padding) and at the next `FileAlignment` boundary (a linker's). `end`
/// bounds what may be read.
fn startsLikePayload(reader: *std.Io.File.Reader, image: Image, end: u64) !bool {
    const first_entry = "zigame-launch.json";
    const image_end = image.end orelse return false;
    // Zig's own ELF linker leaves zeroed room after the last section (about
    // 680 KB in a Debug x86-64 build), so a payload packed over such a
    // launcher starts at the first byte after that room.
    const after_room = (try firstNonZero(reader, image_end, end)) orelse image_end;
    const candidates = [_]u64{
        image_end,
        std.mem.alignForward(u64, image_end, signature_alignment),
        std.mem.alignForward(u64, image_end, image.alignment),
        after_room,
    };
    for (candidates) |at| {
        if (at >= end or end - at < first_entry.len + 1) continue;
        var name: [first_entry.len + 1]u8 = undefined;
        try readAt(reader, &name, at);
        if (std.mem.eql(u8, name[0..first_entry.len], first_entry) and name[first_entry.len] == 0) return true;
    }
    return false;
}

/// Farthest `firstNonZero` looks past an image's end: the room a linker
/// leaves is hundreds of kilobytes, never this much.
pub const max_zero_scan: u64 = 16 * 1024 * 1024;

/// The first byte in `[from, end)` that is not zero, looking no farther than
/// `max_zero_scan`; null when there is none.
pub fn firstNonZero(reader: *std.Io.File.Reader, from: u64, end: u64) !?u64 {
    var chunk: [16 * 1024]u8 = undefined;
    const limit = @min(end, from +| max_zero_scan);
    var at = from;
    while (at < limit) {
        const want: usize = @intCast(@min(chunk.len, limit - at));
        try readAt(reader, chunk[0..want], at);
        if (std.mem.indexOfNone(u8, chunk[0..want], &.{0})) |index| return at + index;
        at += want;
    }
    return null;
}

/// Read exactly `buffer.len` bytes at `offset`.
fn readAt(reader: *std.Io.File.Reader, buffer: []u8, offset: u64) !void {
    const read = try reader.file.readPositionalAll(reader.io, buffer, offset);
    if (read != buffer.len) return error.EndOfStream;
}

// ─── Packing (`zigame build --single-file`) ──────────────────────────────────

pub const PackOptions = struct {
    allocator: Allocator,
    io: std.Io,
    /// The launcher executable the payload is appended to (the bundle's copy).
    host: []const u8,
    /// The bundle folder whose `zigame-launch.json` and `game/` become the
    /// payload.
    bundle_root: []const u8,
    /// Name of the launch file inside `bundle_root`.
    launch_file: []const u8,
    /// Name of the project folder inside `bundle_root`.
    game_dir: []const u8,
    /// Where the single file is written (its parent must exist).
    out_path: []const u8,
};

/// What `pack` produced.
pub const PackResult = struct {
    /// Size of the whole file: executable + payload + trailer.
    total_bytes: u64,
    /// Size of the launcher image (the payload's offset).
    host_bytes: u64,
    /// Size of the tar payload.
    payload_bytes: u64,
    /// Files inside the payload.
    files: usize,
    /// SHA-256 of the payload, in hex; its first `id_hex_len` characters name
    /// the extraction folder.
    digest: [Sha256.digest_length * 2]u8,

    /// The extraction id: the first `id_hex_len` hex characters.
    pub fn id(self: *const PackResult) []const u8 {
        return self.digest[0..id_hex_len];
    }
};

pub const PackError = error{
    /// A file inside the bundle has a path the archive cannot carry.
    PathTooLong,
};

/// Append `bundle_root`'s payload to `host` and write the result to
/// `out_path`. Nothing is held in memory: the executable and every file are
/// streamed through a 64 KB buffer.
pub fn pack(options: PackOptions) !PackResult {
    const allocator = options.allocator;
    const io = options.io;
    const cwd = Dir.cwd();

    const host_buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(host_buffer);
    var host_file = try cwd.openFile(io, options.host, .{});
    defer host_file.close(io);
    var host_reader = host_file.reader(io, host_buffer);
    const launcher = try launcherExtent(&host_reader);
    const host_bytes = launcher.bytes;

    const out_buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(out_buffer);
    var out_file = try cwd.createFile(io, options.out_path, .{ .permissions = .executable_file });
    defer out_file.close(io);
    var out_writer = out_file.writer(io, out_buffer);
    const out = &out_writer.interface;

    // The headers go through memory so a void signature's directory entry can
    // be cleared on the way; the rest of the image streams. On ELF, any slack
    // left after the last section by an in-place incremental relink is zeroed
    // in the copy so `firstNonZero` always lands on the payload.
    const live_bytes = launcher.image_bytes orelse host_bytes;
    var head: [launcher_head_len]u8 = undefined;
    const head_len: usize = @intCast(@min(live_bytes, head.len));
    try readAt(&host_reader, head[0..head_len], 0);
    if (launcher.clear_security_entry) |entry| {
        if (entry + 8 <= head_len) @memset(head[@intCast(entry)..][0..8], 0);
    }
    if (launcher.clear_checksum) |at| {
        if (at + 4 <= head_len) @memset(head[@intCast(at)..][0..4], 0);
    }
    try out.writeAll(head[0..head_len]);
    if (live_bytes > head_len) {
        try host_reader.seekTo(head_len);
        _ = try out.sendFileAll(&host_reader, .limited64(live_bytes - head_len));
    }
    if (host_bytes > live_bytes) {
        @memset(host_buffer, 0);
        var zero_left = host_bytes - live_bytes;
        while (zero_left > 0) {
            const chunk: usize = @intCast(@min(zero_left, host_buffer.len));
            try out.writeAll(host_buffer[0..chunk]);
            zero_left -= chunk;
        }
    }

    // Everything from here to `finish` is hashed: the payload's digest is the
    // identity of the extracted folder.
    const hash_buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(hash_buffer);
    var hashed = std.Io.Writer.Hashed(Sha256).initHasher(out, Sha256.init(.{}), hash_buffer);
    var tar = archive.Writer{ .out = &hashed.writer };

    try packLaunchFile(options, &tar);
    try packGameDir(options, &tar);
    try tar.finish();
    try hashed.writer.flush();

    const payload_bytes = out_writer.logicalPos() - host_bytes;
    const digest = hashed.hasher.finalResult();
    // The digest, then the trailer: the file's last 32 bytes keep the shape
    // every version shares, and the digest is what `prepareIn` checks the
    // payload against before it unpacks a single file.
    const tail = encodeTail(host_bytes, payload_bytes, digest);
    try out.writeAll(&tail);
    try out_writer.end();

    var result = PackResult{
        .total_bytes = host_bytes + payload_bytes + tail_len,
        .host_bytes = host_bytes,
        .payload_bytes = payload_bytes,
        .files = tar.files,
        .digest = undefined,
    };
    _ = std.fmt.bufPrint(&result.digest, "{x}", .{digest}) catch unreachable;
    return result;
}

/// How much of the launcher's first bytes `pack` holds in memory: every PE
/// header a real launcher has, the security data directory included.
const launcher_head_len = 4096;

/// What of a launcher executable `pack` copies.
const LauncherExtent = struct {
    /// Bytes of the launcher that are the program.
    bytes: u64,
    /// ELF only: where the sections/segments end when linker slack follows.
    image_bytes: ?u64 = null,
    /// A PE's security data-directory entry, to be zeroed in the copy.
    clear_security_entry: ?u64 = null,
    /// The checksum that came with that signature, zeroed with it.
    clear_checksum: ?u64 = null,
};

/// The launcher is everything before an older payload (packing a packed
/// executable replaces its payload rather than stacking a second one), less a
/// certificate table that ends it: a signature on the launcher alone is void
/// the moment the payload lands, and a stale table would stop the real
/// signature from being applied after. Its directory entry is cleared either
/// way, so the copy never points at bytes that are not there.
fn launcherExtent(reader: *std.Io.File.Reader) !LauncherExtent {
    const size = try reader.getSize();
    var bytes = size;
    switch (try locate(reader)) {
        .payload => |existing| bytes = existing.offset,
        .none, .damaged => {},
    }
    const image = try readImage(reader, size);
    const table = image.certificates orelse {
        const elf_live = if (image.alignment == 1 and image.end != null) @min(image.end.?, bytes) else null;
        return .{ .bytes = bytes, .image_bytes = elf_live };
    };
    const table_end = std.math.add(u64, table.offset, table.size) catch return .{ .bytes = bytes };
    if (table_end == bytes) bytes = table.offset;
    return .{ .bytes = bytes, .clear_security_entry = image.security_entry, .clear_checksum = image.checksum };
}

/// The launch file goes in first, so a reader learns what the payload is from
/// its first entry.
fn packLaunchFile(options: PackOptions, tar: *archive.Writer) !void {
    const path = try std.fs.path.join(options.allocator, &.{ options.bundle_root, options.launch_file });
    defer options.allocator.free(path);
    const bytes = try Dir.cwd().readFileAlloc(options.io, path, options.allocator, .limited(1 << 20));
    defer options.allocator.free(bytes);
    try tar.writeBytes(options.launch_file, bytes, false);
}

/// One entry of the payload, collected before anything is written so the order
/// (and therefore the digest) does not depend on the file system.
const Planned = struct {
    /// Archive path, always `/`-separated (`game/scenes/main.json`).
    path: []u8,
    size: u64,
    executable: bool,

    fn lessThan(_: void, left: Planned, right: Planned) bool {
        return std.mem.lessThan(u8, left.path, right.path);
    }
};

fn packGameDir(options: PackOptions, tar: *archive.Writer) !void {
    const allocator = options.allocator;
    const io = options.io;
    const game_root = try std.fs.path.join(allocator, &.{ options.bundle_root, options.game_dir });
    defer allocator.free(game_root);

    var planned: std.ArrayList(Planned) = .empty;
    defer {
        for (planned.items) |entry| allocator.free(entry.path);
        planned.deinit(allocator);
    }

    var game = try Dir.cwd().openDir(io, game_root, .{ .iterate = true });
    defer game.close(io);
    var walker = try game.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try entry.dir.statFile(io, entry.basename, .{});
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ options.game_dir, entry.path });
        errdefer allocator.free(path);
        for (path) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        // The archive's own limit, reported here where the file name is known
        // (`errdefer` above frees the path on the way out).
        archive.checkPath(path) catch |err| {
            log.err("{s}: this path cannot go into a single file ({s}); at most {d} bytes, with a `/` no more than {d} bytes from the end", .{
                path,
                @errorName(err),
                archive.max_path_len,
                archive.max_name_len,
            });
            return PackError.PathTooLong;
        };
        try planned.append(allocator, .{
            .path = path,
            .size = stat.size,
            .executable = isExecutable(stat.permissions),
        });
    }
    std.mem.sort(Planned, planned.items, {}, Planned.lessThan);

    const buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(buffer);
    for (planned.items) |entry| {
        // `entry.path` is `<game_dir>/<relative>`; open it back under the game
        // folder, which is where the walk found it.
        var file = try game.openFile(io, entry.path[options.game_dir.len + 1 ..], .{});
        defer file.close(io);
        var reader = file.reader(io, buffer);
        try tar.writeStream(entry.path, entry.size, &reader.interface, entry.executable);
    }
}

/// Whether a file carries the executable bit, on the platforms that have one.
fn isExecutable(permissions: std.Io.File.Permissions) bool {
    return if (comptime std.Io.File.Permissions.has_executable_bit)
        permissions.toMode() & 0o111 != 0
    else
        false;
}

// ─── Starting a single-file game ─────────────────────────────────────────────

/// Where a single-file game unpacked itself.
pub const Prepared = struct {
    allocator: Allocator,
    /// Absolute path of the extracted bundle (`zigame-launch.json` + `game/`).
    dir: []u8,
    /// The payload's full digest, in hex.
    digest: [Sha256.digest_length * 2]u8,
    /// True when this run wrote the folder; false when it was already there.
    extracted: bool,
    /// Files written (0 when the extraction was skipped).
    files: usize,
    /// Payload size in bytes.
    payload_bytes: u64,
    /// The shared lock on this version's folder, held until `deinit`: while
    /// it is, no other version's start prunes the folder (`prune.zig`). Null
    /// from `prepareIn`, which only unpacks.
    in_use: ?prune_mod.InUse = null,

    /// The extraction id: the first `id_hex_len` hex characters of the digest.
    pub fn id(self: *const Prepared) []const u8 {
        return self.digest[0..id_hex_len];
    }

    /// Something took a file out of the folder, or damaged one: it counts as whole
    /// no more, and the next start unpacks it again, beside a copy that still plays
    /// from it. A new download alone would not: the same game has the same folder.
    pub fn unpackAgain(self: *const Prepared, io: std.Io) void {
        const marker = std.fs.path.join(self.allocator, &.{ self.dir, marker_name }) catch return;
        defer self.allocator.free(marker);
        Dir.cwd().deleteFile(io, marker) catch |err| log.warn("{s}: the next start takes it for whole ({s})", .{ self.dir, @errorName(err) });
    }

    /// Frees the path and lets go of the folder (the process ending does too).
    pub fn deinit(self: *Prepared) void {
        if (self.in_use) |*held| held.release();
        self.allocator.free(self.dir);
        self.* = undefined;
    }
};

pub const PrepareError = error{
    /// This machine names no per-user data directory (no `%LOCALAPPDATA%`, no
    /// `$XDG_DATA_HOME`, no `$HOME`).
    NoDataDirectory,
    /// The OS does not let a process learn its own path.
    ExePathUnavailable,
    /// This is a single-file game that cannot be played as it is: truncated,
    /// or damaged after it was built. The `Damage` out-parameter says which,
    /// and `Damage.describe` says it to a person.
    GameFileDamaged,
    /// The program's own file cannot be read, so it does not say whether it
    /// carries a game.
    ProgramUnreadable,
};

/// The single-file door: if the running executable carries a payload, make sure
/// it is extracted and say where. `null` means it does not — the plain engine,
/// or a folder bundle, both of which the caller handles next. A damaged or
/// truncated single file is `error.GameFileDamaged`, with `damage` filled in:
/// it must not fall through to the editor as if it were the engine. Nor must
/// one that cannot be read, `error.ProgramUnreadable`.
pub fn prepareSelf(allocator: Allocator, io: std.Io, damage: *Damage) !?Prepared {
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const path_len = std.process.executablePath(io, &path_buffer) catch return PrepareError.ExePathUnavailable;
    const exe_path = path_buffer[0..path_len];

    var file = std.process.openExecutable(io, .{}) catch |err| return unreadable(exe_path, err);
    defer file.close(io);

    const buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(buffer);
    var reader = file.reader(io, buffer);
    return prepareFrom(allocator, io, &reader, exe_path, null, damage);
}

/// `prepareSelf` for an explicit executable and games directory (null: this
/// machine's data directory): the whole start of a single-file game — find
/// the payload, check it, hold its folder, unpack it, prune older versions —
/// without the running process. What the tests drive.
pub fn launchIn(allocator: Allocator, io: std.Io, exe_path: []const u8, games: ?[]const u8, damage: *Damage) !?Prepared {
    var file = Dir.cwd().openFile(io, exe_path, .{}) catch |err| return unreadable(exe_path, err);
    defer file.close(io);
    const buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(buffer);
    var reader = file.reader(io, buffer);
    return prepareFrom(allocator, io, &reader, exe_path, games, damage);
}

fn unreadable(exe_path: []const u8, err: anyerror) PrepareError {
    log.warn("{s} cannot be read ({s})", .{ exe_path, @errorName(err) });
    return PrepareError.ProgramUnreadable;
}

/// A start: locate the payload, check it, hold its folder, unpack it into
/// `games` (null: this machine's own data directory), then prune the game's
/// older versions (`prune.zig`).
fn prepareFrom(
    allocator: Allocator,
    io: std.Io,
    reader: *std.Io.File.Reader,
    exe_path: []const u8,
    games: ?[]const u8,
    damage: *Damage,
) !?Prepared {
    const trailer = switch (try locate(reader)) {
        .none => return null,
        .damaged => |found| {
            damage.* = found;
            log.err("{s}: {s}", .{ std.fs.path.basename(exe_path), @tagName(found) });
            return PrepareError.GameFileDamaged;
        },
        .payload => |trailer| trailer,
    };
    const owned_games: ?[]u8 = if (games == null) (gamesDir(allocator) orelse return PrepareError.NoDataDirectory) else null;
    defer if (owned_games) |dir| allocator.free(dir);
    const games_dir = games orelse owned_games.?;

    const digest_hex = try payloadDigest(reader, trailer);
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const bundle_name = gameName(&name_buffer, exe_path);
    const folder = try extractionDirIn(allocator, games_dir, bundle_name, digest_hex[0..id_hex_len]);
    defer allocator.free(folder);

    // A damaged payload is refused before anything is written, the lock file
    // included; a version already unpacked is not hashed again.
    const checked: Checked = if (try isExtracted(allocator, io, folder, &digest_hex)) .unchecked else blk: {
        verifyPayload(reader, trailer, &digest_hex, bundle_name) catch |err| {
            if (err == PrepareError.GameFileDamaged) damage.* = .digest_mismatch;
            return err;
        };
        break :blk .checked;
    };

    // Held for as long as this process plays, so another version's start
    // never prunes the folder out from under it.
    var in_use: ?prune_mod.InUse = prune_mod.hold(allocator, io, folder) catch |err| blk: {
        log.warn("{s}: playing without the in-use lock ({s}); another version's clean-up could remove this one while it plays", .{ bundle_name, @errorName(err) });
        break :blk null;
    };
    errdefer if (in_use) |*held| held.release();

    var prepared = unpack(allocator, io, reader, trailer, &digest_hex, bundle_name, games_dir, checked) catch |err| {
        if (err == PrepareError.GameFileDamaged) damage.* = .digest_mismatch;
        return err;
    };
    prepared.in_use = in_use;
    _ = prune_mod.pruneIn(allocator, io, games_dir, bundle_name, prepared.id(), prune_mod.default_keep);
    return prepared;
}

/// Unpack an explicit file into this machine's data directory: `prepareIn`
/// with the real games folder. Neither holds the folder nor prunes — that is
/// a start's job (`prepareSelf`, `launchIn`).
pub fn prepare(
    allocator: Allocator,
    io: std.Io,
    reader: *std.Io.File.Reader,
    trailer: Trailer,
    exe_path: []const u8,
) !Prepared {
    const games = gamesDir(allocator) orelse return PrepareError.NoDataDirectory;
    defer allocator.free(games);
    return prepareIn(allocator, io, reader, trailer, exe_path, games);
}

/// `prepare` into an explicit games directory: the seam the tests use so they
/// never write into the real `%LOCALAPPDATA%`.
pub fn prepareIn(
    allocator: Allocator,
    io: std.Io,
    reader: *std.Io.File.Reader,
    trailer: Trailer,
    exe_path: []const u8,
    games: []const u8,
) !Prepared {
    const digest_hex = try payloadDigest(reader, trailer);
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const bundle_name = gameName(&name_buffer, exe_path);
    return unpack(allocator, io, reader, trailer, &digest_hex, bundle_name, games, .unchecked);
}

/// Whether the payload has already been checked against its digest.
const Checked = enum { unchecked, checked };

/// The payload's digest in hex: from the trailer (version 2), or hashed (a
/// version 1 file, whose id comes from nowhere else).
fn payloadDigest(reader: *std.Io.File.Reader, trailer: Trailer) ![Sha256.digest_length * 2]u8 {
    var digest_hex: [Sha256.digest_length * 2]u8 = undefined;
    if (trailer.digest) |digest| {
        _ = std.fmt.bufPrint(&digest_hex, "{x}", .{digest}) catch unreachable;
    } else {
        try hashPayload(reader, trailer, &digest_hex);
    }
    return digest_hex;
}

/// A version 2 payload must hash to the digest its trailer carries; a version
/// 1 file has nothing to be checked against.
fn verifyPayload(reader: *std.Io.File.Reader, trailer: Trailer, digest_hex: *const [Sha256.digest_length * 2]u8, bundle_name: []const u8) !void {
    if (trailer.digest == null) return;
    var actual: [Sha256.digest_length * 2]u8 = undefined;
    try hashPayload(reader, trailer, &actual);
    if (!std.mem.eql(u8, &actual, digest_hex)) {
        log.err("{s}: the payload hashes to {s}, not to the {s} its trailer carries", .{ bundle_name, &actual, digest_hex });
        return PrepareError.GameFileDamaged;
    }
}

/// Unpack into `<games>/<bundle_name>-<id>` unless that folder already holds
/// this payload, checking the payload first unless `checked` says it was.
fn unpack(
    allocator: Allocator,
    io: std.Io,
    reader: *std.Io.File.Reader,
    trailer: Trailer,
    digest_hex: *const [Sha256.digest_length * 2]u8,
    bundle_name: []const u8,
    games: []const u8,
    checked: Checked,
) !Prepared {
    const dir = try extractionDirIn(allocator, games, bundle_name, digest_hex[0..id_hex_len]);
    errdefer allocator.free(dir);

    var prepared = Prepared{
        .allocator = allocator,
        .dir = dir,
        .digest = digest_hex.*,
        .extracted = false,
        .files = 0,
        .payload_bytes = trailer.length,
    };
    if (try isExtracted(allocator, io, dir, digest_hex)) {
        log.info("{s}: already unpacked in {s}", .{ bundle_name, dir });
        return prepared;
    }

    // The payload is checked BEFORE anything is written: a file damaged after
    // it was built never becomes a folder anybody plays.
    if (checked == .unchecked) try verifyPayload(reader, trailer, digest_hex, bundle_name);

    var turn: Turn = .take(allocator, io, dir);
    defer turn.end(io);
    if (try isExtracted(allocator, io, dir, digest_hex)) {
        log.info("{s}: another start has just unpacked it in {s}", .{ bundle_name, dir });
        return prepared;
    }

    // A folder that is there but not marked is half written: a start crashed, or
    // is still at it. Nothing in it is deleted. Every file is written over whole,
    // and whoever else is unpacking writes the same bytes to the same places.
    try Dir.cwd().createDirPath(io, dir);
    prepared.files = extractWhole(allocator, io, reader, trailer, dir, digest_hex) catch |err| {
        // Another start was quicker, and plays a file that nobody else may write.
        if (try isExtracted(allocator, io, dir, digest_hex)) return prepared;
        return err;
    };
    prepared.extracted = true;
    log.info("{s}: unpacked {d} files into {s}", .{ bundle_name, prepared.files, dir });
    return prepared;
}

/// How long a start waits for another one that is unpacking the same game: a
/// game of some hundred megabytes is there by then. A test's is shorter.
pub var unpack_wait_ms: u32 = 10_000;
const unpack_pause_ms = 20;

/// The suffix of the file beside the folder that is locked meanwhile. It stays,
/// as `prune.zig`'s does; the system lets go of the lock when a program ends.
pub const unpacking_suffix = ".unpacking";

/// **One start at a time unpacks a game**: somebody who double-clicks twice, or
/// an update that waits for whoever starts first, makes two of them. Both at once
/// would do all of it twice, and Windows lets nobody write a file of a game that
/// already plays.
const Turn = struct {
    /// Null when this start has no turn: where files have no locks it unpacks as
    /// if it were alone.
    lock: ?std.Io.File = null,

    fn take(allocator: Allocator, io: std.Io, dir: []const u8) Turn {
        const path = std.mem.concat(allocator, u8, &.{ dir, unpacking_suffix }) catch return .{};
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| Dir.cwd().createDirPath(io, parent) catch return .{};
        const lock = shared_file.create(.cwd(), io, path, .{}) catch return .{};
        const began: std.Io.Timestamp = .now(io, .awake);
        while (true) {
            if (lock.tryLock(io, .exclusive) catch break) return .{ .lock = lock };
            if (began.durationTo(.now(io, .awake)).toMilliseconds() >= unpack_wait_ms) {
                log.warn("{s}: another start has not finished unpacking it; this one goes on beside it", .{dir});
                lock.close(io);
                return .{};
            }
            std.Io.sleep(io, .fromMilliseconds(unpack_pause_ms), .awake) catch {};
        }
        lock.close(io);
        return .{};
    }

    fn end(self: *Turn, io: std.Io) void {
        const lock = self.lock orelse return;
        lock.unlock(io);
        lock.close(io);
        self.lock = null;
    }
};

/// SHA-256 of the payload, written into `out` as hex. One sequential read of
/// the appended bytes — the executable image itself is never touched.
fn hashPayload(reader: *std.Io.File.Reader, trailer: Trailer, out: *[Sha256.digest_length * 2]u8) !void {
    try reader.seekTo(trailer.offset);
    var hasher = Sha256.init(.{});
    var remaining = trailer.length;
    while (remaining > 0) {
        const chunk = try reader.interface.peekGreedy(1);
        const take = @min(chunk.len, remaining);
        hasher.update(chunk[0..take]);
        reader.interface.toss(take);
        remaining -= take;
    }
    _ = std.fmt.bufPrint(out, "{x}", .{hasher.finalResult()}) catch unreachable;
}

/// The name the extraction folder carries: the executable's own file name, put
/// through the packaging name rule. A renamed executable extracts again under
/// its new name, which is the least surprising thing it can do.
fn gameName(buffer: *[name_mod.max_len]u8, exe_path: []const u8) []const u8 {
    const stem = std.fs.path.stem(std.fs.path.basename(exe_path));
    const sanitised = name_mod.sanitize(buffer, stem);
    return if (sanitised.len > 0) sanitised else "game";
}

/// True when `dir` holds a completed extraction of this exact payload.
fn isExtracted(allocator: Allocator, io: std.Io, dir: []const u8, digest: []const u8) !bool {
    const path = try std.fs.path.join(allocator, &.{ dir, marker_name });
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(bytes);
    const first_line = std.mem.sliceTo(std.mem.trim(u8, bytes, " \r\n"), '\n');
    return std.mem.eql(u8, std.mem.trim(u8, first_line, " \r"), digest);
}

fn writeMarker(allocator: Allocator, io: std.Io, dir: []const u8, digest: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, marker_name });
    defer allocator.free(path);
    const contents = try std.fmt.allocPrint(allocator,
        \\{s}
        \\Unpacked by zigame from a single-file game. Delete this folder to
        \\unpack it again; nothing here is edited by the game.
        \\
    , .{digest});
    defer allocator.free(contents);
    // Another start may have written the same just now, and a third one read it.
    const file = try shared_file.create(.cwd(), io, path, .{});
    defer file.close(io);
    try file.writePositionalAll(io, contents, 0);
}

/// `extract`, and the marker once all of it is there.
fn extractWhole(allocator: Allocator, io: std.Io, reader: *std.Io.File.Reader, trailer: Trailer, dir: []const u8, digest: []const u8) !usize {
    const files = try extract(allocator, io, reader, trailer, dir);
    try writeMarker(allocator, io, dir, digest);
    return files;
}

/// Write the payload's entries under `dir`. Returns the number of files. A file
/// that is there is written over and at no moment shorter than it was: another
/// start may be playing it.
pub fn extract(allocator: Allocator, io: std.Io, reader: *std.Io.File.Reader, trailer: Trailer, dir: []const u8) !usize {
    try reader.seekTo(trailer.offset);
    const window = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(window);
    var limited = reader.interface.limited(.limited64(trailer.length), window);

    const file_buffer = try allocator.alloc(u8, copy_buffer_len);
    defer allocator.free(file_buffer);

    var target = try Dir.cwd().openDir(io, dir, .{});
    defer target.close(io);

    var entries = archive.Reader{ .in = &limited.interface };
    var files: usize = 0;
    while (try entries.next()) |entry| {
        switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => {
                if (std.fs.path.dirname(entry.path)) |parent| try target.createDirPath(io, parent);
                var file = try shared_file.create(target, io, entry.path, .{
                    .permissions = if (entry.executable) .executable_file else .default_file,
                });
                defer file.close(io);
                var writer = file.writer(io, file_buffer);
                try entries.streamEntry(&writer.interface);
                try writer.end();
                files += 1;
            },
            .other => log.warn("{s}: skipped (not a file)", .{entry.path}),
        }
    }
    return files;
}

// ─── The per-user data directory ─────────────────────────────────────────────

/// The environment the data directory is read from. `null` fields are unset.
/// (The editor's `user_paths.zig` does the same for its own config directory;
/// this layer cannot import it — `src/package/` is core-only.)
pub const Env = struct {
    /// `LOCALAPPDATA` (Windows).
    local_app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_DATA_HOME` (POSIX).
    xdg_data_home: ?[]const u8 = null,
};

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty. (Zig master keeps the real
/// environment in `std.process.Init`, which only the binary holds.)
fn processEnviron() std.process.Environ {
    if (is_windows) return .{ .block = .global };
    if (builtin.link_libc) {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        return .{ .block = .{ .slice = slice } };
    }
    return .empty;
}

/// `%LOCALAPPDATA%\zigame\games` / `$XDG_DATA_HOME/zigame/games` /
/// `~/.local/share/zigame/games`, or null when nothing says where. Caller frees.
pub fn gamesDirWith(allocator: Allocator, env: Env) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.local_app_data)) |local| return join(allocator, &.{ local, app_dir_name, games_dir_name });
        if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, "AppData", "Local", app_dir_name, games_dir_name });
        return null;
    }
    if (nonEmpty(env.xdg_data_home)) |xdg| return join(allocator, &.{ xdg, app_dir_name, games_dir_name });
    if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, ".local", "share", app_dir_name, games_dir_name });
    return null;
}

/// `gamesDirWith` for the running process. Caller frees.
pub fn gamesDir(allocator: Allocator) ?[]u8 {
    var map = processEnviron().createMap(allocator) catch return null;
    defer map.deinit();
    return gamesDirWith(allocator, .{
        .local_app_data = map.get("LOCALAPPDATA"),
        .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_data_home = map.get("XDG_DATA_HOME"),
    });
}

/// `<games dir>/<Name>-<id>`, the folder one payload unpacks into.
pub fn extractionDirIn(allocator: Allocator, games: []const u8, bundle_name: []const u8, id: []const u8) ![]u8 {
    const folder = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ bundle_name, id });
    defer allocator.free(folder);
    return std.fs.path.join(allocator, &.{ games, folder });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn join(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}
