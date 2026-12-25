//! **Every agent starts through npm's `.cmd` on Windows, however many tools the engine
//! has.** npm installs a CLI there as `claude.cmd`, `codex.cmd` or `gemini.cmd`; a `.cmd`
//! runs in cmd.exe, which takes 8,191 characters on a line and starts nothing past them. A
//! line that names each tool grows with every feature: Claude Code's went from 7,597 to
//! 8,392 so, and its agent never started there. So a line that comes within a fifth of the
//! limit fails here, on every system, long before anybody's agent does.
//!
//! What a person writes and attaches is on no line: messages and pictures' paths go through
//! the program's input.
const std = @import("std");
const antigravity = @import("antigravity.zig");
const api = @import("api.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const gemini = @import("gemini.zig");

const testing = std.testing;

/// What cmd.exe takes on one line, in characters.
const cmd_line_limit = 8191;
/// The longest an agent's line may be: four fifths of that.
const longest_allowed = cmd_line_limit * 4 / 5;

/// The line cmd.exe is handed for a `.cmd`, as it counts it: every argument quoted, a quote
/// inside doubled, one space between (`std.process` on Windows).
fn cmdLineLength(argv: []const []const u8) usize {
    var length: usize = "cmd.exe /d /e:ON /v:OFF /c \"\"".len;
    for (argv) |arg| length += arg.len + 3 + std.mem.count(u8, arg, "\"");
    return length;
}

const npm_folder = "C:\\Users\\a-rather-long-user-name\\AppData\\Roaming\\npm\\";
/// A project as deep as a Windows path goes (260 characters with a file in it).
const project = "C:\\Users\\a-rather-long-user-name\\Documents\\" ++
    "a folder in a folder\\a folder in a folder\\a folder in a folder\\a folder in a folder\\" ++
    "a folder in a folder\\a folder in a folder\\a folder in a folder\\A Game With A Long Name";
const session_id = "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f";
/// Codex's own words of trust for zigame's hook (`codex_tests.zig` has what they are).
const codex_trust = "hooks.state={ \"C:\\\\<session-flags>\\\\config.toml:permission_request:0:0\" = { trusted_hash = \"sha256:b18815615ac706af49383191af68d3ccb46727fec6cf06d82be3fbdd7f76d6bb\" } }";

/// Twenty engine tools a person always denies: Claude Code's line names each.
const denied = blk: {
    var names: [20][]const u8 = undefined;
    for (&names, api.engine_tool_names[0..20]) |*name, tool| name.* = "mcp__zigame__" ++ tool;
    break :blk names;
};

fn config(provider: api.Provider, program: []const u8, mode: api.PermissionMode) api.SpawnConfig {
    return .{
        .provider = provider,
        .executable = program,
        .cwd = project,
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .resume_session_id = session_id,
        .permission_mode = mode,
        .allowed_tools = &api.default_allowed_tools,
        .disallowed_tools = &denied,
        .system_prompt_file = project ++ "\\.zigame\\agent-system.md",
        .settings_file = "C:\\Users\\a-rather-long-user-name\\AppData\\Local\\zigame\\claude\\settings-51800.json",
        .model = "a-model-with-a-rather-long-name[1m]",
        .effort = "medium",
        .project_settings = false,
    };
}

test "every agent's start line keeps a fifth of cmd.exe's 8,191 characters free, in every mode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var too_long: usize = 0;
    for (std.enums.values(api.PermissionMode)) |mode| {
        const for_claude = config(.claude, npm_folder ++ "claude.cmd", mode);
        const for_codex = config(.codex, npm_folder ++ "codex.cmd", mode);
        const for_gemini = config(.gemini, npm_folder ++ "gemini.cmd", mode);
        const for_antigravity = config(.antigravity, npm_folder ++ "agy.cmd", mode);
        const budget = [_][]const u8{ "--max-turns", "1000", "--max-budget-usd", "1000.00" };
        const lanes: claude.Lanes = .{ .hooks_url = "http://127.0.0.1:51800/hooks/", .token = "0123456789abcdef" };
        const lines = [_]struct { []const u8, []const []const u8 }{
            .{ "Claude Code", try claude.ClaudeHost.spawnArgv(arena, for_claude, session_id, .{ .lanes = lanes, .extra_args = &budget }) },
            .{ "codex exec", try codex.CodexHost.buildTurnArgv(arena, for_codex, .workspace_write, session_id, &.{}, null, 1_000_000) },
            .{ "codex exec with the hook", try codex.CodexHost.buildTurnArgv(arena, for_codex, .workspace_write, session_id, &.{}, codex_trust, 1_000_000) },
            .{ "codex app-server", try codex.CodexHost.buildAppServerArgv(arena, for_codex, &.{}, codex_trust, 1_000_000) },
            .{ "Gemini CLI", try gemini.GeminiHost.buildArgv(arena, for_gemini, project ++ "\\" ++ gemini.policy_file, &.{}) },
            .{ "Antigravity CLI", try antigravity.buildArgv(arena, for_antigravity, &.{}) },
        };
        for (lines) |line| {
            const name, const argv = line;
            const length = cmdLineLength(argv);
            if (length <= longest_allowed) continue;
            too_long += 1;
            std.debug.print("{s}, {t}: a {d}-character line; cmd.exe takes {d}, and a fifth of that stays free ({d}). Its longest arguments:\n", .{ name, mode, length, cmd_line_limit, longest_allowed });
            for (argv) |arg| if (arg.len > 400) std.debug.print("  {d}: {s}…\n", .{ arg.len, arg[0..60] });
        }
    }
    try testing.expectEqual(@as(usize, 0), too_long);
}
