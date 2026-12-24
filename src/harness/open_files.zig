//! **Whether a piece of work closes what it opens**: how many files, folders,
//! pipes and sockets this program holds open. A file that is never closed
//! shows nowhere until there are too many: a program may have 256 of them open
//! on a Mac and 1,024 on Linux, and on Windows nobody can rename a folder above
//! one that is open. So a test does the work a few times over and counts
//! (docs/TESTING.md → "What a piece of work leaves open").
//!
//! ```
//! try open_files.expectNoneKept(8, session, struct {
//!     fn importAgain(live: *Session) !void { ... }
//! }.importAgain);
//! ```
const std = @import("std");
const builtin = @import("builtin");

/// How many numbers are looked at: a new file always gets the lowest free one.
const looked_at = 4096;

/// How many files this program has open now. On Windows that counts everything
/// it has a handle to, its threads among them.
pub fn count() usize {
    switch (builtin.os.tag) {
        .windows => {
            var handles: u32 = 0;
            if (windows.GetProcessHandleCount(std.os.windows.GetCurrentProcess(), &handles) == 0) return 0;
            return handles;
        },
        .wasi, .freestanding, .emscripten => return 0,
        else => {
            var open: usize = 0;
            for (0..looked_at) |number| {
                const known = std.posix.system.fcntl(@intCast(number), std.posix.F.GETFD, @as(u32, 0));
                open += @intFromBool(std.posix.errno(known) == .SUCCESS);
            }
            return open;
        },
    }
}

const windows = struct {
    extern "kernel32" fn GetProcessHandleCount(process: std.os.windows.HANDLE, handles: *u32) callconv(.winapi) i32;
};

/// How many more files are open after `work(context)` ran `times` times. It
/// runs once before the first count: some files a program opens once and keeps.
pub fn kept(times: usize, context: anytype, comptime work: anytype) !usize {
    try work(context);
    const before = count();
    for (0..times) |_| try work(context);
    return count() -| before;
}

/// Fails when `work(context)` leaves a file open each time it runs. Fewer than
/// one each time passes: another thread of the test program may have opened one.
pub fn expectNoneKept(times: usize, context: anytype, comptime work: anytype) !void {
    const more = try kept(times, context, work);
    if (more < times) return;
    std.debug.print("{d} files more are open after doing it {d} times\n", .{ more, times });
    return error.FilesLeftOpen;
}

test {
    _ = @import("open_files_tests.zig");
}
