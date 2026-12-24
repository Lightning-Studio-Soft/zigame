//! Old commands in a project's scripts and old tools in Claude Code's rules.
//! The renames are made up: `scene move` was `scene shift`, `screenshot` was
//! `picture`, and the tool `advance_ticks` was `advance_frames`.
const std = @import("std");
const args = @import("../cli/args.zig");
const old_names = @import("../scene/old_names.zig");
const tool_table = @import("../ops/api/tool_table.zig");
const old_calls = @import("old_calls.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

pub const commands = [_]args.UsageLine{
    .{
        .syntax = "zigame scene <dir> move|rotate|scale <id> <x> <y> <z> [--absolute] [--space world|local]",
        .old_commands = &.{.{ .word = "scene shift", .now = "scene move", .since = "1.2.0" }},
        .old_flags = &.{.{ .word = "--fixed", .now = "--absolute", .since = "1.2.0" }},
    },
    .{ .syntax = "zigame screenshot <dir> [--out <path>]", .old_commands = &.{.{ .word = "picture", .now = "screenshot", .since = "1.2.0" }} },
};

pub const tools = [_]tool_table.Tool{.{
    .name = "advance_ticks",
    .description = "Run the simulation a number of ticks.",
    .input_schema = "{\"type\":\"object\"}",
    .mutates = true,
    .was = &.{.{ .name = "advance_frames", .since = "1.2.0" }},
}};

fn expectLines(expected: []const []const u8, found: []const old_names.Found, arena: std.mem.Allocator) !void {
    for (expected, 0..) |line, index| {
        if (index == found.len) {
            std.debug.print("missing: {s}\n", .{line});
            return error.FoundFewer;
        }
        try expectEqualStrings(line, try std.fmt.allocPrint(arena, "{d}: {f}", .{ found[index].line, found[index].use }));
    }
    try expectEqual(expected.len, found.len);
}

test "old_ways calls: an old command in a workflow or a shell script is named with its line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pretended = args.old_commands.pretend(&commands);
    defer _ = args.old_commands.pretend(pretended);
    const shift = "`zigame scene shift` is `zigame scene move` since zigame 1.2.0";
    const picture = "`zigame picture` is `zigame screenshot` since zigame 1.2.0";
    const script =
        \\#!/bin/sh
        \\# zigame scene game shift 3 1 0 2
        \\set -e
        \\zigame scene "$GAME" shift 3 1 0 2 --fixed   # not today's: zigame picture game
        \\"$HOME/zigame/zigame" scene 'my game' \
        \\  shift 3 1 0 2 && zigame picture game; echo zigame scene shift
        \\ci/zigame.exe picture game | tee log
        \\sh -c 'zigame picture game' "zigame scene game move 3 1 0 2" "it's fine"
        \\zigame scene game move 3 1 0 2 --absolute
        \\myzigame picture game
    ;
    const found = try old_calls.inScript(arena, script);
    try expectLines(&.{
        "4: --fixed is called --absolute since zigame 1.2.0",
        "4: " ++ shift,
        "5: " ++ shift,
        "6: " ++ picture,
        "7: " ++ picture,
        "8: " ++ picture,
    }, found, arena);
    // Its author's to change.
    for (found) |one| try expectEqualStrings(old_calls.left_command, one.left);
    try expectEqualStrings(script, try old_names.rewrite(arena, script, found));

    try expectLines(&.{ "3: " ++ picture, "5: " ++ picture }, try old_calls.inScript(arena,
        \\steps:
        \\  - uses: actions/checkout@v4
        \\  - run: zigame picture game
        \\  - run: |
        \\      zigame picture game
        \\      zigame check game
        \\  - name: "Don't zigame"
    ), arena);
    try expectLines(&.{}, try old_calls.inScript(arena, "zigame"), arena);
    try expectLines(&.{}, try old_calls.inScript(arena, "\"zigame\\"), arena);

    for ([_][]const u8{ "tools/ci.sh", "Makefile", ".github/workflows/publish.yml", "build.PS1", ".gitlab-ci.yml" }) |path| try expect(old_calls.isScript(path));
    for ([_][]const u8{ "scripts/game.lua", "project.json", "locales/en.yml", "README.md" }) |path| try expect(!old_calls.isScript(path));
}

test "old_ways calls: a rule that names a tool by an old name is written anew" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pretended = tool_table.pretend(&tools);
    defer _ = tool_table.pretend(pretended);
    const rules =
        \\{
        \\  "permissions": {
        \\    "allow": ["Read", "mcp__zigame__advance_ticks", "Bash(zigame advance_frames)"],
        \\    "deny": ["mcp__zigame__advance_frames", "mcp__zigame__advance_frames_twice", "mcp__other__advance_frames", "xmcp__zigame__advance_frames"]
        \\  }
        \\}
    ;
    const found = try old_calls.inRules(arena, ".claude/settings.json", rules);
    try expectLines(&.{"4: the tool advance_frames is called advance_ticks since zigame 1.2.0"}, found, arena);
    const now = try old_names.rewrite(arena, rules, found);
    try expect(std.mem.indexOf(u8, now, "\"deny\": [\"mcp__zigame__advance_ticks\", \"mcp__zigame__advance_frames_twice\"") != null);
    try expectEqual(@as(usize, 0), (try old_calls.inRules(arena, ".claude/settings.json", now)).len);

    // A person's own file is in no checkpoint, so an undo could not bring it back.
    const own = try old_calls.inRules(arena, ".claude/settings.local.json", rules);
    try expectEqualStrings(old_calls.left_rule, own[0].left);
    try expectEqualStrings(rules, try old_names.rewrite(arena, rules, own));
}

test "old_ways calls: a tool that the settings of another agent CLI name by an old name is listed, and stays" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pretended = tool_table.pretend(&tools);
    defer _ = tool_table.pretend(pretended);
    const said = "the tool advance_frames is called advance_ticks since zigame 1.2.0";
    for ([_]struct { text: []const u8, lines: []const []const u8 }{
        .{ .lines = &.{ "4: " ++ said, "6: " ++ said, "10: " ++ said }, .text =
        \\# Never turn advance_frames off
        \\[mcp_servers.zigame]
        \\command = "zigame"
        \\enabled_tools = ["advance_ticks", "advance_frames"]
        \\startup_timeout_sec = 20
        \\[mcp_servers.zigame.tools.advance_frames]
        \\approval_mode = "approve"
        \\[mcp_servers.zigame.tools.advance_frames_twice]
        \\approval_mode = "approve"
        \\[mcp_servers.zigame.tools."advance_frames"]
        },
        .{ .lines = &.{ "1: " ++ said, "2: " ++ said }, .text =
        \\{ "mcpServers": { "zigame": { "excludeTools": ["advance_frames"] } },
        \\  "tools": { "exclude": ["mcp_zigame_advance_frames", "mcp_other_advance_frames"] } }
        },
        .{ .lines = &.{ "2: " ++ said, "4: " ++ said }, .text =
        \\[[rule]]
        \\toolName = "zigame__advance_frames"
        \\[[rule]]
        \\toolName = "mcp__zigame__advance_frames"
        },
        .{ .lines = &.{ "1: " ++ said, "2: " ++ said }, .text =
        \\{ "mcpServers": { "zigame": { "command": "zigame", "disabledTools": ["advance_frames"] } },
        \\  "asks": { "PreToolUse": [{ "matcher": "call_mcp_tool|mcp_zigame_advance_frames", "hooks": [] }] } }
        },
        // Another server's, in a file that never names zigame.
        .{ .lines = &.{}, .text = "enabled_tools = [\"advance_frames\"]\n" },
        .{ .lines = &.{}, .text = "prompt = \"With zigame, advance_frames plays on.\"\n" },
    }) |file| {
        const found = try old_calls.inOthersRules(arena, file.text);
        try expectLines(file.lines, found, arena);
        for (found) |one| try expectEqualStrings(old_calls.left_others_rule, one.left);
        try expectEqualStrings(file.text, try old_names.rewrite(arena, file.text, found));
    }
    for ([_][]const u8{ ".codex/config.toml", ".gemini/settings.json", ".gemini/policies/zigame.toml", ".agents/hooks.json", ".agent/mcp_config.json", "_agents/agents/tester.md", "_agent/plugins/helper/mcp_config.json" }) |path| try expect(old_calls.isOthersRules(path));
    for ([_][]const u8{ ".claude/settings.json", "scripts/.codex/config.toml", ".codexrc", ".agents", ".agents.md", "scripts/.agents/hooks.json" }) |path| try expect(!old_calls.isOthersRules(path));
}

test "old_ways calls: today nothing is looked for" {
    try expect(!old_calls.any());
}
