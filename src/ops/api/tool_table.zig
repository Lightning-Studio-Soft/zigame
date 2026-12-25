//! The MCP tool table: one `Tool` row per built-in tool, the names that must
//! never be tools, and the resources. The rows live in `tools_*.zig`, one file
//! per run of the table, joined here in the table's order.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.

const std = @import("std");
const builtin = @import("builtin");
const old_name = @import("../../ecs/old_name.zig");
const tools_scene = @import("tools_scene.zig");
const tools_game = @import("tools_game.zig");
const tools_tripo = @import("tools_tripo.zig");
const tools_session = @import("tools_session.zig");
const tools_playtest = @import("tools_playtest.zig");
const tools_world = @import("tools_world.zig");
const tools_history = @import("tools_history.zig");
const tools_settings = @import("tools_settings.zig");
const tools_publish = @import("tools_publish.zig");
const tools_systems = @import("tools_systems.zig");
const tools_authoring = @import("tools_authoring.zig");
const tools_story = @import("tools_story.zig");
const tools_effects = @import("tools_effects.zig");
const tools_lanes = @import("tools_lanes.zig");

/// One entry per capability, in the order the CLI and the MCP tool list present
/// them. The MCP server derives `tools/list` from this table and the CLI derives
/// its subcommand help from it, so the three doors cannot drift. `input_schema`
/// is the JSON Schema of the tool arguments (MCP `inputSchema`).
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
    /// Changes project or world state (MCP `readOnlyHint` is the inverse).
    mutates: bool,
    /// Never auto-approvable: destructive or needs a human (MCP
    /// `_meta["anthropic/requiresUserInteraction"]`).
    requires_user_interaction: bool = false,
    /// Names the tool had before: a call by one is a call of this one
    /// (docs/PROJECT_FORMAT.md -> "When a name changes").
    was: []const old_name.OldName = &.{},
    /// Names its arguments had before, each with the argument it is now.
    old_arguments: []const old_name.OldWord = &.{},
    /// Words an argument took before, each with the word that means it now.
    old_words: []const OldArgumentWord = &.{},
};

/// `mode: "fast"` is `mode: "quick"` since some release.
pub const OldArgumentWord = struct { argument: []const u8, word: []const u8, now: []const u8, since: []const u8 };

/// Every built-in MCP tool, in the order `tools/list`, the CLI help and the
/// chat's `/` commands show them: the row files below, joined in this order
/// (`tool_table_tests.zig` holds the order).
pub const tools = tools_scene.rows ++
    tools_game.rows ++
    tools_tripo.rows ++
    tools_session.rows ++
    tools_playtest.rows ++
    tools_world.rows ++
    tools_history.rows ++
    tools_settings.rows ++
    tools_publish.rows ++
    tools_systems.rows ++
    tools_authoring.rows ++
    tools_story.rows ++
    tools_effects.rows ++
    tools_lanes.rows ++
    tools_lanes.session_rows;

/// **The tool called `name`**, or the one that was called that: then whoever
/// listens on this thread is told (`old_name.zig`). Null for no tool of ours.
pub fn find(name: []const u8) ?*const Tool {
    if (builtin.is_test) for (pretended) |*tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    for (&tools) |*tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    for (renamedTools()) |list| for (list) |*tool| {
        const old = old_name.find(tool.was, name) orelse continue;
        old_name.tell(.{ .kind = .tool, .was = old.name, .now = tool.name, .since = old.since });
        return tool;
    };
    return null;
}

/// Whether any tool had another name.
pub fn anyRenamed() bool {
    for (renamedTools()) |list| for (list) |tool| if (tool.was.len != 0) return true;
    return false;
}

/// What the tool called `name` is called today: `name` itself for one that kept
/// its name and for no tool of ours. Tells nobody.
pub fn nameToday(name: []const u8) []const u8 {
    const before = old_name.listen(null);
    defer _ = old_name.listen(before);
    return if (find(name)) |tool| tool.name else name;
}

/// The tools an old name is looked for in: the table's, and a test's.
fn renamedTools() [2][]const Tool {
    const ours = comptime ours: {
        var list: []const Tool = &.{};
        for (tools) |tool| {
            if (tool.was.len != 0) list = list ++ &[_]Tool{tool};
        }
        break :ours list;
    };
    return .{ ours, if (builtin.is_test) pretended else &.{} };
}

/// `given`, a call's arguments, in the names and words `tool` has for them now:
/// itself when it says no old one. Of an argument said by both its names the
/// new one is read. Whoever listens on this thread is told.
pub fn argumentsToday(arena: std.mem.Allocator, tool: *const Tool, given: ?std.json.ObjectMap) error{OutOfMemory}!?std.json.ObjectMap {
    var now = given orelse return null;
    var ours = false;
    for (tool.old_arguments) |old| {
        const value = now.get(old.word) orelse continue;
        old_name.tell(.{ .kind = .argument, .owner = tool.name, .was = old.word, .now = old.now, .since = old.since });
        if (!ours) now = try now.clone(arena);
        ours = true;
        _ = now.orderedRemove(old.word);
        if (!now.contains(old.now)) try now.put(arena, old.now, value);
    }
    for (tool.old_words) |old| {
        const value = now.get(old.argument) orelse continue;
        if (value != .string or !std.mem.eql(u8, value.string, old.word)) continue;
        old_name.tell(.{ .kind = .word, .owner = old.argument, .was = old.word, .now = old.now, .since = old.since });
        if (!ours) now = try now.clone(arena);
        ours = true;
        try now.put(arena, old.argument, .{ .string = old.now });
    }
    return now;
}

/// The tools a test puts in the table, one of a tool's name in its place.
var pretended: []const Tool = &.{};

/// Pretend `list`, until the answer is handed to `pretend` again. Only a test
/// build looks at it.
pub fn pretend(list: []const Tool) []const Tool {
    defer pretended = list;
    return pretended;
}

comptime {
    @setEvalBranchQuota(100_000);
    for (tools) |tool| {
        old_name.checkList("tool " ++ tool.name, tool.was);
        for (tool.was) |old| {
            for (tools) |other| if (std.mem.eql(u8, other.name, old.name)) @compileError("tool " ++ tool.name ++ ": " ++ old.name ++ " is still a tool, so it is no old name");
        }
        for (tool.old_arguments, 0..) |old, index| {
            old_name.checkSince("tool " ++ tool.name ++ "." ++ old.word, old.since);
            // Of two old names of one argument the first here is read.
            for (tool.old_arguments[0..index]) |before| if (std.mem.eql(u8, before.now, old.now)) old_name.checkNewestFirst("tool " ++ tool.name, before.since, old.since);
        }
        for (tool.old_words) |old| old_name.checkSince("tool " ++ tool.name ++ "." ++ old.argument, old.since);
    }
}

/// Checkpoint-history capabilities that must **never** become MCP tools
/// (docs/HISTORY.md → "Which capabilities may be agent tools"). Like Undo, they
/// are the person's answer to what the agent did, and an agent that can roll
/// itself back can erase the evidence. The test below is the guard.
pub const forbidden_tool_names = [_][]const u8{
    "rollback",
    "return_to_latest",
    "switch_to",
    "make_main_line",
    "keep_both",
    "delete_version",
    "restore_aside",
    "undo",
    "redo",
    // Not a history capability, the same reason: Discard throws away values a
    // person tuned while playing that exist NOWHERE else — no file, no
    // checkpoint, nothing Undo can bring back.
    // Keep is a tool; Discard is the person's.
    "discard_play_changes",
    // Deleting a scene file is the person's, like `asset rm`: git can
    // bring it back, but an agent that clears out "unused" levels is deleting
    // work a person may still want.
    "delete_scene",
    // (`set_signing` was here until the rule on D27, 2026-09-27:
    // "the agent may propose and write that configuration through a tool the
    // person approves". It is a tool now with `requires_user_interaction`, so
    // every write is a card the person answers, and it never names a program
    // to run — `signing.agentProblem`.)
    // Uploading a release publishes OUTSIDE the machine, to the person's own
    // itch.io page with their own credentials: the agent may build a
    // release (`publish`, which asks first) but never put it in front of
    // players.
    "upload_release",
    // Connecting itch.io downloads a program onto the person's machine and
    // logs it into their itch.io account in their browser (D25 as amended
    // 2026-09-27): the person's click, like the upload it prepares.
    "connect_itch",
    // What the person always allows is the person's answer to the
    // agent, like Undo: theirs to look over and to take back, never the
    // agent's to read, trim or wipe.
    "list_permissions",
    "remove_permission",
    "reset_permissions",
    // D49: the person's Add on either list, its Remove, and the switch that
    // skips every prompt — the most dangerous answer of all, never an agent's.
    "add_permission",
    "set_permission_bypass",
    // Setting up Blender downloads a program onto the person's machine and
    // writes into their Blender's own scripts folder: the person's
    // click, like connecting itch.io. The agent's door is `blender_status`,
    // which says when it is missing and who can fix that.
    "setup_blender",
    // Setting up a coding agent downloads a program onto the person's machine and signs
    // it in to their account: the person's click, and an agent asking for it has one.
    "setup_agent",
    // Turbo mode answers every prompt for the person while no one is at the
    // keyboard: turning it on grants
    // what a policy names, so it is the person's, like the switch above.
    "turbo",
    // Taking a lane away throws out its copy (D54 (8)): the person's alone,
    // like delete_scene. The agent stops a lane (`lane_stop`) or merges it.
    "lane_rm",
    // How many lanes' copies are kept and whether they go to the remote:
    // the person's own setting, and the upload reaches the network with
    // their credentials.
    "lane_keep",
};

/// Resources the MCP server exposes (read-only views the agent can pull in).
pub const Resource = struct {
    uri: []const u8,
    name: []const u8,
    description: []const u8,
    mime_type: []const u8,
};

pub const resources = [_]Resource{
    .{ .uri = "zigame://scene", .name = "Open scene", .description = "The open world as scene JSON (same format as scenes/*.json).", .mime_type = "application/json" },
    .{ .uri = "zigame://schema", .name = "Scene schema", .description = "JSON Schema for scene files and every registered component.", .mime_type = "application/schema+json" },
    .{ .uri = "zigame://logs", .name = "Engine logs", .description = "The most recent engine log lines.", .mime_type = "text/plain" },
    .{ .uri = "zigame://events", .name = "Event trace", .description = "The most recent game events with their frame numbers (input, collisions, script errors, spawns, ...).", .mime_type = "application/json" },
    .{ .uri = "zigame://selection", .name = "Selection", .description = "What the person has selected in the editor: the primary entity and the whole set, with names.", .mime_type = "application/json" },
    .{ .uri = "zigame://history", .name = "Checkpoint history", .description = "The project's checkpoints newest first, with their kind, caption, files changed and any versions or forks on them (the `history` tool's answer).", .mime_type = "application/json" },
};
