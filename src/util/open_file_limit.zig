//! **How many files this program may have open at once.** One that a Mac's
//! Finder starts may have 256, one of a Linux desktop 1,024, though both systems
//! allow a program far more as soon as it asks. A folder, a pipe to another
//! program and a connection count too. Past the limit nothing opens any more: no
//! save, no picture and no program. So it is asked for first thing in `main`.
//!
//! Not for all that the system allows, which may be a million: whatever this
//! program starts begins with the same number, and some programs go through
//! every number below it when they start, to close what is not theirs.
const std = @import("std");
const posix = std.posix;

/// Far more than an editor with its lanes or a game's server has open.
pub const wanted = 4096;

/// Asks for `wanted`. A program that is refused goes on with what it had.
/// Nothing to do on Windows, which has no such limit.
pub fn raise() void {
    if (comptime posix.rlimit_resource == void) return;
    var limit = posix.getrlimit(.NOFILE) catch return;
    limit.cur = better(limit.cur, limit.max) orelse return;
    posix.setrlimit(.NOFILE, limit) catch {};
}

/// What to ask for where a program may have `now` and the system allows it
/// `most`, or null when it has enough.
pub fn better(now: u64, most: u64) ?u64 {
    const goal = @min(wanted, most);
    return if (now < goal) goal else null;
}

test {
    _ = @import("open_file_limit_tests.zig");
}
