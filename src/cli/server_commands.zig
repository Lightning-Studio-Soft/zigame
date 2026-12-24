//! **`zigame-server`'s commands** (`src/server_main.zig`, docs/NETWORKING.md ->
//! "The container"): the doors a server box needs, and nothing that draws.
//!
//! - `serve` (and `net serve`): the dedicated server itself.
//! - `net host|join --headless`, with `--bot`: a headless peer, so a second box
//!   can fill a server with bots (`tools/net/soak.sh`'s players) without the
//!   graphics build.
//! - `net simulate`: the project's netcode against simulated players, with no
//!   socket: the box checks the game stays in sync before it takes players.
//! - `check`: the project the box carries is sound, its play tests included.
//! - `version` and `help`.
//!
//! Each is the full `zigame`'s own function (`game_commands.runNet`,
//! `test_commands.runCheck`), so the server build runs the same code; only the
//! dispatch is narrower. Anything else is refused with a pointer to the full
//! `zigame`, and so is a `net host` or `join` with a window.
const std = @import("std");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const game_commands = @import("game_commands.zig");
const test_commands = @import("test_commands.zig");
const engine_version = @import("../version.zig");
const old_name = @import("../ecs/old_name.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

/// Entry point for `server_main.zig`: parse the command line and run it.
pub fn run(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    var out_buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = init.minimal.args.toSlice(arena) catch |err| {
        out.print("zigame-server: cannot read arguments ({s})\n", .{@errorName(err)}) catch {};
        return commands.exit_usage;
    };
    const argv: []const []const u8 = if (raw.len > 0) raw[1..] else &.{};
    // The old names it says, told once each (`commands.run` does the same).
    var heard: old_name.Heard = .{};
    _ = old_name.listen(&heard);
    defer _ = old_name.listen(null);
    const invocation = args_mod.parse(argv) catch |err| {
        out.print("zigame-server: {s}\n\n", .{args_mod.describeError(err)}) catch {};
        usage(out) catch {};
        return commands.exit_usage;
    };
    // The person's answer to the trust question, given ahead, as `zigame` reads it.
    command_session.trust_flag = invocation.trust or if (init.environ_map.get("ZIGAME_TRUST")) |value| std.mem.eql(u8, value, "1") else false;
    var stderr_buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    var said = args_mod.old_commands.say(&stderr.interface, "zigame-server", &heard, 0);
    defer said = args_mod.old_commands.say(&stderr.interface, "zigame-server", &heard, said);
    return execute(init, invocation, argv, out) catch |err| {
        out.flush() catch {};
        std.debug.print("zigame-server: {s}\n", .{@errorName(err)});
        return commands.exit_failure;
    };
}

/// What the server build does with a parsed command line (`argv` for the words
/// of a refusal).
pub fn execute(init: std.process.Init, invocation: Invocation, argv: []const []const u8, out: *Writer) !u8 {
    switch (decide(invocation)) {
        .usage => {
            try usage(out);
            return if (invocation.command == .help) commands.exit_ok else commands.exit_usage;
        },
        .version => {
            try out.print("{s}\n", .{engine_version.caption});
            return commands.exit_ok;
        },
        .net => return game_commands.runNet(init, invocation, out),
        .check => return test_commands.runCheck(init, invocation, out),
        .needs_window => {
            try out.print("zigame-server: `net {s}` here runs only with --headless: this build has no window (the full zigame has one)\n", .{@tagName(invocation.net_action.?)});
            return commands.exit_usage;
        },
        .refused => {
            const word = if (invocation.command == .editor) "editor" else if (argv.len > 0) argv[0] else "";
            try out.print("zigame-server: `{s}` is not in the server build, which runs serve, net simulate, net host|join --headless, check and version; the full zigame has every command (docs/COMMANDS.md)\n", .{word});
            return commands.exit_usage;
        },
    }
}

/// The server build's answer to a command, before anything opens.
pub const Decision = enum { usage, version, net, check, needs_window, refused };

pub fn decide(invocation: Invocation) Decision {
    return switch (invocation.command) {
        .help => .usage,
        .version => .version,
        // No command at all is `zigame`'s editor: here, the list of what there is.
        .editor => if (invocation.implicit and invocation.dir == null) .usage else .refused,
        .check => .check,
        .net => switch (invocation.net_action.?) {
            .serve, .simulate, .told => .net,
            .host, .join => if (invocation.headless) .net else .needs_window,
        },
        else => .refused,
    };
}

/// Whether a line of `zigame --help` is one of the server build's doors.
fn served(comptime syntax: []const u8) bool {
    return std.mem.startsWith(u8, syntax, "zigame serve ") or
        std.mem.startsWith(u8, syntax, "zigame net ") or
        std.mem.startsWith(u8, syntax, "zigame check ");
}

/// `zigame-server --help`: the server build's lines of `zigame --help`, word
/// for word (`args.usage_lines`), each starting `zigame-server`.
pub fn usage(writer: *Writer) Writer.Error!void {
    try writer.writeAll("zigame-server — the zigame dedicated server, with no window, GPU or editor (docs/NETWORKING.md -> \"The container\")\n\nUsage:\n");
    inline for (args_mod.usage_lines) |line| {
        if (comptime served(line.syntax)) {
            try writer.print("  zigame-server{s}\n      {s}\n", .{ line.syntax["zigame".len..], comptime line.description() });
        }
    }
    try writer.writeAll(
        \\  zigame-server --version
        \\      Print the engine's version.
        \\
        \\`net host` and `net join` run here only with --headless. Every other command,
        \\and every one with a window, is the full zigame's.
        \\
    );
}

test {
    _ = @import("server_commands_tests.zig");
}
