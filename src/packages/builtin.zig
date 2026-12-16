//! **The packages this engine carries** — the templates' shared behaviours,
//! embedded in the binary so `zigame new` works offline and any project can
//! `zigame add zigame:<name>` them (docs/PROJECT_FORMAT.md → "Packages",
//! docs/TEMPLATES.md).
//!
//! | package | what | used by |
//! | --- | --- | --- |
//! | `coins` | `coin.lua`, `score.lua` | `platformer`, `sky_climb` |
//! | `camera` | `camera.lua` | `platformer`, `sky_climb` |
//! | `pickups` | `pickup.lua`, `counter.lua` | `top_down_2d`, `mushroom_forest` |
//!
//! Short names on purpose: a behaviour's path is the `Script.path` the drawer
//! shows on one line, and `packages/platformer-kit/scripts/camera.lua` needed
//! 277 px of a 252 px field at 1.0 (`drawer_behaviours_tests.zig`).
//!
//! A carried package is a package like any other once it is on disk: its files
//! under `packages/<name>/`, an entry in `project.json` with the url
//! `zigame:<name>`, the engine version as its `rev`, and its content hash.
//! `zigame packages update` lays down the copy the RUNNING engine carries.
//! Every knob of every script is a `zigame.fields` field, so a template is
//! tuned in the drawer and its package's files never change (the files live
//! under `src/packages/builtin/<name>/`, listed one by one for the same reason
//! templates are: `@embedFile` needs each path, and the list is the review
//! gate on what ships inside the binary).
const std = @import("std");
const content_hash = @import("content_hash.zig");
const entries = @import("entries.zig");
const version = @import("../version.zig");

/// One file of a carried package, `/`-separated, relative to its folder.
pub const File = content_hash.File;

/// A package this engine carries.
pub const Package = struct {
    name: []const u8,
    files: []const File,

    /// Its `url` in `project.json`: `zigame:<name>`.
    pub fn url(comptime self: Package) []const u8 {
        return entries.builtin_scheme ++ self.name;
    }
};

/// Every carried package.
pub const all = [_]Package{
    .{
        .name = "coins",
        .files = &.{
            .{ .path = "package.json", .contents = @embedFile("builtin/coins/package.json") },
            .{ .path = "scripts/coin.lua", .contents = @embedFile("builtin/coins/scripts/coin.lua") },
            .{ .path = "scripts/score.lua", .contents = @embedFile("builtin/coins/scripts/score.lua") },
        },
    },
    .{
        .name = "camera",
        .files = &.{
            .{ .path = "package.json", .contents = @embedFile("builtin/camera/package.json") },
            .{ .path = "scripts/camera.lua", .contents = @embedFile("builtin/camera/scripts/camera.lua") },
        },
    },
    .{
        .name = "pickups",
        .files = &.{
            .{ .path = "package.json", .contents = @embedFile("builtin/pickups/package.json") },
            .{ .path = "scripts/pickup.lua", .contents = @embedFile("builtin/pickups/scripts/pickup.lua") },
            .{ .path = "scripts/counter.lua", .contents = @embedFile("builtin/pickups/scripts/counter.lua") },
        },
    },
};

/// The `rev` a carried package is recorded with: the engine it came from.
pub const rev = version.engine;

/// The carried package called `name`, or null.
pub fn find(name: []const u8) ?*const Package {
    for (&all) |*package| {
        if (std.mem.eql(u8, package.name, name)) return package;
    }
    return null;
}

/// The carried package a `zigame:<name>` url names, or null (for any other url too).
pub fn fromUrl(url_text: []const u8) ?*const Package {
    if (!std.mem.startsWith(u8, url_text, entries.builtin_scheme)) return null;
    return find(url_text[entries.builtin_scheme.len..]);
}

/// The `project.json` entry a fresh copy of `package` is recorded with (the
/// hash is computed from the embedded bytes, which is what lands on disk).
pub fn entryOf(allocator: std.mem.Allocator, package: *const Package, hash: *content_hash.Hash) error{OutOfMemory}!entries.Entry {
    hash.* = try content_hash.ofFiles(allocator, package.files);
    return .{ .name = package.name, .url = urlOf(package), .rev = rev, .hash = hash };
}

/// `zigame:<name>` for a package known only at run time.
pub fn urlOf(package: *const Package) []const u8 {
    inline for (all) |known| {
        if (std.mem.eql(u8, known.name, package.name)) return comptime known.url();
    }
    unreachable;
}

test {
    _ = @import("builtin_tests.zig");
}
