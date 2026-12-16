//! **A package's content hash** — the number `project.json` pins a package to
//! and every load checks the files against (docs/PROJECT_FORMAT.md →
//! "Packages").
//!
//! `sha256-<64 hex>` over every file under the package's folder:
//!
//! ```
//! outer = SHA-256( for each file, sorted by path:  path  0x00  SHA-256(contents) )
//! ```
//!
//! - **Paths are relative, `/`-separated and sorted byte-wise**, so the same
//!   tree hashes the same on every machine and in every walk order.
//! - **A line ending is not content.** Every `\r\n` is read as `\n` before the
//!   inner hash: git on a machine with `core.autocrlf=true` checks a clone out
//!   with CRLF endings, and a package must not read as "modified" because of
//!   the machine it was cloned onto. (A binary file with a CR-LF pair in it is
//!   hashed the same way on every machine too — the rule is only ever "the same
//!   bytes, the same number".)
//! - **`.git` is never part of a package** (at any depth), and neither is a
//!   symlink: a package is plain files, and a link could point anywhere.
//!
//! The same function hashes a tree on disk (`ofDir`) and a list of files in
//! memory (`ofFiles`, the packages this engine carries), so a package laid down
//! from the binary hashes exactly as it will read back from disk.
const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The hash's spelling starts with this.
pub const prefix = "sha256-";
/// Bytes of a hash's text.
pub const text_len = prefix.len + Sha256.digest_length * 2;
/// A hash, spelled.
pub const Hash = [text_len]u8;

/// Most files one package may hold.
pub const max_files: usize = 4096;
/// Largest file one package may hold.
pub const max_file_bytes: usize = 64 * 1024 * 1024;
/// Deepest folder nesting walked.
pub const max_depth: usize = 24;

/// Why a folder could not be hashed.
pub const Error = error{
    /// More than `max_files` files.
    TooManyFiles,
    /// A file over `max_file_bytes`.
    FileTooLarge,
    /// Folders nested deeper than `max_depth`.
    TooDeep,
    /// The folder or one of its files could not be read.
    ReadFailed,
    OutOfMemory,
};

/// One file of a package held in memory: a `/`-separated relative path.
pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

/// Whether `text` is a well-formed hash: `sha256-` and 64 lower-case hex digits.
pub fn isWellFormed(text: []const u8) bool {
    if (text.len != text_len or !std.mem.startsWith(u8, text, prefix)) return false;
    for (text[prefix.len..]) |byte| {
        const hex = std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f');
        if (!hex) return false;
    }
    return true;
}

/// The hash of the files in memory (the order they come in does not matter).
pub fn ofFiles(allocator: Allocator, files: []const File) error{OutOfMemory}!Hash {
    const order = try allocator.alloc(usize, files.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, files, struct {
        fn lessThan(list: []const File, left: usize, right: usize) bool {
            return std.mem.lessThan(u8, list[left].path, list[right].path);
        }
    }.lessThan);
    var outer = Sha256.init(.{});
    for (order) |index| {
        const file = files[index];
        outer.update(file.path);
        outer.update(&.{0});
        const inner = contentsDigest(file.contents);
        outer.update(&inner);
    }
    return spell(outer.finalResult());
}

/// The hash of every file under `dir_path` (absolute or cwd-relative).
pub fn ofDir(allocator: Allocator, io: std.Io, dir_path: []const u8) Error!Hash {
    const paths = try listFiles(allocator, io, dir_path);
    defer freeList(allocator, paths);
    var root = Dir.cwd().openDir(io, dir_path, .{}) catch return error.ReadFailed;
    defer root.close(io);
    var outer = Sha256.init(.{});
    for (paths) |rel| {
        const bytes = root.readFileAlloc(io, rel, allocator, .limited(max_file_bytes)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.FileTooLarge,
            else => error.ReadFailed,
        };
        defer allocator.free(bytes);
        outer.update(rel);
        outer.update(&.{0});
        const inner = contentsDigest(bytes);
        outer.update(&inner);
    }
    return spell(outer.finalResult());
}

/// Every regular file under `dir_path`, as `/`-separated paths relative to it,
/// sorted byte-wise; `.git` folders and symlinks are left out. A folder that
/// does not exist is `ReadFailed`. Free with `freeList`.
pub fn listFiles(allocator: Allocator, io: std.Io, dir_path: []const u8) Error![][]u8 {
    var root = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return error.ReadFailed;
    defer root.close(io);
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    try walk(allocator, io, root, "", 0, &paths);
    std.mem.sort([]u8, paths.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    return paths.toOwnedSlice(allocator);
}

/// Free a list from `listFiles`.
pub fn freeList(allocator: Allocator, list: []const []const u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn walk(allocator: Allocator, io: std.Io, dir: Dir, rel: []const u8, depth: usize, paths: *std.ArrayList([]u8)) Error!void {
    if (depth > max_depth) return error.TooDeep;
    var iterator = dir.iterate();
    while (iterator.next(io) catch return error.ReadFailed) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        const child = if (rel.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, entry.name });
        switch (entry.kind) {
            .file => {
                if (paths.items.len == max_files) {
                    allocator.free(child);
                    return error.TooManyFiles;
                }
                paths.append(allocator, child) catch |err| {
                    allocator.free(child);
                    return err;
                };
            },
            .directory => {
                defer allocator.free(child);
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch return error.ReadFailed;
                defer sub.close(io);
                try walk(allocator, io, sub, child, depth + 1, paths);
            },
            // A link could point anywhere; a device or a pipe is not a file.
            else => allocator.free(child),
        }
    }
}

/// SHA-256 of `bytes` with every `\r\n` read as `\n`.
fn contentsDigest(bytes: []const u8) [Sha256.digest_length]u8 {
    var hasher = Sha256.init(.{});
    var start: usize = 0;
    var index: usize = 0;
    while (index + 1 < bytes.len) : (index += 1) {
        if (bytes[index] == '\r' and bytes[index + 1] == '\n') {
            hasher.update(bytes[start..index]);
            start = index + 1;
        }
    }
    hasher.update(bytes[start..]);
    return hasher.finalResult();
}

fn spell(digest: [Sha256.digest_length]u8) Hash {
    var out: Hash = undefined;
    @memcpy(out[0..prefix.len], prefix);
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(out[prefix.len..], &hex);
    return out;
}

test {
    _ = @import("content_hash_tests.zig");
}
