//! **What each release's public surface was**, frozen: `<version>.txt`, as
//! `tools/zig build surface -- release` wrote it from that release's own code.
//! A file here never changes after its release. Tests and the release tool
//! read it; no game and no editor carries it, `first_shader_names` apart.
const std = @import("std");

pub const Release = struct {
    version: []const u8,
    surface: []const u8,
};

/// Oldest first.
pub const all = [_]Release{
    .{ .version = "1.0.0", .surface = @embedFile("1.0.0.txt") ++ first_shader_names },
};

/// The `shader` lines of the first release of this major version, which refused
/// a project's shader that declared one of the same name. So does every later
/// one, and no other name (`project/shader_check.zig`): the one part of the
/// surface that a game and the editor carry.
///
/// 1.0.0's own `surface` did not write them. They are what a later one said of
/// that release's shaders.
pub const first_shader_names = @embedFile("1.0.0-shaders.txt");

/// Whether an engine of version `engine` has its surface frozen here, with its
/// museum games in `tests/museum/<version>/`: a release does; a pre-release
/// (`1.1.0-rc.1`) never does. Semantic versioning promises nothing for a
/// pre-release, so the release it leads to freezes what that release ships.
pub fn freezes(engine: std.SemanticVersion) bool {
    return engine.pre == null;
}

/// Whether an engine of version `newer` owes `release` its whole surface: a
/// later one of the same major version does.
pub fn holds(newer: std.SemanticVersion, release: Release) bool {
    const version = std.SemanticVersion.parse(release.version) catch return true;
    return version.major == newer.major;
}
