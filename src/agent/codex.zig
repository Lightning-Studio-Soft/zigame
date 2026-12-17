//! The OpenAI Codex CLI adapter of the agent-host contract (`api.AgentHost`,
//! the observed shapes). Verified
//! against `codex-cli 0.146.0-alpha.9.2` on Windows 11, 2026-09-03.
//!
//! **Codex is one process per turn.** Unlike Claude Code there is no
//! `--input-format stream-json` session that stays alive: `codex exec` reads one
//! prompt, streams JSONL to stdout and exits. So this host keeps no child
//! between turns:
//!
//! - `spawn` starts nothing. It records the configuration, writes the
//!   per-project MCP config copy, and queues a synthetic `init` so the editor
//!   can show a ready session before the first message costs anything.
//! - `send` spawns `codex exec --json … -` (or `… resume <thread-id> -` once a
//!   thread id is known), writes the prompt to stdin and closes it. Two reader
//!   threads stream the child's output as in `claude.zig`; when both pipes reach
//!   EOF the turn is reaped and its `result` emitted. A `turn.completed` that
//!   comes before the exit (Codex 0.178 runs about a second longer) is held
//!   until then, so the turn ends once and the next `send` can start one.
//! - `interrupt` kills the turn's process — `codex exec` has no in-band
//!   interrupt — and reports it as an interrupted `result`. The session lives on.
//! - `stop` kills any running turn and emits `exited`.
//!
//! **Approvals go through Codex's PermissionRequest hook** (`codex_hook`,
//! verified against 0.155.0-alpha.9.2 with a scripted model, 2026-09-26, and
//! again against 0.166.0-alpha.5.1 and 0.178.0 on 2026-12-16: a pre-approved
//! tool runs, `run_lua` and `fetch_asset` ask, and a no stops them).
//! `codex exec` rejects `--ask-for-approval` and forces `approval_policy=
//! "never"`, except under `--approve-for-me`, whose approvals a trusted
//! PermissionRequest hook answers before Codex's own model reviewer does. So a
//! session that wants approvals (`SpawnConfig.approvals_via_mcp`) looks up the
//! hook's trust at `spawn` (`codex_trust`, through `codex app-server`, on its
//! own thread) and, when it has it, runs each turn with `--approve-for-me` and
//! an `mcp_tool` hook that calls the engine's `approve` tool: the request
//! arrives through `requestPermission` as the same `permission_request` a
//! Claude prompt does, and the person answers the same card. What the Claude
//! allowlist pre-approves is pre-approved per tool (`mcp_tools_override`) and
//! never asks. Without the trust (no `codex app-server`, no answer in time) —
//! or for a read-only turn — the turn runs the old way: `--sandbox` with
//! `approval_policy="never"`, where a tool outside the allowlist is refused
//! rather than asked about, and the log says why once.
//!
//! **The user's `~/.codex/config.toml` is never written.** The engine's MCP
//! server is passed per invocation with `-c mcp_servers.zigame.url="…"`, which
//! layers over the user's config for that process only. A copy of what was
//! configured is written to `.zigame/codex-mcp.toml` for a human to read; the
//! CLI is not pointed at it.
const std = @import("std");
const builtin = @import("builtin");
const json_depth = @import("../util/json_depth.zig");
const program_path = @import("../util/program_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const api = @import("api.zig");
const claude = @import("claude.zig");
const turn_usage = @import("turn_usage.zig");
const codex_hook = @import("codex_hook.zig");
const codex_trust = @import("codex_trust.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.agent);

/// The MCP server name the CLI sees; Codex names its tools `<server>__<tool>`.
pub const mcp_server_name = "zigame";
/// How an engine tool appears in `tool_use.name` once the adapter flattens
/// Codex's separate `server` and `tool` fields.
pub const tool_name_prefix = mcp_server_name ++ "__";
/// Written beside the other `.zigame/` state purely so a human can see what the
/// CLI was told; `codex` is configured with `-c` flags, not from this file.
pub const mcp_config_file = ".zigame/codex-mcp.toml";
/// The engine tools this provider may call without asking, under its own
/// prefix (`api.allowedToolsFor`).
pub const default_allowed_tools = api.allowedToolsFor(tool_name_prefix);

/// **Codex's `--allowedTools`**:
/// `mcp_servers.zigame.tools={spawn.approval_mode='approve',…}`
/// (`toolsOverrideFrom`), one entry per tool the Claude allowlist
/// pre-approves (`api.engine_tool_names`: every read-only tool and the
/// undoable mutators), passed per invocation like the server's URL.
///
/// ⚠ Without it Codex 0.155 could read a scene and change nothing: it asks
/// before every MCP tool that is not annotated read-only (the engine annotates
/// `readOnlyHint = !mutates`), and under `approval_policy="never"` the ask is a
/// failure — captured: `spawn` refused with "MCP tool call requires approval,
/// but approval policy is never" (fixtures/codex_never_policy_turn.jsonl). A
/// tool not listed here (`fetch_asset`, `run_lua`, …) still asks, which is what
/// the PermissionRequest hook turns into an approval card.
pub const mcp_tools_override = buildToolsOverride();

/// **Every engine tool that would ask, approved**: a session that skips
/// every prompt runs with `approval_policy="never"`, where any mutating MCP
/// tool not approved here is refused — so all of them are; a read-only one
/// never asks (`api.every_asking_engine_tool_name`). A tool the
/// person always denies is refused at the engine's door instead
/// (`mcp.tools.ToolGate.denied`), which tells the agent why.
pub const mcp_tools_override_all = toolsOverrideFrom(&api.every_asking_engine_tool_name);

fn buildToolsOverride() []const u8 {
    return toolsOverrideFrom(&api.engine_tool_names);
}

/// **One `-c` override approving every tool in `names`**:
/// `mcp_servers.zigame.tools={spawn.approval_mode='approve',…}`, a TOML
/// inline table of dotted keys (the same table as `{spawn = {approval_mode =
/// "approve"}, …}`), with no spaces and a literal string cmd.exe does not
/// double. A tool costs its name and 25 characters, where the spaced form
/// cost 34 on Windows: with the PermissionRequest hook, a default-mode
/// turn's line was past cmd.exe's 8,191 characters, and npm's `codex.cmd`
/// never ran. A name must be a bare TOML key, or Codex would read the line
/// as a string.
pub fn toolsOverrideFrom(comptime names: []const []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(400_000);
        var text: []const u8 = "mcp_servers." ++ mcp_server_name ++ ".tools={";
        for (names, 0..) |name, index| {
            for (name) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') @compileError("not a bare TOML key: " ++ name);
            }
            text = text ++ (if (index == 0) "" else ",") ++ name ++ tool_approval;
        }
        const done = text ++ "}";
        return done;
    }
}

/// What follows a tool's name in the tools override (`toolsOverrideFrom`).
pub const tool_approval = ".approval_mode='approve'";

/// Whether the tools override `override` approves exactly the tool `name`:
/// its entry starts the table or follows a comma (`play` is not `replay`).
pub fn toolsOverrideApproves(override: []const u8, name: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, override, index, name)) |at| : (index = at + 1) {
        if (at == 0 or (override[at - 1] != '{' and override[at - 1] != ',')) continue;
        if (std.mem.startsWith(u8, override[at + name.len ..], tool_approval)) return true;
    }
    return false;
}
/// **How long Codex lets one call to zigame's MCP server run**, in seconds:
/// longer than a question card waits for the person
/// (`AgentSession.answer_timeout_seconds`, ten minutes) and than a long
/// `blender_run` or `run_tests` — the same fifteen minutes Claude Code is given
/// (`claude.tool_timeout_ms`). Codex's own default is 60 s, so an `ask_person`
/// waiting on its card failed after a minute.
pub const tool_timeout_seconds: u32 = 15 * 60;
/// The `-c` override that says so (`tool_timeout_sec`, a field of an MCP
/// server's config in Codex 0.155).
pub const mcp_tool_timeout_override = std.fmt.comptimePrint("mcp_servers.{s}.tool_timeout_sec={d}", .{ mcp_server_name, tool_timeout_seconds });
/// **The auto-compact limit's key**: a turn passes
/// `-c model_auto_compact_token_limit=<n>` and Codex compacts once a turn's
/// context passes `n` tokens. Measured on Codex 0.155 against a scripted model
/// that reports its usage: a limit below
/// the usage compacts before the next request, one above it does not, and one
/// above the model's own limit is clamped to it (so 300k on a 272k model
/// changes nothing).
pub const auto_compact_key = "model_auto_compact_token_limit";
/// Largest `config.toml` read for the person's own limit.
const max_user_config_bytes = 1024 * 1024;

/// Whether a Codex `config.toml` (its text) sets `auto_compact_key` at the top
/// level — the person's own limit for every run, which the editor's `-c` would
/// override. A key under a table (a profile) applies only with `--profile`,
/// which the editor never passes.
pub fn configSetsCompactLimit(toml_text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, toml_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        // Every top-level key comes before the first table.
        if (line[0] == '[') return false;
        const rest = if (std.mem.startsWith(u8, line, auto_compact_key))
            line[auto_compact_key.len..]
        else if (std.mem.startsWith(u8, line, "\"" ++ auto_compact_key ++ "\""))
            line[auto_compact_key.len + 2 ..]
        else
            continue;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " \t"), "=")) return true;
    }
    return false;
}

/// The limit a session's turns pass: `asked`, unless the person's own
/// `config.toml` (`user_config`, its text) sets one AND the turn reads that
/// file — an untrusted folder's turn runs with `--ignore-user-config`
/// (`project_settings` false), so theirs does not apply and the editor's does.
pub fn compactLimitFor(asked: ?u32, project_settings: bool, user_config: ?[]const u8) ?u32 {
    const tokens = asked orelse return null;
    if (project_settings) {
        if (user_config) |text| {
            if (configSetsCompactLimit(text)) return null;
        }
    }
    return tokens;
}

/// The person's Codex config: `config.toml` in `CODEX_HOME`, else in `.codex`
/// under their home (`USERPROFILE` on Windows, `HOME` elsewhere); null with
/// neither. Caller frees.
pub fn userConfigPath(allocator: Allocator, environ: *const std.process.Environ.Map) Allocator.Error!?[]u8 {
    if (environ.get("CODEX_HOME")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(allocator, &.{ dir, "config.toml" });
    }
    const home = environ.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(allocator, &.{ home, ".codex", "config.toml" });
}

/// How long `stop` / `interrupt` wait for a killed turn's pipes to close.
pub const stop_grace_ms: i64 = 5000;
/// `result.text` of a turn the user interrupted.
pub const interrupted_text = "interrupted";

pub const capabilities: api.Capabilities = .{
    // `codex exec resume <thread-id>` — verified: the thread id is preserved and
    // the previous turn's context carries into the next one.
    .supports_resume = true,
    // No in-band interrupt; `interrupt` kills the turn's process.
    .supports_interrupt = false,
    // Through the PermissionRequest hook, which calls the engine's `approve`
    // tool (see the file comment). A session whose hook trust could not be
    // looked up refuses instead of asking, and says so in the log.
    .approvals_via_mcp = true,
    .tool_name_prefix = tool_name_prefix,
    // The JSONL stream never mentions MCP server health.
    .reports_mcp_status = false,
    // Observed runs emitted only whole `item.completed` agent messages, but the
    // schema has `item.updated`, which the parser turns into deltas when it comes.
    .streams_text = true,
    // `turn.completed` reports token counts only — never a cost.
    .reports_cost = false,
    // Codex has no AskUserQuestion of its own, but it asks through the
    // engine's `ask_person` tool, which raises the same question card.
    .supports_questions = true,
    .display_name = "Codex CLI",
    // No plan step: `codex exec` has no plan mode and no tool that asks to
    // leave one, so there is no plan the editor could put in front of the
    // person. "Plan first" is not offered.
    .plan_turns = false,
};

pub const Options = struct {
    /// Every raw stdout line is appended here, newline-terminated (the probe's
    /// fixture capture). The host does not close it.
    capture: ?std.Io.File = null,
    /// Extra arguments inserted before the prompt (dev runs).
    extra_args: []const []const u8 = &.{},
    /// The `--sandbox` policy. `workspace-write` lets the agent edit the project
    /// and nothing else, which is the editor's contract. A turn with the
    /// approval hook runs under `--approve-for-me` instead, which the CLI will
    /// not combine with `--sandbox`.
    sandbox: Sandbox = .workspace_write,
    /// How long the hook's trust lookup may take (`codex_trust`).
    trust_timeout_ms: i64 = codex_trust.default_timeout_ms,
    /// **The auto-compact limit** the editor asks for, in tokens: every
    /// turn passes `-c model_auto_compact_token_limit=<n>` — unless the
    /// person's own config sets one (`compactLimitFor`). Null is Auto.
    auto_compact_tokens: ?u32 = null,
    /// The person's `config.toml`, read for a limit of theirs. Null finds it
    /// from the environment (`userConfigPath`) — and reads nothing in a test
    /// build, which never opens the person's files.
    user_config_path: ?[]const u8 = null,
    /// **A lane's own session**:
    /// the token that pins every call this session makes to the
    /// editor's MCP server to one lane. It goes in the child's environment as
    /// `lane_token_variable`, and the command line names only the variable
    /// (`lane_bearer_override`), so it is never in an argv or a log.
    lane_token: ?[]const u8 = null,
};

/// The child's environment variable holding a lane session's token
/// (`Options.lane_token`).
pub const lane_token_variable = "ZIGAME_LANE_TOKEN";
/// Codex sends `Authorization: Bearer <the variable's value>` to the zigame
/// server (its `bearer_token_env_var` setting for a streamable-HTTP server).
pub const lane_bearer_override = "mcp_servers." ++ mcp_server_name ++ ".bearer_token_env_var=\"" ++ lane_token_variable ++ "\"";

/// **The main agent's guide to lanes under Codex**,
/// added to its instructions when the editor serves
/// lanes. It rides every turn: `lane_guide_budget_bytes` holds it short.
pub const lane_guide =
    \\
    \\## Lanes: takes side by side
    \\
    \\- For several takes on one thing, or parts that can be built apart, call `lane_agent`
    \\  once each: a short description (its name in the chat) and a prompt that stands alone.
    \\  Each starts a Codex session in its own copy of the project, shown beside the others.
    \\- Go on meanwhile: your next zigame answer says when one ends; `lane_wait` waits. Each
    \\  ends in a checkpoint in its copy; the person picks what to keep (`merge_lane`).
    \\- spawn_agent's agents share your copy: they are not lanes.
    \\- `@<name>` in the person's message means that lane.
    \\- A single small change is yours to make, on the main copy.
    \\
;
pub const lane_guide_budget_bytes = 640;

pub const Sandbox = enum {
    read_only,
    workspace_write,
    danger_full_access,

    /// The CLI's spelling.
    pub fn flagValue(self: Sandbox) []const u8 {
        return switch (self) {
            .read_only => "read-only",
            .workspace_write => "workspace-write",
            .danger_full_access => "danger-full-access",
        };
    }
};

/// The generic request-id → answer hand-off, shared with the Claude adapter (it
/// holds nothing Claude-specific): the hook's requests wait here for the card.
pub const PendingAnswers = claude.PendingAnswers;
pub const TakeError = claude.TakeError;

/// What the reader threads and the MCP thread queue for the frame loop.
const Incoming = union(enum) {
    stdout_line: []u8,
    stderr_line: []u8,
    /// A PermissionRequest the hook brought to the `approve` bridge.
    permission_request: struct { id: []u8, tool_name: []u8, input_json: []u8 },
    /// The agent's question through the engine's `ask_person` tool.
    question: struct { id: []u8, questions_json: []u8 },
    exited: i32,
};

pub const CodexHost = struct {
    allocator: Allocator,
    options: Options,
    /// Own blocking `Io` (the reader threads and the frame loop share it).
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Broadcast when a reader thread hits end of stream.
    changed: std.Io.Condition = .init,
    incoming: std.ArrayList(Incoming) = .empty,

    /// The session configuration, copied at `spawn` (the caller's `SpawnConfig`
    /// strings do not outlive the call).
    config: ?OwnedConfig = null,
    /// True between `spawn` and `stop`, whether or not a turn is running.
    session_open: bool = false,
    /// Set once `stop` queued the session's `exited`.
    exit_queued: bool = false,

    /// The turn currently running, if any.
    child: ?std.process.Child = null,
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    /// Set when `interrupt` killed the running turn, so its `result` says so.
    turn_interrupted: bool = false,
    /// **The running turn's `result`, held until its process exits**
    /// (`settleTurnEnd`; its text and session id owned with `allocator`).
    /// Codex 0.178 keeps running about a second after `turn.completed`: the
    /// chat sees the turn end once, when the next `send` can start one.
    held_result: ?api.Event = null,
    /// Wall clock at the start of the running turn (the CLI reports no duration).
    turn_started_ms: i64 = 0,

    /// The Codex thread id (`thread.started`), which `exec resume` takes.
    session_id: ?[]u8 = null,
    /// Text already emitted per streaming item, so `item.updated` yields deltas.
    text_progress: TextProgress = .{},
    next_request_id: u32 = 1,
    pending: PendingAnswers,

    /// The PermissionRequest hook's trust lookup (`lookupTrust`), started by
    /// `spawn` when approvals are wanted and joined by the first `send`.
    trust_thread: ?std.Thread = null,
    /// What the lookup found (written by its thread before it ends, read only
    /// after the join): the `-c hooks.state=…` override, or null when there is
    /// no hook for this session.
    trust_arg: ?[]u8 = null,
    /// Why the hook is off, when it is (for the one log line `send` writes).
    trust_problem: []const u8 = "",
    /// `spawn` was asked for approvals through the engine (`SpawnConfig.
    /// approvals_via_mcp`): the hook is wanted.
    approvals_wanted: bool = false,
    /// The hook's state was reported once for this session.
    hook_reported: bool = false,

    const OwnedConfig = struct {
        executable: []u8,
        cwd: []u8,
        mcp_url: []u8,
        model: ?[]u8,
        /// `api.SpawnConfig.effort`, passed at every turn.
        effort: ?[]u8 = null,
        system_prompt_file: ?[]u8,
        permission_mode: api.PermissionMode,
        /// `api.SpawnConfig.project_settings`: false runs every turn with no
        /// project layer (an untrusted folder).
        project_settings: bool = true,
        /// The auto-compact limit every turn of this session passes, decided
        /// at `spawn` (`compactLimitFor`); null passes none.
        auto_compact_tokens: ?u32 = null,

        fn deinit(self: OwnedConfig, allocator: Allocator) void {
            allocator.free(self.executable);
            allocator.free(self.cwd);
            allocator.free(self.mcp_url);
            if (self.model) |model| allocator.free(model);
            if (self.effort) |level| allocator.free(level);
            if (self.system_prompt_file) |path| allocator.free(path);
        }
    };

    /// Heap-allocates the host (threads keep its address).
    pub fn create(allocator: Allocator, options: Options) Allocator.Error!*CodexHost {
        const self = try allocator.create(CodexHost);
        self.* = .{
            .allocator = allocator,
            .options = options,
            .threaded = .init_single_threaded,
            .io = undefined,
            .pending = undefined,
        };
        self.threaded.allocator = allocator;
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.io = self.threaded.io();
        self.pending = PendingAnswers.init(allocator, self.io);
        return self;
    }

    /// Stops the session if running and frees everything.
    pub fn destroy(self: *CodexHost) void {
        self.stop();
        self.finishTrustLookup();
        self.clearTrust();
        self.pending.deinit();
        for (self.incoming.items) |item| self.freeIncoming(item);
        self.incoming.deinit(self.allocator);
        self.text_progress.deinit(self.allocator);
        self.dropHeldResult();
        if (self.session_id) |session_id| self.allocator.free(session_id);
        if (self.config) |config| config.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    // ─── The hook's trust (codex_trust) ─────────────────────────────────────

    /// Starts looking up the PermissionRequest hook's trust on a thread of its
    /// own (`codex app-server` answers in a fraction of a second; the frame
    /// loop never waits for it unless a turn is sent first).
    fn startTrustLookup(self: *CodexHost, executable: []const u8, cwd: []const u8) void {
        const exe_copy = self.allocator.dupe(u8, executable) catch {
            self.trust_problem = "out of memory";
            return;
        };
        const cwd_copy = self.allocator.dupe(u8, cwd) catch {
            self.allocator.free(exe_copy);
            self.trust_problem = "out of memory";
            return;
        };
        self.trust_thread = std.Thread.spawn(.{}, trustThreadMain, .{ self, exe_copy, cwd_copy }) catch {
            self.allocator.free(exe_copy);
            self.allocator.free(cwd_copy);
            self.trust_problem = "the trust lookup's thread did not start";
            return;
        };
    }

    /// The lookup's thread: its OWN `Io`, because the process it runs is
    /// spawned, waited for and killed by this thread alone (`codex_trust`).
    /// The answer is left in `trust_arg` / `trust_problem`, read only after
    /// `finishTrustLookup` joined it.
    fn trustThreadMain(self: *CodexHost, executable: []u8, cwd: []u8) void {
        defer self.allocator.free(executable);
        defer self.allocator.free(cwd);
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.allocator = self.allocator;
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        const argv = [_][]const u8{ executable, "app-server", "-c", codex_hook.config_arg };
        switch (codex_trust.lookup(self.allocator, threaded.io(), &argv, cwd, self.options.trust_timeout_ms)) {
            .trust_arg => |arg| self.trust_arg = arg,
            .problem => |problem| self.trust_problem = problem,
        }
    }

    /// Joins a running lookup (bounded by its own timeout).
    fn finishTrustLookup(self: *CodexHost) void {
        const thread = self.trust_thread orelse return;
        thread.join();
        self.trust_thread = null;
    }

    fn clearTrust(self: *CodexHost) void {
        if (self.trust_arg) |arg| self.allocator.free(arg);
        self.trust_arg = null;
        self.trust_problem = "";
    }

    /// Whether this session's turns run with the approval hook: it was asked
    /// for and its trust is known. Valid after `finishTrustLookup`.
    pub fn hookActive(self: *const CodexHost) bool {
        return self.approvals_wanted and self.trust_arg != null;
    }

    /// The trust override ONE turn runs its hook with, or null for the old
    /// sandbox-and-never way: a read-only turn (Explain) never gets the hook,
    /// because it has nothing to approve and runs in the read-only sandbox.
    pub fn hookArgFor(self: *const CodexHost, turn: api.Turn) ?[]const u8 {
        if (turn.read_only or !self.hookActive()) return null;
        return self.trust_arg;
    }

    /// Says once per session, in the log, whether Codex asks through the
    /// hook or — without its trust — refuses what it would have asked about.
    fn reportHookOnce(self: *CodexHost) Allocator.Error!void {
        if (!self.approvals_wanted or self.hook_reported) return;
        self.hook_reported = true;
        const note = if (self.hookActive())
            try self.allocator.dupe(u8, "approvals: Codex asks through its PermissionRequest hook, answered by the editor's approval card")
        else
            try std.fmt.allocPrint(self.allocator, "approvals are off for this Codex session ({s}): a tool outside the allowlist is refused rather than asked about", .{if (self.trust_problem.len > 0) self.trust_problem else "no hook trust"});
        errdefer self.allocator.free(note);
        try self.push(.{ .stderr_line = note });
    }

    /// The contract interface over this host.
    pub fn host(self: *CodexHost) api.AgentHost {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The Codex thread id to persist and resume. Valid until the next `spawn`.
    pub fn sessionId(self: *const CodexHost) ?[]const u8 {
        return self.session_id;
    }

    // ─── Approval bridge (called from the MCP thread) ───────────────────────

    /// **The PermissionRequest hook's request** (`codex_hook`): Codex called
    /// the engine's `approve` tool through its hook, and the request becomes
    /// the SAME `permission_request` event a Claude prompt does — the chat
    /// pane's approval card — answered with `answerPermission` and handed back
    /// by `takeAnswer`, which the bridge blocks in (ten minutes; the hook waits
    /// eleven). What the person ALWAYS allows never gets here: the editor's
    /// session answers it from the per-user store first, and this host
    /// keeps no set of its own. The bridge itself is never approved through
    /// itself. Returns the request id (allocated with `allocator`).
    pub fn requestPermission(self: *CodexHost, allocator: Allocator, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8) Allocator.Error![]u8 {
        _ = suggestions_json;
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, tool_name, input_json, "[]");
        if (isBridge(tool_name)) {
            self.pending.answer(id, bridge_reply) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnknownRequest => {},
            };
            return id;
        }
        const tool_copy = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tool_copy);
        const input_copy = try self.allocator.dupe(u8, input_json);
        errdefer self.allocator.free(input_copy);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        try self.push(.{ .permission_request = .{ .id = id_copy, .tool_name = tool_copy, .input_json = input_copy } });
        return id;
    }

    /// **The agent's question, on the question card.** Codex has no structured
    /// question of its own, so it asks through the engine's `ask_person` tool
    /// (`ops/ask_ops.zig`), whose call reaches the same bridge: the request is
    /// registered and becomes the SAME `question` event a Claude Code
    /// `AskUserQuestion` does — the chat pane's question card — answered with
    /// `answerQuestion` and handed back by `takeAnswer`, which the tool's
    /// call blocks in. Until 2026-10-15 it was refused at once ("ask in plain
    /// text instead"), so a Codex session could never put a choice in front
    /// of the person. Returns the request id (allocated with `allocator`).
    pub fn requestQuestion(self: *CodexHost, allocator: Allocator, questions_json: []const u8) Allocator.Error![]u8 {
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, "", questions_json, "[]");
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const questions_copy = try self.allocator.dupe(u8, questions_json);
        errdefer self.allocator.free(questions_copy);
        try self.push(.{ .question = .{ .id = id_copy, .questions_json = questions_copy } });
        return id;
    }

    /// Blocks until the frame loop answers `request_id` (or the reply is
    /// already stored); returns the decision JSON the `approve` tool wraps
    /// into Codex's hook shape (`codex_hook.wrapReply`).
    pub fn takeAnswer(self: *CodexHost, allocator: Allocator, request_id: []const u8, timeout: std.Io.Timeout) TakeError![]u8 {
        return self.pending.take(allocator, request_id, timeout);
    }

    /// An allow. Codex refuses `updatedInput` in a PermissionRequest decision,
    /// so there is nothing else to say.
    const allow_reply = "{\"behavior\":\"allow\"}";
    /// What the model gets for calling the bridge itself as a tool.
    const bridge_reply = "{\"behavior\":\"deny\",\"message\":\"approve is the editor's permission bridge, not a tool to call\"}";

    /// Whether `tool_name` is the `approve` bridge itself, however the hook
    /// names it (`mcp__zigame__approve`, `zigame__approve`).
    fn isBridge(tool_name: []const u8) bool {
        return std.mem.endsWith(u8, tool_name, "__" ++ codex_hook.tool_name) and
            std.mem.indexOf(u8, tool_name, mcp_server_name) != null;
    }

    fn newRequestId(self: *CodexHost, allocator: Allocator) Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        const number = self.next_request_id;
        self.next_request_id += 1;
        self.mutex.unlock(self.io);
        return std.fmt.allocPrint(allocator, "req-{d}", .{number});
    }

    // ─── The argv ───────────────────────────────────────────────────────────

    /// The argv for one turn, allocated from `arena` (free it as a whole).
    ///
    /// ```
    /// codex exec --json --color never --skip-git-repo-check
    ///   --sandbox workspace-write                   # without the hook, or:
    ///   -c approval_policy="never"
    ///   ---- with the hook (`hook_trust_arg`) ----
    ///   --approve-for-me                            # the only on-request mode exec has
    ///   -c hooks.PermissionRequest=[…]              # codex_hook.config_arg
    ///   -c hooks.state={ "<key>" = { trusted_hash = "<hash>" } }
    ///   ----
    ///   -c mcp_servers.zigame.url="http://127.0.0.1:<port>/mcp"
    ///   -c mcp_servers.zigame.tool_timeout_sec=900  # a card's ten minutes and more
    ///   -c mcp_servers.zigame.tools={spawn.approval_mode='approve',…}
    ///   [-c model_auto_compact_token_limit=<n>]     # `buildTurnArgv`'s limit
    ///   -C <project dir>
    ///   [-m <model>]
    ///   [resume <thread-id>]
    ///   -                      # the prompt comes from stdin
    /// ```
    ///
    /// The prompt goes on stdin (`-`) rather than in the argv: it avoids the
    /// Windows command-line length limit and the "Reading additional input from
    /// stdin..." stall seen when a prompt argument and a piped stdin are combined.
    /// `--approve-for-me` refuses `--sandbox` (verified), which is why the two
    /// are one or the other; under it, an approval the hook does not answer goes
    /// to Codex's model reviewer, which is why the hook always answers
    /// (`codex_hook.wrapReply`).
    pub fn buildArgv(
        arena: Allocator,
        config: api.SpawnConfig,
        sandbox: Sandbox,
        resume_thread_id: ?[]const u8,
        extra_args: []const []const u8,
        hook_trust_arg: ?[]const u8,
    ) Allocator.Error![]const []const u8 {
        return buildTurnArgv(arena, config, sandbox, resume_thread_id, extra_args, hook_trust_arg, null);
    }

    /// `buildArgv` with the session's auto-compact limit: `-c
    /// model_auto_compact_token_limit=<n>` when `compact_limit` is set, none
    /// for Auto. What `send` runs.
    pub fn buildTurnArgv(
        arena: Allocator,
        config: api.SpawnConfig,
        sandbox: Sandbox,
        resume_thread_id: ?[]const u8,
        extra_args: []const []const u8,
        hook_trust_arg: ?[]const u8,
        compact_limit: ?u32,
    ) Allocator.Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ config.executable, "exec", "--json", "--color", "never", "--skip-git-repo-check" });
        // An untrusted folder: no project layer. Codex loads `.codex/` only for
        // a folder its user config trusts, and a `-c` override of that table
        // does not switch it off — not reading the user config does (measured);
        // the
        // rules files go with it.
        if (!config.project_settings) try argv.appendSlice(arena, &.{ "--ignore-user-config", "--ignore-rules" });
        if (hook_trust_arg) |trust_arg| {
            try argv.appendSlice(arena, &.{ "--approve-for-me", "-c", codex_hook.config_arg, "-c", trust_arg });
        } else {
            try argv.appendSlice(arena, &.{
                "--sandbox",
                runSandbox(config, sandbox).flagValue(),
                "-c",
                try std.fmt.allocPrint(arena, "approval_policy=\"{s}\"", .{approvalPolicy(config.permission_mode)}),
            });
        }
        try argv.appendSlice(arena, &.{
            "-c",
            try mcpConfigOverride(arena, config.mcp_url),
            "-c",
            mcp_tool_timeout_override,
            "-c",
            if (config.permission_mode == .bypass) mcp_tools_override_all else mcp_tools_override,
        });
        if (compact_limit) |tokens| try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, auto_compact_key ++ "={d}", .{tokens}) });
        try argv.appendSlice(arena, &.{ "-C", config.cwd });
        if (config.model) |model| try argv.appendSlice(arena, &.{ "-m", model });
        if (config.effort) |level| try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "model_reasoning_effort=\"{s}\"", .{level}) });
        try argv.appendSlice(arena, extra_args);
        if (resume_thread_id) |thread_id| try argv.appendSlice(arena, &.{ "resume", thread_id });
        try argv.append(arena, "-");
        return argv.toOwnedSlice(arena);
    }

    /// The turn's extra arguments: `extra_args`, and for a lane's session
    /// (`lane_token`) the override that sends its token from the environment.
    pub fn turnExtraArgs(arena: Allocator, extra_args: []const []const u8, lane_token: ?[]const u8) Allocator.Error![]const []const u8 {
        if (lane_token == null) return extra_args;
        return std.mem.concat(arena, []const u8, &.{ extra_args, &.{ "-c", lane_bearer_override } });
    }

    /// The turn's environment: `program_path.childEnviron`'s, and for a
    /// lane's session the process's own with `lane_token_variable` added.
    /// Null inherits this process's as it is. Caller deinits.
    pub fn turnEnviron(allocator: Allocator, lane_token: ?[]const u8) Allocator.Error!?std.process.Environ.Map {
        const token = lane_token orelse return program_path.childEnviron(allocator);
        var environ = (try program_path.childEnviron(allocator)) orelse program_path.readEnviron(allocator) catch return error.OutOfMemory;
        errdefer environ.deinit();
        try environ.put(lane_token_variable, token);
        return environ;
    }

    /// `mcp_servers.zigame.url="<mcp_url>"` — the `-c` override that adds the
    /// engine's streamable-HTTP MCP server for this invocation only.
    pub fn mcpConfigOverride(allocator: Allocator, mcp_url: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "mcp_servers.{s}.url=\"{s}\"", .{ mcp_server_name, mcp_url });
    }

    /// The TOML written to `.zigame/codex-mcp.toml` for a human to read.
    pub fn mcpConfigToml(allocator: Allocator, mcp_url: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator,
            \\# Written by the zigame editor so you can see what the Codex CLI was told.
            \\# The CLI is NOT pointed at this file: the editor passes the same setting
            \\# per invocation with `-c mcp_servers.{s}.url="..."`, so your own
            \\# ~/.codex/config.toml is never modified.
            \\[mcp_servers.{s}]
            \\url = "{s}"
            \\
        , .{ mcp_server_name, mcp_server_name, mcp_url });
    }

    /// The sandbox ONE turn runs in: the session's, or `read-only` for a
    /// read-only turn (Explain) — never looser than the session's.
    pub fn turnSandbox(session: Sandbox, turn: api.Turn) Sandbox {
        return if (turn.read_only) .read_only else session;
    }

    /// **The sandbox a turn really runs in**: full access when the
    /// person skips every prompt — but a read-only turn stays read-only.
    pub fn runSandbox(config: api.SpawnConfig, sandbox: Sandbox) Sandbox {
        if (config.permission_mode == .bypass and sandbox != .read_only) return .danger_full_access;
        return sandbox;
    }

    /// Codex's `approval_policy` for one of our permission modes. `exec` never
    /// prompts a human, so the only real choice is between "run it" and "run
    /// only commands Codex considers trusted".
    pub fn approvalPolicy(mode: api.PermissionMode) []const u8 {
        return switch (mode) {
            .plan => "untrusted",
            .default, .accept_edits, .dont_ask, .bypass => "never",
        };
    }

    /// The prompt bytes written to the turn's stdin: the standing instructions
    /// file (Codex has no `--append-system-prompt-file`) is prepended on the
    /// first turn of a thread, then the user's text and any attachment paths.
    pub fn buildPrompt(self: *CodexHost, allocator: Allocator, turn: api.Turn, include_system: bool) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        if (include_system) {
            if (self.config) |config| if (config.system_prompt_file) |path| {
                if (std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(256 * 1024))) |text| {
                    defer allocator.free(text);
                    out.writer.writeAll(text) catch return error.OutOfMemory;
                    out.writer.writeAll("\n\n---\n\n") catch return error.OutOfMemory;
                } else |err| {
                    log.warn("{s} not read ({s}); Codex runs without the editor instructions", .{ path, @errorName(err) });
                }
            };
        }
        out.writer.writeAll(turn.text) catch return error.OutOfMemory;
        // Codex takes images with `-i FILE`, but only for the initial prompt of a
        // process; naming the path is what works for every turn.
        for (turn.attachments) |attachment| {
            out.writer.print("\n\nAttached file: {s}", .{attachment.path}) catch return error.OutOfMemory;
        }
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    // ─── The vtable ─────────────────────────────────────────────────────────

    const vtable = api.AgentHost.VTable{
        .capabilities = capabilities,
        .spawn = opSpawn,
        .send = opSend,
        .interrupt = opInterrupt,
        .answerPermission = opAnswerPermission,
        .answerQuestion = opAnswerQuestion,
        .poll = opPoll,
        .freeEvents = opFreeEvents,
        .isRunning = opIsRunning,
        .stop = opStop,
    };

    fn from(ctx: *anyopaque) *CodexHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn opSpawn(ctx: *anyopaque, config: api.SpawnConfig) api.Error!void {
        return from(ctx).spawn(config);
    }

    /// Opens a session. No process starts: Codex runs one per turn. A synthetic
    /// `init` is queued so the editor reaches `ready` without spending a turn.
    pub fn spawn(self: *CodexHost, config: api.SpawnConfig) api.Error!void {
        if (config.provider != .codex) return error.SpawnFailed;
        if (self.session_open) self.stop();

        const executable = try self.allocator.dupe(u8, config.executable);
        errdefer self.allocator.free(executable);
        const cwd = try self.allocator.dupe(u8, config.cwd);
        errdefer self.allocator.free(cwd);
        const mcp_url = try self.allocator.dupe(u8, config.mcp_url);
        errdefer self.allocator.free(mcp_url);
        const model = if (config.model) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (model) |value| self.allocator.free(value);
        const effort = if (config.effort) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (effort) |value| self.allocator.free(value);
        const system_prompt_file = if (config.system_prompt_file) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (system_prompt_file) |value| self.allocator.free(value);

        if (self.config) |old| old.deinit(self.allocator);
        self.config = .{
            .executable = executable,
            .cwd = cwd,
            .mcp_url = mcp_url,
            .model = model,
            .effort = effort,
            .system_prompt_file = system_prompt_file,
            .permission_mode = config.permission_mode,
            .project_settings = config.project_settings,
            .auto_compact_tokens = self.compactLimit(config.project_settings),
        };

        if (config.resume_session_id) |thread_id| {
            try self.setSessionId(thread_id);
        } else if (self.session_id) |old| {
            self.allocator.free(old);
            self.session_id = null;
        }
        self.writeMcpConfigCopy(config) catch |err| {
            log.debug("{s} not written: {s}", .{ mcp_config_file, @errorName(err) });
        };

        // The approval hook's trust, looked up while the person types.
        self.finishTrustLookup();
        self.clearTrust();
        self.approvals_wanted = config.approvals_via_mcp;
        self.hook_reported = false;
        if (config.approvals_via_mcp) self.startTrustLookup(config.executable, config.cwd);

        self.session_open = true;
        self.turn_interrupted = false;
        self.exit_queued = false;
        try self.pushInit(config);
        log.info("codex session open ({s}); one process per turn", .{self.session_id orelse "new thread"});
    }

    /// The limit this session's turns pass (`compactLimitFor` over the
    /// person's own `config.toml`, read once per session).
    fn compactLimit(self: *CodexHost, project_settings: bool) ?u32 {
        const asked = self.options.auto_compact_tokens orelse return null;
        if (!project_settings) return asked;
        const user_config = self.readUserConfig();
        defer if (user_config) |text| self.allocator.free(text);
        const limit = compactLimitFor(asked, project_settings, user_config);
        if (limit == null) log.info("the person's config.toml sets {s}; the editor passes none", .{auto_compact_key});
        return limit;
    }

    /// The text of the person's `config.toml`, or null (none, an unreadable
    /// one, or a test build without `Options.user_config_path`).
    fn readUserConfig(self: *CodexHost) ?[]u8 {
        const found = if (self.options.user_config_path) |given|
            self.allocator.dupe(u8, given) catch return null
        else if (builtin.is_test)
            return null
        else blk: {
            var environ = (claude.processEnvironMap(self.allocator) catch return null) orelse return null;
            defer environ.deinit();
            break :blk (userConfigPath(self.allocator, &environ) catch return null) orelse return null;
        };
        defer self.allocator.free(found);
        return std.Io.Dir.cwd().readFileAlloc(self.io, found, self.allocator, .limited(max_user_config_bytes)) catch null;
    }

    /// Queues the synthetic `init` as a stdout line the parser understands.
    /// `mcp_connected` reflects that the server was configured, not that the CLI
    /// reached it (`reports_mcp_status = false`).
    fn pushInit(self: *CodexHost, config: api.SpawnConfig) api.Error!void {
        const line = std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "zigame.session_open",
            .thread_id = self.session_id orelse "",
            .model = config.model orelse "codex",
            .mcp_configured = config.mcp_url.len > 0,
        }, .{}) catch return error.OutOfMemory;
        errdefer self.allocator.free(line);
        try self.push(.{ .stdout_line = line });
    }

    fn writeMcpConfigCopy(self: *CodexHost, config: api.SpawnConfig) !void {
        const toml = try mcpConfigToml(self.allocator, config.mcp_url);
        defer self.allocator.free(toml);
        const path = try std.fs.path.join(self.allocator, &.{ config.cwd, mcp_config_file });
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        }
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = toml });
    }

    fn opSend(ctx: *anyopaque, turn: api.Turn) api.Error!void {
        return from(ctx).send(turn);
    }

    /// Runs one turn: spawn `codex exec`, write the prompt, close stdin.
    pub fn send(self: *CodexHost, turn: api.Turn) api.Error!void {
        // No plan step to show the person (`capabilities.plan_turns`).
        if (turn.plan) return error.PlanUnsupported;
        if (!self.session_open) return error.NotRunning;
        // A turn is already running; the chat pane must wait for its `result`.
        if (self.child != null) return error.WriteFailed;
        const config = self.config orelse return error.NotRunning;

        const spawn_config: api.SpawnConfig = .{
            .provider = .codex,
            .executable = config.executable,
            .cwd = config.cwd,
            .mcp_url = config.mcp_url,
            .permission_mode = config.permission_mode,
            .model = config.model,
            .system_prompt_file = config.system_prompt_file,
            .approvals_via_mcp = self.approvals_wanted,
            .effort = config.effort,
            .project_settings = config.project_settings,
        };
        // The hook's trust is known by now (the lookup is bounded).
        self.finishTrustLookup();
        try self.reportHookOnce();
        const hook_trust_arg = self.hookArgFor(turn);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const extra_args = try turnExtraArgs(arena_state.allocator(), self.options.extra_args, self.options.lane_token);
        const argv = try buildTurnArgv(arena_state.allocator(), spawn_config, turnSandbox(self.options.sandbox, turn), self.session_id, extra_args, hook_trust_arg, config.auto_compact_tokens);

        // The instructions go in only when there is no thread to resume; a
        // resumed thread already has them in its history.
        const prompt = try self.buildPrompt(self.allocator, turn, self.session_id == null);
        defer self.allocator.free(prompt);

        // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
        // working directory first unless told not to (util/program_path.zig).
        var child_environ = try turnEnviron(self.allocator, self.options.lane_token);
        defer if (child_environ) |*map| map.deinit();
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = if (child_environ) |*map| map else null,
            .cwd = .{ .path = config.cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.InvalidExe, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir => {
                log.warn("cannot start {s}: {s}", .{ config.executable, @errorName(err) });
                return error.NotInstalled;
            },
            else => {
                log.warn("spawn of {s} failed: {s}", .{ config.executable, @errorName(err) });
                return error.SpawnFailed;
            },
        };

        self.mutex.lockUncancelable(self.io);
        self.stdout_eof = false;
        self.stderr_eof = false;
        self.turn_interrupted = false;
        self.mutex.unlock(self.io);
        self.dropHeldResult();
        self.turn_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.text_progress.clear();

        self.stdout_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stdout.?, StreamKind.stdout }) catch {
            child.kill(self.io);
            return error.SpawnFailed;
        };
        self.stderr_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stderr.?, StreamKind.stderr }) catch {
            child.kill(self.io);
            self.mutex.lockUncancelable(self.io);
            self.stdout_eof = true;
            self.mutex.unlock(self.io);
            self.stdout_thread.?.join();
            self.stdout_thread = null;
            return error.SpawnFailed;
        };
        self.child = child;

        // The prompt is the child's whole stdin; closing it is what starts the turn.
        if (self.child.?.stdin) |stdin| {
            stdin.writeStreamingAll(self.io, prompt) catch |err| {
                log.warn("write to codex stdin failed: {s}", .{@errorName(err)});
                self.closeStdin();
                return error.WriteFailed;
            };
        }
        self.closeStdin();
    }

    fn opInterrupt(ctx: *anyopaque) api.Error!void {
        return from(ctx).interrupt();
    }

    /// `codex exec` has no in-band interrupt, so the turn's process is killed.
    /// The session survives; the next `send` starts a new process.
    pub fn interrupt(self: *CodexHost) api.Error!void {
        if (self.child == null) return error.NotRunning;
        self.turn_interrupted = true;
        const note = try self.allocator.dupe(u8, "interrupt: the Codex CLI has no in-band interrupt; the turn's process was killed");
        errdefer self.allocator.free(note);
        try self.push(.{ .stderr_line = note });
        self.endTurn(true);
        return;
    }

    fn opAnswerPermission(ctx: *anyopaque, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        return from(ctx).answerPermission(request_id, decision);
    }

    /// The person answered the card for a hook request: stores the decision
    /// the waiting bridge hands back (`{"behavior":"allow"}` — Codex refuses
    /// an edited input, so `updated_input_json` is not passed on — or a deny
    /// with the person's words). "Always allow" is the same allow here: the
    /// editor's session remembers it in the per-user store, and nothing
    /// is written to `~/.codex`.
    pub fn answerPermission(self: *CodexHost, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        const originals = self.pending.original(self.allocator, request_id) catch |err| switch (err) {
            error.UnknownRequest => return error.UnknownRequest,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.allocator.free(originals.tool_name);
        defer self.allocator.free(originals.input_json);
        const reply = switch (decision) {
            .allow => try self.allocator.dupe(u8, allow_reply),
            .deny => |deny| std.json.Stringify.valueAlloc(self.allocator, .{ .behavior = "deny", .message = deny.message }, .{}) catch return error.OutOfMemory,
        };
        defer self.allocator.free(reply);
        self.pending.answer(request_id, reply) catch |err| switch (err) {
            error.UnknownRequest => return error.UnknownRequest,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// The person answered the question card: the waiting `ask_person` call
    /// gets `{"behavior":"allow","updatedInput":<answers_json>}` — the shape
    /// Claude Code's host hands back for its own `AskUserQuestion`, so the
    /// tool reads one answer whichever CLI asked (`ask_ops.readReply`).
    fn opAnswerQuestion(ctx: *anyopaque, request_id: []const u8, answers_json: []const u8) api.Error!void {
        const self = from(ctx);
        const reply = try std.fmt.allocPrint(self.allocator, "{{\"behavior\":\"allow\",\"updatedInput\":{s}}}", .{answers_json});
        defer self.allocator.free(reply);
        self.pending.answer(request_id, reply) catch |err| switch (err) {
            error.UnknownRequest => return error.UnknownRequest,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn opPoll(ctx: *anyopaque, allocator: Allocator) api.Error![]api.Event {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        var batch = self.incoming;
        self.incoming = .empty;
        const both_eof = self.stdout_eof and self.stderr_eof;
        self.mutex.unlock(self.io);
        defer batch.deinit(self.allocator);

        var events: std.ArrayList(api.Event) = .empty;
        errdefer {
            for (events.items) |event| freeEvent(allocator, event);
            events.deinit(allocator);
        }
        for (batch.items, 0..) |item, index| {
            self.convert(allocator, item, &events) catch |err| {
                // Put the unconverted rest back so nothing is lost.
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.incoming.insertSlice(self.allocator, 0, batch.items[index..]) catch {
                    for (batch.items[index..]) |rest| self.freeIncoming(rest);
                };
                batch.items.len = 0;
                return err;
            };
        }
        // A finished turn is reaped here, not as a session exit: the session
        // stays open for the next `send`.
        const turn: TurnState = if (self.child == null) .none else if (both_eof) .{ .exited = self.reapTurn() } else .running;
        try self.settleTurnEnd(allocator, &events, turn);
        return events.toOwnedSlice(allocator);
    }

    /// Where the running turn's process is, as `settleTurnEnd` takes it.
    pub const TurnState = union(enum) {
        /// No process: none started, or `interrupt` killed it.
        none,
        /// Still running, its pipes open.
        running,
        /// Exited with this code and reaped in this poll.
        exited: i32,
    };

    /// **A turn's `result` goes out once, when its process is gone.** While
    /// the process runs, the `result` this poll converted is held; it goes
    /// out when the process exits or is killed (Stop in its last second).
    /// A process that exits with no `result` gets one made up
    /// (`appendTurnEnd`). Public so a test can end a turn with no process
    /// behind it.
    pub fn settleTurnEnd(self: *CodexHost, allocator: Allocator, events: *std.ArrayList(api.Event), turn: TurnState) api.Error!void {
        if (turn == .running) {
            for (events.items, 0..) |event, index| {
                if (event != .result) continue;
                const held = try dupeResult(self.allocator, event);
                self.dropHeldResult();
                self.held_result = held;
                freeEvent(allocator, events.orderedRemove(index));
                break;
            }
            return;
        }
        if (self.held_result) |held| {
            try events.append(allocator, try dupeResult(allocator, held));
            self.dropHeldResult();
            self.turn_interrupted = false;
            return;
        }
        if (turn == .exited) try self.appendTurnEnd(allocator, events, turn.exited);
    }

    fn dropHeldResult(self: *CodexHost) void {
        if (self.held_result) |held| freeEvent(self.allocator, held);
        self.held_result = null;
    }

    /// A turn's process ended without a `turn.completed` / `turn.failed` line
    /// (killed by `interrupt`, or it died): synthesise the closing `result` so
    /// the chat pane never waits forever.
    fn appendTurnEnd(self: *CodexHost, allocator: Allocator, events: *std.ArrayList(api.Event), code: i32) api.Error!void {
        var saw_result = false;
        for (events.items) |event| {
            if (event == .result) saw_result = true;
        }
        const interrupted = self.turn_interrupted;
        self.turn_interrupted = false;
        if (saw_result) return;
        const text = try allocator.dupe(u8, if (interrupted)
            interrupted_text
        else if (code == 0)
            ""
        else
            "the Codex CLI exited without finishing the turn");
        errdefer allocator.free(text);
        const session_id = try allocator.dupe(u8, self.session_id orelse "");
        errdefer allocator.free(session_id);
        try events.append(allocator, .{ .result = .{
            .ok = code == 0 and !interrupted,
            .text = text,
            .num_turns = 1,
            .cost_usd = 0,
            .duration_ms = self.turnDurationMs(),
            .session_id = session_id,
        } });
    }

    fn turnDurationMs(self: *const CodexHost) u64 {
        if (self.turn_started_ms == 0) return 0;
        const elapsed = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.turn_started_ms;
        return if (elapsed > 0) @intCast(elapsed) else 0;
    }

    /// One queued item → events with the caller's allocator; frees the item.
    fn convert(self: *CodexHost, allocator: Allocator, item: Incoming, events: *std.ArrayList(api.Event)) api.Error!void {
        defer self.freeIncoming(item);
        switch (item) {
            .stdout_line => |line| {
                const before = events.items.len;
                parseLine(allocator, line, &self.text_progress, self.allocator, self.turnDurationMs(), self.session_id orelse "", events) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidJson => {
                        // Non-JSON stdout (a warning printed by the CLI) goes to
                        // the log drawer.
                        const copy = try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
                        errdefer allocator.free(copy);
                        try events.append(allocator, .{ .stderr_line = copy });
                        return;
                    },
                };
                for (events.items[before..]) |event| {
                    if (event == .init and event.init.session_id.len > 0) try self.setSessionId(event.init.session_id);
                }
            },
            .stderr_line => |line| {
                const copy = try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
                errdefer allocator.free(copy);
                try events.append(allocator, .{ .stderr_line = copy });
            },
            .permission_request => |request| {
                const id = try allocator.dupe(u8, request.id);
                errdefer allocator.free(id);
                const tool_name = try allocator.dupe(u8, request.tool_name);
                errdefer allocator.free(tool_name);
                const input_json = try allocator.dupe(u8, request.input_json);
                errdefer allocator.free(input_json);
                // The hook carries no suggested rules.
                const suggestions_json = try allocator.dupe(u8, "[]");
                errdefer allocator.free(suggestions_json);
                try events.append(allocator, .{ .permission_request = .{
                    .id = id,
                    .tool_name = tool_name,
                    .input_json = input_json,
                    .suggestions_json = suggestions_json,
                } });
            },
            .question => |question| {
                const id = try allocator.dupe(u8, question.id);
                errdefer allocator.free(id);
                const questions_json = try allocator.dupe(u8, question.questions_json);
                errdefer allocator.free(questions_json);
                try events.append(allocator, .{ .question = .{ .id = id, .questions_json = questions_json } });
            },
            .exited => |code| try events.append(allocator, .{ .exited = .{ .code = code } }),
        }
    }

    /// **Replays one captured stdout line as if the running turn had printed
    /// it** — the seam the editor's pane tests use to put a real `codex exec
    /// --json` capture through this host's parser and into the chat, with no
    /// process at all (a Codex session starts none until `send`). The line is
    /// copied.
    pub fn injectStdoutLine(self: *CodexHost, line: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(copy);
        try self.push(.{ .stdout_line = copy });
    }

    fn setSessionId(self: *CodexHost, session_id: []const u8) Allocator.Error!void {
        if (self.session_id) |current| {
            if (std.mem.eql(u8, current, session_id)) return;
            self.allocator.free(current);
            self.session_id = null;
        }
        self.session_id = try self.allocator.dupe(u8, session_id);
    }

    fn opFreeEvents(ctx: *anyopaque, allocator: Allocator, events: []api.Event) void {
        _ = ctx;
        freeEvents(allocator, events);
    }

    fn opIsRunning(ctx: *anyopaque) bool {
        // The session, not the turn: between turns there is no process at all.
        return from(ctx).session_open;
    }

    fn opStop(ctx: *anyopaque) void {
        from(ctx).stop();
    }

    /// Ends the session: kills any running turn and queues `exited`.
    pub fn stop(self: *CodexHost) void {
        if (!self.session_open) return;
        if (self.child != null) self.endTurn(false);
        self.session_open = false;
        self.exit_queued = true;
        self.pending.cancelAll();
        self.push(.{ .exited = 0 }) catch {};
    }

    /// Ends the running turn.
    ///
    /// `force` kills the process at once (`interrupt`). Otherwise the grace
    /// period lets a turn that has already printed its last line exit by itself,
    /// which is the normal `stop` path — a turn is usually over before `stop`
    /// is called, and killing it then is both rude and wrong.
    ///
    /// ⚠ `std.process.Child.kill` **terminates AND reaps**: it clears `id`, and
    /// `wait` asserts `id != null`. Calling `kill` and then `wait` is a
    /// guaranteed panic (found by the real probe, 2026-09-03), so the two paths
    /// below are exclusive and `reapTurn` guards the field as well.
    fn endTurn(self: *CodexHost, force: bool) void {
        if (self.child == null) return;
        self.closeStdin();
        if (!force) {
            const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(stop_grace_ms), .clock = .awake } }).toDeadline(self.io);
            self.mutex.lockUncancelable(self.io);
            while (!(self.stdout_eof and self.stderr_eof)) {
                self.changed.waitTimeout(self.io, &self.mutex, deadline) catch break;
            }
            self.mutex.unlock(self.io);
        }
        self.mutex.lockUncancelable(self.io);
        const finished = self.stdout_eof and self.stderr_eof;
        self.mutex.unlock(self.io);
        if (finished) {
            _ = self.reapTurn();
            return;
        }
        if (self.child) |*child| child.kill(self.io);
        self.joinReaders();
        self.closeStdin();
        self.child = null;
    }

    fn closeStdin(self: *CodexHost) void {
        const child = &(self.child orelse return);
        if (child.stdin) |stdin| {
            stdin.close(self.io);
            child.stdin = null;
        }
    }

    /// Both pipes closed: join the readers, wait for the process, return its code.
    fn reapTurn(self: *CodexHost) i32 {
        self.joinReaders();
        self.closeStdin();
        var code: i32 = -1;
        // `kill` already reaped and cleared `id`; waiting again trips an assert
        // inside std.
        if (self.child) |*child| if (child.id != null) {
            const term = child.wait(self.io) catch |err| blk: {
                log.warn("waiting for codex failed: {s}", .{@errorName(err)});
                break :blk std.process.Child.Term{ .unknown = 0 };
            };
            code = switch (term) {
                .exited => |exit| @intCast(exit),
                else => -1,
            };
            log.debug("codex turn finished ({f})", .{term});
        };
        self.child = null;
        return code;
    }

    fn joinReaders(self: *CodexHost) void {
        if (self.stdout_thread) |thread| {
            thread.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |thread| {
            thread.join();
            self.stderr_thread = null;
        }
    }

    // ─── Reader threads ─────────────────────────────────────────────────────

    const StreamKind = enum { stdout, stderr };

    fn readLines(self: *CodexHost, file: std.Io.File, kind: StreamKind) void {
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buffer);
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            const streamed = reader.interface.streamDelimiterEnding(&line.writer, '\n') catch |err| {
                if (err == error.ReadFailed) log.debug("{t} read ended: {s}", .{ kind, @errorName(reader.err orelse error.Unknown) });
                break;
            };
            const at_delimiter = reader.interface.bufferedLen() > 0;
            if (at_delimiter) reader.interface.toss(1);
            if (!at_delimiter and streamed == 0) break;
            const text = std.mem.trimEnd(u8, line.written(), "\r");
            if (kind == .stdout) {
                if (self.options.capture) |capture| {
                    capture.writeStreamingAll(self.io, text) catch {};
                    capture.writeStreamingAll(self.io, "\n") catch {};
                }
            }
            const copy = self.allocator.dupe(u8, text) catch break;
            const item: Incoming = switch (kind) {
                .stdout => .{ .stdout_line = copy },
                .stderr => .{ .stderr_line = copy },
            };
            self.push(item) catch {
                self.allocator.free(copy);
                break;
            };
        }
        self.mutex.lockUncancelable(self.io);
        switch (kind) {
            .stdout => self.stdout_eof = true,
            .stderr => self.stderr_eof = true,
        }
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn push(self: *CodexHost, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.incoming.append(self.allocator, item);
    }

    fn freeIncoming(self: *CodexHost, item: Incoming) void {
        switch (item) {
            .stdout_line => |line| self.allocator.free(line),
            .stderr_line => |line| self.allocator.free(line),
            .permission_request => |request| {
                self.allocator.free(request.id);
                self.allocator.free(request.tool_name);
                self.allocator.free(request.input_json);
            },
            .question => |question| {
                self.allocator.free(question.id);
                self.allocator.free(question.questions_json);
            },
            .exited => {},
        }
    }
};

// ─── The JSONL parser ───────────────────────────────────────────────────────

/// How much of each streaming item's text has already been emitted, so an
/// `item.updated` carrying the whole text so far becomes a `text_delta` of only
/// the new suffix. Owned by the host and cleared at the start of every turn.
pub const TextProgress = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { id: []u8, emitted: usize };

    pub fn deinit(self: *TextProgress, allocator: Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.id);
        self.entries.deinit(allocator);
        self.entries = .empty;
    }

    /// Forgets every item (the ids restart at `item_0` each turn).
    pub fn clear(self: *TextProgress) void {
        for (self.entries.items) |*entry| entry.emitted = 0;
    }

    /// The part of `text` not yet emitted for `id`, recording the new length.
    /// Returns "" when nothing was added (or when `text` shrank, which would
    /// mean the item was rewritten rather than extended).
    pub fn delta(self: *TextProgress, allocator: Allocator, id: []const u8, text: []const u8) Allocator.Error![]const u8 {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            if (text.len <= entry.emitted) return "";
            const suffix = text[entry.emitted..];
            entry.emitted = text.len;
            return suffix;
        }
        const id_copy = try allocator.dupe(u8, id);
        errdefer allocator.free(id_copy);
        try self.entries.append(allocator, .{ .id = id_copy, .emitted = text.len });
        return text;
    }

    /// How much of `id` has been emitted (0 when unseen).
    pub fn emitted(self: *const TextProgress, id: []const u8) usize {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry.emitted;
        }
        return 0;
    }
};

pub const ParseError = error{
    OutOfMemory,
    /// The line is not a JSON object.
    InvalidJson,
};

/// Releases the strings of one event produced by `parseLine`.
pub const freeEvent = @import("stream.zig").freeEvent;
/// Frees a slice of events and the slice itself.
pub const freeEvents = @import("stream.zig").freeEvents;

/// Parses one `codex exec --json` stdout line into zero or more `api.Event`s.
///
/// The mapping (verified 2026-09-03, schema names taken from the CLI binary;
/// re-captured on 0.155.0-alpha.9.2 on 2026-09-26 with a scripted model):
/// - `thread.started` → `init` (its `thread_id` is the resume id)
/// - `turn.started` → nothing
/// - `turn.completed` → `result{ok=true}` with the last agent message as text
/// - `turn.failed` → `result{ok=false}` with `error.message`
/// - `item.started` / `item.updated` / `item.completed` carry an `item` whose
///   `type` selects the mapping:
///   - `agent_message` → `text_delta` while it grows, `assistant_text` when done
///   - `mcp_tool_call` → `tool_use` on start, `tool_result` on completion: the
///     result's text blocks (0.155 prints the MCP result object), or
///     `error.message` as a failure
///   - `command_execution` → `tool_use` "shell" / `tool_result` with the
///     output; `status: "declined"` (nothing ran) is a failure that says so
///   - `error` → `stderr_line` (the CLI's own warnings; the turn goes on)
///   - `file_change` → `tool_use` "apply_patch" / `tool_result` listing the paths
///   - `web_search` → `tool_use` "web_search" / `tool_result`
///   - `reasoning` → `thinking` (a collapsed card in the chat)
///   - `todo_list` → `todo` with the whole list, on start and every update
///   - `collab_tool_call` → dropped (debug log only)
/// - the adapter's own `zigame.session_open` → the synthetic `init`
///
/// `progress` tracks partial text across lines; `owner` is the allocator that
/// owns `progress`'s ids (the host's), while every event string is allocated
/// with `allocator`. `duration_ms` is measured by the host (Codex reports none)
/// and `session_id` is the thread id the host knows: `turn.completed` does not
/// repeat it, so without this the closing `result` would carry an empty id.
pub fn parseLine(
    allocator: Allocator,
    line: []const u8,
    progress: *TextProgress,
    owner: Allocator,
    duration_ms: u64,
    session_id: []const u8,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A line nested past what re-serializing a tool input survives is not
    // an event (util/json_depth.zig): std.json.Stringify panics at depth 257.
    if (json_depth.exceeds(trimmed, json_depth.max_depth)) return error.InvalidJson;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const object = switch (root) {
        .object => |value| value,
        else => return error.InvalidJson,
    };
    const kind = getString(object, "type") orelse return error.InvalidJson;

    if (std.mem.eql(u8, kind, "zigame.session_open")) {
        return appendInit(allocator, object, out);
    }
    if (std.mem.eql(u8, kind, "thread.started")) {
        return appendInit(allocator, object, out);
    }
    if (std.mem.eql(u8, kind, "turn.completed")) {
        return appendResult(allocator, object, duration_ms, session_id, true, out);
    }
    if (std.mem.eql(u8, kind, "turn.failed")) {
        return appendResult(allocator, object, duration_ms, session_id, false, out);
    }
    if (std.mem.eql(u8, kind, "turn.started")) return;
    if (std.mem.eql(u8, kind, "item.started") or
        std.mem.eql(u8, kind, "item.updated") or
        std.mem.eql(u8, kind, "item.completed"))
    {
        const item = getObject(object, "item") orelse return;
        const completed = std.mem.eql(u8, kind, "item.completed");
        return appendItem(allocator, arena, item, completed, progress, owner, out);
    }
    log.debug("ignored codex event of type {s}", .{kind});
}

/// `thread.started` (and the adapter's synthetic open) → `Event.init`.
fn appendInit(allocator: Allocator, object: std.json.ObjectMap, out: *std.ArrayList(api.Event)) ParseError!void {
    const session_id = try allocator.dupe(u8, getString(object, "thread_id") orelse "");
    errdefer allocator.free(session_id);
    const model = try allocator.dupe(u8, getString(object, "model") orelse "codex");
    errdefer allocator.free(model);
    // Codex never reports MCP health; `mcp_configured` is what the adapter knows.
    const mcp_connected = if (object.get("mcp_configured")) |value| value == .bool and value.bool else true;
    try out.append(allocator, .{ .init = .{
        .session_id = session_id,
        .model = model,
        .mcp_connected = mcp_connected,
        .tool_count = 0,
    } });
}

/// A `result` event copied with `allocator` (its text and session id).
fn dupeResult(allocator: Allocator, event: api.Event) Allocator.Error!api.Event {
    var copy = event;
    copy.result.text = try allocator.dupe(u8, event.result.text);
    errdefer allocator.free(copy.result.text);
    copy.result.session_id = try allocator.dupe(u8, event.result.session_id);
    return copy;
}

/// `turn.completed` / `turn.failed` → `Event.result`. Codex reports no cost and
/// no turn count, so those are 0 / 1 and `Capabilities.reports_cost` is false;
/// it does report the turn's tokens (`usage`, captured), which become
/// `result.usage`.
fn appendResult(
    allocator: Allocator,
    object: std.json.ObjectMap,
    duration_ms: u64,
    session_id: []const u8,
    ok: bool,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    var text: []const u8 = "";
    if (!ok) {
        if (getObject(object, "error")) |failure| {
            text = getString(failure, "message") orelse "the Codex turn failed";
        } else {
            text = "the Codex turn failed";
        }
    }
    const text_copy = try allocator.dupe(u8, text);
    errdefer allocator.free(text_copy);
    const id_copy = try allocator.dupe(u8, getString(object, "thread_id") orelse session_id);
    errdefer allocator.free(id_copy);
    try out.append(allocator, .{ .result = .{
        .ok = ok,
        .text = text_copy,
        .num_turns = 1,
        .cost_usd = 0,
        .duration_ms = duration_ms,
        .session_id = id_copy,
        .usage = if (getObject(object, "usage")) |usage| turn_usage.readUsage(usage, turn_usage.codex_fields) else null,
    } });
}

fn appendItem(
    allocator: Allocator,
    arena: Allocator,
    item: std.json.ObjectMap,
    completed: bool,
    progress: *TextProgress,
    owner: Allocator,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const item_type = getString(item, "type") orelse return;
    const id = getString(item, "id") orelse "";

    if (std.mem.eql(u8, item_type, "agent_message")) {
        const text = getString(item, "text") orelse return;
        if (completed) {
            // Emit only the tail nobody saw, then the whole message: the chat
            // pane replaces the streamed text with `assistant_text`.
            _ = try progress.delta(owner, id, text);
            const copy = try allocator.dupe(u8, text);
            errdefer allocator.free(copy);
            try out.append(allocator, .{ .assistant_text = copy });
            return;
        }
        const suffix = try progress.delta(owner, id, text);
        if (suffix.len == 0) return;
        const copy = try allocator.dupe(u8, suffix);
        errdefer allocator.free(copy);
        try out.append(allocator, .{ .text_delta = copy });
        return;
    }

    if (std.mem.eql(u8, item_type, "mcp_tool_call")) {
        const server = getString(item, "server") orelse "";
        const tool = getString(item, "tool") orelse "";
        const name = try std.fmt.allocPrint(arena, "{s}__{s}", .{ server, tool });
        if (!completed) return appendToolUse(allocator, arena, out, id, name, item, "arguments");
        // A failed call carries `error.message` and a null `result`
        // (captured on 0.155: "MCP tool call requires approval, but approval
        // policy is never").
        if (getObject(item, "error")) |failure| {
            return appendToolResultRaw(allocator, out, id, getString(failure, "message") orelse "the MCP tool call failed", true);
        }
        return appendToolResultRaw(allocator, out, id, try mcpResultText(arena, item.get("result")), statusFailed(item));
    }

    if (std.mem.eql(u8, item_type, "command_execution")) {
        if (!completed) {
            const input = try std.json.Stringify.valueAlloc(arena, .{ .command = getString(item, "command") orelse "" }, .{});
            return appendToolUseRaw(allocator, out, id, "shell", input);
        }
        const output = getString(item, "aggregated_output") orelse "";
        // `declined` (0.155): an approval said no, so nothing ran and
        // `exit_code` is null — a failure the card must name, not a silent
        // success with no output.
        if (statusIs(item, "declined")) {
            const text = if (output.len > 0)
                try std.fmt.allocPrint(arena, "declined: the command did not run\n{s}", .{output})
            else
                "declined: the command did not run";
            return appendToolResultRaw(allocator, out, id, text, true);
        }
        const failed = if (item.get("exit_code")) |code| code == .integer and code.integer != 0 else false;
        return appendToolResultRaw(allocator, out, id, output, failed or statusFailed(item));
    }

    if (std.mem.eql(u8, item_type, "reasoning")) {
        // 0.155 prints a reasoning summary once, as `item.completed`; any
        // started/updated line carries the text so far and replaces it.
        const text = getString(item, "text") orelse return;
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        const id_copy = try allocator.dupe(u8, id);
        errdefer allocator.free(id_copy);
        const text_copy = try allocator.dupe(u8, text);
        errdefer allocator.free(text_copy);
        try out.append(allocator, .{ .thinking = .{ .id = id_copy, .text = text_copy } });
        return;
    }

    if (std.mem.eql(u8, item_type, "todo_list")) {
        // Started on the first `update_plan`, updated on every later one,
        // completed when the turn ends — each line the whole list.
        return appendTodo(allocator, out, id, item.get("items"));
    }

    if (std.mem.eql(u8, item_type, "error")) {
        // The CLI's own warnings (an unknown model's metadata, a dangerous
        // flag), printed as items in the middle of a turn that goes on: the
        // log drawer's, never a failed turn.
        const message = getString(item, "message") orelse return;
        const copy = try allocator.dupe(u8, message);
        errdefer allocator.free(copy);
        try out.append(allocator, .{ .stderr_line = copy });
        return;
    }

    if (std.mem.eql(u8, item_type, "file_change")) {
        if (!completed) return appendToolUse(allocator, arena, out, id, "apply_patch", item, "changes");
        const summary = try changeSummary(arena, item);
        return appendToolResultRaw(allocator, out, id, summary, statusFailed(item));
    }

    if (std.mem.eql(u8, item_type, "web_search")) {
        if (!completed) {
            const input = try std.json.Stringify.valueAlloc(arena, .{ .query = getString(item, "query") orelse "" }, .{});
            return appendToolUseRaw(allocator, out, id, "web_search", input);
        }
        return appendToolResultRaw(allocator, out, id, getString(item, "query") orelse "", false);
    }

    // `collab_tool_call` has no chat card yet.
    log.debug("ignored codex item of type {s}", .{item_type});
}

/// A `todo_list` item's `items` (`[{"text":…,"completed":bool}]`) → one
/// `Event.todo` carrying the whole list. Entries that are not objects with a
/// text are skipped rather than failing the line.
fn appendTodo(allocator: Allocator, out: *std.ArrayList(api.Event), id: []const u8, items_value: ?std.json.Value) ParseError!void {
    var items: std.ArrayList(api.TodoItem) = .empty;
    errdefer {
        for (items.items) |entry| allocator.free(entry.text);
        items.deinit(allocator);
    }
    if (items_value) |value| if (value == .array) {
        for (value.array.items) |entry| {
            if (entry != .object) continue;
            const text = getString(entry.object, "text") orelse continue;
            const done = if (entry.object.get("completed")) |completed| completed == .bool and completed.bool else false;
            const text_copy = try allocator.dupe(u8, text);
            errdefer allocator.free(text_copy);
            try items.append(allocator, .{ .text = text_copy, .done = done });
        }
    };
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const owned = try items.toOwnedSlice(allocator);
    errdefer {
        for (owned) |entry| allocator.free(entry.text);
        allocator.free(owned);
    }
    try out.append(allocator, .{ .todo = .{ .id = id_copy, .items = owned } });
}

fn statusFailed(item: std.json.ObjectMap) bool {
    return statusIs(item, "failed");
}

fn statusIs(item: std.json.ObjectMap, wanted: []const u8) bool {
    const status = getString(item, "status") orelse return false;
    return std.mem.eql(u8, status, wanted);
}

/// An `mcp_tool_call`'s `result` as the text a tool card shows. 0.146 printed
/// a string; 0.155 prints the MCP result itself, `{"content":[{"type":"text",
/// "text":…}],"structured_content":…}`, whose text blocks are joined with
/// newlines (other blocks become `[<type>]`, as in the Claude parser) — the
/// wrapper is not the tool's answer, and the pane parses the answer's JSON.
fn mcpResultText(arena: Allocator, result: ?std.json.Value) ParseError![]const u8 {
    const value = result orelse return "";
    switch (value) {
        .null => return "",
        .string => |text| return text,
        .object => |object| {
            const content = object.get("content") orelse return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory;
            if (content != .array) return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory;
            var out: std.Io.Writer.Allocating = .init(arena);
            for (content.array.items, 0..) |block, index| {
                if (index > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
                const kind = if (block == .object) getString(block.object, "type") orelse "?" else "?";
                const text = if (block == .object and std.mem.eql(u8, kind, "text")) getString(block.object, "text") else null;
                if (text) |shown| {
                    out.writer.writeAll(shown) catch return error.OutOfMemory;
                } else {
                    out.writer.print("[{s}]", .{kind}) catch return error.OutOfMemory;
                }
            }
            return out.written();
        },
        else => return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory,
    }
}

/// "add a.zig, update b.zig" for a `file_change` item.
fn changeSummary(arena: Allocator, item: std.json.ObjectMap) ParseError![]const u8 {
    const changes = item.get("changes") orelse return "";
    if (changes != .array) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    var first = true;
    for (changes.array.items) |value| {
        if (value != .object) continue;
        const change = value.object;
        if (!first) out.writer.writeAll(", ") catch return error.OutOfMemory;
        first = false;
        out.writer.print("{s} {s}", .{
            getString(change, "kind") orelse "change",
            getString(change, "path") orelse "?",
        }) catch return error.OutOfMemory;
    }
    return out.written();
}

fn appendToolUse(
    allocator: Allocator,
    arena: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    name: []const u8,
    item: std.json.ObjectMap,
    input_key: []const u8,
) ParseError!void {
    const input_json = if (item.get(input_key)) |value|
        std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory
    else
        "{}";
    return appendToolUseRaw(allocator, out, id, name, input_json);
}

fn appendToolUseRaw(
    allocator: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    name: []const u8,
    input_json: []const u8,
) ParseError!void {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const input_copy = try allocator.dupe(u8, input_json);
    errdefer allocator.free(input_copy);
    try out.append(allocator, .{ .tool_use = .{ .id = id_copy, .name = name_copy, .input_json = input_copy } });
}

fn appendToolResultRaw(
    allocator: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    content: []const u8,
    is_error: bool,
) ParseError!void {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const content_copy = try allocator.dupe(u8, content);
    errdefer allocator.free(content_copy);
    try out.append(allocator, .{ .tool_result = .{ .tool_use_id = id_copy, .content = content_copy, .is_error = is_error } });
}

fn getObject(object: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |inner| inner,
        else => null,
    };
}

fn getString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

test {
    _ = @import("codex_tests.zig");
}
