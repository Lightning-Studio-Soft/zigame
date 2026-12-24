//! **The release side of the list of every release** (docs/PACKAGING.md →
//! "The list of every release"): `zigame-engines.json`, made from each
//! release's pin and signed with the release key, the way
//! `update_engine_publish.zig` makes `zigame-update.json`. The reading side
//! is `engine_store_list.zig`.
//!
//! The pins are a folder of `runtimes.json` files, one a release, each named
//! `<version>.json`: the ones in `src/package/runtimes/`, and what
//! `tools/release/engine_list.sh` downloads of the releases no pin names yet.
//!
//! A release is never taken back or changed. So a list that was published
//! before, put beside the pins under its own name, is held to: each release
//! it names is in the new one with the same size and digest, or nothing is
//! signed. A file that was replaced on purpose after that list was made (the
//! Mac files signed late) is let through when it is named (`Options.
//! replaced`), and only that one. The new list also ends later than the old,
//! whatever the clock says, as a zigame that has the old one takes only a
//! list that does.
const std = @import("std");
const runtimes = @import("runtimes.zig");
const list_mod = @import("engine_store_list.zig");
const engine_store = @import("engine_store.zig");
const engine_release = @import("engine_release.zig");
const update_engine_publish = @import("update_engine_publish.zig");
const release_key = @import("update_release_key.zig");
const sign = @import("manifest_sign.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The name the list is published under.
pub const file_name = list_mod.file_name;

pub const Options = struct {
    io: std.Io,
    /// The folder with one pin a release, and the list published before when
    /// there is one.
    pins: []const u8,
    /// Where `zigame-engines.json` is written. Made when it is not there.
    folder: []const u8,
    /// The secret file `zigame update new-key` wrote.
    key_path: []const u8,
    /// The key every zigame checks the list with. A list it does not verify
    /// is worth nothing, so none is written.
    public_key: []const u8 = release_key.public_key,
    /// How long the list may be fetched by, as `zigame-update.json`'s.
    valid_days: u32 = update_engine_publish.default_valid_days,
    /// The files that were replaced on purpose after the list published
    /// before was made (`--replaced`): these may differ from it.
    replaced: []const Named = &.{},
    /// Tests: the clock (Unix seconds); null is the real one.
    now_seconds: ?i64 = null,
};

/// One release's program for one platform, as `--replaced` names it:
/// `1.0.1/macos-aarch64`.
pub const Named = struct {
    version: []const u8,
    target: runtimes.Target,
};

/// The programs `text` names, one `<version>/<platform>` or several with
/// commas between, or null when it is not that. Strings are `text`'s.
pub fn namedIn(arena: Allocator, text: []const u8) Allocator.Error!?[]const Named {
    var found: std.ArrayList(Named) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| try found.append(arena, named(part) orelse return null);
    return found.items;
}

/// The program `<version>/<platform>` names, or null.
pub fn named(text: []const u8) ?Named {
    const version, const platform = std.mem.cutScalar(u8, text, '/') orelse return null;
    if (!engine_release.validVersion(version)) return null;
    return .{ .version = version, .target = runtimes.Target.parse(platform) orelse return null };
}

/// A program that is not the one the list published before names.
pub const Replacement = struct {
    version: []const u8,
    target: runtimes.Target,
    was: runtimes.Entry,
    is: runtimes.Entry,
};

pub const Signed = struct {
    /// `<folder>/zigame-engines.json`.
    path: []const u8,
    /// Until when it may be fetched by (Unix seconds).
    expires: i64,
    /// That is longer than the usual time from now: the list published before
    /// was signed by a clock that was ahead. A zigame keeps the list that may
    /// be fetched by the longest, so this one ends a second after that one.
    past_usual: bool = false,
    /// What it names, oldest first.
    releases: []const list_mod.Release,
    /// What `Options.replaced` let through.
    replaced: []const Replacement = &.{},
    /// Pins with no program in them: those versions are not in the list.
    empty: []const []const u8,
};

pub const Result = union(enum) {
    signed: Signed,
    /// Nothing was written: a sentence that names the file or the release.
    refused: []const u8,
};

/// **Make the list from the pins and sign it.** Everything in the result
/// belongs to `arena`; the secret half is wiped before this returns.
pub fn signPins(arena: Allocator, options: Options) !Result {
    const pins = switch (try readPins(arena, options)) {
        .read => |read| read,
        .refused => |why| return .{ .refused = why },
    };
    if (pins.releases.len == 0) return refuse(arena, "no pin in {s} names a program", .{options.pins});
    const before = switch (try publishedBefore(arena, options)) {
        .read => |read| read,
        .refused => |why| return .{ .refused = why },
    };
    const now_named: list_mod.List = .{ .expires = 0, .releases = pins.releases };
    for (options.replaced) |one| if (now_named.entry(one.version, one.target) == null)
        return refuse(arena, "--replaced names zigame {s} for {s}, and no pin here has it", .{ one.version, one.target.key() });
    const replaced = if (before) |list| switch (try heldTo(arena, list, now_named, options.replaced)) {
        .replaced => |replaced| replaced,
        .refused => |why| return .{ .refused = why },
    } else &.{};

    const now = options.now_seconds orelse std.Io.Timestamp.now(options.io, .real).toSeconds();
    const usual = now + @as(i64, options.valid_days) * std.time.s_per_day;
    const expires = if (before) |list| @max(usual, list.expires +| 1) else usual;
    const bytes = signed: {
        const secret = Dir.cwd().readFileAlloc(options.io, options.key_path, arena, .limited(sign.max_secret_bytes)) catch |err|
            return refuse(arena, "the key could not be read from {s}: {s}", .{ options.key_path, @errorName(err) });
        defer @memset(secret, 0);
        const key = sign.parseSecret(arena, secret) catch |err|
            return refuse(arena, "{s} is no secret key of zigame's: {s}", .{ options.key_path, @errorName(err) });
        break :signed try list_mod.render(arena, pins.releases, expires, key);
    };
    // Read back as every zigame will read it.
    _ = list_mod.open(arena, bytes, options.public_key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(arena, "{s} is not the release key built into zigame (src/package/update_release_key.zig), so no zigame would believe the list", .{options.key_path}),
    };
    if (bytes.len > list_mod.max_bytes) return refuse(arena, "the list is {d} bytes, and a zigame reads no more than {d}", .{ bytes.len, list_mod.max_bytes });

    try Dir.cwd().createDirPath(options.io, options.folder);
    const path = try std.fs.path.join(arena, &.{ options.folder, list_mod.file_name });
    try Dir.cwd().writeFile(options.io, .{ .sub_path = path, .data = bytes });
    return .{ .signed = .{ .path = path, .expires = expires, .past_usual = expires > usual, .releases = pins.releases, .replaced = replaced, .empty = pins.empty } };
}

const Pins = struct { releases: []const list_mod.Release, empty: []const []const u8 };

/// Every pin in the folder, oldest version first. The first one that is no
/// release's pin stops it: a list with a release quietly missing would tell a
/// project its version was never made.
fn readPins(arena: Allocator, options: Options) !union(enum) { read: Pins, refused: []const u8 } {
    var releases: std.ArrayList(list_mod.Release) = .empty;
    var empty: std.ArrayList([]const u8) = .empty;
    var dir = Dir.cwd().openDir(options.io, options.pins, .{ .iterate = true }) catch |err|
        return .{ .refused = try std.fmt.allocPrint(arena, "the pins could not be read from {s}: {s}", .{ options.pins, @errorName(err) }) };
    defer dir.close(options.io);
    var iterator = dir.iterate();
    while (try iterator.next(options.io)) |item| {
        if (item.kind != .file or !std.mem.endsWith(u8, item.name, pin_extension)) continue;
        if (std.mem.eql(u8, item.name, list_mod.file_name)) continue;
        const name = try arena.dupe(u8, item.name);
        const version = name[0 .. name.len - pin_extension.len];
        if (!engine_release.validVersion(version))
            return .{ .refused = try std.fmt.allocPrint(arena, "{s}: a pin is named after its version, as 1.0.0.json is", .{name}) };
        const bytes = dir.readFileAlloc(options.io, name, arena, .limited(runtimes.max_release_manifest_bytes)) catch |err|
            return .{ .refused = try std.fmt.allocPrint(arena, "{s} could not be read: {s}", .{ name, @errorName(err) }) };
        const manifest = runtimes.parse(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotARuntimeManifest => return .{ .refused = try std.fmt.allocPrint(arena, "{s} is no release's runtimes.json: each program needs an https address, a size and a SHA-256", .{name}) },
        };
        if (!std.mem.eql(u8, manifest.engine(), version))
            return .{ .refused = try std.fmt.allocPrint(arena, "{s} is the pin of zigame {s}, not of {s}", .{ name, manifest.engine(), version }) };
        if (manifest.pinnedCount() == 0) {
            try empty.append(arena, version);
            continue;
        }
        try releases.append(arena, .{ .version = version, .targets = manifest.entries });
    }
    std.mem.sort(list_mod.Release, releases.items, {}, olderRelease);
    std.mem.sort([]const u8, empty.items, {}, olderVersion);
    return .{ .read = .{ .releases = releases.items, .empty = empty.items } };
}

/// The list published before, beside the pins. Null when there is none.
fn publishedBefore(arena: Allocator, options: Options) !union(enum) { read: ?list_mod.List, refused: []const u8 } {
    const path = try std.fs.path.join(arena, &.{ options.pins, list_mod.file_name });
    const bytes = Dir.cwd().readFileAlloc(options.io, path, arena, list_mod.file_limit) catch |err| switch (err) {
        error.FileNotFound => return .{ .read = null },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} could not be read: {s}", .{ path, @errorName(err) }) },
    };
    return .{ .read = list_mod.open(arena, bytes, options.public_key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} is not a list signed with the release key ({s}): find out what was published before signing another", .{ path, @errorName(err) }) },
    } };
}

/// The promise the list published `before` made, held to: every program it
/// names is in `list`, and is the same one or one of `allowed`. Answers those
/// that are not the same, or why the promise is broken.
fn heldTo(arena: Allocator, before: list_mod.List, list: list_mod.List, allowed: []const Named) !union(enum) { replaced: []const Replacement, refused: []const u8 } {
    var replaced: std.ArrayList(Replacement) = .empty;
    for (before.releases) |release| for (std.enums.values(runtimes.Target)) |target| {
        const was = release.targets.get(target) orelse continue;
        const is = list.entry(release.version, target) orelse
            return .{ .refused = try std.fmt.allocPrint(arena, "zigame {s} for {s} is in the list published before and has no pin here: a release is never taken back", .{ release.version, target.key() }) };
        if (is.size == was.size and std.mem.eql(u8, is.sha256, was.sha256)) continue;
        for (allowed) |one| {
            if (one.target == target and std.mem.eql(u8, one.version, release.version)) break;
        } else return .{ .refused = try std.fmt.allocPrint(arena, "zigame {s} for {s} is not the program the list published before names: a release is never changed. If its file was replaced on purpose after that list was made: --replaced {s}/{s}", .{ release.version, target.key(), release.version, target.key() }) };
        try replaced.append(arena, .{ .version = release.version, .target = target, .was = was, .is = is });
    };
    return .{ .replaced = replaced.items };
}

const pin_extension = ".json";

fn olderRelease(_: void, left: list_mod.Release, right: list_mod.Release) bool {
    return olderVersion({}, left.version, right.version);
}

fn olderVersion(_: void, left: []const u8, right: []const u8) bool {
    return engine_store.versionOrder(left, right) == .lt;
}

fn refuse(arena: Allocator, comptime format: []const u8, values: anytype) error{OutOfMemory}!Result {
    return .{ .refused = try std.fmt.allocPrint(arena, format, values) };
}

test {
    _ = @import("engine_list_publish_tests.zig");
}
