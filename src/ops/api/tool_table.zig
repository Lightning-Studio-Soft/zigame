//! The MCP tool table: one `Tool` row per built-in tool, the names that must
//! never be tools, and the resources. The rows live in `tools_*.zig`, one file
//! per run of the table, joined here in the table's order.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.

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
};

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
    tools_lanes.rows ++
    tools_lanes.session_rows;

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
