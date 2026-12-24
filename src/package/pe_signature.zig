//! **A game never ships the engine's own signature** (docs/PACKAGING.md ->
//! "What `zigame build` does with it").
//!
//! A release's `zigame.exe` can be signed, and `zigame build` makes a game's
//! launcher from a copy of it: another icon, another version, another
//! subsystem, a payload at its end. Each of those voids the signature, and a
//! signature that does not hold is worse than none: Windows and virus
//! scanners take the file for one that was tampered with, and it would still
//! name the engine's publisher on somebody else's game. So the copy loses the
//! signature first, before anything else is changed, and whoever signs their
//! games signs a program that carries none.
//!
//! What goes is what `signtool` added, and nothing else:
//!
//!   * the certificate table, which ends the file, and the up to seven zero
//!     bytes that `signtool` put before it (it starts at a multiple of 8);
//!   * the data directory's entry that points at it (entry 4, whose "address"
//!     is a file offset);
//!   * the optional header's `CheckSum`, which signing sets. 0 means that the
//!     file has none, as the engine's has before it is signed.
//!
//! So the result is, byte for byte, the program that was signed. A program
//! without a signature is not written to at all.
//!
//! `plan` is a pure function over the file's first bytes and its length, safe
//! on any input: every number the file supplies is checked with
//! `util/span.zig`'s `fits` before it is used (the fuzz target `pe_header`
//! holds it to that).
const std = @import("std");
const pe_subsystem = @import("pe_subsystem.zig");
const single_file = @import("single_file.zig");
const span = @import("../util/span.zig");

const Dir = std.Io.Dir;

/// `IMAGE_DIRECTORY_ENTRY_SECURITY`: which data directory names the table.
const security_directory = 4;
/// Size of a data directory's entry: an address and a size, each a `u32`.
const entry_len = 8;
/// `SizeOfHeaders` and `CheckSum` within the optional header: the same place
/// in PE32 and PE32+.
const headers_size_offset = 60;
const checksum_offset = 64;
/// Where the data directories start in a PE32 and in a PE32+ optional header.
/// Their count is the `u32` right before.
const pe32_directories = 96;
const pe32_plus_directories = 112;
const pe32_magic: u16 = 0x10B;
/// Size of a section header.
const section_len = 40;

pub const Error = error{
    /// The table that the headers name does not end the file, or starts inside
    /// the program: the file was changed after it was signed, or cut short.
    SignatureDamaged,
    /// The headers end further in than `pe_subsystem.max_header_bytes`.
    HeaderTruncated,
};

/// What of a signed program goes.
pub const Cut = struct {
    /// Where the certificate table starts: what is before it stays.
    size: u64,
    /// File offset of the directory entry to clear (`entry_len` bytes).
    security_entry: usize,
    /// File offset of the checksum to clear (4 bytes).
    checksum: usize,
};

/// What to take off the program whose first bytes are `head` and whose length
/// is `size`; null when it carries no signature or is no Windows program.
pub fn plan(head: []const u8, size: u64) Error!?Cut {
    // Whether it is a program at all is not asked here (`pe_subsystem.check`).
    const field = pe_subsystem.locate(head) catch return null;
    const optional = field.optional_header;
    const magic = std.mem.readInt(u16, head[optional..][0..2], .little);
    const directories: usize = if (magic == pe32_magic) pe32_directories else pe32_plus_directories;
    const entry_at = directories + security_directory * entry_len;

    // The COFF header's last fields: `SizeOfOptionalHeader`, characteristics.
    const optional_size = std.mem.readInt(u16, head[optional - 4 ..][0..2], .little);
    if (optional_size < entry_at + entry_len) return null; // no room for the entry, so none
    if (!span.fits(usize, optional, entry_at + entry_len, head.len)) return Error.HeaderTruncated;
    if (std.mem.readInt(u32, head[optional + directories - 4 ..][0..4], .little) <= security_directory) return null;

    const entry = optional + entry_at;
    const table: u64 = std.mem.readInt(u32, head[entry..][0..4], .little);
    const table_len: u64 = std.mem.readInt(u32, head[entry + 4 ..][0..4], .little);
    if (table == 0 or table_len == 0) return null;
    if (!span.fits(u64, table, table_len, size) or table_len != size - table) return Error.SignatureDamaged;

    // Everything the program is made of ends before its signature.
    const headers_size: u64 = std.mem.readInt(u32, head[optional + headers_size_offset ..][0..4], .little);
    if (table < entry + entry_len or table < headers_size) return Error.SignatureDamaged;
    const section_count: usize = std.mem.readInt(u16, head[optional - 18 ..][0..2], .little);
    const sections = optional + optional_size;
    if (!span.fits(usize, sections, section_count * section_len, head.len)) return Error.HeaderTruncated;
    for (0..section_count) |index| {
        const section = head[sections + index * section_len ..][0..section_len];
        const raw_len: u64 = std.mem.readInt(u32, section[16..20], .little);
        const raw_at: u64 = std.mem.readInt(u32, section[20..24], .little);
        if (raw_len != 0 and !span.fits(u64, raw_at, raw_len, table)) return Error.SignatureDamaged;
    }
    return .{ .size = table, .security_entry = entry, .checksum = optional + checksum_offset };
}

/// Clear in `head` what pointed at the signature. The caller cuts the file.
pub fn clear(head: []u8, cut: Cut) void {
    @memset(head[cut.security_entry..][0..entry_len], 0);
    @memset(head[cut.checksum..][0..4], 0);
}

/// One sentence per refusal, for `zigame build`'s report.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        Error.SignatureDamaged => "the zigame that this game would be made from was changed after it was signed (its signature does not end the file), so it is not shipped as a game; download zigame again",
        Error.HeaderTruncated => pe_subsystem.describe(pe_subsystem.Error.HeaderTruncated),
    };
}

/// `plan` on a file: what `zigame build` asks of a launcher before it writes
/// anything. Returns whether the file is signed.
pub fn checkFile(io: std.Io, path: []const u8) !bool {
    const file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var head: [pe_subsystem.max_header_bytes]u8 = undefined;
    const read = try file.readPositionalAll(io, &head, 0);
    return try plan(head[0..read], (try file.stat(io)).size) != null;
}

/// Take the signature off the program at `path`, in place: only ever a copy.
/// Returns the file's new length, or null when it had no signature and nothing
/// was written.
pub fn removeFile(io: std.Io, path: []const u8) !?u64 {
    const file = try Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var head: [pe_subsystem.max_header_bytes]u8 = undefined;
    const read = try file.readPositionalAll(io, &head, 0);
    const cut = try plan(head[0..read], size) orelse return null;
    const end = try withoutPadding(io, file, size, cut.size);
    clear(head[0..read], cut);
    try file.writePositionalAll(io, head[cut.security_entry..][0..entry_len], cut.security_entry);
    try file.writePositionalAll(io, head[cut.checksum..][0..4], cut.checksum);
    try file.setLength(io, end);
    return end;
}

/// Where the program ended before `signtool` padded it for the table at
/// `table`: fewer than `single_file.signature_alignment` zero bytes after the
/// end of its image. Anything else there (a single file's payload) stays.
fn withoutPadding(io: std.Io, file: std.Io.File, size: u64, table: u64) !u64 {
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const end = (try single_file.readImage(&reader, size)).end orelse return table;
    if (end >= table or table - end >= single_file.signature_alignment) return table;
    var padding: [single_file.signature_alignment]u8 = undefined;
    const count: usize = @intCast(table - end);
    if (try file.readPositionalAll(io, padding[0..count], end) != count) return table;
    return if (std.mem.allEqual(u8, padding[0..count], 0)) end else table;
}
