//! **What each release's public surface was**, frozen: `<version>.txt`, as
//! `tools/zig build surface -- release` wrote it from that release's own code.
//! A file here never changes after its release. Tests and the release tool
//! read it; no game and no editor carries it.
const std = @import("std");

pub const Release = struct {
    version: []const u8,
    surface: []const u8,
};

/// Oldest first.
pub const all = [_]Release{
    .{ .version = "1.0.0", .surface = @embedFile("1.0.0.txt") },
};

/// Whether an engine of version `newer` owes `release` its whole surface: a
/// later one of the same major version does.
pub fn holds(newer: std.SemanticVersion, release: Release) bool {
    const version = std.SemanticVersion.parse(release.version) catch return true;
    return version.major == newer.major;
}
