//! The agent host (docs/ARCHITECTURE.md "Agent host"): the
//! provider-agnostic contract (`api`), CLI discovery for the first-run sheet
//! (`discover`), the Claude Code stream-json parser (`stream`) and the
//! adapters — `claude.ClaudeHost`, `codex.CodexHost` and `gemini.GeminiHost`,
//! which runs Google's two (`antigravity` is the second one's table).
//! What was verified against each real CLI (and what was not).
//! Zero C dependencies (lives in the core module).
//!
//! The adapters differ in shape, not just in flags: Claude Code and Google's
//! CLIs keep one process alive for the whole session and take turns on stdin,
//! while Codex runs one process per turn. `api.Capabilities`, read off the host, is
//! what lets the editor treat them alike without pretending they are the same.
const std = @import("std");

pub const api = @import("api.zig");
pub const discover = @import("discover.zig");
pub const stream = @import("stream.zig");
/// What one set-up of an agent holds, and why a field of it is refused.
pub const account = @import("account.zig");
/// Every way to sign in to each agent, and out.
pub const ways = @import("ways.zig");
/// The person's accounts on disk, and which one a project uses.
pub const accounts = @import("accounts.zig");
/// How every account stands on this computer.
pub const account_look = @import("account_look.zig");
/// The one place an agent's program is started from.
pub const launch = @import("launch.zig");
pub const claude = @import("claude.zig");
pub const claude_settings = @import("claude_settings.zig");
pub const codex = @import("codex.zig");
/// Codex's PermissionRequest hook: the config, the trust lookup, the reply.
pub const codex_hook = @import("codex_hook.zig");
/// The hook's trust lookup through `codex app-server` (blocking, bounded).
pub const codex_trust = @import("codex_trust.zig");
/// Gemini's parts (the protocol, the rules, the bridge) are its own imports.
pub const gemini = @import("gemini.zig");
/// Antigravity's too: what it does its own way in the host Gemini runs in.
pub const antigravity = @import("antigravity.zig");
pub const turn_usage = @import("turn_usage.zig");
pub const models = @import("models.zig");
/// The project's agent state on disk, and the person's model and effort choice in it.
pub const state_file = @import("state_file.zig");
pub const stdin_writer = @import("stdin_writer.zig");
pub const process_tree = @import("process_tree.zig");
/// What a person still has to do before an agent answers, and the words for it.
pub const setup = @import("setup.zig");
/// What each maker offers: which account, what it costs, how large it is.
pub const setup_offers = @import("setup_offers.zig");
/// What can go wrong on the way, each with a sentence and the next button.
pub const setup_trouble = @import("setup_trouble.zig");
/// The same in a terminal.
pub const setup_report = @import("setup_report.zig");
/// Runs the makers' own installers.
pub const maker_install = @import("maker_install.zig");
/// Git, for a computer without it: undo and the history need it.
pub const setup_git = @import("setup_git.zig");
/// One command as a child process, its lines read as they come: an installer, a sign-in.
pub const console_process = @import("console_process.zig");
/// Who brought a program that is there: an update goes the same way.
pub const installed_by = @import("installed_by.zig");
pub const turbo = @import("turbo.zig");
pub const turbo_run = @import("turbo_run.zig");
pub const turbo_report = @import("turbo_report.zig");

pub const AgentHost = api.AgentHost;
pub const SpawnConfig = api.SpawnConfig;
pub const Event = api.Event;
pub const Provider = api.Provider;
pub const Discovery = api.Discovery;
pub const Capabilities = api.Capabilities;
pub const ClaudeHost = claude.ClaudeHost;
pub const CodexHost = codex.CodexHost;
pub const GeminiHost = gemini.GeminiHost;
pub const PendingAnswers = claude.PendingAnswers;

/// What `provider`'s CLI can do, without building its host (the setup card
/// describes every CLI, installed or not). Claude Code's are the defaults.
pub fn capabilitiesOf(provider: Provider) Capabilities {
    return switch (provider) {
        .claude => .{},
        .codex => codex.capabilities,
        .gemini => gemini.capabilities,
        .antigravity => antigravity.capabilities,
    };
}

/// A provider's host, owned by the caller. The editor keeps one of these rather
/// than a bare `api.AgentHost` because the MCP `approve` bridge needs the
/// concrete type (`requestPermission` / `takeAnswer` are not vtable calls).
pub const Host = union(Provider) {
    claude: *ClaudeHost,
    codex: *CodexHost,
    gemini: *GeminiHost,
    antigravity: *GeminiHost,

    /// Builds the adapter for `wanted`.
    pub fn create(allocator: std.mem.Allocator, wanted: Provider) std.mem.Allocator.Error!Host {
        return switch (wanted) {
            .claude => .{ .claude = try ClaudeHost.create(allocator, .{}) },
            .codex => .{ .codex = try CodexHost.create(allocator, .{}) },
            .gemini => .{ .gemini = try GeminiHost.create(allocator, .{}) },
            .antigravity => .{ .antigravity = try GeminiHost.create(allocator, .{ .cli = &antigravity.antigravity_cli }) },
        };
    }

    /// Stops the session and frees the adapter.
    pub fn destroy(self: Host) void {
        switch (self) {
            inline else => |host| host.destroy(),
        }
    }

    /// The contract interface over the adapter.
    pub fn interface(self: Host) AgentHost {
        return switch (self) {
            inline else => |host| host.host(),
        };
    }

    /// What this provider can do.
    pub fn capabilities(self: Host) Capabilities {
        return self.interface().capabilities();
    }

    pub fn provider(self: Host) Provider {
        return std.meta.activeTag(self);
    }

    /// The id to persist in `.zigame/agent.json` and resume with.
    pub fn sessionId(self: Host) ?[]const u8 {
        return switch (self) {
            inline else => |host| host.sessionId(),
        };
    }

    /// **The editor is closing**: ask the CLI to end, its running turn with
    /// it. Never waits; `stopBy` does.
    pub fn askToStop(self: Host, turn_running: bool) void {
        switch (self) {
            inline else => |host| host.askToStop(turn_running),
        }
    }

    /// Collect what `askToStop` asked, killing it once `grace` is over.
    pub fn stopBy(self: Host, grace: process_tree.Grace) void {
        switch (self) {
            inline else => |host| host.stopBy(grace),
        }
    }

    /// Whether a turn's child process is live (as opposed to the session).
    pub fn hasChild(self: Host) bool {
        return switch (self) {
            inline else => |host| host.child != null,
        };
    }

    // ─── The approval bridge (MCP listener thread) ──────────────────────────

    /// Queues a `permission_request` and returns its id. An adapter with no
    /// session to show it in answers a deny at once.
    pub fn requestPermission(self: Host, allocator: std.mem.Allocator, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8) std.mem.Allocator.Error![]u8 {
        return switch (self) {
            inline else => |host| host.requestPermission(allocator, tool_name, input_json, suggestions_json),
        };
    }

    /// Queues a `question` (AskUserQuestion) and returns its id.
    pub fn requestQuestion(self: Host, allocator: std.mem.Allocator, questions_json: []const u8) std.mem.Allocator.Error![]u8 {
        return switch (self) {
            inline else => |host| host.requestQuestion(allocator, questions_json),
        };
    }

    /// Blocks until the frame loop answers `request_id`.
    pub fn takeAnswer(self: Host, allocator: std.mem.Allocator, request_id: []const u8, timeout: std.Io.Timeout) claude.TakeError![]u8 {
        return switch (self) {
            inline else => |host| host.takeAnswer(allocator, request_id, timeout),
        };
    }

    /// Withdraw `request_id` once its wait ended: the answer that arrived
    /// meanwhile, or null — and an answer after this is refused
    /// (`claude.PendingAnswers.withdraw`).
    pub fn withdraw(self: Host, allocator: std.mem.Allocator, request_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        return switch (self) {
            inline else => |host| host.pending.withdraw(allocator, request_id),
        };
    }

    /// **The models the running CLI said it offers**, once (the caller owns
    /// the list): Claude Code's `initialize` answer, Gemini's and Antigravity's
    /// session. Codex says none in a turn; its catalog is asked of the CLI
    /// (`models.askCodex`).
    pub fn takeReportedModels(self: Host) ?models.ModelList {
        return switch (self) {
            .codex => null,
            .claude => |host| host.takeReportedModels(),
            .gemini, .antigravity => |host| host.takeReportedModels(),
        };
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("host_open_files_tests.zig");
    _ = @import("question_open_files_tests.zig");
}
