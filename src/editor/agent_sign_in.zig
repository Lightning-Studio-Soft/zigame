//! **A sign-in, or a sign-out, as the maker's own program does it**: started with the
//! account's set-up (`agent/launch.zig`), beside the window, for the setup card and
//! Settings. What it prints, its page and its code are read from the process this gives.
//!
//! It runs beside its program, never in a project's folder: nothing of a project has a word
//! in it.
const std = @import("std");
const agent_api = @import("../agent/api.zig");
const launch = @import("../agent/launch.zig");
const ways = @import("../agent/ways.zig");
const blocking_io = @import("../util/blocking_io.zig");
const console_card = @import("../agent/console_process.zig");

const Allocator = std.mem.Allocator;

/// More than any of the programs' ways in has.
const max_args = 7;

/// **Run `executable` with `args`** for the account of `set_up` (null: the agent as it is
/// found). A `key` goes to its input and nowhere else. The caller's to `destroy`.
pub fn start(allocator: Allocator, provider: agent_api.Provider, executable: []const u8, set_up: ?*const launch.SetUp, args: []const []const u8, key: ?[]const u8) error{ OutOfMemory, WriteFailed }!*console_card.ConsoleProcess {
    std.debug.assert(args.len <= max_args);
    var argv: [max_args + 1][]const u8 = undefined;
    argv[0] = executable;
    @memcpy(argv[1..][0..args.len], args);
    var display_buffer: [128]u8 = undefined;
    var environ = try launch.environ(allocator, null, set_up);
    defer environ.deinit();
    environ.makeFolder(blocking_io.io());
    const process = try console_card.ConsoleProcess.startWith(allocator, argv[0 .. args.len + 1], std.fs.path.dirname(executable) orelse ".", display(&display_buffer, provider, args), .{
        .stdin = .pipe,
        .environ = &environ.map,
        .maker = provider,
    });
    errdefer process.destroy();
    if (key) |secret| process.sendLast(secret) catch return error.WriteFailed;
    return process;
}

/// "codex login --device-auth": what runs, by the program's plain name.
fn display(buffer: []u8, provider: agent_api.Provider, args: []const []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll(ways.programName(provider)) catch {};
    for (args) |arg| writer.print(" {s}", .{arg}) catch break;
    return writer.buffered();
}

test {
    _ = @import("agent_sign_in_tests.zig");
}
