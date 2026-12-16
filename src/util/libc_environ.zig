//! **libc's `environ` must never shrink under std's view of it** (Linux).
//!
//! `start.zig` hands std the process environment as a SLICE over the `envp`
//! array the kernel put on the stack, its length counted once at start-up, and
//! every `std.Io.Threaded` reads that array later: `std.debug`'s own instance
//! scans it for `NO_COLOR` on the first log line, and every spawn through
//! `init.io`, `std.testing.io` or `blocking_io.inheritProcessEnviron` builds the
//! child's environment from it. glibc's `unsetenv` removes a variable by
//! shifting the rest of that same array down IN PLACE, so the counted slice
//! then ends in a NULL that std unwraps (a panic in Debug, a segfault with no
//! output in ReleaseFast). SDL does exactly that when it shows a window: the
//! xdg-activation protocol asks it to clear `XDG_ACTIVATION_TOKEN`, which COSMIC
//! (and any compositor with xdg-activation) hands every app it launches. The
//! editor died on the first log line after its window opened (2026-10-27).
//!
//! `detach` points libc's `environ` at a heap copy of the array before SDL can
//! touch it: libc then edits the copy, and the array std reads stays exactly as
//! it was counted. A child spawned through std still gets the start-up
//! environment, the activation token included: a used token is one the
//! compositor refuses, nothing more.
const std = @import("std");
const builtin = @import("builtin");

/// Only glibc/musl on Linux keep `environ` this way and only there does SDL's
/// Wayland backend clear a variable.
const applies = builtin.os.tag == .linux and builtin.link_libc;

var detached: std.atomic.Value(bool) = .init(false);

/// Once per process, before anything may `unsetenv` (`platform.Window.init`
/// calls it before SDL starts). The copy lives for the life of the process.
pub fn detach() void {
    if (comptime applies) {
        if (detached.swap(true, .acq_rel)) return;
        // Out of memory leaves libc on the original array: no worse than before.
        _ = detachWith(std.heap.page_allocator) catch return;
    }
}

/// Point libc's `environ` at a copy of the array it points at now and return
/// the copy, which the caller owns and must keep alive while it is `environ`
/// (the strings are shared: libc never edits them in place). The seam the
/// tests drive; `detach` is the once-per-process door.
pub fn detachWith(allocator: std.mem.Allocator) error{OutOfMemory}![:null]?[*:0]u8 {
    if (comptime !applies) @compileError("libc_environ.detachWith is for Linux with libc");
    const current = std.c.environ;
    var count: usize = 0;
    while (current[count] != null) : (count += 1) {}
    const copy = try allocator.allocSentinel(?[*:0]u8, count, null);
    @memcpy(copy, current[0..count]);
    std.c.environ = copy.ptr;
    return copy;
}

test {
    _ = @import("libc_environ_tests.zig");
}
