//! **A double-clicked `zigame.exe` opens no console**.
//!
//! `zigame.exe` is the CLI, so it is a console program, and Windows gives a
//! console program a console window of its own when it starts with none to
//! share: a double-click in Explorer opening the welcome sheet, a shortcut to
//! the editor, a bundle packaged before its launcher was made a GUI program
//! (`package/pe_subsystem.zig`). That console exists only for this process.
//! When the process is about to show a window of its own and is the console's
//! ONLY process, it lets go of it (`FreeConsole`) and the black window closes
//! a moment after it appeared. Started from a terminal the console has other
//! processes — the shell — and nothing changes: the CLI keeps printing where
//! the person typed.
//!
//! The decision is `shouldReleaseConsole`, pure and tested; the Win32 calls
//! are the few lines of `releaseIfOnlyOwner`. Core tier.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");

/// Whether this start shows a window of its own rather than printing an
/// answer: the editor and the welcome sheet (`zigame`, `zigame editor`), and a
/// packaged game's launcher (`zigame` with a launch file beside it) — every
/// one of them `.editor`, implicitly or by name — unless `--headless`, whose
/// output is the point (a launcher test piping `--headless --seconds 2`).
pub fn entersGuiMode(invocation: args.Invocation) bool {
    return invocation.command == .editor and !invocation.headless;
}

/// Let go of the console when it exists only for this process and the process
/// is entering a GUI mode. `process_count` is `GetConsoleProcessList`'s: 0 is
/// no console at all (a GUI program, a service — nothing to let go of), 1 is a
/// console Windows made for this process alone, 2 or more is a terminal's,
/// shared with the shell that is waiting for this process's output.
pub fn shouldReleaseConsole(invocation: args.Invocation, process_count: u32) bool {
    return process_count == 1 and entersGuiMode(invocation);
}

/// `GetStdHandle`/`SetStdHandle` ids: `STD_INPUT_HANDLE`, `STD_OUTPUT_HANDLE`,
/// `STD_ERROR_HANDLE` ((DWORD)-10, -11, -12).
const std_handles = [_]u32{ 0xFFFF_FFF6, 0xFFFF_FFF5, 0xFFFF_FFF4 };

const kernel32 = struct {
    extern "kernel32" fn GetConsoleProcessList(list: [*]u32, count: u32) callconv(.winapi) u32;
    extern "kernel32" fn FreeConsole() callconv(.winapi) i32;
    extern "kernel32" fn SetStdHandle(which: u32, handle: ?*anyopaque) callconv(.winapi) i32;
};

/// Windows: ask how many processes share this console and let go of it when
/// `shouldReleaseConsole` says so. The standard handles are set to none as
/// well, so nothing later writes to a handle the released console may have
/// closed (and a handle value the system may hand to someone else): stdout
/// and stderr then behave as a double-clicked GUI program's, which write
/// nowhere and fail nothing. Call it before anything touches stdout or stderr.
/// Returns whether the console was released. Elsewhere: false.
pub fn releaseIfOnlyOwner(invocation: args.Invocation) bool {
    if (builtin.os.tag != .windows) return false;
    // No system call at all for a command that prints its answer.
    if (!entersGuiMode(invocation)) return false;
    // The count, not the list: a buffer too small still returns the count.
    var processes: [4]u32 = undefined;
    const count = kernel32.GetConsoleProcessList(&processes, processes.len);
    if (!shouldReleaseConsole(invocation, count)) return false;
    if (kernel32.FreeConsole() == 0) return false;
    for (std_handles) |which| _ = kernel32.SetStdHandle(which, null);
    return true;
}

test {
    _ = @import("console_release_tests.zig");
}
