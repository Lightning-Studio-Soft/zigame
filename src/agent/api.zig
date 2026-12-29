//! The agent-host contract (docs/ARCHITECTURE.md "Agent host"): the
//! editor's chat pane hosts an external coding-agent CLI as a child process and
//! talks to it over stdio. This file is the provider-agnostic vocabulary; each
//! provider is an adapter implementing `AgentHost` and producing `Event`s the
//! chat pane renders with `ds.chat.*`: `claude.ClaudeHost` (Claude Code),
//! `codex.CodexHost` (OpenAI Codex CLI) and `gemini.GeminiHost` (Google's
//! Gemini CLI, and its Antigravity CLI with the table in `antigravity.zig`).
//! Providers differ in ways the UI must not hard-code -- one keeps a
//! process alive across turns, another runs one process per turn; one calls
//! our MCP `approve` tool itself, another has its host call it -- so every such
//! difference is declared in `Capabilities` and read from the host, never
//! assumed by `editor/`.
//!
//! Threading: the adapter reads the child's stdout on its own thread and queues
//! events; the editor drains them with `poll` on the frame loop. `send`,
//! `interrupt` and the answer calls are made from the frame loop. Nothing here
//! touches the engine World; agent tool calls reach the engine through the MCP
//! server, and approvals come back the same way (the `approve` host tool).
const std = @import("std");
const launch = @import("launch.zig");
const ops_api = @import("../ops/api.zig");

pub const Provider = enum { claude, codex, gemini, antigravity };

/// **The CLIs the editor offers**, in the setup card's order (Claude Code
/// first: the editor was built against it), which is also the order it picks
/// from when nobody chose (`discover.pickInstalled`): Google's two come last,
/// so neither starts ahead of Claude Code or Codex by
/// itself. A provider that is not here keeps its adapter and its tests, and
/// no door of the editor starts it: not the setup card, not the picker, not
/// `--agent`, not a saved or project choice.
pub const offered_providers = [_]Provider{ .claude, .codex, .gemini, .antigravity };

/// The offered CLIs' names, each between two `quote`s, with `separator` between
/// them: how the help, a refusal and a tool's schema say what `--agent` and
/// `set_agent_model` take.
pub fn offeredNames(comptime quote: []const u8, comptime separator: []const u8) []const u8 {
    const holder = struct {
        const names: []const u8 = build: {
            var out: []const u8 = "";
            for (offered_providers, 0..) |provider, index| {
                if (index > 0) out = out ++ separator;
                out = out ++ quote ++ @tagName(provider) ++ quote;
            }
            break :build out;
        };
    };
    return holder.names;
}

/// Whether the editor offers `provider` (`offered_providers`).
pub fn isOffered(provider: Provider) bool {
    for (offered_providers) |offered| {
        if (offered == provider) return true;
    }
    return false;
}

pub const PermissionMode = enum { default, accept_edits, plan, dont_ask, bypass };

/// What a provider's CLI can actually do. The editor reads this off the host
/// instead of testing `provider == .claude`, which is what keeps the trait
/// honest: a capability nobody declares is a capability nobody may assume. The
/// defaults describe Claude Code, so `claude.zig` needs no entry of its own.
pub const Capabilities = struct {
    /// A previous conversation can be continued by id (`SpawnConfig.resume_session_id`).
    supports_resume: bool = true,
    /// The current turn can be stopped without ending the session. When false,
    /// `interrupt` kills the turn's process and the adapter says so in a
    /// `stderr_line`; the session itself survives.
    supports_interrupt: bool = true,
    /// Permission prompts arrive through the engine's MCP `approve` tool, so the
    /// chat pane can show an approval card mid-turn. When false the CLI has no
    /// out-of-band approval hook and is run in its own sandboxed / never-ask
    /// mode instead: nothing will ever raise `Event.permission_request`.
    approvals_via_mcp: bool = true,
    /// A permission prompt carries the call's exact arguments. False: it has
    /// only the CLI's own line about the call, which a person can read on the
    /// card and a Turbo policy cannot check, so Turbo mode is refused.
    exact_calls: bool = true,
    /// How the provider names a tool of the engine's MCP server in its stream
    /// (`tool_use.name`), so the chat pane can shorten it for display.
    tool_name_prefix: []const u8 = "mcp__zigame__",
    /// The provider reports whether the MCP server connected (`Event.init`'s
    /// `mcp_connected` is observed). When false that field only reflects that
    /// the adapter configured the server, not that the CLI reached it.
    reports_mcp_status: bool = true,
    /// Assistant text arrives as `text_delta` while it is generated. When false
    /// the chat pane only gets whole `assistant_text` messages.
    streams_text: bool = true,
    /// `Event.result.cost_usd` is a real number. When false the provider does
    /// not report cost and the field is always 0.
    reports_cost: bool = true,
    /// A plan turn (`Turn.plan`) can end in a plan the person approves: the
    /// CLI asks to leave its plan mode through the engine's `approve` tool
    /// (Claude Code's `ExitPlanMode`), which the chat shows as the plan card.
    /// False: the chat does not offer "Plan first", and `send` refuses a plan
    /// turn rather than pretending to run one.
    plan_turns: bool = true,
    /// A `question` event (a structured multiple-choice ask) can occur.
    supports_questions: bool = true,
    /// Human-readable provider name for the chat pane's status line.
    display_name: []const u8 = "Claude Code",
    /// The CLI can run one turn with no write permission at all
    /// (`Turn.read_only`), which is what Explain needs. False: the chat does
    /// not offer Explain, and `send` refuses a read-only turn.
    read_only_turns: bool = true,
    /// The CLI can begin a turn nobody sent, when something it left running
    /// ends (`Event.result.background`): its first words or call are what says
    /// that a turn runs.
    starts_own_turns: bool = true,
    /// It has no way to leave a project's own settings out, so it starts only
    /// in a trusted one (`SpawnConfig.project_settings`).
    needs_trust: bool = false,
};

/// How to start a session. `executable` is an absolute path found by `discover`.
pub const SpawnConfig = struct {
    provider: Provider,
    executable: []const u8,
    /// The project directory (the CLI's working directory; it reads the project's
    /// CLAUDE.md / .mcp.json from here).
    cwd: []const u8,
    /// The engine's MCP endpoint, e.g. "http://127.0.0.1:51800/mcp".
    mcp_url: []const u8,
    /// Resume this session id when set (persisted per project in .zigame/agent.json).
    resume_session_id: ?[]const u8 = null,
    permission_mode: PermissionMode = .default,
    /// Tool patterns pre-approved without a prompt, e.g. "Read", "mcp__zigame__spawn".
    allowed_tools: []const []const u8 = &.{},
    /// **Tools the person always denies**, each under the CLI's own
    /// name ("Bash", "mcp__zigame__run_lua"): Claude Code gets
    /// `--disallowedTools`, which holds in every permission mode.
    disallowed_tools: []const []const u8 = &.{},
    /// Standing instructions appended to the provider's system prompt (a file path).
    system_prompt_file: ?[]const u8 = null,
    /// **A file that says what is approved in place of the command line** (Claude Code:
    /// `claude_settings.zig`, just written with `allowed_tools` and the lanes' hooks in it).
    /// Null: they are on the line.
    settings_file: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// The reasoning effort the person chose (`models.isEffortSafe`), passed in
    /// the CLI's own setting: Claude Code `--effort <level>`, Codex `-c
    /// model_reasoning_effort="<level>"`, Antigravity `thought_level` in its
    /// open session; Gemini takes none. Null leaves the CLI on its own.
    effort: ?[]const u8 = null,
    /// Route permission prompts to the engine's MCP `approve` tool so the chat can
    /// show an approval card (Claude: `--permission-prompt-tool mcp__zigame__approve`).
    approvals_via_mcp: bool = true,
    /// **The project's own agent settings may load** (docs/PRIVACY.md →
    /// "Trusting a project"). False for a folder the person opened without
    /// trusting: nothing the project's files declare may run. Claude Code
    /// gets `--setting-sources user` — no project or local settings, so no
    /// hooks, no `env`, no permission rules and no `.mcp.json` approvals
    /// (`--strict-mcp-config` is always passed) — and Codex
    /// `--ignore-user-config --ignore-rules`, because its project layer is
    /// switched on by the trust table in the user's own config. Gemini and
    /// Antigravity cannot be told to leave a project's files out: they do not
    /// start at all.
    project_settings: bool = true,
    /// **The person's own set-up of the agent** (its folder, variables, arguments); null
    /// starts it as it is found. Borrowed for the call: a host that starts programs later
    /// holds one of its own (`SetUp.retain`).
    set_up: ?*launch.SetUp = null,
};

pub const Attachment = struct {
    /// "image/png" for screenshots; the adapter embeds the file as a base64 image
    /// block when the provider supports it, else mentions the path.
    mime_type: []const u8,
    path: []const u8,
};

pub const Turn = struct {
    text: []const u8,
    attachments: []const Attachment = &.{},
    /// **A turn that may change nothing** (Explain):
    /// enforced by the turn's tool permissions, never by asking
    /// nicely. Claude Code switches the session to `plan` mode for the turn
    /// and back after its result; Codex runs the turn's process in the
    /// `read-only` sandbox; Antigravity's host refuses everything but reads; a
    /// provider that cannot (`Capabilities.read_only_turns` false) refuses the
    /// turn. The engine refuses every
    /// mutating MCP tool while one runs as well (`AgentSession.toolGate`).
    read_only: bool = false,
    /// **A plan turn** ("Plan first"): it runs
    /// exactly like a `read_only` one — the CLI in its plan mode, the engine's
    /// gate closed — until the agent asks to leave plan mode with its plan
    /// (`permission_request` for `plan_tool_name`). The person's Approve on
    /// the plan card is what opens the gate for the rest of the turn; Reject
    /// keeps it shut. Implies `read_only` until then. A provider without
    /// `Capabilities.plan_turns` refuses it (`error.PlanUnsupported`).
    plan: bool = false,
};

/// The tool a CLI calls to leave plan mode with its plan, which the approve
/// bridge turns into the plan card instead of refusing it (Claude Code's
/// `ExitPlanMode`; its input is `{"plan": "<markdown>"}`).
pub const plan_tool_name = "ExitPlanMode";

/// **What a read-only or plan turn still lets the agent do on the main copy**:
/// make a lane and start a session in it, so it can try things while it
/// plans. Every other write to the main copy stays refused; a call routed to a
/// lane is the lane's (`mcp/tools.zig` → `gateRefusal`). Bare engine names.
pub const read_only_turn_lane_tools = [_][]const u8{ "lane_new", "lane_agent" };

/// Whether a read-only or plan turn lets `name` (a bare engine tool name) act
/// on the main copy although it writes: one of `read_only_turn_lane_tools`.
pub fn makesLaneInReadOnlyTurn(name: []const u8) bool {
    for (read_only_turn_lane_tools) |tool| {
        if (std.mem.eql(u8, tool, name)) return true;
    }
    return false;
}

/// Tokens ONE turn used, as the CLI reported them. Every count is what the CLI
/// said; nothing is estimated here.
pub const Usage = struct {
    /// Every prompt token the turn sent, cached or not.
    input_tokens: u64 = 0,
    /// Of `input_tokens`, those served from the provider's prompt cache.
    cached_input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    /// Input and output together — the one number a caption shows.
    pub fn total(self: Usage) u64 {
        return self.input_tokens +| self.output_tokens;
    }
};

/// One more picture of a tool result (`Event.tool_result.more_images`): its
/// file's bytes, and the line of text before it ("" when there is none).
pub const ResultImage = struct { image: []const u8, caption: []const u8 = "" };

/// One event from the agent stream. Text slices are owned by the event and freed
/// with `freeEvents`.
pub const Event = union(enum) {
    /// The session started (Claude: `system/init`).
    init: struct {
        session_id: []const u8,
        model: []const u8,
        /// Whether the engine's MCP server reported connected.
        mcp_connected: bool,
        tool_count: u32,
        /// The conversation asked for (`SpawnConfig.resume_session_id`) could
        /// not be gone on with, and this is a fresh one in its place.
        started_over: bool = false,
    },
    /// A fragment of assistant text as it streams.
    text_delta: []const u8,
    /// A complete assistant message (also emitted after the deltas).
    assistant_text: []const u8,
    /// The agent invoked a tool (before the result). `parent_id` is the main
    /// agent's `Agent` call a subagent made it under ("" for the main agent's
    /// own).
    tool_use: struct { id: []const u8, name: []const u8, input_json: []const u8, parent_id: []const u8 = "" },
    /// A tool finished. `image` is the first picture the result carried (the
    /// engine's `screenshot`, a PNG the agent read) as its file's bytes, decoded
    /// from the stream's base64 — empty when it carried none — and
    /// `image_caption` the line of text right before it, when there is one;
    /// `more_images` are the pictures after it, in their order. All owned like
    /// the strings. The chat shows them side by side.
    tool_result: struct {
        tool_use_id: []const u8,
        content: []const u8,
        is_error: bool,
        image: []const u8 = "",
        image_caption: []const u8 = "",
        more_images: []const ResultImage = &.{},
        parent_id: []const u8 = "",
        /// The `Agent` call's own result when its subagent went on in the
        /// background (Claude Code's `tool_use_result.status:
        /// "async_launched"`), or a `SendMessage`'s that set a finished one
        /// to work again (`resumedAgentId`): the subagent is still working.
        async_launched: bool = false,
    },
    /// The provider asked for permission through the engine's `approve` tool; the
    /// chat pane shows an approval card and answers with `answerPermission`.
    permission_request: struct { id: []const u8, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8 },
    /// The agent asked the user a structured question (AskUserQuestion); answer
    /// with `answerQuestion`.
    question: struct { id: []const u8, questions_json: []const u8 },
    /// The turn ended.
    result: struct {
        ok: bool,
        text: []const u8,
        num_turns: u32,
        /// **The provider's RUNNING total for the conversation**, in USD — not
        /// this turn's. Claude Code's own schema (2.1.283) says so of
        /// `total_cost_usd`: cumulative across the turns of a streaming
        /// session, continued from the transcript on a resume, zeroed on a
        /// crash result. 0 when the provider reports no money
        /// (`Capabilities.reports_cost`). What one turn cost is
        /// `turn_cost_usd`.
        cost_usd: f64,
        duration_ms: u64,
        session_id: []const u8,
        /// Tokens THIS turn used, when the CLI reports them per turn (Codex's
        /// `turn.completed.usage`; Claude Code's `model_usage_since_last_result`,
        /// every model's and every subagent's tokens since the last result, else
        /// its main-loop `usage`). Null when it reports none.
        usage: ?Usage = null,
        /// What THIS turn cost, in USD: this result's running total minus the
        /// last one's (`turn_usage.Meter`). Adapters leave it null; the
        /// editor's session fills it in, because only it knows the total a
        /// resumed conversation had reached. Null when it cannot be known —
        /// never a guess.
        turn_cost_usd: ?f64 = null,
        /// **The turn stopped at its step limit** (Claude Code's
        /// `error_max_turns`, the editor's `--max-turns`), not because the
        /// agent failed: the chat says which limit and offers to carry on.
        turn_limit: bool = false,
        /// **The turn stopped at its money limit** (Claude Code's
        /// `error_max_budget_usd`, a Turbo run's `--max-budget-usd`).
        budget_limit: bool = false,
        /// **A turn the CLI started on its own**: a background subagent finished
        /// and the main agent was told (Claude Code's `origin.kind:
        /// "task-notification"`), or a command did (Antigravity CLI). No
        /// message of the person's started it.
        background: bool = false,
        /// Subagents still working when this turn ended (Claude Code's
        /// `subagent_stats`: spawned less completed and failed). Each one that
        /// finishes starts a turn of its own.
        subagents: u32 = 0,
    },
    /// The provider is retrying an API call (Claude: `system/api_retry`).
    retry: struct { attempt: u32, max_retries: u32, error_kind: []const u8 },
    /// A line the child wrote to stderr (shown in the log drawer).
    stderr_line: []const u8,
    /// The agent's reasoning, apart from its answer (Codex `reasoning`
    /// items): the chat shows it as a collapsed "thinking" card. `id` is the
    /// provider's item id; another event with the same id replaces the text.
    thinking: struct { id: []const u8, text: []const u8 },
    /// The agent's plan as a checklist (Codex `todo_list`, which its
    /// `update_plan` tool writes): the WHOLE list every time, so another event
    /// with the same `id` updates the one card in place.
    todo: struct { id: []const u8, items: []const TodoItem },
    /// **A subagent's news** (Claude Code's `Agent` calls, each a lane's work:):
    /// it started, said something, used a
    /// tool, or ended. Its tool calls are `tool_use` / `tool_result` with
    /// `parent_id` set.
    subagent: Subagent,
    /// The child process exited; no more events will follow.
    ///
    /// `reason` is why in plain words, when the adapter knows: it would not or
    /// could not start the CLI here, or the CLI is not signed in. "" otherwise.
    exited: struct { code: i32, reason: []const u8 = "" },
};

/// What a `subagent` event says happened.
pub const SubagentWhat = enum {
    /// It started (`text` is what the main agent called it, `kind` its type).
    started,
    /// It wrote words of its own (`text`).
    said,
    /// It is working (`text` is the tool it last used).
    working,
    /// It took up new work after it had ended: a follow-up the main agent
    /// sent it (Codex's `send_input`; `text` says what woke it).
    resumed,
    /// It finished (`text` is its summary).
    done,
    /// It failed or was stopped (`text` is what it said, if anything).
    failed,
};

/// One `subagent` event; strings are owned like every event's.
pub const Subagent = struct {
    /// The main agent's `Agent` call it runs under (`parent_tool_use_id`).
    parent_id: []const u8,
    /// Its own id (Claude Code's `agent_id` / `task_id`), "" when the line
    /// did not say.
    agent_id: []const u8 = "",
    what: SubagentWhat,
    text: []const u8 = "",
    /// Its type, on `started` ("lane").
    kind: []const u8 = "",
};

/// One step of a `todo` plan. Codex reports only done or not done: a step it
/// marked in progress arrives as not done.
pub const TodoItem = struct {
    text: []const u8,
    done: bool,
};

pub const PermissionDecision = union(enum) {
    /// Run the tool; `updated_input_json` is the (possibly modified) input, `null`
    /// keeps the original. `persist` is the card's **Always allow**: the
    /// editor's session remembers it in the per-user store
    /// (`project/permissions.zig`) and answers the tool from it from then
    /// on; the CLI is sent the same allow as Allow once, and no provider writes
    /// a rule of its own (nothing goes into the project's `.claude/`).
    /// `leave_plan_mode` is the plan card's Approve: the reply also tells the
    /// CLI to leave its plan mode for the mode it was spawned in (Claude Code:
    /// a `setMode` permission update), so the rest of the turn may write.
    allow: struct { updated_input_json: ?[]const u8 = null, persist: bool = false, leave_plan_mode: bool = false },
    /// Block the tool; `message` is shown to the agent (it may adjust).
    deny: struct { message: []const u8 },
};

pub const Error = error{
    /// The executable is missing or not runnable.
    NotInstalled,
    /// The child could not be spawned or its pipes set up.
    SpawnFailed,
    /// The child is not running.
    NotRunning,
    /// A write to the child's stdin failed.
    WriteFailed,
    /// The answer references an unknown request id.
    UnknownRequest,
    /// A read-only turn was asked of a CLI that cannot enforce one
    /// (`Capabilities.read_only_turns`).
    ReadOnlyUnsupported,
    /// A plan turn was asked of a CLI with no plan step the editor can show
    /// (`Capabilities.plan_turns`).
    PlanUnsupported,
    /// The person has not answered the project's trust card yet
    /// (docs/PRIVACY.md → "Trusting a project"): no CLI starts in the folder
    /// until they do.
    TrustPending,
    /// The account the person chose for this agent can't be used
    /// (`editor/session_accounts.zig`): no other is started in its place.
    AccountStopped,
    OutOfMemory,
};

pub const AgentHost = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Declared once per provider (a value, not a call: it never varies per
        /// instance). Defaults describe Claude Code.
        capabilities: Capabilities = .{},
        spawn: *const fn (ctx: *anyopaque, config: SpawnConfig) Error!void,
        /// Queue a user turn. Returns when the message is handed to the child.
        send: *const fn (ctx: *anyopaque, turn: Turn) Error!void,
        /// Stop the current turn without ending the session.
        interrupt: *const fn (ctx: *anyopaque) Error!void,
        answerPermission: *const fn (ctx: *anyopaque, request_id: []const u8, decision: PermissionDecision) Error!void,
        /// `answers_json` follows the provider's shape (Claude: `{"questions": [...], "answers": {...}}`).
        answerQuestion: *const fn (ctx: *anyopaque, request_id: []const u8, answers_json: []const u8) Error!void,
        /// Drain queued events (frame loop). Caller frees with `freeEvents`.
        poll: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]Event,
        freeEvents: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, events: []Event) void,
        isRunning: *const fn (ctx: *anyopaque) bool,
        /// End the session (close stdin, wait, kill after a grace period).
        stop: *const fn (ctx: *anyopaque) void,
    };

    /// What this provider can do (see `Capabilities`).
    pub fn capabilities(self: AgentHost) Capabilities {
        return self.vtable.capabilities;
    }
    pub fn spawn(self: AgentHost, config: SpawnConfig) Error!void {
        return self.vtable.spawn(self.ctx, config);
    }
    pub fn send(self: AgentHost, turn: Turn) Error!void {
        return self.vtable.send(self.ctx, turn);
    }
    pub fn interrupt(self: AgentHost) Error!void {
        return self.vtable.interrupt(self.ctx);
    }
    pub fn answerPermission(self: AgentHost, request_id: []const u8, decision: PermissionDecision) Error!void {
        return self.vtable.answerPermission(self.ctx, request_id, decision);
    }
    pub fn answerQuestion(self: AgentHost, request_id: []const u8, answers_json: []const u8) Error!void {
        return self.vtable.answerQuestion(self.ctx, request_id, answers_json);
    }
    pub fn poll(self: AgentHost, allocator: std.mem.Allocator) Error![]Event {
        return self.vtable.poll(self.ctx, allocator);
    }
    pub fn freeEvents(self: AgentHost, allocator: std.mem.Allocator, events: []Event) void {
        return self.vtable.freeEvents(self.ctx, allocator, events);
    }
    pub fn isRunning(self: AgentHost) bool {
        return self.vtable.isRunning(self.ctx);
    }
    pub fn stop(self: AgentHost) void {
        return self.vtable.stop(self.ctx);
    }
};

/// Where a provider's CLI was found (or not), for the first-run sheet.
pub const Discovery = struct {
    provider: Provider,
    /// Absolute path when installed.
    executable: ?[]const u8,
    /// Version string when the executable answered `--version`.
    version: ?[]const u8,
    /// The command the first-run sheet offers to run when not installed.
    install_hint: []const u8,
    /// Not installed, but a program of its name is here: that one's path.
    other_program: ?[]const u8 = null,
    /// That program is the CLI, and cannot be used (`version` says which one it is).
    unusable: Unusable = .no,

    pub const Unusable = enum { no, does_not_start, no_answer, too_old };
};

/// Mutating engine tools a project session may still call without asking. Every
/// one of them is undoable through the checkpoint history and none of them can
/// lose work: the line is "can the person get it back", not "does it write".
/// Anything NOT here and not read-only prompts.
///
/// `play_sound` is not in this list because it does not mutate — it is picked up
/// by the read-only rule below. The editor's mixer is silent unless the user
/// asked for a device, so an approval card for it would be noise.
pub const auto_approved_mutators = [_][]const u8{
    "spawn",
    // A prefab instance is spawning several entities at once.
    "instantiate",
    "set_component",
    "remove_component",
    "load_scene",
    "play",
    "pause",
    "stop",
    "step",
    // **The agent's own playtest loop never asks** (docs/GAME_QUALITY.md,
    // shortfall 4): inject, step, look. `inject_input` queues a press for the
    // next stepped frame of the live game — no file, gone at Stop.
    // `run_tests` plays the project's tests/*.lua in the live session and
    // then puts back the world it found, unsaved edits included
    // (`run_tests_world_tests.zig`); its only writes are snapshots and, with
    // `update_golden`, golden PNGs under tests/ — files the turn's checkpoint
    // commits and Undo reverts. The rest of the loop (`eval`, `get_state`,
    // `events`, `probe_pixels`, `screenshot`) is read-only and listed below
    // by construction.
    "inject_input",
    "run_tests",
    // Those calls in one: it queues input, steps the live game and writes pictures under
    // .zigame/screenshots/, where `screenshot`'s go.
    "play_look",
    // A kit in one call, and a credit for it (docs/GAME_QUALITY.md,
    // shortfall 2): each is ONE `edit:` checkpoint Undo reverts — files the
    // person gets back. `fetch_asset` is NOT here: it downloads, so it asks.
    "import_assets",
    "credit_asset",
    // Sounds and music the engine makes (docs/AUDIO.md → "Making sounds and
    // music"): new files under assets/ (or files it made itself — never one
    // it did not: a path without a recipe is refused), each call ONE `edit:`
    // checkpoint Undo reverts; a preview writes only under .zigame/. No
    // network, no project code.
    "make_sound",
    "make_music",
    // Time controls change how the live game runs, never a file: the same
    // standing as play/pause/step. `restart_from_checkpoint` is NOT here — it
    // drops unsaved world edits, so the person approves it.
    "set_time_controls",
    "play_from_here",
    "checkpoint",
    // A level started in the live game, like `load_scene`: gone at Stop.
    // `reset_progress` is NOT here: it deletes the progress file, which no
    // checkpoint brings back, so the person approves it.
    "start_level",
    // A shipped Blender stage (docs/ASSETS.md → "A stage needs no approval;
    // a script asks"): only the engine's own script runs, headless with
    // autoexec off, on a .blend under art/ — never code inside the file nor
    // a script of the agent's (that is `blender_run`, which asks). The file
    // it changes is the turn's checkpoint's, which Undo reverts.
    "blender_stage",
    // **Project edits never ask**:
    // each changes only the live world or files inside the
    // project, and the turn's checkpoint commits it, so Undo takes it back.
    // The Windows session on the 1.0 candidate stopped its follow-ups on
    // "Allow save_scene?" three times, and the first-look recipe steered
    // around `destroy`, `rename`, `make_prefab` and `transform` (13 cards
    // before it did). What still asks
    // (`allowlist_tests.zig` names each): the shell and the web, downloads
    // (`fetch_asset`, `tripo_download`, packages), money (`tripo_generate`),
    // the game's network, native builds, publishing, signing, code the agent
    // wrote or the project ships (`run_lua`, `blender_run`,
    // `call_project_tool`), a file outside the project (`bench`'s trace),
    // git refs (`save_version`, `fork`), a repository where there is none
    // (`start_history`) and what no checkpoint brings back
    // (`load_snapshot`, `load_game`, `restart_from_checkpoint`,
    // `reset_progress`).
    "rename",
    "destroy",
    // A list of the entity edits above, all or nothing, as one edit.
    "edit_entities",
    // A Spawner's copies written into the scene as ordinary entities, one edit.
    "unpack_spawner",
    "save_scene",
    "create_scene",
    "duplicate_scene",
    "rename_scene",
    "set_start_scene",
    "set_active_scene",
    "set_variable",
    "spawn_now",
    "set_bus_volume",
    "show_screen",
    "hide_screen",
    "set_theme",
    "set_string",
    "set_input_map",
    "save_game",
    "import_asset",
    "tripo_clean",
    "tripo_import",
    "write_agent_files",
    "write_publish_workflow",
    "keep_play_changes",
    "snapshot",
    "set_net_settings",
    "set_perf_settings",
    "reparent",
    "duplicate",
    "make_prefab",
    "make_ragdoll",
    "break_now",
    "ragdoll_pose",
    "crowd_spawn",
    "crowd_damage",
    "apply_prefab",
    "revert_overrides",
    "transform",
    "select",
    "set_window_settings",
    "set_audio_settings",
    "set_rendering_settings",
    "set_metadata_settings",
    "set_physics_settings",
    "set_environment",
    "set_art_style",
    "set_snap_settings",
    "set_camera_bookmark",
    "delete_camera_bookmark",
    "set_tag_color",
    "set_publish_settings",
    "remove_package",
    "blender_export",
    "regenerate_region",
    "edit_planet",
    "edit_copies",
    "aim",
    "place",
    "make_texture",
    // A time line's file, and one in the running game (docs/STORY.md).
    "set_timeline",
    "play_timeline",
    "make_effect",
    "bake_effect",
    "make_body",
    "pose_bones",
    "blend_shapes",
    "borrow_clips",
    // **A Codex session in a lane of its own never asks**:
    // it works in a copy the main line has none of until a
    // merge, and the session's own calls ask as the main agent's do.
    "lane_agent",
};

/// The engine's MCP tools a project session may call without asking, by bare
/// name. Every provider prefixes them differently (`Capabilities.tool_name_prefix`),
/// so the prefixed lists below are derived rather than written out.
///
/// ⚠ **Derived from `ops.api.tools`, not hand-written.** The hand-written list
/// drifted: `compare`, `history`, `get_state`, `events`, `probe_pixels`,
/// `get_selection`, `list_versions`, `plan_rollback` and eight more are all
/// read-only and all prompted, so a turn that read the history asked four
/// times (gate run 2026-09-04). A tool is here when it does not mutate and does
/// not require a human, or when it is one of `auto_approved_mutators` — so a
/// new read-only tool is auto-approved by construction and a new destructive
/// one is not.
pub const engine_tool_names = buildEngineToolNames();

fn buildEngineToolNames() [engineToolCount()][]const u8 {
    const holder = struct {
        const list: [engineToolCount()][]const u8 = build: {
            @setEvalBranchQuota(100_000);
            var out: [engineToolCount()][]const u8 = undefined;
            var count: usize = 0;
            for (ops_api.tools) |tool| {
                if (!autoApproves(tool)) continue;
                out[count] = tool.name;
                count += 1;
            }
            break :build out;
        };
    };
    return holder.list;
}

fn engineToolCount() usize {
    @setEvalBranchQuota(100_000);
    var count: usize = 0;
    for (ops_api.tools) |tool| {
        if (autoApproves(tool)) count += 1;
    }
    return count;
}

/// The rule itself, in one place so the test can state it in the same words.
fn autoApproves(tool: ops_api.Tool) bool {
    // The bridge itself is never something the agent calls directly.
    if (std.mem.eql(u8, tool.name, "approve")) return false;
    if (tool.requires_user_interaction) return false;
    if (!tool.mutates) return true;
    for (auto_approved_mutators) |name| {
        if (std.mem.eql(u8, name, tool.name)) return true;
    }
    return false;
}

/// **Every engine tool an agent may call**, by bare name. Not the bridge
/// itself.
pub const every_engine_tool_name = buildEveryEngineToolName();

fn buildEveryEngineToolName() [ops_api.tools.len - 1][]const u8 {
    const holder = struct {
        const list: [ops_api.tools.len - 1][]const u8 = build: {
            @setEvalBranchQuota(100_000);
            var out: [ops_api.tools.len - 1][]const u8 = undefined;
            var count: usize = 0;
            for (ops_api.tools) |tool| {
                if (std.mem.eql(u8, tool.name, "approve")) continue;
                out[count] = tool.name;
                count += 1;
            }
            break :build out;
        };
    };
    return holder.list;
}

/// **Every engine tool a CLI would ask before**: the ones that mutate —
/// Codex 0.155 asks before every MCP tool not annotated read-only and lets a
/// read-only one through, so a session that skips every prompt approves
/// exactly these (`asking_engine_tool_names_skipped` is what is left). Not
/// the bridge.
pub const every_asking_engine_tool_name = buildEveryAskingEngineToolName();

fn buildEveryAskingEngineToolName() [askingEngineToolCount()][]const u8 {
    const holder = struct {
        const list: [askingEngineToolCount()][]const u8 = build: {
            @setEvalBranchQuota(100_000);
            var out: [askingEngineToolCount()][]const u8 = undefined;
            var count: usize = 0;
            for (ops_api.tools) |tool| {
                if (!asksFirst(tool)) continue;
                out[count] = tool.name;
                count += 1;
            }
            break :build out;
        };
    };
    return holder.list;
}

fn askingEngineToolCount() usize {
    @setEvalBranchQuota(100_000);
    var count: usize = 0;
    for (ops_api.tools) |tool| {
        if (asksFirst(tool)) count += 1;
    }
    return count;
}

/// A tool annotated `readOnlyHint = false` (`mcp/tools.zig`), not the bridge.
fn asksFirst(tool: ops_api.Tool) bool {
    return tool.mutates and !std.mem.eql(u8, tool.name, "approve");
}

/// **The engine tools that still ask while a CLI approves every other one**,
/// by bare name: what Codex's tools table names under its server's
/// `default_tools_approval_mode = "approve"` (`codex.mcp_tools_override`).
/// Every tool `engine_tool_names` leaves out, but a plain read-only one,
/// which Codex lets through on its annotations alone (`plainReadOnly`; the
/// bridge is one). Derived from the same flags, so a new read-only tool or
/// a new `auto_approved_mutators` entry costs the CLI's command line nothing,
/// and a new tool that asks is named here by construction.
pub const asking_engine_tool_names = namesWhere(asksInSession);

/// **What still asks with every prompt skipped**: neither in
/// `every_asking_engine_tool_name` nor plain read-only, so a read-only tool
/// that needs the person (`destructiveHint`), which Codex before 0.170 asks
/// before (`codex.mcp_tools_override_all`).
pub const asking_engine_tool_names_skipped = namesWhere(asksWhenSkipped);

fn asksInSession(tool: ops_api.Tool) bool {
    return !autoApproves(tool) and !plainReadOnly(tool);
}

fn asksWhenSkipped(tool: ops_api.Tool) bool {
    return !asksFirst(tool) and !plainReadOnly(tool);
}

/// Annotated `readOnlyHint = true` and `destructiveHint = false`
/// (`mcp/tools.zig` writes `!mutates` and `requires_user_interaction`):
/// Codex's default mode (`auto`) never asks before such a tool, in every
/// release from 0.146 to 0.179, so approving it changes nothing.
fn plainReadOnly(tool: ops_api.Tool) bool {
    return !tool.mutates and !tool.requires_user_interaction;
}

/// Every `ops_api.tools` name `keep` keeps, in the table's order.
fn namesWhere(comptime keep: fn (ops_api.Tool) bool) [countWhere(keep)][]const u8 {
    const holder = struct {
        const list: [countWhere(keep)][]const u8 = build: {
            @setEvalBranchQuota(100_000);
            var out: [countWhere(keep)][]const u8 = undefined;
            var count: usize = 0;
            for (ops_api.tools) |tool| {
                if (!keep(tool)) continue;
                out[count] = tool.name;
                count += 1;
            }
            break :build out;
        };
    };
    return holder.list;
}

fn countWhere(comptime keep: fn (ops_api.Tool) bool) usize {
    @setEvalBranchQuota(100_000);
    var count: usize = 0;
    for (ops_api.tools) |tool| {
        if (keep(tool)) count += 1;
    }
    return count;
}

/// The provider's own file tools a project session may use without asking: read
/// anything, edit inside the project. These names are not prefixed.
pub const file_tool_names = [_][]const u8{ "Read", "Grep", "Glob", "Edit", "Write" };

/// How many tools an allowlist holds.
pub const allowed_tools_len = file_tool_names.len + engine_tool_names.len;

// "Always allow" is not a rule any CLI keeps: until 2026-09-27 an
// `alwaysAllowRuleJson` here built the `addRules` entry Claude Code wrote
// into the project's `.claude/settings.local.json`. The editor's session
// remembers the answer per user and per project instead
// (`project/permissions.zig`), for every CLI alike — and still per TOOL,
// never per payload: the lesson of the gate run of 2026-09-04, where a rule
// scoped to the exact arguments made one turn ask four times.

/// `file_tool_names` followed by every `engine_tool_names` entry under `prefix`.
/// Returns an array rather than a slice so each provider can name it as a `const`
/// and pass `&that` — a slice built here would point at a temporary.
pub fn allowedToolsFor(comptime prefix: []const u8) [allowed_tools_len][]const u8 {
    const holder = struct {
        const list: [allowed_tools_len][]const u8 = build: {
            var out: [allowed_tools_len][]const u8 = undefined;
            for (file_tool_names, 0..) |name, index| out[index] = name;
            for (engine_tool_names, 0..) |name, index| {
                out[file_tool_names.len + index] = prefix ++ name;
            }
            break :build out;
        };
    };
    return holder.list;
}

/// Default tool allowlist for a Claude Code session: read anything, edit inside
/// the project, every non-destructive engine tool. Everything else prompts.
pub const default_allowed_tools = allowedToolsFor("mcp__zigame__");

test "the default allowlist never pre-approves a tool that requires user interaction" {
    for (ops_api.tools) |tool| {
        if (!tool.requires_user_interaction) continue;
        for (default_allowed_tools) |allowed| {
            const prefix = "mcp__zigame__";
            if (std.mem.startsWith(u8, allowed, prefix)) {
                try std.testing.expect(!std.mem.eql(u8, allowed[prefix.len..], tool.name));
            }
        }
    }
}

test "every read-only engine tool is allowlisted, and no destructive one is" {
    // ⚠ The gate finding: the allowlist was hand-written and had drifted, so
    // read-only tools prompted. `compare` was the one that showed it — a turn
    // that read the history asked four times in a row.
    for (ops_api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "approve")) continue;
        var listed = false;
        for (engine_tool_names) |name| {
            if (std.mem.eql(u8, name, tool.name)) listed = true;
        }
        if (tool.requires_user_interaction) {
            try std.testing.expect(!listed);
        } else if (!tool.mutates) {
            // Read-only: allowlisted by construction, so a new one is not
            // silently a prompt.
            try std.testing.expect(listed);
        }
    }
    // The named cases the gate run tripped over.
    for ([_][]const u8{ "compare", "history", "get_state", "events", "probe_pixels", "get_selection", "plan_rollback", "list_versions", "list_forks" }) |name| {
        var listed = false;
        for (engine_tool_names) |allowed| {
            if (std.mem.eql(u8, allowed, name)) listed = true;
        }
        try std.testing.expect(listed);
    }
    // …and the ones that must still ask (`allowlist_tests.zig` names the rest;
    // `destroy` and `save_scene` are project edits since D48).
    for ([_][]const u8{ "fetch_asset", "run_lua" }) |name| {
        for (engine_tool_names) |allowed| {
            try std.testing.expect(!std.mem.eql(u8, allowed, name));
        }
    }
    // The bridge is never a tool the agent calls for itself.
    for (engine_tool_names) |allowed| {
        try std.testing.expect(!std.mem.eql(u8, allowed, "approve"));
    }
}

test "allowedToolsFor prefixes only the engine tools" {
    const codex_list = allowedToolsFor("zigame__");
    try std.testing.expectEqual(file_tool_names.len + engine_tool_names.len, codex_list.len);
    try std.testing.expectEqualStrings("Read", codex_list[0]);
    try std.testing.expectEqualStrings("zigame__list_entities", codex_list[file_tool_names.len]);
    // The Claude list is the same set under the Claude prefix.
    try std.testing.expectEqual(codex_list.len, default_allowed_tools.len);
    try std.testing.expectEqualStrings("mcp__zigame__list_entities", default_allowed_tools[file_tool_names.len]);
}

test {
    _ = @import("allowlist_tests.zig");
    _ = @import("providers_tests.zig");
}
