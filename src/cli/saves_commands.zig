//! **`zigame saves`**: the project's saved games, one of them kept as a sample,
//! and every sample loaded as a player's game loads it, with what is lost
//! (docs/PROJECT_FORMAT.md → "Sample saves"). `ops/sample_save_ops.zig` does
//! the work; this prints it. `commands.zig` opens the project.
const std = @import("std");
const args_mod = @import("args.zig");
const mcp_tools = @import("../mcp/tools.zig");
const game_tools = @import("../mcp/game_tools.zig");
const sample = @import("../save/sample.zig");
const sample_save_ops = @import("../ops/sample_save_ops.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Losses printed of one sample; `--json` has all of them.
const shown_losses = 20;

/// `zigame saves <dir> [ls] | keep <slot> [--name <name>] | check [<name>]
/// [--json]`. 1 when a sample does not load whole.
pub fn run(arena: Allocator, session: *Session, invocation: args_mod.Invocation, out: *Writer) !u8 {
    return switch (invocation.saves_action orelse .ls) {
        .ls => list(arena, session, invocation, out),
        .keep => {
            const answer = sample_save_ops.act(session, arena, .{ .action = .keep, .slot = invocation.rest()[0], .name = invocation.name }) catch |err| return refused(out, err);
            try out.print("{s}.\n", .{answer.note});
            return 0;
        },
        .check => {
            const rest = invocation.rest();
            const answer = sample_save_ops.act(session, arena, .{ .action = .check, .name = if (rest.len > 0) rest[0] else null }) catch |err| return refused(out, err);
            if (invocation.json) {
                try out.print("{s}\n", .{try sample_save_ops.answerJson(arena, answer)});
            } else {
                try out.print("{s}: {s}.\n", .{ invocation.dir.?, answer.note });
                for (answer.samples) |one| try sample.writeWords(out, one, shown_losses);
            }
            return if (answer.not_whole > 0) 1 else 0;
        },
    };
}

fn list(arena: Allocator, session: *Session, invocation: args_mod.Invocation, out: *Writer) !u8 {
    const slots = session.ops().listSaves(arena) catch |err| return refused(out, err);
    if (invocation.json) {
        try out.print("{s}\n", .{try game_tools.savesJson(arena, slots)});
        return 0;
    }
    if (slots.len == 0) {
        try out.print("{s}: no saved games.\n", .{invocation.dir.?});
        return 0;
    }
    try out.print("{s}: {d} saved game{s}, the newest first.\n", .{ invocation.dir.?, slots.len, if (slots.len == 1) "" else "s" });
    for (slots) |slot| {
        if (slot.reason.len > 0) {
            try out.print("  {s}: {s}\n", .{ slot.slot, slot.reason });
        } else {
            try out.print("  {s}: {s}, {d} entit{s}, {d} variable{s}\n", .{ slot.slot, slot.scene, slot.entities, if (slot.entities == 1) "y" else "ies", slot.variables, if (slot.variables == 1) "" else "s" });
        }
    }
    return 0;
}

fn refused(out: *Writer, err: anytype) !u8 {
    try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
    return 1;
}

test {
    _ = @import("saves_commands_tests.zig");
}
