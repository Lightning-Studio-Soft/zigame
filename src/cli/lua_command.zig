//! **`zigame lua <dir> "<chunk>"`** — the command-line door of the `run_lua`
//! op (docs/SCRIPTING.md → "The agent's Lua", D24 as amended). Core tier on
//! purpose, like `package_commands.zig`: `cli/commands.zig` opens the session
//! and hands its `api.Ops` here, so what a person sees on the terminal is
//! tested in the fast `zig build test`.
//!
//! The chunk runs against the default scene with the scripts' API; a change is
//! one `edit: Lua: <first line>` checkpoint (its body names the chunk), or,
//! in a project without git, the scene saved. `--json` prints what the MCP tool
//! answers (`mcp/tools.writeRunLuaJson`), so the two doors say one thing.
const std = @import("std");
const api = @import("../ops/api.zig");
const mcp_tools = @import("../mcp/tools.zig");

const Writer = std.Io.Writer;

/// Done.
pub const exit_ok: u8 = 0;
/// The chunk failed, or the op did (the reason is printed).
pub const exit_failure: u8 = 1;

/// What `zigame lua` was asked, from the parsed command line.
pub const LuaCommand = struct {
    /// The chunk, as typed (one shell word: quote it).
    source: []const u8,
    json: bool = false,
    /// Where a change is saved when there is no git to checkpoint it.
    scene_path: []const u8,
};

/// Run the chunk, then print its answer, what it touched and the checkpoint.
pub fn lua(arena: std.mem.Allocator, ops: api.Ops, command: LuaCommand, out: *Writer) !u8 {
    var result = ops.runLua(arena, .{ .source = command.source, .checkpoint = .direct_edit }) catch |err| {
        try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
        return exit_failure;
    };
    defer result.deinit();
    // No git: the change is kept in the scene file all the same.
    const saved = result.changed() and result.err.len == 0 and result.checkpoint_error != null;
    if (saved) {
        ops.saveScene(command.scene_path) catch |err| {
            try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
            return exit_failure;
        };
    }
    if (command.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try mcp_tools.writeRunLuaJson(&json, &result);
        try out.writeByte('\n');
        return if (result.err.len > 0) exit_failure else exit_ok;
    }
    if (result.err.len > 0) {
        try out.print("error: {s}\n", .{result.err});
    } else {
        try out.print("{s}\n", .{result.value_json});
    }
    try writeTouched(out, result.changes);
    if (result.commit.len > 0) {
        try out.print("  changed the scene: checkpoint {s}\n", .{result.commit[0..@min(result.commit.len, 7)]});
    } else if (saved) {
        try out.print("  changed the scene: saved {s} (not checkpointed: no git)\n", .{command.scene_path});
    } else if (result.changed() and result.err.len > 0) {
        try out.writeAll("  not saved: the chunk failed, so what it changed before the error was thrown away with this process\n");
    }
    return if (result.err.len > 0) exit_failure else exit_ok;
}

/// `  touched: #4 Coin 1 (set MeshRenderer), #9 Enemy (spawned)` — one line.
fn writeTouched(out: *Writer, changes: []const api.LuaChange) !void {
    if (changes.len == 0) return;
    try out.writeAll("  touched:");
    var index: usize = 0;
    var first_entry = true;
    while (index < changes.len) {
        const group = changes[index];
        var end = index;
        while (end < changes.len and changes[end].entity == group.entity and std.mem.eql(u8, changes[end].name, group.name)) end += 1;
        try out.print("{s} #{d} {s} (", .{ if (first_entry) "" else ",", group.entity, if (group.name.len > 0) group.name else "unnamed" });
        for (changes[index..end], 0..) |change, position| {
            if (position > 0) try out.writeAll(", ");
            switch (change.kind) {
                .set => try out.print("set {s}", .{change.component}),
                .remove => try out.print("removed {s}", .{change.component}),
                .spawned => try out.writeAll("spawned"),
                .destroyed => try out.writeAll("destroyed"),
            }
        }
        try out.writeAll(")");
        first_entry = false;
        index = end;
    }
    try out.writeAll("\n");
}

test {
    _ = @import("lua_command_tests.zig");
}
