//! **How a program ended, all of it.** An exit code has 32 bits on Windows, and
//! a crash uses them (0xC0000005 is a bad memory access). `std.process.Child.wait`
//! keeps the lowest eight, and `main` has no more to answer with: a crash reads
//! as 5, and 256 as success. A process that only waits for the one that does the
//! work (a game's old version for its new one, a zigame for an older one) ends as
//! that one ended: `return exit_code.own(try exit_code.wait(io, &child));`.
//!
//! No import but std: the tests' stand-in program is built with this file too
//! (`tests/stand_in/main.zig`).
const std = @import("std");
const builtin = @import("builtin");

const windows = std.os.windows;

/// Waits for `child` to end and answers its whole exit code; for one that a
/// signal ended, a shell's spelling of it (128 and the signal).
pub fn wait(io: std.Io, child: *std.process.Child) std.process.Child.WaitError!u32 {
    // Asked before std's wait, which closes the handle.
    const whole: ?u32 = if (builtin.os.tag == .windows) waitWhole(child.id.?) else null;
    return switch (try child.wait(io)) {
        .exited => |code| whole orelse code,
        .signal, .stopped => |signal| 128 +| @as(u32, @backingInt(signal)),
        .unknown => 1,
    };
}

/// `code` for `main` to answer with. One that eight bits cannot hold ends this
/// process here, with all of it.
pub fn own(code: u32) u8 {
    return std.math.cast(u8, code) orelse switch (builtin.os.tag) {
        .windows => if (builtin.link_libc) std.c.exit(@bitCast(code)) else windows.ntdll.RtlExitUserProcess(code),
        // `wait` answers none there.
        else => unreachable,
    };
}

/// Null when Windows does not say.
fn waitWhole(process: windows.HANDLE) ?u32 {
    if (windows.ntdll.NtWaitForSingleObject(process, .FALSE, null) != windows.NTSTATUS.WAIT_0) return null;
    var info: windows.PROCESS.BASIC_INFORMATION = undefined;
    const asked = windows.ntdll.NtQueryInformationProcess(process, .BasicInformation, &info, @sizeOf(windows.PROCESS.BASIC_INFORMATION), null);
    return if (asked == .SUCCESS) @backingInt(info.ExitStatus) else null;
}

test {
    _ = @import("exit_code_tests.zig");
}
