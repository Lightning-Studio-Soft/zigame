//! The binary's log function when there is no console at all
//! (`console_log.zig`): a packaged Windows launcher is a GUI program
//! (`pe_subsystem.zig`), and a double-clicked one starts with NO standard
//! handles — and after the editor lets go of its console
//! (`cli/console_release.zig`) neither has it. A log line must then be written
//! nowhere and fail nothing: no crash, no hang, no stack trace printed about
//! the failure. Core tier: part of `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const console_log = @import("console_log.zig");
const log_buffer = @import("../ops/log_buffer.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `STD_ERROR_HANDLE`, (DWORD)-12.
const std_error_handle: u32 = 0xFFFF_FFF4;

const kernel32 = struct {
    extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetStdHandle(which: u32, handle: ?*anyopaque) callconv(.winapi) i32;
};

test "with no standard error handle, a log line goes nowhere and nothing fails" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The process's stderr becomes what a double-clicked GUI program has:
    // none. Put back before anything else in this binary writes.
    const saved = kernel32.GetStdHandle(std_error_handle);
    try expect(kernel32.SetStdHandle(std_error_handle, null) != 0);
    defer _ = kernel32.SetStdHandle(std_error_handle, saved);

    // A fresh Io reads the process's stderr the first time it is locked, as a
    // launcher's does at its first warning; this is the path every
    // `std.log.defaultLog` call (and so `console_log.logFn`) takes.
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var buffer: [64]u8 = undefined;
    const locked = try io.lockStderr(&buffer, null);
    // No console behind it: the terminal check answers "no colour" rather
    // than failing.
    try expect(locked.terminal_mode == .no_color);
    // Longer than the buffer, so the write really reaches the (missing)
    // handle inside the call: refused with an error, never a panic.
    const line = "a warning with nowhere to go, long enough to be written out before the call returns";
    const written = std.log.defaultLogFileTerminal(.warn, .default, "{s}", .{line}, locked.terminal());
    const reason = locked.file_writer.err;
    io.unlockStderr();
    try std.testing.expectError(error.WriteFailed, written);
    try expectEqual(@as(?anyerror, error.NotOpenForWriting), reason);
}

test "the log drawer keeps a line whatever the console does with it" {
    // Every line reaches the ring buffer the `logs` op and the drawer read,
    // including ones a packaged game's lowered level keeps off stderr.
    const before = console_log.stderrLevel();
    defer console_log.setStderrLevel(before);
    console_log.setStderrLevel(.err);
    console_log.logFn(.info, .console_check, "kept for the drawer {d}", .{42});
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    const newest = snapshot.get(snapshot.len() - 1);
    try expectEqualStrings("kept for the drawer 42", newest.slice());
    try expectEqualStrings("console_check", newest.scopeName());
}
