//! **Another try for a file that another program has open.** On Windows a
//! program that reads a file may keep everybody else from replacing, renaming
//! or deleting it meanwhile, and a virus scanner opens every new one. That is
//! over in a moment, so whoever writes a file that matters asks again before
//! it gives up:
//!
//! ```zig
//! var tries: held_file.Tries = .{};
//! while (true) {
//!     dir.rename(old, dir, new, io) catch |err| if (tries.again(io, err)) continue else return err;
//!     break;
//! }
//! ```
const std = @import("std");
const builtin = @import("builtin");

/// How often one file is asked for again, and how long after each time: a
/// quarter of a second in all.
pub const most = 10;
pub const pause_ms = 25;

/// Whether `err` is what a file answers that another program has open. Windows
/// says the same of one that nobody may write.
pub fn maybe(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy, error.Unexpected => true,
        else => false,
    };
}

/// The tries that are left for one file. None on a system where an open file
/// is in nobody's way: what is refused there stays refused.
pub const Tries = struct {
    left: u32 = if (builtin.os.tag == .windows) most else 0,

    /// Whether to try again after `err`: yes only after a pause.
    pub fn again(self: *Tries, io: std.Io, err: anyerror) bool {
        if (self.left == 0 or !maybe(err)) return false;
        self.left -= 1;
        std.Io.sleep(io, .fromMilliseconds(pause_ms), .awake) catch {};
        return true;
    }
};

test {
    _ = @import("held_file_tests.zig");
}
