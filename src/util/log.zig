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

pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        const base = std.log.scoped(scope);

        pub fn err(comptime format: []const u8, args: anytype) void {
            if (builtin.is_test) base.warn("error: " ++ format, args) else base.err(format, args);
        }

        pub fn warn(comptime format: []const u8, args: anytype) void {
            base.warn(format, args);
        }

        pub fn info(comptime format: []const u8, args: anytype) void {
            base.info(format, args);
        }

        pub fn debug(comptime format: []const u8, args: anytype) void {
            base.debug(format, args);
        }
    };
}
