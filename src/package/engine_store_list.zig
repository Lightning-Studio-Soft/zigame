//! **The list of every release** (docs/PACKAGING.md → "Engines kept side by
//! side"): `zigame-engines.json`, attached to the newest release beside
//! `zigame-update.json` and signed with the same key.
//!
//! A zigame knows every release older than itself from its own pins
//! (`engine_store_pins.zig`). The list is how it learns of one made later on
//! an older line: a fix such as 1.0.1, published after 1.1.0.
//!
//! ```json
//! { "zigame_engines": 1, "product": "zigame", "expires": 1800000000,
//!   "releases": { "1.0.1": { "targets": { "linux-x86_64": {
//!     "url": "https://…", "size": 219324992, "sha256": "…" } } } },
//!   "signature": "…" }
//! ```
//!
//! The rules are `zigame-update.json`'s: the signature covers the canonical
//! form (`update.canonicalize`), and nothing in the list is read before it
//! verifies. Its own first member keeps the two apart: neither is ever taken
//! for the other, though one key signs both. Members this version does not
//! know are covered by the signature and left alone.
const std = @import("std");
const update = @import("update.zig");
const runtimes = @import("runtimes.zig");
const engine_release = @import("engine_release.zig");
const update_engine = @import("update_engine.zig");
const sign = @import("manifest_sign.zig");

const Allocator = std.mem.Allocator;

/// The file's name: in a release, in the store, and beside an engine only the
/// list knows.
pub const file_name = "zigame-engines.json";
/// Where the newest one is.
pub const latest_url = runtimes.release_repository ++ "/releases/latest/download/" ++ file_name;
/// The copy the pre-release channel's fixed release keeps
/// (`tools/release/channel_pre.sh`).
pub const channel_url = runtimes.release_repository ++ "/releases/download/" ++ engine_release.pre_release_tag ++ "/" ++ file_name;
/// **Where the list is looked for**, in this order. A place that is down, has
/// none, or serves one that was altered or is out of date is not the end: the
/// next is asked. A list is believed by its signature alone, so a place needs
/// no trust, and one more is one more line here.
pub const places = [_][]const u8{ latest_url, channel_url };
/// The member that makes a file this list, and its value.
pub const marker_member = "zigame_engines";
pub const format_version = 1;
/// Largest list read: a release is about 800 bytes of it.
pub const max_bytes: usize = 1024 * 1024;
/// The same for a file: std refuses one that reaches its limit.
pub const file_limit: std.Io.Limit = .limited(max_bytes + 1);

/// One release: its version and the program for each platform it was built for.
pub const Release = struct {
    version: []const u8,
    targets: std.EnumArray(runtimes.Target, ?runtimes.Entry),
};

pub const Error = error{
    /// Not JSON, or not a list of zigame's releases.
    NotAList,
    /// It carries no signature.
    Unsigned,
    /// Its signature is not the release key's.
    BadSignature,
    OutOfMemory,
};

/// A list whose signature was verified. Everything in it belongs to the arena
/// it was opened with.
pub const List = struct {
    /// Until when a release may be fetched because of it (Unix seconds).
    expires: i64,
    releases: []const Release,

    /// The program of `version` for `target`, or null.
    pub fn entry(self: *const List, version: []const u8, target: runtimes.Target) ?runtimes.Entry {
        const found = self.release(version) orelse return null;
        return found.targets.get(target);
    }

    pub fn release(self: *const List, version: []const u8) ?*const Release {
        for (self.releases) |*candidate| if (std.mem.eql(u8, candidate.version, version)) return candidate;
        return null;
    }
};

/// Read `bytes` as a list signed with `public_key`. The signature is checked
/// before a version, a URL or a digest is looked at; an entry that is not
/// https with a plausible size and a hex digest is left out.
pub fn open(arena: Allocator, bytes: []const u8, public_key: []const u8) Error!List {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAList,
    };
    const root = switch (value) {
        .object => |map| map,
        else => return error.NotAList,
    };
    switch (root.get(marker_member) orelse return error.NotAList) {
        .integer => |number| if (number != format_version) return error.NotAList,
        else => return error.NotAList,
    }
    const signature = textOf(root.get("signature")) orelse return error.Unsigned;
    if (signature.len == 0 or public_key.len == 0) return error.Unsigned;
    const canonical = update.canonicalize(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAList,
    };
    sign.verify(canonical, signature, public_key) catch return error.BadSignature;

    // Signed by the release key from here on.
    const product = textOf(root.get(update_engine.product_member)) orelse return error.NotAList;
    if (!std.mem.eql(u8, product, update_engine.product_name)) return error.NotAList;
    const expires = switch (root.get(update_engine.expires_member) orelse return error.NotAList) {
        .integer => |seconds| seconds,
        else => return error.NotAList,
    };
    var releases: std.ArrayList(Release) = .empty;
    const listed = switch (root.get("releases") orelse return error.NotAList) {
        .object => |map| map,
        else => return error.NotAList,
    };
    for (listed.keys(), listed.values()) |version, body| {
        if (!engine_release.validVersion(version)) continue;
        const members = switch (body) {
            .object => |map| map,
            else => continue,
        };
        const targets = switch (members.get("targets") orelse continue) {
            .object => |map| map,
            else => continue,
        };
        var release: Release = .{ .version = version, .targets = .initFill(null) };
        for (std.enums.values(runtimes.Target)) |target| {
            release.targets.set(target, entryOf(targets.get(target.key()) orelse continue));
        }
        try releases.append(arena, release);
    }
    return .{ .expires = expires, .releases = releases.items };
}

fn entryOf(value: std.json.Value) ?runtimes.Entry {
    const members = switch (value) {
        .object => |map| map,
        else => return null,
    };
    const entry: runtimes.Entry = .{
        .url = textOf(members.get("url")) orelse return null,
        .size = switch (members.get("size") orelse return null) {
            .integer => |number| std.math.cast(u64, number) orelse return null,
            else => return null,
        },
        .sha256 = textOf(members.get("sha256")) orelse return null,
    };
    return if (runtimes.validEntry(entry)) entry else null;
}

fn textOf(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// **The list as it is published**, signed with `key`: the release side, and
/// what a test makes its own lists with. Caller frees.
pub fn render(allocator: Allocator, releases: []const Release, expires: i64, key: sign.Ed25519.KeyPair) (error{OutOfMemory} || sign.Error)![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const unsigned = try document(arena, releases, expires, null);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, unsigned, .{}) catch return error.OutOfMemory;
    const canonical = update.canonicalize(arena, value) catch return error.OutOfMemory;
    const signature = try sign.sign(key, canonical);
    return document(allocator, releases, expires, &signature);
}

fn document(allocator: Allocator, releases: []const Release, expires: i64, signature: ?[]const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, releases, expires, signature) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(writer: *std.Io.Writer, releases: []const Release, expires: i64, signature: ?[]const u8) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField(marker_member);
    try json.write(format_version);
    try json.objectField(update_engine.product_member);
    try json.write(update_engine.product_name);
    try json.objectField(update_engine.expires_member);
    try json.write(expires);
    try json.objectField("releases");
    try json.beginObject();
    for (releases) |release| {
        try json.objectField(release.version);
        try json.beginObject();
        try json.objectField("targets");
        try json.beginObject();
        for (std.enums.values(runtimes.Target)) |target| {
            const entry = release.targets.get(target) orelse continue;
            try json.objectField(target.key());
            try json.write(entry);
        }
        try json.endObject();
        try json.endObject();
    }
    try json.endObject();
    if (signature) |text| {
        try json.objectField("signature");
        try json.write(text);
    }
    try json.endObject();
    try writer.writeByte('\n');
}
