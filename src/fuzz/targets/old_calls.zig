//! Fuzz target: the old commands and tools in a project's own files
//! (`project/old_calls.zig`): a shell script or a CI workflow, whose lines are
//! read the way a shell reads them and handed to the CLI's own parser, and
//! Claude Code's settings. The renames are made up (`old_calls_tests`). Every
//! place is in the text; the settings an upgrade makes are still JSON, and
//! name no old tool.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const args = @import("../../cli/args.zig");
const tool_table = @import("../../ops/api/tool_table.zig");
const old_calls = @import("../../project/old_calls.zig");
const old_calls_tests = @import("../../project/old_calls_tests.zig");
const old_names = @import("../../scene/old_names.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// Old commands and tools in a project's own files (`project/old_calls.zig`).
pub const target = Target{
    .name = "old_calls",
    .format = .text,
    .run = runOldCalls,
    .dictionary = &.{
        "zigame ",     "zigame.exe ",       "\"$HOME/zigame/zigame\" ", "scene shift",                    "scene \"$GAME\" shift 3 1 0 2", "--fixed", "--fixed=true",   "picture game",
        " \\\n",       " && ",              " | ",                      "; ",                             "\n",                            "'",       "\"",             "#",
        "$(",          ")",                 "`",                        "mcp__zigame__advance_frames",    "mcp__zigame__",                 "run: ",   "- ",             "\r\n",
        "screenshot ", "--out picture.png", "--",                       "\"mcp__zigame__advance_ticks\"", "sh -c '",                       "\\",      "advance_frames",
    },
};

fn runOldCalls(allocator: Allocator, input: []const u8) anyerror!void {
    const commands = args.old_commands.pretend(&old_calls_tests.commands);
    defer _ = args.old_commands.pretend(commands);
    const tools = tool_table.pretend(&old_calls_tests.tools);
    defer _ = tool_table.pretend(tools);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lines = try old_calls.inScript(arena, input);
    try common.placesInOrder("old_calls", input, lines);
    if ((try old_names.rewrite(arena, input, lines)).len != input.len) return common.oracle("old_calls: a script is a person's to change, and was", input, "");

    const path = ".claude/settings.json";
    const rules = try old_calls.inRules(arena, path, input);
    try common.placesInOrder("old_calls", input, rules);
    const today = try old_names.rewrite(arena, input, rules);
    if ((try old_calls.inRules(arena, path, today)).len != 0) return common.oracle("old_calls: settings rewritten in today's names name an old tool", input, today);
    if (try std.json.validate(arena, input) and !try std.json.validate(arena, today)) return common.oracle("old_calls: rewritten settings are no JSON", input, today);
}
