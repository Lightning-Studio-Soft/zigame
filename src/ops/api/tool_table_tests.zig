//! The tool table's guards: what must never be a tool, what must be, the
//! schemas, and the order the rows are joined in.
const std = @import("std");
const api = @import("../api.zig");

const tools = api.tools;
const forbidden_tool_names = api.forbidden_tool_names;
const DebugDrawLayer = api.DebugDrawLayer;
const project_tool_prefix = api.project_tool_prefix;

test "no history capability that needs a human is an MCP tool" {
    for (forbidden_tool_names) |forbidden| {
        for (tools) |tool| {
            if (std.mem.eql(u8, tool.name, forbidden)) {
                std.debug.print("api.tools must not offer \"{s}\": it is a human action (docs/HISTORY.md)\n", .{forbidden});
                return error.ForbiddenToolPresent;
            }
        }
    }
}

test "the history tools that are allowed are all present" {
    const allowed = [_][]const u8{ "history", "start_history", "plan_rollback", "save_version", "list_versions", "fork", "list_forks", "plan_switch", "compare", "list_aside", "delete_aside" };
    for (allowed) |wanted| {
        var found = false;
        for (tools) |tool| {
            if (std.mem.eql(u8, tool.name, wanted)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "every tool has an object input schema and a name without spaces" {
    for (tools) |tool| {
        try std.testing.expect(std.mem.indexOfScalar(u8, tool.name, ' ') == null);
        try std.testing.expect(std.mem.startsWith(u8, tool.input_schema, "{\"type\":\"object\""));
        // The schemas are hand-written JSON; make sure each one parses.
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tool.input_schema, .{});
        defer parsed.deinit();
    }
}

test "the environment tools name every field that makes shadows" {
    for (tools) |tool| {
        if (!std.mem.eql(u8, tool.name, "get_environment") and !std.mem.eql(u8, tool.name, "set_environment")) continue;
        for ([_][]const u8{ "shadow_lights", "contact_shadows", "shadow_memory" }) |field| {
            errdefer std.debug.print("{s} does not name {s}\n", .{ tool.name, field });
            try std.testing.expect(std.mem.indexOf(u8, tool.description, field) != null);
        }
    }
}

test "set_debug_draw's schema offers every debug-draw layer" {
    // It was hand-written with the first eight, and the agent was never offered
    // the four layers four streams added after them (found by the characters
    // stream, 2026-09-29): the list is the Layer enum's now.
    const tool = for (tools) |candidate| {
        if (std.mem.eql(u8, candidate.name, "set_debug_draw")) break candidate;
    } else return error.TestUnexpectedResult;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tool.input_schema, .{});
    defer parsed.deinit();
    for ([_][]const u8{ "show", "hide", "only" }) |key| {
        const offered = parsed.value.object.get("properties").?.object.get(key).?.object.get("items").?.object.get("enum").?.array.items;
        inline for (@typeInfo(DebugDrawLayer).@"enum".field_names) |layer| {
            var found = false;
            for (offered) |value| found = found or std.mem.eql(u8, value.string, layer);
            if (!found) {
                std.debug.print("set_debug_draw.{s} does not offer `{s}`\n", .{ key, layer });
                return error.LayerNotOffered;
            }
        }
    }
}

test "no built-in tool or person-only action has a name a project tool could take" {
    // Every project tool is `project_<name>` over MCP, so a built-in
    // named that way could be shadowed — or could shadow one.
    for (tools) |tool| try std.testing.expect(!std.mem.startsWith(u8, tool.name, project_tool_prefix));
    for (forbidden_tool_names) |name| try std.testing.expect(!std.mem.startsWith(u8, name, project_tool_prefix));
}

test "the tool table keeps every row it had at the split, in order" {
    // `tools` was one array in api.zig until 2026-10-17; now it is the row files
    // of `api/` joined with `++`. The MCP list, the CLI help and the chat's `/`
    // commands show it in this order. A new row may go anywhere; a row that
    // goes missing or moves past another one fails here.
    const at_split = [_][]const u8{
        "list_entities",           "get_entity",             "spawn",                  "set_component",
        "remove_component",        "rename",                 "destroy",                "load_scene",
        "save_scene",              "list_scenes",            "create_scene",           "duplicate_scene",
        "rename_scene",            "set_start_scene",        "set_active_scene",       "screenshot",
        "capture",                 "play_sound",             "set_variable",           "spawn_now",
        "set_bus_volume",          "get_buses",              "show_screen",            "hide_screen",
        "get_screens",             "screen_layout",          "get_theme",              "set_theme",
        "get_strings",             "set_string",             "get_input_map",          "set_input_map",
        "save_game",               "load_game",              "list_saves",             "get_progress",
        "reset_progress",          "start_level",            "get_variables",          "import_asset",
        "list_assets",             "import_assets",          "fetch_asset",            "credit_asset",
        "make_sound",              "make_music",             "play",                   "pause",
        "stop",                    "step",                   "set_time_controls",      "play_from_here",
        "restart_from_checkpoint", "logs",                   "check",                  "build_native",
        "write_agent_files",       "checkpoint",             "list_play_changes",      "write_publish_workflow",
        "keep_play_changes",       "get_schema",             "approve",                "ask_person",
        "inject_input",            "rumble",                 "controllers",            "get_state",
        "events",                  "probe_pixels",           "run_tests",              "bench",
        "snapshot",                "load_snapshot",          "replay",                 "list_snapshots",
        "list_replays",            "get_timings",            "get_perf",               "net_simulate",
        "net_status",              "get_perf_settings",      "get_net_settings",       "set_net_settings",
        "set_perf_settings",       "get_signing",            "set_signing",            "test_signing",
        "reparent",                "duplicate",              "list_prefabs",           "make_prefab",
        "make_ragdoll",            "break_now",              "ragdoll_pose",           "crowd_stats",
        "crowd_spawn",             "crowd_damage",           "crowd_query",            "cloth_stats",
        "instantiate",             "apply_prefab",           "revert_overrides",       "transform",
        "select",                  "get_selection",          "get_debug_draw",         "set_debug_draw",
        "history",                 "plan_rollback",          "save_version",           "list_versions",
        "fork",                    "list_forks",             "plan_switch",            "compare",
        "list_aside",              "get_window_settings",    "set_window_settings",    "get_audio_settings",
        "set_audio_settings",      "get_rendering_settings", "set_rendering_settings", "get_metadata_settings",
        "set_metadata_settings",   "get_physics_settings",   "set_physics_settings",   "get_snap_settings",
        "get_environment",         "set_environment",        "get_art_style",          "set_art_style",
        "set_snap_settings",       "list_camera_bookmarks",  "set_camera_bookmark",    "delete_camera_bookmark",
        "list_tag_colors",         "eval",                   "run_lua",                "set_tag_color",
        "get_publish_settings",    "set_publish_settings",   "plan_publish",           "publish",
        "list_packages",           "add_package",            "update_package",         "remove_package",
        "list_project_tools",      "call_project_tool",      "blender_status",         "blender_run",
        "blender_render",          "blender_export",         "art_check_mesh",         "art_check_rig",
        "art_check_animation",     "planet_stats",           "regenerate_region",      "edit_planet",
        "fighter_frames",          "bake_vat",
    };
    var next: usize = 0;
    for (tools) |tool| {
        if (next < at_split.len and std.mem.eql(u8, tool.name, at_split[next])) next += 1;
    }
    if (next != at_split.len) {
        std.debug.print("api.tools lost \"{s}\" or moved it past a row that came after it\n", .{at_split[next]});
        return error.ToolRowMissingOrMoved;
    }
}
