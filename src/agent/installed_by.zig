//! **Who put an agent's program on this computer**: its maker's own installer, or a
//! package manager the person chose. An update goes the way the program came: the
//! maker's installer beside npm's copy would leave two of them, and which one a
//! terminal starts would be luck.
const std = @import("std");
const api = @import("api.zig");

/// The way a program came.
pub const Manager = enum {
    maker,
    npm,
    pnpm,
    bun,
    homebrew,
    winget,
    /// The system's own, or the person's own hand: how is not to be seen from here.
    other,

    /// As a person calls it; empty for the two nobody has to name.
    pub fn label(self: Manager) []const u8 {
        return switch (self) {
            .maker, .other => "",
            .npm => "npm",
            .pnpm => "pnpm",
            .bun => "Bun",
            .homebrew => "Homebrew",
            .winget => "WinGet",
        };
    }
};

/// Who brought the program whose links lead to `path` (`std.Io.Dir.realPathFile`'s
/// answer), from the folders each of them uses.
pub fn of(provider: api.Provider, path: []const u8) Manager {
    // Each row in the order it is asked: npm's folder may lie inside Homebrew's.
    const rows = [_]struct { by: Manager, folder: []const u8 }{
        .{ .by = .pnpm, .folder = "/pnpm/" },
        .{ .by = .bun, .folder = "/.bun/" },
        .{ .by = .npm, .folder = "/node_modules/" },
        .{ .by = .npm, .folder = "/npm/" },
        .{ .by = .homebrew, .folder = "/Caskroom/" },
        .{ .by = .homebrew, .folder = "/Cellar/" },
        .{ .by = .winget, .folder = "/WinGet/" },
    };
    for (rows) |row| if (holds(path, row.folder)) return row.by;
    const own: []const []const u8 = switch (provider) {
        .claude => &.{ "/.local/bin/claude", "/.local/share/claude/" },
        .codex => &.{ "/.local/bin/codex", "/packages/standalone/", "/OpenAI/Codex/" },
        .antigravity => &.{ "/.local/bin/agy", "/agy/bin/" },
        .gemini => &.{},
    };
    for (own) |folder| if (holds(path, folder)) return .maker;
    return .other;
}

/// Whether `path` has `folder` in it, whichever way its separators lean and however
/// Windows writes its letters.
fn holds(path: []const u8, folder: []const u8) bool {
    if (path.len < folder.len) return false;
    for (0..path.len - folder.len + 1) |start| {
        for (folder, path[start..][0..folder.len]) |wanted, found| {
            const letter = if (found == '\\') '/' else found;
            if (std.ascii.toLower(letter) != std.ascii.toLower(wanted)) break;
        } else return true;
    }
    return false;
}

/// The command that updates it (or puts it right) by the way it came, for a person to
/// run; null where the maker's installer does it, or nobody can say. `path` as for `of`.
pub fn updateCommand(buffer: []u8, provider: api.Provider, path: []const u8) ?[]const u8 {
    const by = of(provider, path);
    const package = switch (provider) {
        .claude => "@anthropic-ai/claude-code",
        .codex => "@openai/codex",
        .gemini => "@google/gemini-cli",
        .antigravity => return if (by == .homebrew) std.fmt.bufPrint(buffer, "brew upgrade {s}", .{caskOf(path) orelse "antigravity-cli"}) catch null else null,
    };
    return switch (by) {
        // Outside: https://code.claude.com/docs/en/setup#update-claude-code and
        // https://github.com/openai/codex#readme, checked 2026-12-23
        .npm => std.fmt.bufPrint(buffer, "npm install -g {s}@latest", .{package}) catch null,
        .pnpm => std.fmt.bufPrint(buffer, "pnpm add -g {s}@latest", .{package}) catch null,
        .bun => std.fmt.bufPrint(buffer, "bun add -g {s}@latest", .{package}) catch null,
        .homebrew => std.fmt.bufPrint(buffer, "brew upgrade {s}", .{caskOf(path) orelse switch (provider) {
            .claude => "claude-code",
            .codex => "codex",
            .gemini => "gemini-cli",
            .antigravity => unreachable, // answered above
        }}) catch null,
        .winget => switch (provider) {
            .claude => "winget upgrade Anthropic.ClaudeCode",
            else => null, // neither maker names a WinGet package of its own
        },
        .maker, .other => null,
    };
}

/// The name under which Homebrew keeps it: Claude Code has two (`claude-code@latest`).
fn caskOf(path: []const u8) ?[]const u8 {
    for ([_][]const u8{ "/Caskroom/", "/Cellar/" }) |folder| {
        const start = (std.mem.find(u8, path, folder) orelse continue) + folder.len;
        const name = std.mem.sliceTo(path[start..], '/');
        if (name.len > 0) return name;
    }
    return null;
}

test {
    _ = @import("installed_by_tests.zig");
}
