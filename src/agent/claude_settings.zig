//! **The settings zigame starts Claude Code with** (`--settings`): the tools it may use
//! without asking and the lanes' hooks (`ClaudeHost.settingsJson`), in a file.
//!
//! ⚠ **Why not on the command line**: every tool the engine gets made that longer, and npm's
//! `claude.cmd` runs in cmd.exe, which takes 8,191 characters and starts nothing past them.
//!
//! ⚠ **Why not in the project**: a tool of the engine's that runs unasked writes there, and
//! an agent must not be able to say what it may do unasked. Every path such a tool takes
//! stays inside the project (`Project.resolve`), so none reaches this folder
//! (`mcp/settings_file_tools_tests.zig`). Whether Claude Code reads the file again while it
//! runs is in none of its docs, so nothing here counts on either.
//!
//! **A file for each port.** The hooks' address holds the port of the engine that started
//! the agent. Two editors can have one project open, each on a port of its own, and one port
//! has one engine: so nobody writes over a file whose agent still runs. An editor removes
//! its file as it closes; one that crashed leaves a few kilobytes, which the next start on
//! that port (a project keeps its port) writes anew and then removes.
const std = @import("std");
const turbo = @import("turbo.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;
pub const Env = turbo.Env;

/// Names another folder, as `ZIGAME_TURBO_LOGS` does for Turbo mode's logs.
pub const folder_override = "ZIGAME_CLAUDE_SETTINGS";

/// `<state>/zigame/claude`: `%LOCALAPPDATA%`, `$XDG_STATE_HOME`, else `~/.local/state`.
/// Null when the machine names none of them. Caller frees.
pub fn folderWith(allocator: Allocator, env: Env) ?[]u8 {
    return turbo.stateDirWith(allocator, env, "claude");
}

/// This user's folder. **Null in a test build without the override.** Caller frees.
pub fn folder(allocator: Allocator) ?[]u8 {
    return turbo.dirFromEnvironment(allocator, folder_override, folderWith);
}

/// The file in `in_folder` for the engine at `mcp_url` ("http://127.0.0.1:51800/mcp"); null
/// for an address without a port. Caller frees.
pub fn pathFor(allocator: Allocator, in_folder: []const u8, mcp_url: []const u8) Allocator.Error!?[]u8 {
    const address = std.Uri.parse(mcp_url) catch return null;
    const name = try std.fmt.allocPrint(allocator, "settings-{d}.json", .{address.port orelse return null});
    defer allocator.free(name);
    return try std.fs.path.join(allocator, &.{ in_folder, name });
}

/// Puts `text` at `path`, whole, making its folder.
pub fn write(io: std.Io, path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, text, .{ .private = true });
}

test {
    _ = @import("claude_settings_tests.zig");
}
