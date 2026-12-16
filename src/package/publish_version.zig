//! **Version bumps for `/publish`**: the dotted versions the
//! validated manifest accepts (`project/metadata_settings.zig`), moved the way
//! npm's `semver.inc` moves them, so a person who knows semver is never
//! surprised:
//!
//! | from | patch | minor | major |
//! | --- | --- | --- | --- |
//! | `0.0.0` | `0.0.1` | `0.1.0` | `1.0.0` |
//! | `1.2.3` | `1.2.4` | `1.3.0` | `2.0.0` |
//! | `1.2` | `1.2.1` | `1.3.0` | `2.0.0` |
//! | `1.2.3-beta.1` | `1.2.3` | `1.3.0` | `2.0.0` |
//! | `1.2.0-rc.1` | `1.2.0` | `1.2.0` | `2.0.0` |
//! | `2.0.0-rc.1` | `2.0.0` | `2.0.0` | `2.0.0` |
//!
//! A pre-release bumps to the release it was leading up to; `+build` metadata
//! is dropped; a fourth number is dropped (the result is always three). The
//! ordering a publish refuses by ("not newer than the last release") is the
//! updater's own, `update.isNewer`, so the two can never disagree about which
//! version a game will take.
const std = @import("std");
const metadata_settings = @import("../project/metadata_settings.zig");

/// How a publish moves the version before it builds.
pub const Bump = enum {
    /// Publish the version the project already has.
    none,
    patch,
    minor,
    major,
};

/// Longest version (the manifest's limit).
pub const max_len = metadata_settings.max_version_bytes;

/// The three numbers and whether a pre-release suffix followed them.
const Parts = struct {
    numbers: [3]u64 = .{ 0, 0, 0 },
    prerelease: bool = false,
};

fn parts(version: []const u8) Parts {
    var result = Parts{};
    const without_build = std.mem.sliceTo(version, '+');
    const dash = std.mem.indexOfScalar(u8, without_build, '-');
    result.prerelease = dash != null;
    const core = without_build[0 .. dash orelse without_build.len];
    var numbers = std.mem.splitScalar(u8, core, '.');
    var index: usize = 0;
    while (numbers.next()) |part| : (index += 1) {
        if (index == result.numbers.len) break;
        result.numbers[index] = std.fmt.parseInt(u64, part, 10) catch 0;
    }
    return result;
}

/// `current` moved by `how`, written into `buffer`. `none` answers `current`
/// itself (copied). An empty `current` is `0.0.0`.
pub fn bump(buffer: *[max_len]u8, current: []const u8, how: Bump) []const u8 {
    const from = if (current.len == 0) metadata_settings.default_version else current;
    if (how == .none) {
        const taken = @min(from.len, buffer.len);
        @memcpy(buffer[0..taken], from[0..taken]);
        return buffer[0..taken];
    }
    const read = parts(from);
    var numbers = read.numbers;
    switch (how) {
        .none => unreachable,
        .major => {
            if (!(read.prerelease and numbers[1] == 0 and numbers[2] == 0)) numbers[0] +|= 1;
            numbers[1] = 0;
            numbers[2] = 0;
        },
        .minor => {
            if (!(read.prerelease and numbers[2] == 0)) numbers[1] +|= 1;
            numbers[2] = 0;
        },
        .patch => {
            if (!read.prerelease) numbers[2] +|= 1;
        },
    }
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ numbers[0], numbers[1], numbers[2] }) catch buffer[0..0];
}

/// What each bump would give from `current`, for the sheet's buttons.
pub const Next = struct {
    patch_buffer: [max_len]u8 = undefined,
    patch_len: usize = 0,
    minor_buffer: [max_len]u8 = undefined,
    minor_len: usize = 0,
    major_buffer: [max_len]u8 = undefined,
    major_len: usize = 0,

    pub fn of(current: []const u8) Next {
        var next = Next{};
        next.patch_len = bump(&next.patch_buffer, current, .patch).len;
        next.minor_len = bump(&next.minor_buffer, current, .minor).len;
        next.major_len = bump(&next.major_buffer, current, .major).len;
        return next;
    }

    pub fn patch(self: *const Next) []const u8 {
        return self.patch_buffer[0..self.patch_len];
    }
    pub fn minor(self: *const Next) []const u8 {
        return self.minor_buffer[0..self.minor_len];
    }
    pub fn major(self: *const Next) []const u8 {
        return self.major_buffer[0..self.major_len];
    }
};
