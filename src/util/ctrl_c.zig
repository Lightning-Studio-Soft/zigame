//! **Ctrl+C while a command has something under way**: `follow` notes it instead of ending
//! this program at once, so the command can stop what it started and take it away; `end`
//! gives the system's own behaviour back. For a command that waits in a loop and asks
//! `pressed` there. The end of the terminal, a kill (TERM) and Ctrl+Break count too.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const is_windows = builtin.os.tag == .windows;

var came: std.atomic.Value(bool) = .init(false);
var following: std.atomic.Value(bool) = .init(false);

/// Whether it was pressed since `follow`.
pub fn pressed() bool {
    return came.load(.acquire);
}

/// Whether a press is only noted now.
pub fn isFollowed() bool {
    return following.load(.acquire);
}

pub fn follow() void {
    came.store(false, .release);
    following.store(true, .release);
    if (is_windows) {
        _ = console.SetConsoleCtrlHandler(console.note, 1);
    } else {
        const action: posix.Sigaction = .{ .handler = .{ .handler = signals.note }, .mask = posix.sigemptyset(), .flags = 0 };
        for (signals.followed, &signals.before) |signal, *kept| {
            posix.sigaction(signal, null, kept);
            // One the caller told us to ignore (`nohup`, a script's background job) stays ignored.
            if (kept.handler.handler != posix.SIG.IGN) posix.sigaction(signal, &action, null);
        }
    }
}

pub fn end() void {
    if (!following.swap(false, .acq_rel)) return;
    if (is_windows) {
        _ = console.SetConsoleCtrlHandler(console.note, 0);
    } else {
        for (signals.followed, &signals.before) |signal, *kept| posix.sigaction(signal, kept, null);
    }
}

const signals = struct {
    const followed = [_]posix.SIG{ .INT, .TERM, .HUP };
    var before: [followed.len]posix.Sigaction = undefined;

    fn note(_: posix.SIG) callconv(.c) void {
        came.store(true, .release);
    }
};

const console = struct {
    const ctrl_break: u32 = 1;
    /// Windows ends a program about this long after its console was closed, or as soon as
    /// the handler returns.
    const closing_ms = 4500;
    const step_ms = 50;

    fn note(event: u32) callconv(.winapi) i32 {
        came.store(true, .release);
        // The console closes: the command has until this returns.
        if (event > ctrl_break) for (0..closing_ms / step_ms) |_| {
            if (!following.load(.acquire)) break;
            Sleep(step_ms);
        };
        return 1;
    }

    extern "kernel32" fn SetConsoleCtrlHandler(routine: *const fn (event: u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;
    extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
};

/// What the system calls as it is pressed, for a test where nothing can press it.
pub const noteForTest = if (!builtin.is_test) {} else if (is_windows) console.note else signals.note;

test {
    _ = @import("ctrl_c_tests.zig");
}
