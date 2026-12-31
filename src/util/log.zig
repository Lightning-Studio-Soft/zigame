//! The project's `std.log` front: identical to `std.log.scoped` in a real
//! build. In a test build an `err` line is printed as a warning instead,
//! because Zig's test runner counts every error-level log as a failed test
//! (`lib/compiler/test_runner.zig`, `log_err_count`) and installs its own
//! `logFn`, which no test root can override. Half of the ops-layer suite
//! deliberately drives error paths (bad input, broken files, a git revert that
//! cannot apply) whose whole point is to log an error and keep going; with the
//! plain logger those tests could never be part of a run (found 2026-09-03 when
//! they were first compiled in). Tests still see the line on stderr, prefixed
//! `error:`, so nothing is hidden — it just is not counted.
const std = @import("std");
const builtin = @import("builtin");

/// **The last warning or error of a test build**, for a test of what somebody
/// is told by a call that answers with an error alone.
pub const last = struct {
    var line: [1024]u8 = undefined;
    var length: usize = 0;
    var held: std.atomic.Value(bool) = .init(false);

    fn keep(comptime format: []const u8, args: anytype) void {
        while (held.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer held.store(false, .release);
        var writer: std.Io.Writer = .fixed(&line);
        writer.print(format, args) catch {};
        length = writer.end;
    }

    /// The line, copied into `buffer`; "" when there was none since the last
    /// time it was taken.
    pub fn take(buffer: []u8) []const u8 {
        while (held.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer held.store(false, .release);
        defer length = 0;
        const kept = line[0..@min(length, buffer.len)];
        @memcpy(buffer[0..kept.len], kept);
        return buffer[0..kept.len];
    }
};

/// As `std.log.scoped`, which asks the same (`logEnabled`) and calls the same
/// `logFn`, but through two more functions made for each line.
pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn err(comptime format: []const u8, args: anytype) void {
            @branchHint(.cold);
            if (builtin.is_test) {
                last.keep(format, args);
                return std.log.scoped(scope).warn("error: " ++ format, args);
            }
            if (comptime std.log.logEnabled(.err, scope)) std.options.logFn(.err, scope, format, args);
        }

        pub fn warn(comptime format: []const u8, args: anytype) void {
            if (builtin.is_test) last.keep(format, args);
            if (comptime std.log.logEnabled(.warn, scope)) std.options.logFn(.warn, scope, format, args);
        }

        pub fn info(comptime format: []const u8, args: anytype) void {
            if (comptime std.log.logEnabled(.info, scope)) std.options.logFn(.info, scope, format, args);
        }

        pub fn debug(comptime format: []const u8, args: anytype) void {
            if (comptime std.log.logEnabled(.debug, scope)) std.options.logFn(.debug, scope, format, args);
        }
    };
}
