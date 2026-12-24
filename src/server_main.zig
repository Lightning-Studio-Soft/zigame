//! The `zigame-server` binary: `serve` and the other doors a server box needs,
//! with no window, GPU or editor code in it (`cli/server_commands.zig`,
//! docs/NETWORKING.md -> "The container"). `zig build server` builds it from
//! the same core modules as `zigame` and none of the graphics ones, so a match
//! it serves is the full build's game; the log and the panic handler are the
//! full build's too (`main.zig`).
const std = @import("std");
const console_log = @import("package/console_log.zig");
const crash_report = @import("util/crash_report.zig");
const fatal_signal = @import("util/fatal_signal.zig");
const open_file_limit = @import("util/open_file_limit.zig");
const server_commands = @import("cli/server_commands.zig");

/// The same `std.log` as `zigame`: the ring buffer and stderr, at the same
/// runtime level, so `serve` prints the same lines from either binary.
pub const std_options: std.Options = .{ .logFn = console_log.logFn };

/// The same panic path as `zigame` (`main.zig`); outside the editor the opt-in
/// crash report is off, so this is the default handler.
pub const panic = std.debug.FullPanic(crashPanic);

fn crashPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = crash_report.onPanic(message, first_trace_address orelse @returnAddress(), null);
    std.debug.defaultPanic(message, first_trace_address);
}

/// What tells `runtime/standalone.zig` that this binary has no window code.
pub const zigame_windowless = true;

pub fn main(init: std.process.Init) u8 {
    fatal_signal.install();
    open_file_limit.raise();
    return server_commands.run(init);
}

test {
    _ = server_commands;
}
