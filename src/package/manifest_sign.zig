//! **Signing the update manifest** — Ed25519 over the canonical `latest.json`
//! (the rule (5), docs/PACKAGING.md → "Updates").
//!
//! A game that downloads a new copy of itself trusts whoever wrote the manifest
//! it read. TLS proves the *host*; a signature proves the *publisher*, which is
//! what survives a hijacked bucket, a stale CDN edge or an HTTP mirror. So:
//!
//!   * `zigame build <dir> --new-update-key` writes the secret to
//!     `<project>/.zigame/update-key.secret` (`.zigame/` is in the `.gitignore`
//!     every project is created with, so it is never committed) and prints the
//!     **public** key;
//!   * `zigame build <dir> --update <base-url>` signs the manifest with that
//!     secret when it is there, and bakes the public key into the launch file;
//!   * a launched game verifies before it believes a version number. A manifest
//!     with no signature, while a public key is configured, is **ignored** —
//!     never "unsigned means unrestricted" (`update.zig`).
//!
//! What is signed is the **canonical form** of the manifest: the same JSON with
//! the `signature` member removed, every object's keys sorted, and no
//! whitespace (`update.canonicalize`). Two publishers' JSON writers can then
//! disagree about spacing and key order and still produce the same bytes to
//! sign.
//!
//! The stored secret is the Ed25519 **seed** (32 bytes), which is what the
//! standard library recommends keeping: the key pair is recomputed from it, and
//! the public half is written beside it only so a human can read it back
//! without running anything.
const std = @import("std");
const whole_file = @import("../util/whole_file.zig");
const log = @import("../util/log.zig").scoped(.build);

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;

/// Ed25519, exactly as the standard library implements it.
pub const Ed25519 = std.crypto.sign.Ed25519;

/// Directory inside a project the secret lives in (git-ignored by `zigame new`).
pub const key_dir = ".zigame";

/// File name of the secret inside `key_dir`.
pub const secret_file_name = "update-key.secret";

/// Project-relative path of the secret.
pub const secret_path = key_dir ++ "/" ++ secret_file_name;

/// Value of `zigame_update_key`; a different one is not this format.
pub const format_version: u32 = 1;

/// Largest secret file `parseSecret` accepts (it is two base64 strings).
pub const max_secret_bytes: usize = 4 * 1024;

/// Base64 of a 32-byte public key: 44 characters.
pub const public_text_len = base64.Encoder.calcSize(Ed25519.PublicKey.encoded_length);

/// Base64 of a 64-byte signature: 88 characters.
pub const signature_text_len = base64.Encoder.calcSize(Ed25519.Signature.encoded_length);

/// A public key in the form it travels in (base64, no line breaks).
pub const PublicText = [public_text_len]u8;

/// A signature in the form it travels in (base64, no line breaks).
pub const SignatureText = [signature_text_len]u8;

pub const Error = error{
    /// Not base64, or the wrong number of bytes for this kind of key.
    MalformedKey,
    /// Not base64, or not 64 bytes.
    MalformedSignature,
    /// The signature does not belong to this message and this key.
    BadSignature,
};

/// The secret file's shape. The seed is the 32 bytes everything else is derived
/// from; `public` is written for the human reading the file.
pub const SecretFile = struct {
    zigame_update_key: u32 = 0,
    algorithm: []const u8 = "ed25519",
    /// Base64 of the 32-byte seed. **Never publish this.**
    seed: []const u8 = "",
    /// Base64 of the 32-byte public key, for reference.
    public: []const u8 = "",
};

/// A new random key pair from the system's entropy.
pub fn generate(io: std.Io) Ed25519.KeyPair {
    return Ed25519.KeyPair.generate(io);
}

/// The key pair a seed produces. The same seed always gives the same keys,
/// which is what makes the secret file the whole of the secret.
pub fn fromSeed(seed: [Ed25519.KeyPair.seed_length]u8) Error!Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(seed) catch return Error.MalformedKey;
}

/// The public key as base64.
pub fn publicText(pair: Ed25519.KeyPair) PublicText {
    var text: PublicText = undefined;
    _ = base64.Encoder.encode(&text, &pair.public_key.toBytes());
    return text;
}

/// A base64 public key back to bytes.
pub fn parsePublic(text: []const u8) Error!Ed25519.PublicKey {
    var bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    decodeExact(&bytes, text) catch return Error.MalformedKey;
    return Ed25519.PublicKey.fromBytes(bytes) catch return Error.MalformedKey;
}

/// Sign `message` (the canonical manifest) and return the base64 signature.
/// Deterministic: the same message and key always give the same signature, so a
/// rebuilt manifest is byte-identical and a mirror can be compared.
pub fn sign(pair: Ed25519.KeyPair, message: []const u8) Error!SignatureText {
    const signature = pair.sign(message, null) catch return Error.MalformedKey;
    var text: SignatureText = undefined;
    _ = base64.Encoder.encode(&text, &signature.toBytes());
    return text;
}

/// Check a base64 signature over `message` against a base64 public key.
/// `error.BadSignature` is the answer to "someone changed the manifest".
pub fn verify(message: []const u8, signature_text: []const u8, public_key_text: []const u8) Error!void {
    const public_key = try parsePublic(public_key_text);
    var bytes: [Ed25519.Signature.encoded_length]u8 = undefined;
    decodeExact(&bytes, signature_text) catch return Error.MalformedSignature;
    const signature = Ed25519.Signature.fromBytes(bytes);
    signature.verify(message, public_key) catch return Error.BadSignature;
}

/// Base64 into a buffer whose length is the answer: a longer or shorter input
/// is a malformed key, never a truncated one.
fn decodeExact(out: []u8, text: []const u8) !void {
    if (text.len != base64.Encoder.calcSize(out.len)) return error.WrongLength;
    try base64.Decoder.decode(out, text);
}

/// The secret file's contents for a key pair: JSON, one key per line, with the
/// warning a human needs when they open it. Caller frees.
pub fn renderSecret(allocator: Allocator, pair: Ed25519.KeyPair) error{OutOfMemory}![]u8 {
    const seed = pair.secret_key.seed();
    var seed_text: [base64.Encoder.calcSize(Ed25519.KeyPair.seed_length)]u8 = undefined;
    _ = base64.Encoder.encode(&seed_text, &seed);
    const public = publicText(pair);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(SecretFile{
        .zigame_update_key = format_version,
        .seed = &seed_text,
        .public = &public,
    }, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const ParseSecretError = Error || error{
    /// Not JSON, or not a `zigame_update_key` file.
    NotAKeyFile,
    OutOfMemory,
};

/// Read back what `renderSecret` wrote.
pub fn parseSecret(allocator: Allocator, bytes: []const u8) ParseSecretError!Ed25519.KeyPair {
    var parsed = std.json.parseFromSlice(SecretFile, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ParseSecretError.NotAKeyFile,
    };
    defer parsed.deinit();
    if (parsed.value.zigame_update_key != format_version) return ParseSecretError.NotAKeyFile;
    if (!std.mem.eql(u8, parsed.value.algorithm, "ed25519")) return ParseSecretError.NotAKeyFile;

    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    decodeExact(&seed, parsed.value.seed) catch return Error.MalformedKey;
    return fromSeed(seed);
}

/// Load the project's signing key, or null when there is none. A file that is
/// there but unreadable is an error: silently building an unsigned manifest
/// because the key could not be parsed is how an update goes out unsigned.
pub fn loadSecret(allocator: Allocator, io: std.Io, project_dir: []const u8) !?Ed25519.KeyPair {
    const path = try std.fs.path.join(allocator, &.{ project_dir, key_dir, secret_file_name });
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_secret_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |other| return other,
    };
    defer allocator.free(bytes);
    return try parseSecret(allocator, bytes);
}

/// **The project's key while git writes the project's files.** Where a history holds
/// it all the same (a `git add -f`, an older zigame), an Undo, a rollback, a switch
/// or a merge deletes it from the disk or writes an older one over it, and nobody
/// else may have it. `hold` it before, `putBack` after, however that ended.
pub const HeldSecret = struct {
    allocator: Allocator,
    io: std.Io,
    path: []u8,
    /// Null: there is none, or it could not be read.
    bytes: ?[]u8,

    pub fn hold(allocator: Allocator, io: std.Io, project_dir: []const u8) error{OutOfMemory}!HeldSecret {
        const path = try std.fs.path.join(allocator, &.{ project_dir, key_dir, secret_file_name });
        errdefer allocator.free(path);
        const bytes = whole_file.read(allocator, io, path, max_secret_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unread: {
                log.warn("{s} could not be read ({s}): if the history holds it, this may take it from the disk", .{ path, @errorName(err) });
                break :unread null;
            },
        };
        return .{ .allocator = allocator, .io = io, .path = path, .bytes = bytes };
    }

    pub fn putBack(self: HeldSecret) void {
        defer self.allocator.free(self.path);
        const bytes = self.bytes orelse return;
        defer self.allocator.free(bytes);
        if (whole_file.read(self.allocator, self.io, self.path, max_secret_bytes) catch null) |now| {
            defer self.allocator.free(now);
            if (std.mem.eql(u8, now, bytes)) return;
        }
        self.write(bytes) catch |err| return log.err("the key that signs the game's updates is gone from {s} and could not be put back ({s}): the history still holds it, `git log --all -- {s}` says where", .{ self.path, @errorName(err), secret_path });
        log.warn("{s} stays as it was: it signs the game's updates, and no history takes it from the disk", .{self.path});
    }

    fn write(self: HeldSecret, bytes: []const u8) !void {
        // Git takes a folder away with the last file in it.
        if (std.fs.path.dirname(self.path)) |folder| try std.Io.Dir.cwd().createDirPath(self.io, folder);
        try whole_file.replace(self.io, self.path, bytes, .{ .private = true });
    }
};

/// Write a fresh key into `<project>/.zigame/update-key.secret`, refusing to
/// overwrite one that is already there (a lost signing key means every
/// installed copy of the game stops accepting updates).
pub fn writeSecret(allocator: Allocator, io: std.Io, project_dir: []const u8, pair: Ed25519.KeyPair) !void {
    const dir = try std.fs.path.join(allocator, &.{ project_dir, key_dir });
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, secret_file_name });
    defer allocator.free(path);
    const contents = try renderSecret(allocator, pair);
    defer allocator.free(contents);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = contents,
        // `error.PathAlreadyExists` from the write itself: of two that make a
        // key at once, one is told, and neither takes the other's.
        .flags = .{ .permissions = owner_only_permissions, .exclusive = true },
    });
}

/// `0o600` (owner read/write) on POSIX, the default on Windows, where file
/// permissions are ACLs this API cannot express — a signing key written
/// world-readable is a signing key anyone with a shell on the machine has.
/// `Permissions` is a different type per OS (`std.posix.mode_t` vs a Windows
/// attribute enum), so the branch has to be `comptime`.
pub const owner_only_permissions: std.Io.File.Permissions = blk: {
    if (@hasDecl(std.Io.File.Permissions, "fromMode")) break :blk .fromMode(0o600);
    break :blk .default_file;
};
