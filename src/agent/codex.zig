//! The OpenAI Codex CLI adapter of the agent-host contract (`api.AgentHost`,
//! the observed shapes). Verified
//! against `codex-cli 0.146.0-alpha.9.2` on Windows 11, 2026-09-03.
//!
//! **Codex is one process per turn.** This host keeps no child between turns:
//!
//! - `spawn` starts nothing. It records the configuration, writes the
//!   per-project MCP config copy, and queues a synthetic `init` so the editor
//!   can show a ready session before the first message costs anything.
//! - `send` spawns **`codex app-server`** (`Transport.app_server`, the
//!   default) and speaks its JSON-RPC on stdio: `initialize`, `thread/start`
//!   (or `thread/resume` once a thread id is known), then `turn/start` with
//!   the prompt when the thread's answer comes; when the main thread's
//!   `turn/completed` arrives, stdin is closed and the server exits (or is
//!   killed `stop_grace_ms` later). The thread becomes the session's (`init`,
//!   resumed next turn) only once Codex takes the turn: one opened for a turn
//!   that never began has no instructions in it. An app-server that does not
//!   answer its opening in `answer_timeout_ms` ends the turn as failed, and a
//!   turn it refuses at several requests still ends once. The app-server sends the reply and the
//!   reasoning summary in pieces as the model writes them (`text_delta`);
//!   `codex exec --json` sends each only whole, so a long reply looked hung
//!   until it all appeared (checked with 0.166 and 0.178, 2026-12-16).
//!   A folder not trusted (`SpawnConfig.project_settings = false`) runs
//!   **`codex exec --json … -`** (or `… resume <thread-id> -`), the one that
//!   can leave the person's config and rules out: the prompt goes to stdin,
//!   which is closed. Either way two reader threads stream the child's output
//!   as in `claude.zig`; when both pipes reach EOF the turn is reaped and its
//!   `result` emitted. A turn's end that comes before the exit (Codex 0.178
//!   runs about a second longer) is held until then, so the turn ends once and
//!   the next `send` can start one.
//! - **Every item that does work is a step** (a command, a file change, an
//!   MCP call, a web search, a code-mode script and each tool it calls, a
//!   kind this parser has not met), and **each sub-agent is a card** as a
//!   Claude Code subagent is (`appendCollab`: its task, its steps, its words,
//!   its end; a wait or a follow-up goes on the agent it names). A sub-agent
//!   lives in the turn's process: one still working when the turn ends is
//!   told as stopped.
//! - `interrupt` kills the turn's process — `codex exec` has no in-band
//!   interrupt, and a kill also ends the app-server's sub-agents and needs no
//!   answer from it — and reports it as an interrupted `result`. The session
//!   lives on.
//! - `stop` kills any running turn and emits `exited`.
//! - **A kill ends the turn's whole process tree and never holds the frame**
//!   (`ProcessTree`, `CodexHost.endTurn`): npm's `codex.cmd` is cmd.exe
//!   running node running codex.exe, and a kill of cmd.exe alone left the
//!   other two running. On POSIX a process left holding the pipes held the
//!   editor too: closing a pipe does not end a read there, so the reader
//!   threads, and the frame joining them, waited for it. The turn leads
//!   a process group of its own (POSIX) or runs in a job object (Windows).
//!   Pipes still open `kill_drain_ms` after the kill (a process that left the
//!   tree holds them), the turn is left to a thread of its own, which closes
//!   them once its readers end; the host takes the next turn at once.
//! - **Nothing written to a turn waits for Codex to read it** (the prompt,
//!   the opening, `turn/start`, the answers to its requests): a thread of
//!   the turn's own writes its stdin (`stdin_writer.zig`). A pipe holds 4
//!   KiB on Windows, and a long prompt to npm's `codex.cmd` starting cold
//!   held the editor until Codex read it.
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
const StdinWriter = @import("stdin_writer.zig").StdinWriter;

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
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

/// How long a turn's process may run on once its input is closed
/// (`Options.stop_grace_ms`).
pub const stop_grace_ms: i64 = 5000;
/// How long the app-server may take to answer its opening
/// (`Options.answer_timeout_ms`): `thread/resume` reads the thread's history.
pub const answer_timeout_ms: i64 = 60_000;
/// How long a killed turn's pipes may stay open before the host gives up
/// on them (`CodexHost.orphanTurn`): the most a Stop holds the frame.
pub const kill_drain_ms: i64 = 300;
/// `result.text` of a turn the user interrupted.
pub const interrupted_text = "interrupted";

pub const capabilities: api.Capabilities = .{
    // `thread/resume` (exec: `codex exec resume <thread-id>`) — verified: the
    // thread id is preserved and the previous turn's context carries into the
    // next one.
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
    // The app-server sends the reply in pieces (`item/agentMessage/delta`).
    // `codex exec` (a folder not trusted) sends it only whole.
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
    /// How a turn talks to Codex (`Transport`). A folder the person has not
    /// trusted runs `exec` whatever this says (`turnTransport`).
    transport: Transport = .app_server,
    /// How long a turn's process may run on once its input is closed (the
    /// app-server once its turn is over; any turn at `stop`) before it is
    /// killed with everything it started.
    stop_grace_ms: i64 = stop_grace_ms,
    /// How long the app-server may take to answer `initialize` and the
    /// thread's request before the turn ends as failed.
    answer_timeout_ms: i64 = answer_timeout_ms,
    /// A kill ends the turn with everything it started (its process group;
    /// on Windows its job object). False ends only the process the host
    /// started: a test's stand-in for a process that left the tree.
    kill_whole_tree: bool = true,
};

/// **How a turn talks to Codex.** Both run one process per turn, under the
/// same hook, MCP server and overrides, and resume the same thread.
pub const Transport = enum {
    /// `codex app-server`: JSON-RPC on stdio (`appServerOpening`). The reply
    /// and the reasoning summary stream in as the model writes them, and a
    /// sub-agent's own steps and words reach its card. 0.166 and 0.178 measured.
    app_server,
    /// `codex exec --json`: whole messages only (0.178 prints a reply once it
    /// is finished), and of a sub-agent only what the main agent's calls say.
    /// The only one that can leave the person's config and rules out
    /// (`--ignore-user-config`), so an untrusted folder's turns run it.
    exec,

    /// The spelling `--transport` takes.
    pub fn flagValue(self: Transport) []const u8 {
        return switch (self) {
            .app_server => "app-server",
            .exec => "exec",
        };
    }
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
    /// The running turn's stdin, written by a thread of its own: a prompt
    /// past the pipe's buffer never holds the frame (`stdin_writer.zig`).
    stdin_writer: ?*StdinWriter = null,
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
    /// The running turn's transport (`turnTransport`).
    turn_transport: Transport = .exec,
    /// **An app-server turn's prompt**, sent as `turn/start` once its thread
    /// is open (`serviceAppServer`); owned with `allocator`.
    pending_prompt: ?[]u8 = null,
    /// When an app-server turn's stdin was closed after its end, plus
    /// `Options.stop_grace_ms`: a process still running then is killed, so
    /// the held `result` goes out (`lingering`). 0 when not set.
    linger_deadline_ms: i64 = 0,
    /// When the lingering app-server was killed, plus `kill_drain_ms`: its
    /// pipes still open then, the host gives up on it (`orphanTurn`). 0
    /// when not killed.
    kill_deadline_ms: i64 = 0,
    /// The running turn's whole process tree (`ProcessTree`).
    tree: ProcessTree = .{},
    /// Counts the turns the host gave up on (`orphanTurn`): a reader thread
    /// queues a line only while this is still the count it started with
    /// (under `mutex`).
    reader_generation: u32 = 0,
    /// The host's hold on itself (until `destroy`) and one for each turn
    /// given up on whose thread (`Orphan.reap`) still runs: their readers use
    /// the host's mutex and `Io`. The last to let go frees it (`letGo`), so
    /// `destroy` never waits for a process.
    holds: std.atomic.Value(u32) = .init(1),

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

    /// Stops the session if running and frees everything. A turn it gave up
    /// on (`orphanTurn`) that still runs keeps the host's own struct until
    /// it ends (`holds`); nothing else of it.
    pub fn destroy(self: *CodexHost) void {
        self.stop();
        self.finishTrustLookup();
        self.clearTrust();
        self.pending.deinit();
        for (self.incoming.items) |item| self.freeIncoming(item);
        self.incoming.deinit(self.allocator);
        self.text_progress.deinit(self.allocator);
        self.dropHeldResult();
        self.dropPendingPrompt();
        if (self.session_id) |session_id| self.allocator.free(session_id);
        if (self.config) |config| config.deinit(self.allocator);
        self.letGo();
    }

    /// Lets go of one of the host's `holds`; the last frees it.
    fn letGo(self: *CodexHost) void {
        if (self.holds.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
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

    /// **The transport one turn runs** (`Options.transport`): an untrusted
    /// folder's runs `exec`, the only one that leaves the person's config and
    /// rules out (`--ignore-user-config`; the app-server has no such flag).
    pub fn turnTransport(preferred: Transport, config: api.SpawnConfig) Transport {
        if (!config.project_settings) return .exec;
        return preferred;
    }

    /// The argv of an app-server turn, allocated from `arena`:
    ///
    /// ```
    /// codex app-server
    ///   [-c hooks.PermissionRequest=[…] -c hooks.state={…}]   # with the hook
    ///   -c mcp_servers.zigame.url="http://127.0.0.1:<port>/mcp"
    ///   -c mcp_servers.zigame.tool_timeout_sec=900
    ///   -c mcp_servers.zigame.tools={spawn = {approval_mode = "approve"}, …}
    ///   [-c model_auto_compact_token_limit=<n>] [-c model_reasoning_effort="<level>"]
    /// ```
    ///
    /// The rest of what `buildTurnArgv` passes as flags (the folder, the
    /// model, the sandbox, the approval policy, the thread to resume) goes in
    /// `thread/start` / `thread/resume` (`appServerOpening`).
    pub fn buildAppServerArgv(
        arena: Allocator,
        config: api.SpawnConfig,
        extra_args: []const []const u8,
        hook_trust_arg: ?[]const u8,
        compact_limit: ?u32,
    ) Allocator.Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ config.executable, "app-server" });
        if (hook_trust_arg) |trust_arg| try argv.appendSlice(arena, &.{ "-c", codex_hook.config_arg, "-c", trust_arg });
        try argv.appendSlice(arena, &.{
            "-c",
            try mcpConfigOverride(arena, config.mcp_url),
            "-c",
            mcp_tool_timeout_override,
            "-c",
            if (config.permission_mode == .bypass) mcp_tools_override_all else mcp_tools_override,
        });
        if (compact_limit) |tokens| try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, auto_compact_key ++ "={d}", .{tokens}) });
        if (config.effort) |level| try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "model_reasoning_effort=\"{s}\"", .{level}) });
        try argv.appendSlice(arena, extra_args);
        return argv.toOwnedSlice(arena);
    }

    /// `thread/start`'s and `thread/resume`'s parameters (camel case, as the
    /// app-server's schema spells them); null fields are left out.
    const ThreadParams = struct {
        threadId: ?[]const u8 = null,
        cwd: []const u8,
        model: ?[]const u8 = null,
        sandbox: []const u8,
        approvalPolicy: []const u8,
        approvalsReviewer: ?[]const u8 = null,
    };

    /// **What an app-server turn writes first**, one JSON-RPC message per
    /// line: `initialize` (id 1), `initialized`, then `thread/start` or, for a
    /// known thread, `thread/resume` (id 2) with the folder, model, sandbox
    /// and approval policy. With the hook the policy is `on-request` and
    /// approvals go to the hook, then to Codex's own reviewer (`auto_review`,
    /// what exec's `--approve-for-me` is), never to the editor as a JSON-RPC
    /// request; without it, `approvalPolicy` (as exec's `-c approval_policy`).
    /// `turn/start` follows when the thread's answer comes (`appServerTurnStart`).
    pub fn appServerOpening(
        arena: Allocator,
        config: api.SpawnConfig,
        sandbox: Sandbox,
        resume_thread_id: ?[]const u8,
        hook: bool,
    ) Allocator.Error![]u8 {
        const params: ThreadParams = .{
            .threadId = resume_thread_id,
            .cwd = config.cwd,
            .model = config.model,
            .sandbox = runSandbox(config, sandbox).flagValue(),
            .approvalPolicy = if (hook) "on-request" else approvalPolicy(config.permission_mode),
            .approvalsReviewer = if (hook) "auto_review" else null,
        };
        return std.fmt.allocPrint(arena,
            \\{{"jsonrpc":"2.0","id":{d},"method":"initialize","params":{{"clientInfo":{{"name":"zigame","title":"zigame editor","version":"1"}}}}}}
            \\{{"jsonrpc":"2.0","method":"initialized"}}
            \\{{"jsonrpc":"2.0","id":{d},"method":"{s}","params":{f}}}
            \\
        , .{
            rpc_initialize_id,
            rpc_thread_id,
            if (resume_thread_id == null) "thread/start" else "thread/resume",
            std.json.fmt(params, .{ .emit_null_optional_fields = false }),
        });
    }

    /// `turn/start` (id 3): the prompt, as one text input, on `thread_id`.
    pub fn appServerTurnStart(allocator: Allocator, thread_id: []const u8, prompt: []const u8) Allocator.Error![]u8 {
        const Input = struct { type: []const u8 = "text", text: []const u8 };
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/start\",\"params\":{f}}}\n", .{
            rpc_turn_id,
            std.json.fmt(.{ .threadId = thread_id, .input = [_]Input{.{ .text = prompt }} }, .{}),
        });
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

    /// Runs one turn: spawn `codex app-server` and write the opening (the
    /// prompt follows as `turn/start`), or spawn `codex exec`, write the
    /// prompt and close stdin (`turnTransport`).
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
        const transport = turnTransport(self.options.transport, spawn_config);
        const sandbox = turnSandbox(self.options.sandbox, turn);
        const argv = switch (transport) {
            .exec => try buildTurnArgv(arena_state.allocator(), spawn_config, sandbox, self.session_id, extra_args, hook_trust_arg, config.auto_compact_tokens),
            .app_server => try buildAppServerArgv(arena_state.allocator(), spawn_config, extra_args, hook_trust_arg, config.auto_compact_tokens),
        };

        // The instructions go in only when there is no thread to resume; a
        // resumed thread already has them in its history.
        const prompt = try self.buildPrompt(self.allocator, turn, self.session_id == null);
        defer self.allocator.free(prompt);
        const opening = if (transport == .app_server) try appServerOpening(arena_state.allocator(), spawn_config, sandbox, self.session_id, hook_trust_arg != null) else "";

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
            // The whole tree, for a kill (`ProcessTree`).
            .pgid = if (is_windows) null else 0,
            .start_suspended = is_windows,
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
        self.tree = ProcessTree.adopt(&child);

        self.mutex.lockUncancelable(self.io);
        self.stdout_eof = false;
        self.stderr_eof = false;
        self.turn_interrupted = false;
        const generation = self.reader_generation;
        self.mutex.unlock(self.io);
        self.dropHeldResult();
        self.dropPendingPrompt();
        self.turn_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.text_progress.clear(self.allocator);
        self.turn_transport = transport;
        self.linger_deadline_ms = 0;
        self.kill_deadline_ms = 0;

        self.stdout_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stdout.?, StreamKind.stdout, generation }) catch {
            // No reader yet: nothing reads the pipes `wait` closes.
            self.tree.kill(&child, true);
            _ = child.wait(self.io) catch {};
            self.tree.release();
            return error.SpawnFailed;
        };
        self.child = child;
        self.stderr_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stderr.?, StreamKind.stderr, generation }) catch {
            self.mutex.lockUncancelable(self.io);
            self.stderr_eof = true;
            self.mutex.unlock(self.io);
            self.endTurn(true);
            return error.SpawnFailed;
        };
        self.stdin_writer = StdinWriter.start(self.allocator, child.stdin.?, "codex") catch {
            self.endTurn(true);
            return error.SpawnFailed;
        };
        self.child.?.stdin = null;

        switch (transport) {
            // The prompt is the child's whole stdin; closing it is what starts the turn.
            .exec => {
                self.writeStdin(prompt) catch |err| {
                    self.endTurn(true);
                    return err;
                };
                self.closeStdin();
            },
            // The thread opens first; the prompt goes as `turn/start` when
            // its answer comes (`serviceAppServer`). stdin stays open until
            // the turn ends: closed, the app-server exits.
            .app_server => {
                self.pending_prompt = try self.allocator.dupe(u8, prompt);
                self.writeStdin(opening) catch |err| {
                    self.endTurn(true);
                    return err;
                };
            },
        }
    }

    /// Queues `bytes` for the running turn's stdin; never waits on the pipe
    /// (`stdin_writer.zig`).
    fn writeStdin(self: *CodexHost, bytes: []const u8) api.Error!void {
        const writer = self.stdin_writer orelse return error.NotRunning;
        writer.write(bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed => return error.WriteFailed,
        };
    }

    /// Whether the running turn's stdin is still open for writes.
    fn stdinOpen(self: *CodexHost) bool {
        const writer = self.stdin_writer orelse return false;
        return !writer.isClosing();
    }

    fn dropPendingPrompt(self: *CodexHost) void {
        if (self.pending_prompt) |prompt| self.allocator.free(prompt);
        self.pending_prompt = null;
    }

    /// **The app-server's side of the turn**, after each poll's lines: the
    /// answers to its own requests, the prompt once the thread is open
    /// (`turn/start`), and stdin closed once the turn is over, so the
    /// process exits (killed `stop_grace_ms` later if it has not). Nothing
    /// for an exec turn, or with no process (a replayed capture).
    fn serviceAppServer(self: *CodexHost) void {
        const progress = &self.text_progress;
        if (self.child == null) return;
        if (self.turn_transport != .app_server) return;
        for (progress.replies.items) |reply| {
            self.writeStdin(reply) catch |err| {
                log.warn("answering codex app-server failed: {s}", .{@errorName(err)});
            };
            self.allocator.free(reply);
        }
        progress.replies.clearRetainingCapacity();
        if (progress.thread_ready) {
            progress.thread_ready = false;
            if (self.pending_prompt) |prompt| {
                defer self.dropPendingPrompt();
                if (appServerTurnStart(self.allocator, progress.main_thread orelse "", prompt)) |line| {
                    defer self.allocator.free(line);
                    self.writeStdin(line) catch |err| {
                        log.warn("turn/start to codex app-server failed: {s}", .{@errorName(err)});
                    };
                } else |_| {
                    log.warn("turn/start not sent: out of memory", .{});
                    progress.turn_over = true;
                }
            }
        }
        if (progress.turn_over and self.stdinOpen()) {
            self.closeStdin();
            self.linger_deadline_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + self.options.stop_grace_ms;
        }
    }

    /// **An app-server that outlives its turn** (stdin closed
    /// `Options.stop_grace_ms` ago, its pipes still open; the turn's
    /// `result` is held until it is gone) is killed with everything it
    /// started, and the poll goes on: a later one reaps it when its pipes
    /// close, or gives up on it `kill_drain_ms` after the kill
    /// (`orphanTurn`). Never waits.
    fn lingering(self: *CodexHost) TurnState {
        if (self.linger_deadline_ms == 0) return .running;
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (now < self.linger_deadline_ms) return .running;
        if (self.kill_deadline_ms == 0) {
            log.warn("codex app-server still ran {d} ms after its turn ended; killed with what it started", .{self.options.stop_grace_ms});
            self.killTree();
            self.kill_deadline_ms = now + kill_drain_ms;
            return .running;
        }
        if (now < self.kill_deadline_ms) return .running;
        self.orphanTurn();
        return .{ .exited = -1 };
    }

    /// **An app-server that does not answer its opening** (`initialize`,
    /// the thread's request) within `Options.answer_timeout_ms` ends the
    /// turn as failed; it is then closed, and killed if it lingers, as any
    /// turn that is over.
    fn checkAnswered(self: *CodexHost, allocator: Allocator, events: *std.ArrayList(api.Event)) api.Error!void {
        const progress = &self.text_progress;
        if (self.child == null or self.turn_transport != .app_server) return;
        if (progress.main_thread != null or progress.turn_over) return;
        const limit_ms: u64 = @intCast(@max(0, self.options.answer_timeout_ms));
        const waited_ms = self.turnDurationMs();
        if (waited_ms < limit_ms) return;
        progress.turn_over = true;
        var buffer: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "codex app-server did not answer within {d} s", .{@max(1, (limit_ms + 999) / 1000)}) catch "codex app-server did not answer";
        log.warn("{s}; the turn ends", .{text});
        // Its one error is running out of memory.
        appendResultOf(allocator, false, text, waited_ms, self.session_id orelse "", null, events) catch return error.OutOfMemory;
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
        try self.checkAnswered(allocator, &events);
        self.serviceAppServer();
        // A finished turn is reaped here, not as a session exit: the session
        // stays open for the next `send`. Its pipes closed, the reap is the
        // join of readers that are done and the wait for a process that is.
        const turn: TurnState = if (self.child == null)
            .none
        else if (both_eof)
            .{ .exited = self.reapTurn() }
        else
            self.lingering();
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
    /// A process that exits with no `result`, or that `interrupt` killed,
    /// gets one made up (`appendTurnEnd`). Public so a test can end a turn with no process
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
        if (turn == .exited) {
            try self.appendTurnEnd(allocator, events, turn.exited);
        } else if (self.turn_interrupted) {
            // `interrupt` killed the process and forgot it: nothing is left to
            // reap, and the turn still ends, once.
            try self.appendTurnEnd(allocator, events, -1);
        }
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

    /// Ends the running turn and forgets its process.
    ///
    /// `force` kills it at once (`interrupt`). Otherwise the grace period
    /// (`Options.stop_grace_ms`) lets a turn that has already printed its
    /// last line exit by itself, which is the normal `stop` path — a turn is
    /// usually over before `stop` is called, and killing it then is both
    /// rude and wrong.
    ///
    /// **The kill ends the whole tree** (`ProcessTree`: npm's `codex.cmd` is
    /// cmd.exe running node running codex.exe, and a kill of the first alone
    /// left the others running; on POSIX, the frame waiting on the pipes they
    /// held) and
    /// waits at most `kill_drain_ms` for the pipes to close; still open, the
    /// turn is left to a thread of its own (`orphanTurn`). A pipe is closed
    /// only once its reader is joined.
    ///
    /// ⚠ `std.process.Child.kill` is never used: it **terminates, waits AND
    /// closes the pipes** under the reader threads, and only the process it
    /// was handed.
    fn endTurn(self: *CodexHost, force: bool) void {
        if (self.child == null) return;
        self.closeStdin();
        if (!force) _ = self.waitForPipes(self.options.stop_grace_ms);
        if (!self.pipesClosed()) {
            self.killTree();
            _ = self.waitForPipes(kill_drain_ms);
        }
        if (self.pipesClosed()) {
            _ = self.reapTurn();
            return;
        }
        self.orphanTurn();
    }

    /// Kills the running turn's tree (`Options.kill_whole_tree`), waiting
    /// for none of it.
    fn killTree(self: *CodexHost) void {
        if (self.child) |*child| self.tree.kill(child, self.options.kill_whole_tree);
    }

    /// Waits at most `limit_ms` for both pipes to reach their end; true when
    /// they have.
    fn waitForPipes(self: *CodexHost, limit_ms: i64) bool {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } }).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!(self.stdout_eof and self.stderr_eof)) {
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch break;
        }
        return self.stdout_eof and self.stderr_eof;
    }

    fn pipesClosed(self: *CodexHost) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stdout_eof and self.stderr_eof;
    }

    /// **Gives up on a killed turn whose pipes stay open**: something it
    /// started left the tree and holds them. A thread of its own
    /// (`Orphan.reap`) joins the readers when the pipes close, then closes
    /// them and reaps the process; the readers' late lines are dropped
    /// (`reader_generation`). The host forgets the turn at once, so the
    /// next one can start.
    fn orphanTurn(self: *CodexHost) void {
        const child = self.child orelse return;
        log.warn("a killed codex turn's pipes stay open (something it started holds them); a thread of its own waits for them", .{});
        self.mutex.lockUncancelable(self.io);
        self.reader_generation +%= 1;
        self.stdout_eof = true;
        self.stderr_eof = true;
        self.mutex.unlock(self.io);
        const orphan: Orphan = .{
            .host = self,
            .child = child,
            .stdout_thread = self.stdout_thread,
            .stderr_thread = self.stderr_thread,
            .stdin_writer = self.stdin_writer,
            .tree = self.tree,
        };
        self.child = null;
        self.stdout_thread = null;
        self.stderr_thread = null;
        self.stdin_writer = null;
        self.tree = .{};
        self.linger_deadline_ms = 0;
        self.kill_deadline_ms = 0;
        const owned = self.allocator.create(Orphan) catch return orphan.abandon();
        owned.* = orphan;
        _ = self.holds.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, Orphan.reap, .{owned}) catch {
            _ = self.holds.fetchSub(1, .acq_rel);
            self.allocator.destroy(owned);
            return orphan.abandon();
        };
        thread.detach();
    }

    /// Whether every turn given up on has ended, waiting at most `limit_ms`
    /// (a test's, before `destroy`, so its allocator sees nothing left).
    pub fn awaitOrphans(self: *CodexHost, limit_ms: i64) bool {
        const started = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        while (self.holds.load(.acquire) > 1) {
            if (std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - started >= limit_ms) return false;
            std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch return false;
        }
        return true;
    }

    /// Closes the running turn's stdin once what is queued is written;
    /// never waits.
    fn closeStdin(self: *CodexHost) void {
        if (self.stdin_writer) |writer| writer.close();
        const child = &(self.child orelse return);
        if (child.stdin) |stdin| {
            stdin.close(self.io);
            child.stdin = null;
        }
    }

    /// Both pipes closed: join the readers and the stdin writer, wait for
    /// the process, return its code.
    fn reapTurn(self: *CodexHost) i32 {
        self.joinReaders();
        self.closeStdin();
        if (self.stdin_writer) |writer| writer.finish();
        self.stdin_writer = null;
        var code: i32 = -1;
        // A reaped process has no `id`; waiting again trips an assert inside std.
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
        self.tree.release();
        self.linger_deadline_ms = 0;
        self.kill_deadline_ms = 0;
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

    /// A reader thread: queues each line of `file` until its end. `generation`
    /// is `reader_generation` when the turn started: once the host has given
    /// the turn up (`orphanTurn`), its lines and its end are dropped.
    fn readLines(self: *CodexHost, file: std.Io.File, kind: StreamKind, generation: u32) void {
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
            if (kind == .stdout and self.isCurrent(generation)) {
                if (self.options.capture) |capture| {
                    capture.writeStreamingAll(self.io, text) catch {};
                    capture.writeStreamingAll(self.io, "\n") catch {};
                }
            }
            // The thread's answer can carry its whole history: only what the
            // parser reads of it goes to the frame (`compactThreadAnswer`).
            const small = if (kind == .stdout) compactThreadAnswer(self.allocator, text) catch null else null;
            const copy = small orelse self.allocator.dupe(u8, text) catch break;
            const item: Incoming = switch (kind) {
                .stdout => .{ .stdout_line = copy },
                .stderr => .{ .stderr_line = copy },
            };
            self.pushFrom(generation, item) catch {
                self.allocator.free(copy);
                break;
            };
        }
        self.mutex.lockUncancelable(self.io);
        if (generation == self.reader_generation) switch (kind) {
            .stdout => self.stdout_eof = true,
            .stderr => self.stderr_eof = true,
        };
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Whether the reader of the turn `generation` still reads the host's
    /// turn (`orphanTurn` has not given it up).
    fn isCurrent(self: *CodexHost, generation: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return generation == self.reader_generation;
    }

    /// `push` for a reader thread of the turn `generation`: a line of a turn
    /// the host gave up on is freed instead.
    fn pushFrom(self: *CodexHost, generation: u32, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (generation != self.reader_generation) {
            self.freeIncoming(item);
            return;
        }
        try self.incoming.append(self.allocator, item);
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

// ─── A turn's processes ─────────────────────────────────────────────────────

/// **A turn's whole process tree**, so that a kill reaches what the turn
/// started too: npm's `codex.cmd` is cmd.exe running node running
/// codex.exe, which hold the turn's pipes as long as any of them runs. On
/// POSIX the turn leads a process group of its own (`SpawnOptions.pgid`);
/// on Windows it starts suspended, goes into a job object, then runs.
const ProcessTree = struct {
    job: if (is_windows) ?std.os.windows.HANDLE else void = if (is_windows) null else {},

    /// Right after `spawn`: on Windows, the job object, and the process let
    /// run (it starts suspended, so nothing it starts escapes the job).
    fn adopt(child: *const std.process.Child) ProcessTree {
        if (!is_windows) return .{};
        defer _ = std.os.windows.ntdll.NtResumeThread(child.thread_handle, null);
        const process = child.id orelse return .{};
        const job = job_object.CreateJobObjectW(null, null) orelse {
            log.warn("no job object for the codex turn: a kill ends only its first process", .{});
            return .{};
        };
        // A process that asks to leave the job may: the job is for the
        // kill, and Codex may run tools that ask.
        var limits = std.mem.zeroes(job_object.BasicLimits);
        limits.limit_flags = job_object.limit_breakaway_ok;
        _ = job_object.SetInformationJobObject(job, job_object.basic_limit_information, &limits, @sizeOf(job_object.BasicLimits));
        if (job_object.AssignProcessToJobObject(job, process) == 0) {
            std.os.windows.CloseHandle(job);
            log.warn("the codex turn is not in its job object: a kill ends only its first process", .{});
            return .{};
        }
        return .{ .job = job };
    }

    /// Kills every process of the tree — or, `whole` false, only the first
    /// — and waits for none: the pipes closing says they are gone.
    fn kill(self: *const ProcessTree, child: *const std.process.Child, whole: bool) void {
        const id = child.id orelse return;
        if (is_windows) {
            if (whole) if (self.job) |job| {
                if (job_object.TerminateJobObject(job, 1) != 0) return;
            };
            _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
        } else {
            if (whole) std.posix.kill(-id, .KILL) catch |err| log.debug("codex's process group was gone: {s}", .{@errorName(err)});
            std.posix.kill(id, .KILL) catch |err| log.debug("codex was gone: {s}", .{@errorName(err)});
        }
    }

    /// Closes the job object (Windows), once the turn is reaped.
    fn release(self: *ProcessTree) void {
        if (is_windows) if (self.job) |job| std.os.windows.CloseHandle(job);
        self.* = .{};
    }
};

/// The Win32 job-object calls `ProcessTree` needs, which std does not declare.
const job_object = struct {
    const HANDLE = std.os.windows.HANDLE;
    /// `JOBOBJECT_BASIC_LIMIT_INFORMATION`.
    const BasicLimits = extern struct {
        per_process_user_time_limit: i64,
        per_job_user_time_limit: i64,
        limit_flags: u32,
        minimum_working_set_size: usize,
        maximum_working_set_size: usize,
        active_process_limit: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
    };
    /// `JobObjectBasicLimitInformation`.
    const basic_limit_information: c_int = 2;
    /// `JOB_OBJECT_LIMIT_BREAKAWAY_OK`.
    const limit_breakaway_ok: u32 = 0x800;
    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *const anyopaque, length: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, exit_code: c_uint) callconv(.winapi) c_int;
};

/// **A killed turn the host gave up on** (`CodexHost.orphanTurn`): its
/// process, its reader and stdin-writer threads and its tree, until what
/// holds its pipes ends.
const Orphan = struct {
    host: *CodexHost,
    child: std.process.Child,
    stdout_thread: ?std.Thread,
    stderr_thread: ?std.Thread,
    stdin_writer: ?*StdinWriter,
    tree: ProcessTree,

    /// Its own thread: joins the readers (they end when the pipes close) and
    /// the stdin writer, then closes the pipes and reaps the process. The last thing it does
    /// is let go of the host (`CodexHost.letGo`): after `destroy`, that frees it.
    fn reap(self: *Orphan) void {
        const host = self.host;
        if (self.stdout_thread) |thread| thread.join();
        if (self.stderr_thread) |thread| thread.join();
        if (self.stdin_writer) |writer| writer.finish();
        if (self.child.stdin) |stdin| {
            stdin.close(host.io);
            self.child.stdin = null;
        }
        if (self.child.id != null) _ = self.child.wait(host.io) catch |err| log.debug("waiting for a codex turn given up on failed: {s}", .{@errorName(err)});
        self.tree.release();
        host.allocator.destroy(self);
        host.letGo();
    }

    /// No thread for it: its readers run on, and the host is never freed.
    fn abandon(self: Orphan) void {
        if (self.stdout_thread) |thread| thread.detach();
        if (self.stderr_thread) |thread| thread.detach();
        if (self.stdin_writer) |writer| writer.finishWithin(0);
        _ = self.host.holds.fetchAdd(1, .acq_rel);
    }
};

// ─── The JSONL parser ───────────────────────────────────────────────────────

/// **What the parser remembers across the lines of one turn**, owned by the
/// host and cleared at the start of every turn (`clear`):
///
/// - how much of each streaming item's text went out already, so an
///   `item.updated` carrying the whole text so far becomes a `text_delta` of
///   only the new suffix;
/// - the reasoning summary so far, per item, which the app-server streams in
///   pieces and the chat shows whole (`Event.thinking` replaces by id);
/// - the items whose card went out, so a completion with no start still makes
///   one and an update makes no second;
/// - the turn's sub-agents: which thread is whose, and whether its end was told;
/// - for `codex app-server`, the host's to-do list: the main thread is ready
///   for `turn/start`, the turn is over (close stdin), answers to the server's
///   requests.
pub const TextProgress = struct {
    entries: std.ArrayList(Entry) = .empty,
    reasoning: std.ArrayList(Reasoning) = .empty,
    started: std.ArrayList([]u8) = .empty,
    agents: std.ArrayList(Agent) = .empty,
    /// The app-server's main thread (`thread/start` / `thread/resume`'s
    /// answer). Every other thread is a sub-agent's.
    main_thread: ?[]u8 = null,
    /// The model the main thread's answer named, for the `init` that
    /// adopts the thread once Codex takes the turn (`turn/start`'s answer).
    thread_model: ?[]u8 = null,
    /// The main thread's tokens this turn: the sum of every model call's
    /// (`thread/tokenUsage/updated`'s `last`).
    usage: ?api.Usage = null,
    /// The thread's `total` the last count carried: one that comes again
    /// unchanged is no new call.
    usage_total: ?api.Usage = null,
    /// The main thread is open: the host sends `turn/start`, then clears it.
    thread_ready: bool = false,
    /// The turn is over (its `turn/completed`, or a request it failed): the
    /// host closes stdin and the app-server exits.
    turn_over: bool = false,
    /// JSON-RPC answers to the server's own requests, each a line the host
    /// writes to stdin and frees.
    replies: std.ArrayList([]u8) = .empty,
    /// Counts the turns, so `codex exec`'s item ids (`item_0` again every
    /// turn) still make a sub-agent card id no earlier turn used.
    turn_serial: u32 = 0,

    const Entry = struct { id: []u8, emitted: usize };
    const Reasoning = struct { id: []u8, text: std.ArrayList(u8) = .empty, part: i64 = 0 };
    /// One sub-agent: its thread, the card (the `spawn_agent` call) its work
    /// folds under, whether its end was told, and its last words. A
    /// sub-agent's own sub-agent (`nested`) works under the same card and
    /// tells it nothing of its own: the card is the first one's.
    /// `busy`: the app-server shows its own turn open (`turn/started` until
    /// `turn/completed`); a wait that answers "completed" meanwhile is old
    /// news, and the turn's end tells the agent's.
    pub const Agent = struct { thread: []u8, call: []u8, ended: bool = false, said: []u8 = &.{}, nested: bool = false, busy: bool = false };

    pub fn deinit(self: *TextProgress, allocator: Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
        self.reasoning.deinit(allocator);
        self.started.deinit(allocator);
        self.agents.deinit(allocator);
        self.replies.deinit(allocator);
        self.* = .{};
    }

    /// Forgets the turn: every item (the exec ids restart at `item_0`), its
    /// sub-agents, its thread and the host's to-do list.
    pub fn clear(self: *TextProgress, allocator: Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.id);
        self.entries.clearRetainingCapacity();
        for (self.reasoning.items) |*entry| {
            allocator.free(entry.id);
            entry.text.deinit(allocator);
        }
        self.reasoning.clearRetainingCapacity();
        for (self.started.items) |id| allocator.free(id);
        self.started.clearRetainingCapacity();
        for (self.agents.items) |agent| {
            allocator.free(agent.thread);
            allocator.free(agent.call);
            allocator.free(agent.said);
        }
        self.agents.clearRetainingCapacity();
        for (self.replies.items) |reply| allocator.free(reply);
        self.replies.clearRetainingCapacity();
        if (self.main_thread) |thread| allocator.free(thread);
        self.main_thread = null;
        if (self.thread_model) |model| allocator.free(model);
        self.thread_model = null;
        self.usage = null;
        self.usage_total = null;
        self.thread_ready = false;
        self.turn_over = false;
        self.turn_serial +%= 1;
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

    /// The sub-agent working on `thread`, if this turn spawned it.
    pub fn agentOn(self: *const TextProgress, thread: []const u8) ?*Agent {
        for (self.agents.items) |*agent| {
            if (std.mem.eql(u8, agent.thread, thread)) return agent;
        }
        return null;
    }

    fn addAgent(self: *TextProgress, allocator: Allocator, thread: []const u8, call: []const u8, nested: bool) Allocator.Error!*Agent {
        if (self.agentOn(thread)) |known| return known;
        const thread_copy = try allocator.dupe(u8, thread);
        errdefer allocator.free(thread_copy);
        const call_copy = try allocator.dupe(u8, call);
        errdefer allocator.free(call_copy);
        try self.agents.append(allocator, .{ .thread = thread_copy, .call = call_copy, .nested = nested });
        return &self.agents.items[self.agents.items.len - 1];
    }

    /// Records that `id`'s card went out; false when it already had.
    fn noteStarted(self: *TextProgress, allocator: Allocator, id: []const u8) Allocator.Error!bool {
        for (self.started.items) |known| {
            if (std.mem.eql(u8, known, id)) return false;
        }
        const copy = try allocator.dupe(u8, id);
        errdefer allocator.free(copy);
        try self.started.append(allocator, copy);
        return true;
    }

    fn reasoningFor(self: *TextProgress, allocator: Allocator, id: []const u8) Allocator.Error!*Reasoning {
        for (self.reasoning.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry;
        }
        const copy = try allocator.dupe(u8, id);
        errdefer allocator.free(copy);
        try self.reasoning.append(allocator, .{ .id = copy });
        return &self.reasoning.items[self.reasoning.items.len - 1];
    }

    /// Whether a line on `thread` is the main agent's: no thread named, or
    /// the main thread (or none known yet: a sub-agent cannot come first).
    fn isMain(self: *const TextProgress, thread: ?[]const u8) bool {
        const named = thread orelse return true;
        const main = self.main_thread orelse return true;
        return std.mem.eql(u8, named, main);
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

/// The kind a sub-agent's card says it is (`Event.Subagent.kind`).
pub const subagent_kind = "sub-agent";
/// What a sub-agent still working when the main turn ended says: the turn's
/// process exits, and the sub-agent with it.
pub const stopped_with_turn = "stopped: the turn ended before it finished";

/// The app-server's request ids for one turn (`appServerOpening`, `appServerTurnStart`).
pub const rpc_initialize_id = 1;
pub const rpc_thread_id = 2;
pub const rpc_turn_id = 3;

/// `codex app-server`'s token counts (`TokenUsageBreakdown`): `inputTokens`
/// already includes `cachedInputTokens`, as in `turn.completed.usage`.
pub const app_server_usage_fields: turn_usage.UsageFields = .{
    .input = &.{"inputTokens"},
    .cached = &.{"cachedInputTokens"},
    .output = &.{"outputTokens"},
};

/// Parses one stdout line of a Codex turn into zero or more `api.Event`s:
/// a `codex exec --json` line (it has a `type`) or a `codex app-server`
/// JSON-RPC message (it has a `method` or an `id`).
///
/// **`codex exec --json`** (verified 2026-09-03, schema names taken from the
/// CLI binary; re-captured on 0.155.0-alpha.9.2 on 2026-09-26 and on 0.178.0
/// on 2026-12-16 with a scripted model):
/// - `thread.started` → `init` (its `thread_id` is the resume id)
/// - `turn.started` → nothing
/// - `turn.completed` → `result{ok=true}` with the last agent message as text
/// - `turn.failed` → `result{ok=false}` with `error.message`
/// - `item.started` / `item.updated` / `item.completed` carry an `item` whose
///   `type` selects the mapping:
///   - `agent_message` → `text_delta` while it grows, `assistant_text` when done
///     (0.178 prints only the whole message: exec never streams it)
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
///   - `tool_call` (0.178's code-mode `exec`, a script that calls tools) →
///     a step named by its `tool`
///   - `collab_tool_call` → the sub-agent cards (`appendCollab`)
///   - any other kind → a step named by its kind, never nothing
/// - the adapter's own `zigame.session_open` → the synthetic `init`
///
/// **`codex app-server`** (`parseRpc`): the same cards from its notifications,
/// with the answer streamed (`item/agentMessage/delta`), the reasoning
/// summary streamed, and the sub-agents' own steps.
///
/// `progress` tracks the turn across lines; `owner` is the allocator that
/// owns `progress`'s memory (the host's), while every event string is
/// allocated with `allocator`. `duration_ms` is measured by the host (exec
/// reports none) and `session_id` is the thread id the host knows:
/// `turn.completed` does not repeat it, so without this the closing `result`
/// would carry an empty id.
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
    const kind = getString(object, "type") orelse {
        if (object.get("method") != null or object.get("id") != null) {
            return parseRpc(allocator, arena, object, progress, owner, duration_ms, session_id, out);
        }
        return error.InvalidJson;
    };

    if (std.mem.eql(u8, kind, "zigame.session_open")) {
        return appendInit(allocator, object, out);
    }
    if (std.mem.eql(u8, kind, "thread.started")) {
        return appendInit(allocator, object, out);
    }
    if (std.mem.eql(u8, kind, "turn.completed")) {
        try appendResult(allocator, object, duration_ms, session_id, true, out);
        return endOpenAgents(allocator, progress, out);
    }
    if (std.mem.eql(u8, kind, "turn.failed")) {
        try appendResult(allocator, object, duration_ms, session_id, false, out);
        return endOpenAgents(allocator, progress, out);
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
    return appendInitOf(allocator, getString(object, "thread_id") orelse "", getString(object, "model") orelse "codex", if (object.get("mcp_configured")) |value| value == .bool and value.bool else true, out);
}

fn appendInitOf(allocator: Allocator, thread_id: []const u8, model_name: []const u8, mcp_connected: bool, out: *std.ArrayList(api.Event)) ParseError!void {
    const session_id = try allocator.dupe(u8, thread_id);
    errdefer allocator.free(session_id);
    const model = try allocator.dupe(u8, model_name);
    errdefer allocator.free(model);
    // Codex never reports MCP health; `mcp_configured` is what the adapter knows.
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
    const usage = if (getObject(object, "usage")) |found| turn_usage.readUsage(found, turn_usage.codex_fields) else null;
    return appendResultOf(allocator, ok, text, duration_ms, getString(object, "thread_id") orelse session_id, usage, out);
}

fn appendResultOf(allocator: Allocator, ok: bool, text: []const u8, duration_ms: u64, session_id: []const u8, usage: ?api.Usage, out: *std.ArrayList(api.Event)) ParseError!void {
    const text_copy = try allocator.dupe(u8, text);
    errdefer allocator.free(text_copy);
    const id_copy = try allocator.dupe(u8, session_id);
    errdefer allocator.free(id_copy);
    try out.append(allocator, .{ .result = .{
        .ok = ok,
        .text = text_copy,
        .num_turns = 1,
        .cost_usd = 0,
        .duration_ms = duration_ms,
        .session_id = id_copy,
        .usage = usage,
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
        const input = try jsonOf(arena, item.get("arguments"));
        if (!completed) return startStep(allocator, progress, owner, out, id, name, input, "");
        // A failed call carries `error.message` and a null `result`
        // (captured on 0.155: "MCP tool call requires approval, but approval
        // policy is never").
        if (getObject(item, "error")) |failure| {
            return finishStep(allocator, progress, owner, out, id, name, input, "", getString(failure, "message") orelse "the MCP tool call failed", true);
        }
        return finishStep(allocator, progress, owner, out, id, name, input, "", try mcpResultText(arena, item.get("result")), statusFailed(item));
    }

    if (std.mem.eql(u8, item_type, "command_execution")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .command = getString(item, "command") orelse "" }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, id, "shell", input, "");
        return finishCommand(allocator, arena, progress, owner, out, id, input, "", getString(item, "aggregated_output") orelse "", item.get("exit_code"), item);
    }

    if (std.mem.eql(u8, item_type, "reasoning")) {
        // 0.155 prints a reasoning summary once, as `item.completed`; any
        // started/updated line carries the text so far and replaces it.
        const text = getString(item, "text") orelse return;
        return appendThinking(allocator, out, id, text);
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
        return appendStderr(allocator, out, message);
    }

    if (std.mem.eql(u8, item_type, "file_change")) {
        const input = try jsonOf(arena, item.get("changes"));
        if (!completed) return startStep(allocator, progress, owner, out, id, "apply_patch", input, "");
        return finishStep(allocator, progress, owner, out, id, "apply_patch", input, "", try changeSummary(arena, item), statusFailed(item) or statusIs(item, "declined"));
    }

    if (std.mem.eql(u8, item_type, "web_search")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .query = getString(item, "query") orelse "" }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, id, "web_search", input, "");
        return finishStep(allocator, progress, owner, out, id, "web_search", input, "", getString(item, "query") orelse "", false);
    }

    if (std.mem.eql(u8, item_type, "tool_call")) {
        // 0.178's code mode: the model's `exec` script, which calls other
        // tools (they come as their own items). The line says only which tool.
        const name = getString(item, "tool") orelse "tool_call";
        const input = try otherFields(arena, item);
        if (!completed) return startStep(allocator, progress, owner, out, id, name, input, "");
        return finishStep(allocator, progress, owner, out, id, name, input, "", if (statusFailed(item)) "failed" else "done", statusFailed(item));
    }

    if (std.mem.eql(u8, item_type, "collab_tool_call")) {
        const call = readCollab(arena, item, .exec) orelse return;
        const card = if (progress.turn_serial == 0) id else try std.fmt.allocPrint(arena, "{s}~{d}", .{ id, progress.turn_serial });
        return appendCollab(allocator, arena, progress, owner, out, card, call, completed, null);
    }

    return appendGenericStep(allocator, arena, progress, owner, out, id, item_type, item, completed, "");
}

// ─── codex app-server ───────────────────────────────────────────────────────

/// One `codex app-server` JSON-RPC message → events (and the host's to-do
/// list in `progress`). Captured from 0.178.0 and 0.166.0 on 2026-12-16 with
/// a scripted model:
/// - the answer to `thread/start` / `thread/resume` → `init` (the thread
///   id) and `thread_ready`; an error answer to any of the turn's requests →
///   a failed `result` that says what Codex said
/// - `item/agentMessage/delta` → `text_delta`; `item/completed` of the
///   `agentMessage` → `assistant_text` (the whole message, which replaces it)
/// - `item/reasoning/summaryTextDelta` → `thinking` with the summary so far
/// - `item/started` / `item/completed` → the same cards as exec's items
///   (`appendAppItem`); a sub-agent's own (another thread's) fold under its card
/// - `turn/plan/updated` → `todo`; `thread/tokenUsage/updated` → the turn's tokens
/// - the main thread's `turn/completed` → `result`; a sub-agent's → its end
/// - `error`, `warning` and their kin → `stderr_line`
/// - a request of the server's own (an approval the hook did not answer, an
///   elicitation) → a "no" in `replies` and a log line saying so
fn parseRpc(
    allocator: Allocator,
    arena: Allocator,
    object: std.json.ObjectMap,
    progress: *TextProgress,
    owner: Allocator,
    duration_ms: u64,
    session_id: []const u8,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const method = getString(object, "method") orelse return appendResponse(allocator, object, progress, owner, duration_ms, session_id, out);
    if (object.get("id")) |request_id| return answerServerRequest(allocator, arena, method, request_id, progress, owner, out);
    const params = getObject(object, "params") orelse return;
    const thread = getString(params, "threadId");
    const main = progress.isMain(thread);

    if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
        // A sub-agent's words stream too; its card shows them whole.
        if (!main) return;
        const piece = getString(params, "delta") orelse return;
        if (piece.len == 0) return;
        const copy = try allocator.dupe(u8, piece);
        errdefer allocator.free(copy);
        try out.append(allocator, .{ .text_delta = copy });
        return;
    }
    if (std.mem.eql(u8, method, "item/reasoning/summaryTextDelta")) {
        if (!main) return;
        const item_id = getString(params, "itemId") orelse return;
        const piece = getString(params, "delta") orelse return;
        const part = if (params.get("summaryIndex")) |value| (if (value == .integer) value.integer else 0) else 0;
        const entry = try progress.reasoningFor(owner, item_id);
        if (entry.text.items.len > 0 and part != entry.part) try entry.text.appendSlice(owner, "\n\n");
        entry.part = part;
        try entry.text.appendSlice(owner, piece);
        return appendThinking(allocator, out, item_id, entry.text.items);
    }
    if (std.mem.eql(u8, method, "item/started") or std.mem.eql(u8, method, "item/completed")) {
        const item = getObject(params, "item") orelse return;
        return appendAppItem(allocator, arena, item, std.mem.eql(u8, method, "item/completed"), thread, progress, owner, out);
    }
    if (std.mem.eql(u8, method, "turn/started")) {
        // A sub-agent's turn: its task, or a follow-up it took up, which
        // works its ended card again.
        if (main) return;
        const woken = progress.agentOn(thread.?) orelse return;
        woken.busy = true;
        return wake(allocator, out, woken, "follow-up");
    }
    if (std.mem.eql(u8, method, "turn/completed")) {
        const turn = getObject(params, "turn") orelse return;
        const status = getString(turn, "status") orelse "completed";
        const failure = if (getObject(turn, "error")) |found| getString(found, "message") else null;
        if (!main) {
            const agent = progress.agentOn(thread.?) orelse return;
            agent.busy = false;
            if (std.mem.eql(u8, status, "completed")) return tellEnd(allocator, out, agent, .done, "");
            return tellEnd(allocator, out, agent, .failed, failure orelse status);
        }
        progress.turn_over = true;
        const ok = std.mem.eql(u8, status, "completed");
        const text = if (ok) "" else if (std.mem.eql(u8, status, "interrupted")) interrupted_text else failure orelse "the Codex turn failed";
        const reported: ?u64 = if (turn.get("durationMs")) |value| (if (value == .integer and value.integer >= 0) @intCast(value.integer) else null) else null;
        try appendResultOf(allocator, ok, text, reported orelse duration_ms, thread orelse session_id, progress.usage, out);
        return endOpenAgents(allocator, progress, out);
    }
    if (std.mem.eql(u8, method, "turn/plan/updated")) {
        if (!main) return;
        const turn_id = getString(params, "turnId") orelse "";
        return appendPlan(allocator, out, try std.fmt.allocPrint(arena, "plan-{s}", .{turn_id}), params.get("plan"));
    }
    if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
        if (!main) return;
        const tokens = getObject(params, "tokenUsage") orelse return;
        const last = getObject(tokens, "last") orelse return;
        const call = turn_usage.readUsage(last, app_server_usage_fields) orelse return;
        // Codex sends the count again when only the rate limits changed:
        // the thread's `total` is the same, and its `last` no new call.
        if (getObject(tokens, "total")) |total_object| if (turn_usage.readUsage(total_object, app_server_usage_fields)) |total| {
            if (progress.usage_total) |seen| if (std.meta.eql(seen, total)) return;
            progress.usage_total = total;
        };
        var sum = progress.usage orelse api.Usage{};
        sum.input_tokens +|= call.input_tokens;
        sum.cached_input_tokens +|= call.cached_input_tokens;
        sum.output_tokens +|= call.output_tokens;
        progress.usage = sum;
        return;
    }
    if (std.mem.eql(u8, method, "error")) {
        const failure = getObject(params, "error") orelse return;
        const message = getString(failure, "message") orelse return;
        const retrying = if (params.get("willRetry")) |value| value == .bool and value.bool else false;
        if (!retrying) return appendStderr(allocator, out, message);
        return appendStderr(allocator, out, try std.fmt.allocPrint(arena, "Codex retries: {s}", .{message}));
    }
    if (std.mem.eql(u8, method, "warning") or std.mem.eql(u8, method, "configWarning") or
        std.mem.eql(u8, method, "deprecationNotice") or std.mem.eql(u8, method, "guardianWarning"))
    {
        // Each sub-agent repeats the session's warnings.
        if (!main) return;
        const message = getString(params, "message") orelse getString(params, "summary") orelse return;
        return appendStderr(allocator, out, message);
    }
    if (std.mem.eql(u8, method, "mcpServer/startupStatus/updated")) {
        if (!main or !std.mem.eql(u8, getString(params, "status") orelse "", "failed")) return;
        const failure = getString(params, "error") orelse "no reason given";
        return appendStderr(allocator, out, try std.fmt.allocPrint(arena, "Codex could not start the MCP server {s}: {s}", .{ getString(params, "name") orelse "?", failure }));
    }
    log.debug("ignored codex app-server notification {s}", .{method});
}

/// **The thread's answer, made small off the frame's thread.** Codex answers
/// `thread/resume` with the thread's whole history (every turn and its
/// items: 34 KB for six short turns with 0.178, and it grows with the
/// thread), and the frame's thread parses every line whole. A reader thread
/// keeps only what `appendResponse` reads: the thread's id and the model.
/// Null when the line is not that answer, or does not parse: it then goes
/// on as it is. Caller frees.
pub fn compactThreadAnswer(allocator: Allocator, line: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, line, "{\"id\":2,\"result\":")) return null;
    const Answer = struct {
        id: i64,
        result: struct {
            thread: struct { id: []const u8 },
            model: ?[]const u8 = null,
        },
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const answer = std.json.parseFromSliceLeaky(Answer, arena_state.allocator(), line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (answer.id != rpc_thread_id) return null;
    const Small = struct {
        id: i64,
        result: struct {
            thread: struct { id: []const u8 },
            model: ?[]const u8,
        },
    };
    const small: Small = .{ .id = answer.id, .result = .{ .thread = .{ .id = answer.result.thread.id }, .model = answer.result.model } };
    return try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(small, .{ .emit_null_optional_fields = false })});
}

/// The answer to one of the turn's own requests (`rpc_*_id`).
fn appendResponse(
    allocator: Allocator,
    object: std.json.ObjectMap,
    progress: *TextProgress,
    owner: Allocator,
    duration_ms: u64,
    session_id: []const u8,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const id_value = object.get("id") orelse return;
    const id: i64 = if (id_value == .integer) id_value.integer else return;
    if (getObject(object, "error")) |failure| {
        if (id < rpc_initialize_id or id > rpc_turn_id) return;
        // The turn cannot start: say what Codex said, and end it, once
        // (each request of the opening can be refused).
        if (progress.turn_over) return;
        progress.turn_over = true;
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "codex app-server refused the turn: {s}", .{getString(failure, "message") orelse "no reason given"}) catch "codex app-server refused the turn";
        return appendResultOf(allocator, false, text, duration_ms, session_id, null, out);
    }
    if (id == rpc_turn_id) {
        // Codex took the turn: from now on its thread is the session's. A
        // thread opened for a turn that never began (a Stop, a refusal) has
        // no instructions in it, and is never resumed.
        const thread_id = progress.main_thread orelse return;
        return appendInitOf(allocator, thread_id, progress.thread_model orelse "codex", true, out);
    }
    if (id != rpc_thread_id) return;
    const result = getObject(object, "result") orelse return;
    const thread = getObject(result, "thread") orelse return;
    const thread_id = getString(thread, "id") orelse return;
    const thread_copy = try owner.dupe(u8, thread_id);
    errdefer owner.free(thread_copy);
    const model_copy = if (getString(result, "model")) |model| try owner.dupe(u8, model) else null;
    if (progress.main_thread) |old| owner.free(old);
    if (progress.thread_model) |old| owner.free(old);
    progress.main_thread = thread_copy;
    progress.thread_model = model_copy;
    progress.thread_ready = true;
}

/// **A request of the server's own** gets a "no" (`replies`): approvals go
/// through the PermissionRequest hook, which answers before Codex asks its
/// client, so one that reaches here is one the editor never offered to answer.
/// Unanswered, it would hold the turn forever.
fn answerServerRequest(
    allocator: Allocator,
    arena: Allocator,
    method: []const u8,
    request_id: std.json.Value,
    progress: *TextProgress,
    owner: Allocator,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const Answer = struct { method: []const u8, result: []const u8 };
    const answers = [_]Answer{
        .{ .method = "item/commandExecution/requestApproval", .result = "{\"decision\":\"decline\"}" },
        .{ .method = "item/fileChange/requestApproval", .result = "{\"decision\":\"decline\"}" },
        .{ .method = "execCommandApproval", .result = "{\"decision\":\"denied\"}" },
        .{ .method = "applyPatchApproval", .result = "{\"decision\":\"denied\"}" },
        .{ .method = "mcpServer/elicitation/request", .result = "{\"action\":\"decline\"}" },
        .{ .method = "item/permissions/requestApproval", .result = "{\"permissions\":{}}" },
        .{ .method = "item/tool/requestUserInput", .result = "{\"answers\":{}}" },
        .{ .method = "item/tool/call", .result = "{\"success\":false,\"errorMessage\":\"the zigame editor offers no dynamic tools\"}" },
    };
    const id_json = try jsonOf(arena, request_id);
    var reply: ?[]u8 = null;
    for (answers) |answer| {
        if (std.mem.eql(u8, answer.method, method)) {
            reply = try std.fmt.allocPrint(owner, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n", .{ id_json, answer.result });
        }
    }
    const line = reply orelse try std.fmt.allocPrint(owner, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":{f}}}}}\n", .{
        id_json,
        std.json.fmt(try std.fmt.allocPrint(arena, "the zigame editor does not answer {s}", .{method}), .{}),
    });
    {
        errdefer owner.free(line);
        try progress.replies.append(owner, line);
    }
    return appendStderr(allocator, out, try std.fmt.allocPrint(arena, "Codex asked the editor {s}; it said no (approvals go through the PermissionRequest hook)", .{method}));
}

/// One `item/started` / `item/completed` of the app-server. A sub-agent's
/// (another thread's) steps fold under its card; its words are its news.
fn appendAppItem(
    allocator: Allocator,
    arena: Allocator,
    item: std.json.ObjectMap,
    completed: bool,
    thread: ?[]const u8,
    progress: *TextProgress,
    owner: Allocator,
    out: *std.ArrayList(api.Event),
) ParseError!void {
    const item_type = getString(item, "type") orelse return;
    const id = getString(item, "id") orelse "";
    // A thread this turn did not spawn (yet): nothing of the main chat's.
    const agent: ?*TextProgress.Agent = if (progress.isMain(thread)) null else progress.agentOn(thread.?) orelse return;
    const parent = if (agent) |found| found.call else "";

    if (std.mem.eql(u8, item_type, "userMessage") or std.mem.eql(u8, item_type, "hookPrompt") or
        std.mem.eql(u8, item_type, "functionCallOutput")) return;

    if (std.mem.eql(u8, item_type, "agentMessage")) {
        if (!completed) return;
        const text = getString(item, "text") orelse return;
        if (agent) |found| {
            owner.free(found.said);
            found.said = &.{};
            found.said = try owner.dupe(u8, text);
            return appendNews(allocator, out, found, .said, text);
        }
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        try out.append(allocator, .{ .assistant_text = copy });
        return;
    }
    if (std.mem.eql(u8, item_type, "reasoning") or std.mem.eql(u8, item_type, "plan")) {
        if (agent != null or !completed) return;
        if (getString(item, "text")) |text| return appendThinking(allocator, out, id, text);
        const summary = try joinStrings(arena, item.get("summary"));
        return appendThinking(allocator, out, id, if (summary.len > 0) summary else try joinStrings(arena, item.get("content")));
    }
    if (std.mem.eql(u8, item_type, "commandExecution")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .command = getString(item, "command") orelse "" }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, id, "shell", input, parent);
        return finishCommand(allocator, arena, progress, owner, out, id, input, parent, getString(item, "aggregatedOutput") orelse "", item.get("exitCode"), item);
    }
    if (std.mem.eql(u8, item_type, "fileChange")) {
        const input = try jsonOf(arena, item.get("changes"));
        if (!completed) return startStep(allocator, progress, owner, out, id, "apply_patch", input, parent);
        return finishStep(allocator, progress, owner, out, id, "apply_patch", input, parent, try changeSummary(arena, item), statusFailed(item) or statusIs(item, "declined"));
    }
    if (std.mem.eql(u8, item_type, "mcpToolCall")) {
        const name = try std.fmt.allocPrint(arena, "{s}__{s}", .{ getString(item, "server") orelse "", getString(item, "tool") orelse "" });
        const input = try jsonOf(arena, item.get("arguments"));
        if (!completed) return startStep(allocator, progress, owner, out, id, name, input, parent);
        if (getObject(item, "error")) |failure| {
            return finishStep(allocator, progress, owner, out, id, name, input, parent, getString(failure, "message") orelse "the MCP tool call failed", true);
        }
        return finishStep(allocator, progress, owner, out, id, name, input, parent, try mcpResultText(arena, item.get("result")), statusFailed(item));
    }
    if (std.mem.eql(u8, item_type, "dynamicToolCall")) {
        const tool = getString(item, "tool") orelse "tool";
        const name = if (getString(item, "namespace")) |space| try std.fmt.allocPrint(arena, "{s}__{s}", .{ space, tool }) else tool;
        const input = try jsonOf(arena, item.get("arguments"));
        if (!completed) return startStep(allocator, progress, owner, out, id, name, input, parent);
        const failed = statusFailed(item) or (if (item.get("success")) |value| value == .bool and !value.bool else false);
        return finishStep(allocator, progress, owner, out, id, name, input, parent, try mcpResultText(arena, if (item.get("contentItems")) |items| blk: {
            var wrapper: std.json.ObjectMap = .empty;
            try wrapper.put(arena, "content", items);
            break :blk std.json.Value{ .object = wrapper };
        } else null), failed);
    }
    if (std.mem.eql(u8, item_type, "webSearch")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .query = getString(item, "query") orelse "" }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, id, "web_search", input, parent);
        return finishStep(allocator, progress, owner, out, id, "web_search", input, parent, getString(item, "query") orelse "", false);
    }
    if (std.mem.eql(u8, item_type, "imageView")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .path = getString(item, "path") orelse "" }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, id, "view_image", input, parent);
        return finishStep(allocator, progress, owner, out, id, "view_image", input, parent, getString(item, "path") orelse "", false);
    }
    if (std.mem.eql(u8, item_type, "collabAgentToolCall")) {
        const call = readCollab(arena, item, .app_server) orelse return;
        return appendCollab(allocator, arena, progress, owner, out, id, call, completed, agent);
    }
    if (std.mem.eql(u8, item_type, "subAgentActivity")) {
        const working = progress.agentOn(getString(item, "agentThreadId") orelse return) orelse return;
        return appendNews(allocator, out, working, .working, getString(item, "kind") orelse "working");
    }
    if (std.mem.eql(u8, item_type, "contextCompaction")) {
        if (agent != null or !completed) return;
        return appendStderr(allocator, out, "Codex compacted the conversation to fit its context");
    }
    return appendGenericStep(allocator, arena, progress, owner, out, id, item_type, item, completed, parent);
}

// ─── Sub-agents ─────────────────────────────────────────────────────────────

/// A sub-agent call, read from either shape.
const Collab = struct {
    /// The model's tool, in snake case: `spawn_agent`, `wait_agent`,
    /// `send_input`, `resume_agent`, `close_agent`, …
    tool: []const u8,
    receivers: []const []const u8,
    prompt: []const u8,
    /// Each receiver's `{status, message}` (snake or camel status).
    states: ?std.json.ObjectMap,
    failed: bool,
};

const Shape = enum { exec, app_server };

/// `collab_tool_call` (exec: `tool`, `receiver_thread_ids`, `prompt`,
/// `agents_states`, `status`) or `collabAgentToolCall` (app-server: the same
/// in camel case, `tool` too: `spawnAgent`, `wait`, `sendInput`, …).
fn readCollab(arena: Allocator, item: std.json.ObjectMap, shape: Shape) ?Collab {
    const raw_tool = getString(item, "tool") orelse return null;
    const receivers_value = item.get(if (shape == .exec) "receiver_thread_ids" else "receiverThreadIds");
    var receivers: std.ArrayList([]const u8) = .empty;
    if (receivers_value) |value| if (value == .array) {
        for (value.array.items) |entry| if (entry == .string) receivers.append(arena, entry.string) catch return null;
    };
    return .{
        .tool = snakeTool(arena, raw_tool) catch return null,
        .receivers = receivers.items,
        .prompt = getString(item, "prompt") orelse "",
        .states = getObject(item, if (shape == .exec) "agents_states" else "agentsStates"),
        .failed = statusFailed(item),
    };
}

/// `spawnAgent` → `spawn_agent`; `wait` → `wait_agent` (the model's name for it).
fn snakeTool(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, raw, "wait")) return "wait_agent";
    var out: std.ArrayList(u8) = .empty;
    for (raw) |char| {
        if (std.ascii.isUpper(char)) {
            try out.append(arena, '_');
            try out.append(arena, std.ascii.toLower(char));
        } else try out.append(arena, char);
    }
    return out.items;
}

/// How a sub-agent stands, from a state's `status` in either spelling.
fn standing(status: []const u8) enum { working, done, failed } {
    if (std.mem.eql(u8, status, "completed")) return .done;
    if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "pending_init") or std.mem.eql(u8, status, "pendingInit")) return .working;
    return .failed;
}

/// **A sub-agent call → the folded sub-agent cards** (`editor/chat_subagents.zig`,
/// the cards Claude Code's subagents get):
/// - `spawn_agent` is the card: a `tool_use` when it starts; when it ends,
///   a `subagent` `started` (with the task) per spawned agent, and a
///   `tool_result` that leaves the card working (`async_launched`).
/// - every other call on an agent this turn spawned is a step of THAT agent's
///   card, one per agent it names (`<call>/<thread>`). A follow-up
///   (`send_input`, …) or a `resume_agent` is logged when it starts; an
///   ended card works again (`resumed`) only when the agent takes the
///   follow-up up: its own turn begins (app-server), or the call went
///   through (exec). A refused follow-up, or a resume with none, leaves the
///   card as it was; the state such a call reports is from before it. One
///   that waits on or closes an agent
///   (`wait_agent`, `close_agent`, …) is logged when it ends, for each agent it
///   says something of, and their states tell each one's end (`done` /
///   `failed`, once): logged at its start, a wait would be the last step of
///   every agent it waits on.
/// - a call that names no agent of this turn is a card of its own.
/// `agent` is the sub-agent that made the call (app-server), whose card its
/// call and any agent it spawns fold under; null for the main agent's.
fn appendCollab(
    allocator: Allocator,
    arena: Allocator,
    progress: *TextProgress,
    owner: Allocator,
    out: *std.ArrayList(api.Event),
    card: []const u8,
    call: Collab,
    completed: bool,
    agent: ?*TextProgress.Agent,
) ParseError!void {
    const own_parent = if (agent) |found| found.call else "";
    if (std.mem.eql(u8, call.tool, "spawn_agent")) {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .prompt = call.prompt }, .{});
        if (!completed) return startStep(allocator, progress, owner, out, card, call.tool, input, own_parent);
        if (call.failed or call.receivers.len == 0) {
            return finishStep(allocator, progress, owner, out, card, call.tool, input, own_parent, "the sub-agent did not start", true);
        }
        _ = try startStepOnce(allocator, progress, owner, out, card, call.tool, input, own_parent);
        // A sub-agent's own sub-agents work under its card.
        const root = if (agent) |found| found.call else card;
        for (call.receivers) |thread| {
            const spawned = try progress.addAgent(owner, thread, root, agent != null);
            if (agent == null) {
                try appendSubagent(allocator, out, .{ .parent_id = root, .agent_id = spawned.thread, .what = .started, .text = call.prompt, .kind = subagent_kind });
            }
        }
        return appendToolResultFull(allocator, out, card, "started", false, own_parent, agent == null);
    }

    const follow_up = std.mem.eql(u8, call.tool, "send_input") or
        std.mem.eql(u8, call.tool, "send_message") or std.mem.eql(u8, call.tool, "followup_task");
    const wakes = follow_up or std.mem.eql(u8, call.tool, "resume_agent");
    const input = if (call.prompt.len > 0) try std.json.Stringify.valueAlloc(arena, .{ .message = call.prompt }, .{}) else "{}";
    var named: usize = 0;
    for (call.receivers) |thread| {
        const target = progress.agentOn(thread) orelse continue;
        named += 1;
        const step = try std.fmt.allocPrint(arena, "{s}/{s}", .{ card, thread });
        if (!completed) {
            if (wakes) _ = try startStepOnce(allocator, progress, owner, out, step, call.tool, input, target.call);
            continue;
        }
        const state = if (call.states) |states| (if (states.get(thread)) |value| (if (value == .object) value.object else null) else null) else null;
        const status = if (state) |found| getString(found, "status") orelse "" else "";
        const message = if (state) |found| getString(found, "message") orelse "" else "";
        const line = if (status.len == 0)
            (if (call.failed) "failed" else "done")
        else if (message.len > 0)
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ status, message })
        else
            status;
        try finishStep(allocator, progress, owner, out, step, call.tool, input, target.call, line, call.failed);
        if (wakes) {
            // exec shows no sub-agent's turn: a follow-up that went through
            // is the agent working again. The app-server shows it begin
            // (`turn/started`), which is when the card works again.
            if (follow_up and !call.failed and progress.main_thread == null) try wake(allocator, out, target, "follow-up");
            continue;
        }
        if (status.len == 0) continue;
        switch (standing(status)) {
            .working => {},
            // While its own turn runs, that turn's end tells it (Codex 0.166
            // can answer a wait with the state from before a follow-up).
            // Only the app-server shows that turn: through exec (a folder not
            // trusted), such a wait still ends the card early.
            .done => if (!target.busy) try tellEnd(allocator, out, target, .done, message),
            .failed => try tellEnd(allocator, out, target, .failed, if (message.len > 0) message else statusWords(status)),
        }
    }
    if (named > 0) return;
    // An agent of an earlier turn, or none: a card of its own.
    const own_input = try std.json.Stringify.valueAlloc(arena, .{ .targets = call.receivers, .message = call.prompt }, .{});
    if (!completed) return startStep(allocator, progress, owner, out, card, call.tool, own_input, own_parent);
    return finishStep(allocator, progress, owner, out, card, call.tool, own_input, own_parent, if (call.failed) "failed" else "done", call.failed);
}

/// An agent that had ended takes up new work (a follow-up): its card works again.
fn wake(allocator: Allocator, out: *std.ArrayList(api.Event), agent: *TextProgress.Agent, why: []const u8) ParseError!void {
    if (!agent.ended) return;
    agent.ended = false;
    return appendNews(allocator, out, agent, .resumed, why);
}

/// What a sub-agent's state that is not a success says on its card.
fn statusWords(status: []const u8) []const u8 {
    if (std.mem.eql(u8, status, "shutdown")) return "closed";
    if (std.mem.eql(u8, status, "not_found") or std.mem.eql(u8, status, "notFound")) return "not found";
    if (std.mem.eql(u8, status, "errored")) return "failed";
    return status;
}

/// A sub-agent's end, told once: `done` with its last words unless its card
/// already has them, or `failed` with why.
fn tellEnd(allocator: Allocator, out: *std.ArrayList(api.Event), agent: *TextProgress.Agent, what: api.SubagentWhat, words: []const u8) ParseError!void {
    if (agent.ended) return;
    agent.ended = true;
    const text = if (what == .done and std.mem.eql(u8, std.mem.trim(u8, words, " \t\r\n"), std.mem.trim(u8, agent.said, " \t\r\n"))) "" else words;
    return appendNews(allocator, out, agent, what, text);
}

/// The main turn ended: every sub-agent still working stops with it.
fn endOpenAgents(allocator: Allocator, progress: *TextProgress, out: *std.ArrayList(api.Event)) ParseError!void {
    for (progress.agents.items) |*agent| try tellEnd(allocator, out, agent, .failed, stopped_with_turn);
}

fn appendNews(allocator: Allocator, out: *std.ArrayList(api.Event), agent: *const TextProgress.Agent, what: api.SubagentWhat, text: []const u8) ParseError!void {
    if (agent.nested) return;
    return appendSubagent(allocator, out, .{ .parent_id = agent.call, .agent_id = agent.thread, .what = what, .text = text });
}

fn appendSubagent(allocator: Allocator, out: *std.ArrayList(api.Event), news: api.Subagent) ParseError!void {
    const parent_id = try allocator.dupe(u8, news.parent_id);
    errdefer allocator.free(parent_id);
    const agent_id = try allocator.dupe(u8, news.agent_id);
    errdefer allocator.free(agent_id);
    const text = try allocator.dupe(u8, news.text);
    errdefer allocator.free(text);
    const kind = try allocator.dupe(u8, news.kind);
    errdefer allocator.free(kind);
    try out.append(allocator, .{ .subagent = .{ .parent_id = parent_id, .agent_id = agent_id, .what = news.what, .text = text, .kind = kind } });
}

// ─── Steps ──────────────────────────────────────────────────────────────────

/// **Any other item is a step**, named by its kind, so nothing Codex does
/// is silent: its fields are the input, its status the answer.
fn appendGenericStep(
    allocator: Allocator,
    arena: Allocator,
    progress: *TextProgress,
    owner: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    item_type: []const u8,
    item: std.json.ObjectMap,
    completed: bool,
    parent: []const u8,
) ParseError!void {
    const input = try otherFields(arena, item);
    if (!completed) return startStep(allocator, progress, owner, out, id, item_type, input, parent);
    const failed = statusFailed(item);
    return finishStep(allocator, progress, owner, out, id, item_type, input, parent, if (failed) "failed" else getString(item, "status") orelse "done", failed);
}

/// A step's card, once per item (an `item.updated` makes no second one).
fn startStep(allocator: Allocator, progress: *TextProgress, owner: Allocator, out: *std.ArrayList(api.Event), id: []const u8, name: []const u8, input: []const u8, parent: []const u8) ParseError!void {
    _ = try startStepOnce(allocator, progress, owner, out, id, name, input, parent);
}

fn startStepOnce(allocator: Allocator, progress: *TextProgress, owner: Allocator, out: *std.ArrayList(api.Event), id: []const u8, name: []const u8, input: []const u8, parent: []const u8) ParseError!bool {
    if (!try progress.noteStarted(owner, id)) return false;
    try appendToolUseRaw(allocator, out, id, name, input, parent);
    return true;
}

/// A step's answer, after its card (made now if its start never came).
fn finishStep(allocator: Allocator, progress: *TextProgress, owner: Allocator, out: *std.ArrayList(api.Event), id: []const u8, name: []const u8, input: []const u8, parent: []const u8, content: []const u8, is_error: bool) ParseError!void {
    _ = try startStepOnce(allocator, progress, owner, out, id, name, input, parent);
    return appendToolResultFull(allocator, out, id, content, is_error, parent, false);
}

/// A command's answer: its output; `declined` (nothing ran, `exit_code`
/// null) is a failure the card must name, not a silent success with no output.
fn finishCommand(allocator: Allocator, arena: Allocator, progress: *TextProgress, owner: Allocator, out: *std.ArrayList(api.Event), id: []const u8, input: []const u8, parent: []const u8, output: []const u8, exit_code: ?std.json.Value, item: std.json.ObjectMap) ParseError!void {
    if (statusIs(item, "declined")) {
        const text = if (output.len > 0)
            try std.fmt.allocPrint(arena, "declined: the command did not run\n{s}", .{output})
        else
            "declined: the command did not run";
        return finishStep(allocator, progress, owner, out, id, "shell", input, parent, text, true);
    }
    const failed = if (exit_code) |code| code == .integer and code.integer != 0 else false;
    return finishStep(allocator, progress, owner, out, id, "shell", input, parent, output, failed or statusFailed(item));
}

fn appendThinking(allocator: Allocator, out: *std.ArrayList(api.Event), id: []const u8, text: []const u8) ParseError!void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const text_copy = try allocator.dupe(u8, text);
    errdefer allocator.free(text_copy);
    try out.append(allocator, .{ .thinking = .{ .id = id_copy, .text = text_copy } });
}

fn appendStderr(allocator: Allocator, out: *std.ArrayList(api.Event), message: []const u8) ParseError!void {
    const copy = try allocator.dupe(u8, message);
    errdefer allocator.free(copy);
    try out.append(allocator, .{ .stderr_line = copy });
}

/// A `todo_list` item's `items` (`[{"text":…,"completed":bool}]`) → one
/// `Event.todo` carrying the whole list. Entries that are not objects with a
/// text are skipped rather than failing the line.
fn appendTodo(allocator: Allocator, out: *std.ArrayList(api.Event), id: []const u8, items_value: ?std.json.Value) ParseError!void {
    return appendSteps(allocator, out, id, items_value, "text", "completed");
}

/// `turn/plan/updated`'s `plan` (`[{"step":…,"status":"completed"|…}]`) →
/// one `Event.todo` with the whole list.
fn appendPlan(allocator: Allocator, out: *std.ArrayList(api.Event), id: []const u8, plan: ?std.json.Value) ParseError!void {
    return appendSteps(allocator, out, id, plan, "step", "status");
}

fn appendSteps(allocator: Allocator, out: *std.ArrayList(api.Event), id: []const u8, items_value: ?std.json.Value, text_key: []const u8, done_key: []const u8) ParseError!void {
    var items: std.ArrayList(api.TodoItem) = .empty;
    errdefer {
        for (items.items) |entry| allocator.free(entry.text);
        items.deinit(allocator);
    }
    if (items_value) |value| if (value == .array) {
        for (value.array.items) |entry| {
            if (entry != .object) continue;
            const text = getString(entry.object, text_key) orelse continue;
            const done = if (entry.object.get(done_key)) |flag| switch (flag) {
                .bool => |yes| yes,
                .string => |status| std.mem.eql(u8, status, "completed"),
                else => false,
            } else false;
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
                const text = if (block == .object and (std.mem.eql(u8, kind, "text") or std.mem.eql(u8, kind, "inputText"))) getString(block.object, "text") else null;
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

/// "add a.zig, update b.zig" for a `file_change` item. A change's `kind` is
/// a word (exec) or `{"type": word}` (app-server).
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
        const kind = getString(change, "kind") orelse if (getObject(change, "kind")) |object| getString(object, "type") orelse "change" else "change";
        out.writer.print("{s} {s}", .{ kind, getString(change, "path") orelse "?" }) catch return error.OutOfMemory;
    }
    return out.written();
}

/// A value as JSON text ("{}" for none).
fn jsonOf(arena: Allocator, value: ?std.json.Value) ParseError![]const u8 {
    const found = value orelse return "{}";
    return std.json.Stringify.valueAlloc(arena, found, .{}) catch error.OutOfMemory;
}

/// An item's fields but its `id`, `type` and `status`, as a JSON object: a
/// step's input when the item has no input of its own.
fn otherFields(arena: Allocator, item: std.json.ObjectMap) ParseError![]const u8 {
    var copy: std.json.ObjectMap = .empty;
    var iterator = item.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "status")) continue;
        try copy.put(arena, key, entry.value_ptr.*);
    }
    return jsonOf(arena, .{ .object = copy });
}

/// The strings of an array joined with blank lines ("" for none).
fn joinStrings(arena: Allocator, value: ?std.json.Value) ParseError![]const u8 {
    const found = value orelse return "";
    if (found != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (found.array.items) |entry| {
        if (entry != .string or entry.string.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, entry.string);
    }
    return out.items;
}

fn appendToolUseRaw(
    allocator: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    name: []const u8,
    input_json: []const u8,
    parent: []const u8,
) ParseError!void {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const input_copy = try allocator.dupe(u8, input_json);
    errdefer allocator.free(input_copy);
    const parent_copy = try allocator.dupe(u8, parent);
    errdefer allocator.free(parent_copy);
    try out.append(allocator, .{ .tool_use = .{ .id = id_copy, .name = name_copy, .input_json = input_copy, .parent_id = parent_copy } });
}

fn appendToolResultFull(
    allocator: Allocator,
    out: *std.ArrayList(api.Event),
    id: []const u8,
    content: []const u8,
    is_error: bool,
    parent: []const u8,
    async_launched: bool,
) ParseError!void {
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    const content_copy = try allocator.dupe(u8, content);
    errdefer allocator.free(content_copy);
    const parent_copy = try allocator.dupe(u8, parent);
    errdefer allocator.free(parent_copy);
    try out.append(allocator, .{ .tool_result = .{
        .tool_use_id = id_copy,
        .content = content_copy,
        .is_error = is_error,
        .parent_id = parent_copy,
        .async_launched = async_launched,
    } });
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
