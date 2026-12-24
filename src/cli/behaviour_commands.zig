//! **`zigame behaviour`**: where zigame does something else than an older one
//! did with the same game, which way the project has it, and one of them turned
//! on or off (docs/PROJECT_FORMAT.md → "Behaviour"). `ops/behaviour_ops.zig`
//! does the work; this prints it. `commands.zig` opens the project.
const std = @import("std");
const args_mod = @import("args.zig");
const mcp_tools = @import("../mcp/tools.zig");
const behaviour_ops = @import("../ops/behaviour_ops.zig");
const Session = @import("../ops/ops.zig").Session;
const shell_word = @import("../util/shell_word.zig");

const Writer = std.Io.Writer;

/// `zigame behaviour <dir> [ls] | on|off <name|all> [--json]`.
pub fn run(arena: std.mem.Allocator, session: *Session, invocation: args_mod.Invocation, out: *Writer) !u8 {
    const action = invocation.behaviour_action orelse .ls;
    const answer = behaviour_ops.act(session, arena, switch (action) {
        .ls => .{},
        .on, .off => .{ .turn = invocation.rest()[0], .on = action == .on },
    }) catch |err| {
        try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
        return 1;
    };
    if (invocation.json) {
        try out.print("{s}\n", .{try behaviour_ops.answerJson(arena, answer)});
        return 0;
    }
    try out.print("{s}: {s}.\n", .{ invocation.dir.?, answer.note });
    for (answer.changes) |change| {
        try out.print("  {s:<3} {s} (since {s})\n      on:  {s}\n      off: {s}\n", .{ if (change.on) "on" else "off", change.name, change.since, change.now, change.before });
    }
    if (answer.checkpoint != null) try out.print("Undo it with `zigame undo {f}`.\n", .{shell_word.of(invocation.dir.?)});
    return 0;
}

test {
    _ = @import("behaviour_commands_tests.zig");
}
