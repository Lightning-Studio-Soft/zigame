//! **Every release this zigame knows without asking anybody**: the pins in
//! `runtimes/`, embedded. A release's pin names each platform's program with
//! its size and SHA-256, so a project made with an older zigame can have that
//! version again even if no release list was ever read (docs/PACKAGING.md →
//! "Engines kept side by side").
//!
//! A pin is never removed: a project that names its version still needs it.
//! `engine_store_tests.zig` fails when a file in `runtimes/` is not in `all`.

/// The versions, oldest first; each is a file in `runtimes/`.
pub const versions = [_][]const u8{
    "1.0.0",
    "1.0.1",
    "1.1.0-rc.1",
    "1.1.0-rc.2",
    "1.1.0-rc.3",
};

/// Each version's pin, as committed.
pub const all = blk: {
    var contents: [versions.len][]const u8 = undefined;
    for (versions, &contents) |version, *content| content.* = @embedFile("runtimes/" ++ version ++ ".json");
    const list = contents;
    break :blk list;
};

/// A release whose program for one platform does not start on every PC, and
/// the fix release its projects run on there instead: the same version, built
/// again. Nothing else ever takes a fix by itself.
pub const StandIn = struct {
    version: []const u8,
    target: @import("runtimes.zig").Target,
    by: []const u8,
};

pub const stand_ins = [_]StandIn{
    // 1.0.0's Linux program was built for a CPU with AVX-512, and stops at
    // once on one without it.
    .{ .version = "1.0.0", .target = .linux_x86_64, .by = "1.0.1" },
};
