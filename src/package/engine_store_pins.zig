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
    "1.0.2",
    "1.0.3",
    "1.1.0-rc.1",
    "1.1.0-rc.2",
    "1.1.0-rc.3",
    "1.1.0-rc.4",
};

/// Each version's pin, as committed.
pub const all = blk: {
    var contents: [versions.len][]const u8 = undefined;
    for (versions, &contents) |version, *content| content.* = @embedFile("runtimes/" ++ version ++ ".json");
    const list = contents;
    break :blk list;
};

/// A release whose program for one platform does not start on every computer, and
/// the fix release its projects run on there instead: the same version, built
/// again. Nothing else ever takes a fix by itself.
pub const StandIn = struct {
    version: []const u8,
    target: @import("runtimes.zig").Target,
    by: []const u8,
    /// What `version`'s program needs of the CPU, by the names its system has
    /// for them: Linux in /proc/cpuinfo, macOS under `hw.optional.arm`. A
    /// computer with all of it still opens a project in a copy of `version`
    /// until `by` is on it.
    needs: []const []const u8,
};

pub const stand_ins = [_]StandIn{
    // 1.0.0's Linux program was built for the CPU of the machine that built
    // it: it stops at once on one without AVX-512, and holds instructions of
    // each of these. With all but the last two it starts, and stops later: on
    // an Intel CPU, which has no `sse4a`, with the first picture, and on an
    // AMD one before Zen 5, which has no `avx_vnni`, with the first download.
    .{ .version = "1.0.0", .target = .linux_x86_64, .by = "1.0.1", .needs = &.{
        "avx512f",      "avx512bw",    "avx512dq",         "avx512vl", "avx512ifma", "avx512vbmi",
        "avx512_vbmi2", "avx512_vnni", "avx512_vpopcntdq", "gfni",     "sse4a",      "avx_vnni",
    } },
    // Its Mac program was built on an M5, and holds instructions that no Mac
    // before that one has: there it stops at once.
    .{ .version = "1.0.0", .target = .macos_aarch64, .by = "1.0.1", .needs = &.{"FEAT_CSSC"} },
};
