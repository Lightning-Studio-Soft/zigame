//! **The release side of zigame's own updates**: the key and the signed list
//! (docs/PACKAGING.md → "zigame updates itself", "Signing a release's list").
//!
//! - `newKey` makes the key pair once and writes the secret half to a file
//!   that must stay off every repository; its public half goes into
//!   `update_release_key.zig`.
//! - `signDownloads` reads a release's finished downloads from one folder,
//!   hashes each, and writes `zigame-update.json` beside them, signed.
const std = @import("std");
const update = @import("update.zig");
const sign = @import("manifest_sign.zig");
const engine = @import("update_engine.zig");
const engine_release = @import("engine_release.zig");
const runtimes = @import("runtimes.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Kind = engine.Kind;

/// One download the list names.
pub const Asset = struct {
    kind: Kind,
    url: []const u8,
    size: u64,
    sha256: []const u8,
};

pub const RenderError = error{ OutOfMemory, InvalidVersion, NoAssets } || sign.Error;

/// The list as it is published: `"zigame_update": 1`, `"product": "zigame"`,
/// the version, the notes and every asset's URL, size and SHA-256 under its
/// kind's key, then `signature` over the canonical form of all of it (the
/// games' rule, `update.canonicalize`).
pub fn renderList(allocator: Allocator, version: []const u8, notes: []const u8, assets: []const Asset, key: sign.Ed25519.KeyPair, expires: i64) RenderError![]u8 {
    if (!engine_release.validVersion(version)) return error.InvalidVersion;
    if (assets.len == 0) return error.NoAssets;
    const Entry = struct { url: []const u8, size: u64, sha256: []const u8 };
    const Targets = std.json.ArrayHashMap(Entry);
    var targets: Targets = .{};
    defer targets.map.deinit(allocator);
    for (assets) |asset| try targets.map.put(allocator, asset.kind.targetKey(), .{ .url = asset.url, .size = asset.size, .sha256 = asset.sha256 });

    const Body = struct {
        zigame_update: u32,
        product: []const u8,
        expires: i64,
        version: []const u8,
        notes: []const u8,
        targets: Targets,
    };
    const body: Body = .{
        .zigame_update = update.format_version,
        .product = engine.product_name,
        .expires = expires,
        .version = version,
        .notes = notes,
        .targets = targets,
    };
    const unsigned = try std.json.Stringify.valueAlloc(allocator, body, .{});
    defer allocator.free(unsigned);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, unsigned, .{}) catch return error.OutOfMemory;
    defer parsed.deinit();
    const canonical = update.canonicalize(allocator, parsed.value) catch return error.OutOfMemory;
    defer allocator.free(canonical);
    const signature = try sign.sign(key, canonical);

    const SignedBody = struct {
        zigame_update: u32,
        product: []const u8,
        expires: i64,
        version: []const u8,
        notes: []const u8,
        targets: Targets,
        signature: []const u8,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(SignedBody{
        .zigame_update = body.zigame_update,
        .product = body.product,
        .expires = body.expires,
        .version = body.version,
        .notes = body.notes,
        .targets = body.targets,
        .signature = &signature,
    }, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `<repository>/releases/download/v<version>/<name>`: where GitHub serves a
/// release's asset. Caller frees.
pub fn assetUrl(allocator: Allocator, version: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/releases/download/v{s}/{s}", .{ runtimes.release_repository, version, name });
}

/// What `signDownloads` wrote.
pub const Signed = struct {
    /// The kinds whose download was in the folder.
    kinds: std.EnumSet(Kind) = .empty,
    /// `<folder>/zigame-update.json`. Owned.
    path: []u8,
    /// Its signature was checked with `SignOptions.public_key`.
    checked: bool,
};

pub const SignOptions = struct {
    allocator: Allocator,
    io: std.Io,
    /// The folder holding the release's downloads under their asset names
    /// (`Kind.assetName`). The list is written here too.
    folder: []const u8,
    version: []const u8,
    notes: []const u8 = "",
    /// The secret file `newKey` wrote.
    key_path: []const u8,
    /// The public half the list must verify with, or it is not written: the one
    /// built into this zigame. Installed copies read the list with the one built
    /// into them: the same, except in a release that changes it
    /// (`not_the_release_key`). Empty (a build without a key) checks nothing.
    public_key: []const u8 = engine.public_key,
    /// Where the release's assets are served from; null is GitHub's
    /// `releases/download/v<version>/`.
    base_url: ?[]const u8 = null,
    /// How long the list is believed after it is signed: an older list served
    /// again (to hold installs on a version with a known flaw) stops working.
    valid_days: u32 = default_valid_days,
    /// Tests: the clock (Unix seconds); null is the real one.
    now_seconds: ?i64 = null,
};

/// A list is believed this long after it is signed: a release older than
/// that is signed again (`zigame update sign`) to stay installable.
pub const default_valid_days: u32 = 180;

/// Why `error.NotTheReleaseKey` signed nothing, for the person who ran `zigame
/// update sign` with the key at `{s}`, and what to do when the release is the
/// one that changes the key.
pub const not_the_release_key =
    "the public half of {s} is not the one built into this zigame (src/package/update_release_key.zig). " ++
    "The first release with a new key in it is signed by hand: with the old key, the only one that installed copies know, " ++
    "by the zigame of the release before (docs/PACKAGING.md -> Signing a release's list)";

/// **Sign a release's downloads**: hash every download the folder holds and
/// write the signed `zigame-update.json` beside them. Kinds whose download is
/// missing are left out of the list (those installs keep the notice). A key
/// whose public half is not `SignOptions.public_key` signs nothing.
pub fn signDownloads(options: SignOptions) !Signed {
    const allocator = options.allocator;
    const io = options.io;
    const secret = try Dir.cwd().readFileAlloc(io, options.key_path, allocator, .limited(sign.max_secret_bytes));
    defer {
        @memset(secret, 0);
        allocator.free(secret);
    }
    const key = try sign.parseSecret(allocator, secret);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var assets: std.ArrayList(Asset) = .empty;
    var kinds: std.EnumSet(Kind) = .empty;
    for (Kind.all) |kind| {
        const path = try std.fs.path.join(arena, &.{ options.folder, kind.assetName() });
        const stat = Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |other| return other,
        };
        const digest = try update.hashFile(arena, io, path);
        const url = if (options.base_url) |base|
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), kind.assetName() })
        else
            try assetUrl(arena, options.version, kind.assetName());
        if (!update.isSecureUrl(url)) return error.InsecureUrl;
        try assets.append(arena, .{ .kind = kind, .url = url, .size = stat.size, .sha256 = try arena.dupe(u8, &digest) });
        kinds.insert(kind);
    }
    const now = options.now_seconds orelse std.Io.Timestamp.now(io, .real).toSeconds();
    const bytes = try renderList(allocator, options.version, options.notes, assets.items, key, now + @as(i64, options.valid_days) * std.time.s_per_day);
    defer allocator.free(bytes);
    const checked = options.public_key.len > 0;
    if (checked) {
        var manifest = try update.parseManifest(allocator, bytes);
        defer manifest.deinit();
        if (update.checkSignature(&manifest, options.public_key) != .verified) return error.NotTheReleaseKey;
    }
    const out = try std.fs.path.join(allocator, &.{ options.folder, engine.manifest_name });
    errdefer allocator.free(out);
    try Dir.cwd().writeFile(io, .{ .sub_path = out, .data = bytes });
    return .{ .kinds = kinds, .path = out, .checked = checked };
}

/// **Make the release key**: a new pair, the secret half written to
/// `secret_path` (owner-only on POSIX; never over an existing file), the
/// public half returned for `update_release_key.zig`.
pub fn newKey(allocator: Allocator, io: std.Io, secret_path: []const u8) !sign.PublicText {
    const pair = sign.generate(io);
    if (std.fs.path.dirname(secret_path)) |folder| try Dir.cwd().createDirPath(io, folder);
    const contents = try sign.renderSecret(allocator, pair);
    defer {
        @memset(contents, 0);
        allocator.free(contents);
    }
    var file = try Dir.cwd().createFile(io, secret_path, .{ .exclusive = true, .permissions = sign.owner_only_permissions });
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
    return sign.publicText(pair);
}

test {
    _ = @import("update_engine_publish_tests.zig");
}
