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
const log_console = @import("../ops/log_console.zig");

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
    // launcher's does at its first warning; what is written on it is what
    // `console_log.logFn` writes.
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
    const shown: log_buffer.Line = .of("{s}", &.{line});
    var text: log_buffer.Text = undefined;
    text.fill(shown, text.buffer.len);
    const written = log_console.showOn(locked.terminal(), .warn, "", shown, &text);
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

test "the console shows what passes the level and the scope, and all of it" {
    // Standard error is a pipe for a moment, which Windows has other calls for.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Asked for the quiet scopes back, it would rightly show them.
    if (std.c.getenv(console_log.verbose_env) != null) return error.SkipZigTest;
    const posix = std.posix;
    const before = console_log.stderrLevel();
    defer console_log.setStderrLevel(before);

    var ends: [2]posix.fd_t = undefined;
    try expect(posix.system.pipe(&ends) == 0);
    defer _ = posix.system.close(ends[0]);
    {
        const old: posix.fd_t = @intCast(posix.system.dup(posix.STDERR_FILENO));
        defer _ = posix.system.close(old);
        _ = posix.system.dup2(ends[1], posix.STDERR_FILENO);
        _ = posix.system.close(ends[1]);
        defer _ = posix.system.dup2(old, posix.STDERR_FILENO);

        console_log.setStderrLevel(.warn);
        console_log.logFn(.info, .console_check, "too low {d}", .{1});
        console_log.logFn(.warn, .console_check, "loud enough {d}", .{2});
        console_log.logFn(.err, .default, "an error {d}", .{3});
        console_log.setStderrLevel(.debug);
        console_log.logFn(.info, .dvui, "chatter {d}", .{4});
        console_log.logFn(.warn, .dvui, "no chatter {d}", .{5});
        console_log.logFn(.debug, .console_check, "everything {d}", .{6});
    }
    var said: [1024]u8 = undefined;
    var length: usize = 0;
    while (true) {
        const more = posix.system.read(ends[0], said[length..].ptr, said.len - length);
        if (more <= 0) break;
        length += @intCast(more);
    }
    var lines = std.mem.tokenizeScalar(u8, said[0..length], '\n');
    // What stands before the message has colours where somebody asks for them.
    for ([_][]const u8{ "loud enough 2", "an error 3", "no chatter 5", "everything 6" }) |wanted| {
        try expect(std.mem.endsWith(u8, lines.next() orelse "", wanted));
    }
    try expect(lines.next() == null);
}
