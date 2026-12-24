//! `installed_by`: an update goes the way the program came, so there is never a second
//! copy beside it.
const std = @import("std");
const installed_by = @import("installed_by.zig");
const api = @import("api.zig");

const Case = struct { provider: api.Provider, path: []const u8, by: installed_by.Manager, command: ?[]const u8 };

test "installed_by: each way a CLI comes is told from its path, with the command that updates it" {
    const cases = [_]Case{
        .{ .provider = .claude, .path = "/home/you/.local/share/claude/versions/2.1.357", .by = .maker, .command = null },
        .{ .provider = .claude, .path = "C:\\Users\\you\\.local\\bin\\claude.exe", .by = .maker, .command = null },
        .{ .provider = .claude, .path = "/home/you/.npm-global/lib/node_modules/@anthropic-ai/claude-code/cli.js", .by = .npm, .command = "npm install -g @anthropic-ai/claude-code@latest" },
        .{ .provider = .claude, .path = "C:\\Users\\you\\AppData\\Roaming\\npm\\claude.cmd", .by = .npm, .command = "npm install -g @anthropic-ai/claude-code@latest" },
        .{ .provider = .claude, .path = "/opt/homebrew/Caskroom/claude-code@latest/2.1.357/claude", .by = .homebrew, .command = "brew upgrade claude-code@latest" },
        .{ .provider = .claude, .path = "C:\\Users\\you\\AppData\\Local\\Microsoft\\WinGet\\Links\\claude.exe", .by = .winget, .command = "winget upgrade Anthropic.ClaudeCode" },
        .{ .provider = .claude, .path = "/usr/bin/claude", .by = .other, .command = null },
        .{ .provider = .codex, .path = "/home/you/.codex/packages/standalone/releases/0.180.0/codex", .by = .maker, .command = null },
        .{ .provider = .codex, .path = "C:\\Users\\you\\AppData\\Local\\Programs\\OpenAI\\Codex\\bin\\codex.exe", .by = .maker, .command = null },
        // npm of a Homebrew node: npm brought it, not brew.
        .{ .provider = .codex, .path = "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js", .by = .npm, .command = "npm install -g @openai/codex@latest" },
        .{ .provider = .codex, .path = "/home/you/.local/share/pnpm/global/5/node_modules/@openai/codex/bin/codex.js", .by = .pnpm, .command = "pnpm add -g @openai/codex@latest" },
        .{ .provider = .codex, .path = "/home/you/.bun/install/global/node_modules/@openai/codex/bin/codex.js", .by = .bun, .command = "bun add -g @openai/codex@latest" },
        .{ .provider = .antigravity, .path = "C:\\Users\\you\\AppData\\Local\\agy\\bin\\agy.exe", .by = .maker, .command = null },
        .{ .provider = .antigravity, .path = "/opt/homebrew/Caskroom/antigravity-cli/1.4.0/agy", .by = .homebrew, .command = "brew upgrade antigravity-cli" },
        .{ .provider = .gemini, .path = "/usr/local/Cellar/gemini-cli/0.30.0/bin/gemini", .by = .homebrew, .command = "brew upgrade gemini-cli" },
    };
    for (cases) |case| {
        errdefer std.debug.print("at {s}\n", .{case.path});
        try std.testing.expectEqual(case.by, installed_by.of(case.provider, case.path));
        var buffer: [128]u8 = undefined;
        const command = installed_by.updateCommand(&buffer, case.provider, case.path);
        if (case.command) |wanted| try std.testing.expectEqualStrings(wanted, command orelse return error.NoCommand) else try std.testing.expect(command == null);
    }
}
