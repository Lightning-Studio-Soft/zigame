//! **The agent's own playtest loop never asks** (docs/GAME_QUALITY.md,
//! shortfall 4). In the
//! baseline run `inject_input` stopped on an approval card, so the loop the
//! engine tells the agent to verify with — inject, step, look — waited on a
//! person in the middle of every check. Every tool of that loop is live play
//! state or a read, never a project file a person could lose, so every one is
//! on the default allowlist and on Codex's per-tool override.
const std = @import("std");
const api = @import("api.zig");
const codex = @import("codex.zig");
const claude = @import("claude.zig");
const ops_api = @import("../ops/api.zig");

/// The verify loop, as docs/TESTING.md teaches it: start and stop the game,
/// step it, press things, then read what happened and look at it.
const playtest_loop = [_][]const u8{
    "play",      "pause",  "stop",         "step",       "inject_input", "eval",
    "get_state", "events", "probe_pixels", "screenshot", "run_tests",
};

fn listed(name: []const u8) bool {
    for (api.engine_tool_names) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

test "every tool of the playtest loop runs without a card, for Claude Code and for Codex" {
    var missing: usize = 0;
    for (playtest_loop) |name| {
        if (!listed(name)) {
            std.debug.print("{s} is not on the default allowlist: the agent's playtest stops on a card\n", .{name});
            missing += 1;
        }
        // Codex reads the same set as a per-tool `approval_mode = "approve"`
        // (an entry starts the table or follows ", ": `play` is not `replay`).
        var first_buffer: [96]u8 = undefined;
        const first = try std.fmt.bufPrint(&first_buffer, "{{{s} = {{approval_mode = \"approve\"}}", .{name});
        var later_buffer: [96]u8 = undefined;
        const later = try std.fmt.bufPrint(&later_buffer, ", {s} = {{approval_mode = \"approve\"}}", .{name});
        if (std.mem.indexOf(u8, codex.mcp_tools_override, first) == null and std.mem.indexOf(u8, codex.mcp_tools_override, later) == null) {
            std.debug.print("{s} is not in Codex's tool override\n", .{name});
            missing += 1;
        }
        // The Claude list carries it under the engine's prefix.
        var prefixed_buffer: [96]u8 = undefined;
        const prefixed = try std.fmt.bufPrint(&prefixed_buffer, "mcp__zigame__{s}", .{name});
        var in_claude = false;
        for (api.default_allowed_tools) |allowed| {
            if (std.mem.eql(u8, allowed, prefixed)) in_claude = true;
        }
        if (!in_claude) missing += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "the playtest loop's tools are real tools, and none of them needs a person" {
    for (playtest_loop) |name| {
        var found: ?ops_api.Tool = null;
        for (ops_api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) found = tool;
        }
        const tool = found orelse {
            std.debug.print("{s} is no tool in api.tools\n", .{name});
            return error.NoSuchTool;
        };
        try std.testing.expect(!tool.requires_user_interaction);
    }
}

/// Whether Codex's per-tool override pre-approves `name` (an entry starts the
/// table or follows ", ": `play` is not `replay`).
fn inCodexOverride(name: []const u8) bool {
    var first_buffer: [96]u8 = undefined;
    const first = std.fmt.bufPrint(&first_buffer, "{{{s} = {{approval_mode = \"approve\"}}", .{name}) catch return false;
    var later_buffer: [96]u8 = undefined;
    const later = std.fmt.bufPrint(&later_buffer, ", {s} = {{approval_mode = \"approve\"}}", .{name}) catch return false;
    return std.mem.indexOf(u8, codex.mcp_tools_override, first) != null or std.mem.indexOf(u8, codex.mcp_tools_override, later) != null;
}

/// Whether Claude Code's `--allowedTools` names `name` exactly (an engine
/// tool under its prefix, or one of the CLI's own).
fn inClaudeArgv(argv: []const []const u8, name: []const u8) bool {
    for (argv, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--allowedTools") or index + 1 == argv.len) continue;
        var names = std.mem.splitScalar(u8, argv[index + 1], ',');
        while (names.next()) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
    }
    return false;
}

/// The argv the editor starts Claude Code with (`agent_session` passes the
/// default allowlist).
fn claudeArgv(arena: std.mem.Allocator) ![]const []const u8 {
    return claude.ClaudeHost.buildArgv(arena, .{
        .provider = .claude,
        .executable = "claude",
        .cwd = ".",
        .mcp_url = "http://127.0.0.1:1/mcp",
        .allowed_tools = &api.default_allowed_tools,
    }, "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", &.{});
}

/// **Project edits**: engine
/// tools that change only the live world or files inside the project, each
/// one the turn's checkpoint commits and Undo reverts. The Windows session on
/// the 1.0 candidate stopped a follow-up on "Allow save_scene? ·
/// scenes/main.json" twice in "the fox is too fast" and once in "add a
/// score"; the first look's 13 cards were `destroy`, `rename`, `make_prefab`
/// and `transform`.
const project_edits = [_][]const u8{
    // Entities and scene files.
    "rename",                 "destroy",                "save_scene",           "create_scene",
    "duplicate_scene",        "rename_scene",           "set_start_scene",      "set_active_scene",
    // The game's own state, screens, strings, input and saves (saves/ is the project's in the editor).
    "set_variable",           "spawn_now",              "set_bus_volume",       "show_screen",
    "hide_screen",            "set_theme",              "set_string",           "set_input_map",
    "save_game",              "import_asset",
    // A Tripo model already on this machine: Blender with the engine's own script, and the import.
              "tripo_clean",          "tripo_import",
    // Files the engine writes into the project.
    "write_agent_files",      "write_publish_workflow", "keep_play_changes",    "snapshot",
    "set_net_settings",       "set_perf_settings",
    // The world: hierarchy, prefabs, ragdolls, crowds, the selection.
         "reparent",             "duplicate",
    "make_prefab",            "make_ragdoll",           "break_now",            "ragdoll_pose",
    "crowd_spawn",            "crowd_damage",           "apply_prefab",         "revert_overrides",
    "transform",              "select",
    // project.json and the scene's settings.
                    "set_window_settings",  "set_audio_settings",
    "set_rendering_settings", "set_metadata_settings",  "set_physics_settings", "set_environment",
    "set_art_style",          "set_snap_settings",      "set_camera_bookmark",  "delete_camera_bookmark",
    "set_tag_color",          "set_publish_settings",   "remove_package",
    // Blender's export (the engine's own script, autoexec off), terrain, and the drawn textures.
          "blender_export",
    "regenerate_region",      "edit_planet",            "aim",                  "place",
    "make_texture",
};

test "a project edit runs without a card, for Claude Code and for Codex" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const argv = try claudeArgv(arena_state.allocator());
    var asking: usize = 0;
    for (project_edits) |name| {
        var found: ?ops_api.Tool = null;
        for (ops_api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) found = tool;
        }
        const tool = found orelse {
            std.debug.print("{s} is no tool in api.tools\n", .{name});
            return error.NoSuchTool;
        };
        try std.testing.expect(tool.mutates);
        var prefixed_buffer: [96]u8 = undefined;
        const prefixed = try std.fmt.bufPrint(&prefixed_buffer, "mcp__zigame__{s}", .{name});
        if (!listed(name) or !inCodexOverride(name) or !inClaudeArgv(argv, prefixed) or tool.requires_user_interaction) {
            std.debug.print("{s} is a project edit, and it still raises an approval card\n", .{name});
            asking += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), asking);
}

/// What still asks every time: the shell, the web and downloads, money, the
/// game's network, native builds, publishing and fetched packages, signing
/// (outside the project), code the agent wrote or the project ships, and
/// what no checkpoint brings back.
const still_asks = [_][]const u8{
    "fetch_asset",        "tripo_generate",          "tripo_download",    "add_package",
    "update_package",     "publish",                 "build_native",      "set_signing",
    "allow_game_network", "blender_run",             "call_project_tool", "run_lua",
    "bench",              "restart_from_checkpoint", "load_snapshot",     "reset_progress",
    "save_version",       "fork",                    "load_game",
};

test "a shell command, the web, a download and what no checkpoint brings back still ask" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const argv = try claudeArgv(arena_state.allocator());
    // The CLI's own shell and web tools are on neither list (Codex's shell
    // goes to its PermissionRequest hook, the same card).
    for ([_][]const u8{ "Bash", "WebFetch", "WebSearch", "Task", "NotebookEdit" }) |name| {
        if (inClaudeArgv(argv, name)) {
            std.debug.print("{s} is pre-approved for Claude Code\n", .{name});
            return error.PreApproved;
        }
        for (codex.default_allowed_tools) |allowed| try std.testing.expect(!std.mem.eql(u8, allowed, name));
    }
    for (still_asks) |name| {
        var known = false;
        for (ops_api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) known = true;
        }
        if (!known) {
            std.debug.print("{s} is no tool in api.tools\n", .{name});
            return error.NoSuchTool;
        }
        var prefixed_buffer: [96]u8 = undefined;
        const prefixed = try std.fmt.bufPrint(&prefixed_buffer, "mcp__zigame__{s}", .{name});
        if (listed(name) or inCodexOverride(name) or inClaudeArgv(argv, prefixed)) {
            std.debug.print("{s} is pre-approved, but it must ask\n", .{name});
            return error.PreApproved;
        }
    }
}

test "a kit comes in without a card, and a download always asks" {
    // The baseline's agent spent 47 calls importing a kit a file at a time
    // (docs/GAME_QUALITY.md, shortfall 2): bringing a kit in and crediting it
    // are one undoable checkpoint each, so neither asks; fetching from the web
    // is a network path the person approves every time (docs/PRIVACY.md).
    for ([_][]const u8{ "import_assets", "credit_asset" }) |name| {
        if (!listed(name)) {
            std.debug.print("{s} is not on the default allowlist: a kit import stops on a card\n", .{name});
            return error.NotListed;
        }
    }
    if (listed("fetch_asset")) return error.PreApproved;
    for (ops_api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "fetch_asset")) try std.testing.expect(tool.requires_user_interaction);
    }
}

test "blender_stage: a shipped Blender stage runs without a card, and a script of the agent's asks every time" {
    // Run 6 (docs/ASSETS.md → "A stage needs no approval; a script asks"):
    // the engine's own stages, headless with autoexec off, stopped on the
    // same card as the agent's own Python. Approval is per tool, so the
    // stage is its own tool; blender_stages only reads.
    for ([_][]const u8{ "blender_stage", "blender_stages" }) |name| {
        if (!listed(name)) {
            std.debug.print("{s} is not on the default allowlist: a shipped stage stops on a card\n", .{name});
            return error.NotListed;
        }
    }
    if (listed("blender_run")) return error.PreApproved;
    var found = false;
    for (ops_api.tools) |tool| {
        if (!std.mem.eql(u8, tool.name, "blender_run")) continue;
        found = true;
        try std.testing.expect(tool.requires_user_interaction);
    }
    try std.testing.expect(found);
}
