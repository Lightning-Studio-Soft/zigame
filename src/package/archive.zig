//! A minimal **ustar** (POSIX.1-1988 tar) writer and streaming reader: the
//! container `zigame build --single-file` appends to the launcher executable.
//!
//! Why tar and not a format of our own: it is the simplest container that
//! streams one file at a time in both directions, it needs no compression (the
//! payload is game data, and a shipped executable should start now rather than
//! after inflating), and — the argument that settled it — a bundle stuck inside
//! an `.exe` can still be recovered with tools everyone already has:
//!
//! ```
//! tail -c +<offset+1> "My Game.exe" | head -c <length> | tar tvf -
//! ```
//!
//! What is written: regular files only, `mode` reduced to "executable or not",
//! `mtime`/`uid`/`gid` zeroed and the entries sorted by path, so the same
//! bundle always produces the same bytes — and therefore the same payload
//! digest, which is what names the extraction folder (`single_file.zig`).
//!
//! Limits, all reported rather than silently truncated:
//!   * a path is at most `max_path_len` bytes (100 in the `name` field, or a
//!     `prefix/name` split at a `/` with at most 155 bytes before it);
//!   * an entry is at most `max_entry_size` (what 11 octal digits describe);
//!   * `..`, absolute paths and Windows drive letters are refused on **both**
//!     sides — an archive read out of our own executable is still treated as
//!     untrusted input, because a "zip slip" writes outside the target folder.
const std = @import("std");

/// Every tar structure is a whole number of these.
pub const block_size = 512;

/// The `name` field; a longer path must be split into `prefix` + `name`.
pub const max_name_len = 100;

/// The `prefix` field (ustar's answer to long paths).
pub const max_prefix_len = 155;

/// Longest path this archive can carry: `prefix` + `/` + `name`.
pub const max_path_len = max_prefix_len + 1 + max_name_len;

/// Largest entry the 11-octal-digit size field can describe (8 GiB - 1).
pub const max_entry_size: u64 = (1 << 33) - 1;

/// Field offsets inside a header block (`man 5 tar`).
const name_offset = 0;
const mode_offset = 100;
const uid_offset = 108;
const gid_offset = 116;
const size_offset = 124;
const mtime_offset = 136;
const checksum_offset = 148;
const checksum_len = 8;
const type_offset = 156;
const magic_offset = 257;
const prefix_offset = 345;

const ustar_magic = "ustar\x00";
const ustar_version = "00";

/// File modes written: the executable bit is the only permission a game bundle
/// needs to carry across platforms.
const mode_file = 0o644;
const mode_executable = 0o755;

/// What an entry is. The single-file payload writes no directories (extraction
/// creates parent folders); a `.deb`'s data does (`Writer.writeDirectory`),
/// because dpkg creates no folder it is not told about.
pub const Kind = enum { file, directory, other };

/// A header read from an archive. `path` borrows the reader's buffer and stays
/// valid until the next call to `Reader.next`.
pub const Entry = struct {
    path: []const u8,
    size: u64,
    kind: Kind,
    executable: bool,
};

/// The refusals this module names itself; the rest belong to the stream
/// (`error.WriteFailed`, `error.ReadFailed`, `error.EndOfStream`).
pub const Error = error{
    /// The path does not fit `prefix` + `/` + `name`.
    PathTooLong,
    /// Empty, absolute, a drive letter, or holding a `..` component.
    UnsafePath,
    /// The entry is larger than the size field can describe.
    EntryTooLarge,
    /// A header's checksum or a numeric field does not hold up.
    CorruptArchive,
};

// ─── Writing ─────────────────────────────────────────────────────────────────

/// Writes ustar entries into any `std.Io.Writer` (a file, a buffer, a hashing
/// wrapper). The caller owns the writer and flushes it; `finish` writes the two
/// zero blocks that end an archive.
pub const Writer = struct {
    out: *std.Io.Writer,
    /// Entries written so far (the build summary prints it).
    files: usize = 0,
    /// Bytes of file content written (headers and padding excluded).
    content_bytes: u64 = 0,

    pub const WriteError = Error || std.Io.Writer.Error;
    pub const StreamError = WriteError || std.Io.Reader.StreamError;

    /// One entry whose contents are already in memory.
    pub fn writeBytes(self: *Writer, path: []const u8, bytes: []const u8, executable: bool) WriteError!void {
        try self.writeHeader(path, bytes.len, executable);
        try self.out.writeAll(bytes);
        try self.writePadding(bytes.len);
        self.files += 1;
        self.content_bytes += bytes.len;
    }

    /// One entry of exactly `size` bytes streamed from `source` (a file
    /// reader): the contents never pass through memory whole.
    pub fn writeStream(self: *Writer, path: []const u8, size: u64, source: *std.Io.Reader, executable: bool) StreamError!void {
        try self.writeHeader(path, size, executable);
        try source.streamExact64(self.out, size);
        try self.writePadding(size);
        self.files += 1;
        self.content_bytes += size;
    }

    /// A directory entry, mode 0755. `path` ends in `/` by convention
    /// (`./opt/my-game/`); it is not counted in `files`.
    pub fn writeDirectory(self: *Writer, path: []const u8) WriteError!void {
        var header: [block_size]u8 = undefined;
        try buildEntryHeader(&header, path, 0, mode_executable, '5');
        try self.out.writeAll(&header);
    }

    /// End the archive: the two zero blocks every tar reader expects.
    pub fn finish(self: *Writer) std.Io.Writer.Error!void {
        try self.out.splatByteAll(0, block_size * 2);
    }

    fn writeHeader(self: *Writer, path: []const u8, size: u64, executable: bool) WriteError!void {
        var header: [block_size]u8 = undefined;
        try buildHeader(&header, path, size, executable);
        try self.out.writeAll(&header);
    }

    fn writePadding(self: *Writer, size: u64) std.Io.Writer.Error!void {
        const remainder: usize = @intCast(size % block_size);
        if (remainder != 0) try self.out.splatByteAll(0, block_size - remainder);
    }
};

/// Fill a 512-byte header block for a regular file.
pub fn buildHeader(header: *[block_size]u8, path: []const u8, size: u64, executable: bool) Error!void {
    return buildEntryHeader(header, path, size, if (executable) mode_executable else mode_file, '0');
}

/// A header of any type (`'0'` a file, `'5'` a directory) with this mode.
fn buildEntryHeader(header: *[block_size]u8, path: []const u8, size: u64, mode: u64, type_flag: u8) Error!void {
    try validatePath(path);
    if (size > max_entry_size) return Error.EntryTooLarge;
    const split = try splitPath(path);

    @memset(header, 0);
    @memcpy(header[name_offset..][0..split.name.len], split.name);
    @memcpy(header[prefix_offset..][0..split.prefix.len], split.prefix);
    writeOctal(header[mode_offset..][0..8], mode);
    writeOctal(header[uid_offset..][0..8], 0);
    writeOctal(header[gid_offset..][0..8], 0);
    writeOctal(header[size_offset..][0..12], size);
    // Zero mtime on purpose: the same bundle must produce the same bytes.
    writeOctal(header[mtime_offset..][0..12], 0);
    header[type_offset] = type_flag;
    @memcpy(header[magic_offset..][0..ustar_magic.len], ustar_magic);
    @memcpy(header[magic_offset + ustar_magic.len ..][0..ustar_version.len], ustar_version);

    // The checksum is computed with its own field read as spaces, then written
    // as six octal digits, a NUL and a space (what every reader accepts).
    @memset(header[checksum_offset..][0..checksum_len], ' ');
    const sum = checksum(header);
    writeOctal(header[checksum_offset..][0..7], sum);
    header[checksum_offset + 7] = ' ';
}

/// `prefix` + `name`: ustar's way of carrying a path longer than 100 bytes.
const Split = struct {
    prefix: []const u8 = "",
    name: []const u8,
};

fn splitPath(path: []const u8) Error!Split {
    if (path.len <= max_name_len) return .{ .name = path };
    if (path.len > max_path_len) return Error.PathTooLong;
    // The split falls on a `/`; the tail must fit `name` and the head `prefix`.
    // Start where `prefix` can still hold everything before it.
    var index: usize = if (path.len > max_prefix_len) path.len - max_prefix_len else 0;
    while (index < path.len) : (index += 1) {
        if (path[index] != '/') continue;
        const prefix = path[0..index];
        const name = path[index + 1 ..];
        if (prefix.len <= max_prefix_len and name.len <= max_name_len and name.len > 0) {
            return .{ .prefix = prefix, .name = name };
        }
    }
    return Error.PathTooLong;
}

/// A path an archive may carry: relative, `/`-separated, no `..`, no drive
/// letter, no `:` anywhere (an NTFS stream: `game/save:hidden`), no NUL, and
/// no segment ending in a dot or a space (Windows renames those) — the rule
/// `gltf.externalPath` holds a model's URIs to. Enforced when writing *and*
/// when extracting.
pub fn validatePath(path: []const u8) Error!void {
    if (path.len == 0) return Error.UnsafePath;
    if (path.len > max_path_len) return Error.PathTooLong;
    if (path[0] == '/' or path[0] == '\\') return Error.UnsafePath;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return Error.UnsafePath;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return Error.UnsafePath;
        // `.` itself names the folder it is in (a .deb's `./opt/...`); any
        // other segment ending in a dot or a space is one Windows renames.
        if (component.len > 0 and !std.mem.eql(u8, component, ".") and
            (component[component.len - 1] == '.' or component[component.len - 1] == ' ')) return Error.UnsafePath;
    }
}

/// Everything `buildHeader` will insist on, without writing anything: the
/// packer checks each path here, where it can still name the file that is too
/// long, instead of half way through an archive.
pub fn checkPath(path: []const u8) Error!void {
    try validatePath(path);
    _ = try splitPath(path);
}

/// Right-aligned octal digits, zero padded, with a trailing NUL.
fn writeOctal(field: []u8, value: u64) void {
    @memset(field, '0');
    field[field.len - 1] = 0;
    var rest = value;
    var index = field.len - 1;
    while (index > 0) {
        index -= 1;
        field[index] = '0' + @as(u8, @intCast(rest % 8));
        rest /= 8;
        if (rest == 0) break;
    }
}

/// The unsigned sum of every byte, the checksum field itself read as spaces.
fn checksum(header: *const [block_size]u8) u32 {
    var sum: u32 = 0;
    for (header, 0..) |byte, index| {
        const counted: u8 = if (index >= checksum_offset and index < checksum_offset + checksum_len) ' ' else byte;
        sum += counted;
    }
    return sum;
}

fn parseOctal(field: []const u8) Error!u64 {
    const trimmed = std.mem.trim(u8, std.mem.sliceTo(field, 0), " ");
    if (trimmed.len == 0) return 0;
    return std.fmt.parseInt(u64, trimmed, 8) catch Error.CorruptArchive;
}

// ─── Reading ─────────────────────────────────────────────────────────────────

/// Streams an archive one entry at a time out of any `std.Io.Reader`. An
/// entry's contents are read (or skipped) before the next header, so a 3 GB
/// archive costs one buffer, not 3 GB.
pub const Reader = struct {
    in: *std.Io.Reader,
    /// The current entry's path (`prefix` and `name` joined here).
    path_buffer: [max_path_len]u8 = undefined,
    /// Content bytes of the current entry not yet read.
    pending: u64 = 0,
    /// Padding after the current entry's content.
    padding: usize = 0,

    pub const NextError = Error || std.Io.Reader.Error;
    pub const StreamError = std.Io.Reader.StreamError;

    /// The next entry, or null at the end of the archive. Anything left unread
    /// from the previous entry is skipped first.
    pub fn next(self: *Reader) NextError!?Entry {
        try self.finishEntry();
        const header = try self.in.takeArray(block_size);
        if (isZeroBlock(header)) return null;

        const stored = try parseOctal(header[checksum_offset..][0..checksum_len]);
        var probe: [block_size]u8 = header.*;
        @memset(probe[checksum_offset..][0..checksum_len], ' ');
        if (stored != checksum(&probe)) return Error.CorruptArchive;

        const name = std.mem.sliceTo(header[name_offset..][0..max_name_len], 0);
        const prefix = std.mem.sliceTo(header[prefix_offset..][0..max_prefix_len], 0);
        var length: usize = 0;
        if (prefix.len > 0) {
            @memcpy(self.path_buffer[0..prefix.len], prefix);
            length = prefix.len;
            self.path_buffer[length] = '/';
            length += 1;
        }
        if (length + name.len > self.path_buffer.len) return Error.PathTooLong;
        @memcpy(self.path_buffer[length..][0..name.len], name);
        length += name.len;
        const path = self.path_buffer[0..length];
        try validatePath(path);

        const size = try parseOctal(header[size_offset..][0..12]);
        const mode = try parseOctal(header[mode_offset..][0..8]);
        const kind: Kind = switch (header[type_offset]) {
            '0', 0 => Kind.file,
            '5' => Kind.directory,
            else => Kind.other,
        };
        self.pending = if (kind == .file) size else 0;
        self.padding = paddingFor(self.pending);
        return .{
            .path = path,
            .size = self.pending,
            .kind = kind,
            .executable = mode & 0o100 != 0,
        };
    }

    /// Write the current entry's contents into `out`. Call it at most once per
    /// entry; `next` skips whatever is left.
    pub fn streamEntry(self: *Reader, out: *std.Io.Writer) StreamError!void {
        const size = self.pending;
        self.pending = 0;
        try self.in.streamExact64(out, size);
    }

    /// Skip the rest of the current entry, its padding included.
    fn finishEntry(self: *Reader) std.Io.Reader.Error!void {
        if (self.pending > 0) {
            try self.in.discardAll64(self.pending);
            self.pending = 0;
        }
        if (self.padding > 0) {
            try self.in.discardAll(self.padding);
            self.padding = 0;
        }
    }
};

fn paddingFor(size: u64) usize {
    const remainder: usize = @intCast(size % block_size);
    return if (remainder == 0) 0 else block_size - remainder;
}

fn isZeroBlock(block: *const [block_size]u8) bool {
    for (block) |byte| {
        if (byte != 0) return false;
    }
    return true;
}
