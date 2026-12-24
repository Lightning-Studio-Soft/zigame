//! **A file that several zigames make at the same moment**, to lock it or to
//! add to it. On a Mac making a file that another one is just making can answer
//! `FileNotFound`, in a folder that is there, and one that then goes on
//! without its lock does what the lock is for: of 24 projects that four
//! windows opened at once, 23 were in the list. It is there a moment later.
//!
//! ```
//! const lock = try shared_file.create(.cwd(), io, path, .{ .lock = .exclusive });
//! ```
//!
//! `shared_file_tests.zig` reads `src/` for a call of the library's own.
const std = @import("std");
const builtin = @import("builtin");

const Dir = std.Io.Dir;

/// How often such a file is asked for again, and how long after each time.
const most = if (builtin.os.tag.isDarwin()) 20 else 0;
const pause_ms = 1;

/// `Dir.createFile` for a file that keeps what is in it: `options.truncate`
/// is not looked at. Where the folder is missing it still fails.
pub fn create(dir: Dir, io: std.Io, path: []const u8, options: Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    var kept = options;
    kept.truncate = false;
    var tries: u32 = 0;
    while (true) : (tries += 1) return dir.createFile(io, path, kept) catch |err| {
        if (err != error.FileNotFound or tries >= most) return err;
        std.Io.sleep(io, .fromMilliseconds(pause_ms), .awake) catch return err;
        continue;
    };
}

test {
    _ = @import("shared_file_tests.zig");
}
