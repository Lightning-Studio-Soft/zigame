//! **The policy file every Gemini session starts with**,
//! `.zigame/gemini-policy.toml`, passed with
//! `--admin-policy`. Gemini CLI decides per tool call whether it runs, asks or
//! is refused from layers of such files, and the admin layer is the highest:
//! without this one, an "allow" rule in the person's own `~/.gemini` runs a
//! shell command the engine never hears about (seen on 0.73.0), and neither
//! their Always denied list nor a Turbo policy could hold.
//!
//! What it says:
//! - **everything that writes, runs or reaches the network asks** — and every
//!   ask goes to the engine's bridge (`gemini.zig`);
//! - what the person always denies is not offered to the model at all;
//! - the plan mode an Explain turn runs in writes nothing, not even the
//!   `.md` files Gemini's own plan mode allows;
//! - the engine's own `approve` is never a tool to call, and Gemini's
//!   subagents and plan switch are off: the chat has no card for them.
//!
//! ⚠ Three ways this would silently not hold, each refused instead:
//! - the CLI ignores `--admin-policy` when this machine's administrator has
//!   policy files of their own (`systemPolicies`);
//! - it ignores the WHOLE file when one rule does not read, and goes on
//!   (`rejected` finds that line on stderr);
//! - a rule with `mcpName` is not matched where the CLI checks a call (it
//!   looks for a server called `mcp_zigame`), so the rules name the tools.
const std = @import("std");
const builtin = @import("builtin");
const acp = @import("gemini_acp.zig");

const Allocator = std.mem.Allocator;

/// Where it is written, under the project folder.
pub const file = ".zigame/gemini-policy.toml";

/// The file's text for a session whose person always denies `denied`
/// (`SpawnConfig.disallowed_tools`: "Bash", "zigame__run_lua").
pub fn text(allocator: Allocator, denied: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    write(&out.writer, denied) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(out: *std.Io.Writer, denied: []const []const u8) std.Io.Writer.Error!void {
    try out.writeAll(
        \\# Written by the zigame editor for every Gemini CLI session: what asks goes to
        \\# the editor's approval card. Do not edit; it is replaced at the next start.
        \\
        \\[[rule]]
        \\toolName = ["enter_plan_mode", "exit_plan_mode", "invoke_agent", "
    ++ acp.registry_prefix ++
        \\approve"]
        \\decision = "deny"
        \\priority = 999
        \\
        \\[[rule]]
        \\toolName = ["write_file", "replace", "run_shell_command"]
        \\decision = "deny"
        \\priority = 900
        \\modes = ["plan"]
        \\
        \\[[rule]]
        \\toolName = ["run_shell_command", "write_file", "replace", "web_fetch", "google_web_search", "activate_skill", "mcp_*"]
        \\decision = "ask_user"
        \\priority = 500
        \\
    );
    for (denied) |name| try writeDenied(out, name);
}

/// One always-denied tool, under every name the CLI has for it.
fn writeDenied(out: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    if (std.mem.startsWith(u8, name, acp.tool_name_prefix)) {
        return writeDenyRule(out, acp.registry_prefix, name[acp.tool_name_prefix.len..]);
    }
    var known = false;
    for (acp.native_names) |pair| {
        if (!std.mem.eql(u8, pair.ours, name)) continue;
        known = true;
        try writeDenyRule(out, "", pair.gemini);
    }
    if (std.mem.eql(u8, name, "MultiEdit")) return writeDenyRule(out, "", "replace");
    // Gemini's own name ("list_directory"), as its card showed it.
    if (!known) try writeDenyRule(out, "", name);
}

/// ⚠ One unreadable rule makes the CLI drop the whole file, so a name that
/// is not plainly a tool's is left out; the host refuses it when it asks
/// (`GeminiHost.disallowed`).
fn writeDenyRule(out: *std.Io.Writer, prefix: []const u8, name: []const u8) std.Io.Writer.Error!void {
    if (name.len == 0) return;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return;
    try out.print("\n[[rule]]\ntoolName = \"{s}{s}\"\ndecision = \"deny\"\npriority = 999\n", .{ prefix, name });
}

/// Whether a stderr line says the CLI dropped our file ("[ADMIN] Policy file
/// error in gemini-policy.toml:"): the session then has none of the rules.
pub fn rejected(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "[ADMIN] Policy file error") != null;
}

/// Where this machine's administrator keeps Gemini policies. With any there
/// the CLI uses those and ignores `--admin-policy`.
pub fn systemFolder() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "C:\\ProgramData\\gemini-cli\\policies",
        .macos => "/Library/Application Support/GeminiCli/policies",
        else => "/etc/gemini-cli/policies",
    };
}

/// Whether `folder` holds a policy file the CLI would read instead of ours. A
/// folder that is there and cannot be looked into counts as one.
pub fn systemPolicies(io: std.Io, folder: []const u8) bool {
    var opened = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName, error.NoDevice => false,
        else => true,
    };
    defer opened.close(io);
    var entries = opened.iterate();
    while (entries.next(io) catch return true) |entry| {
        if (std.ascii.endsWithIgnoreCase(entry.name, ".toml")) return true;
    }
    return false;
}

test {
    _ = @import("gemini_policy_tests.zig");
}
