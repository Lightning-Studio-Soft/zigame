//! The editor's agent session:
//! owns the provider's host (`agent.Host` — Claude Code,
//! Codex, Gemini or Antigravity), the CLI discovery for the first-run sheet, the
//! per-project state in `.zigame/agent.json` (session id, provider, model — the
//! next open resumes the same conversation — plus the person's model pick and
//! the conversation's running cost total, per provider in
//! `.zigame/agent-<provider>.json`), which of the person's accounts it runs with
//! (`session_accounts.zig`), what each turn cost (`turn_usage.Meter`
//! over that running total), plan turns and their one card-worthy prompt,
//! the standing instructions in
//! `.zigame/agent-system.md`, and the `approve` bridge the MCP server calls on
//! its listener thread. The chat pane folds the events `poll` returns into its
//! conversation; nothing here draws.
//!
//! **Provider selection**, highest priority first, among the CLIs the editor
//! offers (`api.offered_providers`):
//! 1. `Options.provider` — the explicit `--agent claude|codex|gemini|antigravity`
//!    choice.
//! 2. `.zigame/agent.json`'s `provider`, so reopening a project resumes the same
//!    conversation and a resume can never cross providers (a Codex thread id
//!    means nothing to Claude Code).
//! 3. `project.json`'s `agent.provider`, read as raw JSON: `project.Manifest`
//!    does not model that key and this module must not make it.
//! 4. Claude Code when installed, else Codex, else Google's Gemini and
//!    Antigravity (never ahead of the other two by themselves,
//!    `api.offered_providers`).
//!
//! Nothing here may test `provider == .claude`. What the providers do
//! differently is declared in `api.Capabilities` and read from the host, which
//! is what keeps a second adapter honest.
//!
//! **What the person always allows**:
//! the approve bridge asks the per-user
//! store (`project/permissions.zig`) before it raises a card, and answers a
//! tool the person always allows in this project at once, whichever CLI asked;
//! the card's **Always allow** writes the store (`answerPermission`). Nothing
//! is written into the project's own files, and neither CLI's rule store is
//! used. A read-only turn is refused before the store is asked, and the
//! bridge itself is never in it.
//!
//! Threading: everything except `approveHandler`'s callback runs on the frame
//! loop. The callback runs on the MCP listener thread and only touches the host's
//! thread-safe hand-off (`requestPermission` / `requestQuestion` / `takeAnswer`),
//! the per-user store (a file read on this session's own `Io`) and the
//! `approvals` table under its mutex.
const std = @import("std");
const agent = @import("../agent/agent.zig");
const api = agent.api;
const discover = agent.discover;
const setup = agent.setup;
const mcp_tools = @import("../mcp/tools.zig");
const lane_route = @import("../mcp/lane_route.zig");
const permissions = @import("../project/permissions.zig");
const agent_recipes = @import("../project/agent_recipes.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const session_accounts = @import("session_accounts.zig");
const SessionAccounts = session_accounts.SessionAccounts;
const art_styles = @import("../project/art_styles.zig");
const chosen_style = @import("chosen_style.zig");
const Project = @import("../project/project.zig").Project;
const blocking_io = @import("../util/blocking_io.zig");
const settings = @import("settings.zig");
const lane_hooks = @import("../lanes/hooks.zig");
const codex_lanes = @import("../lanes/codex_lanes.zig");
const mcp_server = @import("../mcp/server.zig");

const Allocator = std.mem.Allocator;
/// The longest lane name a card says (a lane's name is a short slug).
const max_lane_name_len = 64;
const log = @import("../util/log.zig").scoped(.agent);

/// Per-project agent state, git-ignored with the rest of `.zigame/`.
pub const state_file = ".zigame/agent.json";
/// The standing instructions appended to the provider's system prompt.
pub const system_prompt_file = ".zigame/agent-system.md";
/// How long a permission prompt waits for a click before it is denied.
pub const answer_timeout_seconds: i64 = 10 * 60;
/// Largest `agent.json` read back.
const max_state_bytes = 16 * 1024;

pub const Options = struct {
    /// Dev runs: cap the agent's turns per user message. Claude Code only —
    /// neither other CLI has a turn cap, and the flag is silently not applied.
    max_turns: ?u32 = null,
    /// The `--agent claude|codex|gemini|antigravity` choice. `null` resolves it
    /// from the project (see the file comment).
    provider: ?api.Provider = null,
    /// **`--dangerously-skip-permissions`**: every permission prompt of
    /// this editor run is skipped, as if the person had turned the switch on
    /// for this project — in a trusted project only, never remembered.
    skip_permissions: bool = false,
    /// Look for the CLIs before `create` returns, not beside the window: what is sent
    /// at startup (`--say`, `--turbo`) needs its agent there.
    look_first: bool = false,
    /// Where the person's accounts are; null is this computer's (a test names its own).
    accounts_place: ?agent.accounts.Place = null,
};

/// Where the person stands on the folder's trust card (docs/PRIVACY.md →
/// "Trusting a project", `trust_card.zig`).
pub const Trust = enum {
    /// Trusted — or a project the person just made: the CLI reads the
    /// project's own settings, as it always did.
    trusted,
    /// Opened without trusting: the CLI starts with the project's own
    /// settings off (`api.SpawnConfig.project_settings`).
    untrusted,
    /// The card has not been answered: no CLI starts (`error.TrustPending`).
    pending,
};

pub const Status = enum {
    /// No provider CLI was found; the first-run sheet shows the install command.
    no_cli,
    /// A CLI exists but no session runs (before `spawn`, after `stop`).
    stopped,
    /// Spawned; waiting for the first `init`.
    starting,
    /// `init` arrived: the model is known and the MCP status reported.
    ready,
    /// The child exited (`exit_code`); the pane offers "Restart agent".
    exited,
};

/// What `.zigame/agent.json` holds (`agent.state_file.State`).
pub const State = agent.state_file.State;

/// How many providers the first-run card lists.
pub const provider_count = std.enums.values(api.Provider).len;

/// The `provider` spelling used in `agent.json` and `project.json`.
pub fn providerName(provider: api.Provider) []const u8 {
    return @tagName(provider);
}

/// The provider a name refers to, or null when it names none of ours.
pub fn providerFromName(name: []const u8) ?api.Provider {
    return std.meta.stringToEnum(api.Provider, name);
}

pub const AgentSession = struct {
    allocator: Allocator,
    project: *const Project,
    /// The chosen provider's adapter.
    host: agent.Host,
    /// The provider actually in use.
    provider: api.Provider,
    /// Which of the person's accounts each provider runs with in this project.
    accounts: SessionAccounts,
    /// Every provider's discovery, so the first-run card can list them all.
    /// Indexed by `@intFromEnum(provider)`.
    discoveries: [provider_count]api.Discovery,
    options: Options,
    status: Status = .no_cli,
    /// Nobody has looked yet which CLIs are here (`create`).
    looking: bool = false,
    /// **The folder's trust** (`Trust`): the project runtime sets it from the
    /// trust card before the first spawn; every spawn reads it.
    trust: Trust = .trusted,
    /// The engine's MCP endpoint the CLI is pointed at.
    mcp_url: ?[]u8 = null,
    /// **Claude Code's lane hooks** (`lanes/hooks.zig`) when the editor
    /// serves lanes: each spawn of Claude Code then gets the lane subagent
    /// type and the hooks (`useLaneHooks`). Not owned.
    lane_hooks: ?*lane_hooks.Hooks = null,
    /// Where those hooks post, made from `mcp_url` at spawn (owned).
    hooks_url: ?[]u8 = null,
    /// Where Claude Code's settings are kept, and the file of the one that runs
    /// (`agent/claude_settings.zig`). Null: on its command line.
    claude_settings_folder: ?[]u8 = null,
    claude_settings_file: ?[]u8 = null,
    /// **A Codex session per lane** (`lanes/codex_lanes.zig`) when the editor
    /// serves lanes: each spawn tells it the CLI a lane's session runs
    /// (Codex's, or none), and `poll` adds its sessions' events. Not owned.
    codex_lanes: ?*codex_lanes.CodexLanes = null,
    /// The provider's session id (from `init`, or the resumed one).
    session_id: ?[]u8 = null,
    /// The model name from `init`.
    model: ?[]u8 = null,
    /// **The model the person picked** in the session strip
    /// (`State.model_choice`), passed as `SpawnConfig.model` at every spawn;
    /// null is the CLI's own default (no flag at all).
    model_choice: ?[]u8 = null,
    /// The models the active provider's CLI accepts (`agent.models`) — what
    /// the picker lists after "Default". Re-read when the provider changes,
    /// and replaced by what the CLI itself reports once a session runs.
    models: agent.models.ModelList = .{},
    /// The reasoning effort the person picked (`State.effort_choice`), passed
    /// as `SpawnConfig.effort` when the model takes it; null is the CLI's own.
    effort_choice: ?[]u8 = null,
    /// `state_file.generation()` when the choice was last read (`followChoice`).
    choice_generation: u32 = 0,
    /// The model and effort the running CLI was started with (`followChoice`).
    spawned_choice: u64 = 0,
    /// **Ask Codex for the models the person's account has** once a Codex
    /// session has started (docs/PRIVACY.md): set by `create`, never in tests.
    live_models: bool = false,
    /// That ask, on its own thread (`LiveModels`); null when none ran yet.
    live: ?*LiveModels = null,
    /// The editor is closing: nothing is started again.
    closing: bool = false,
    /// Turns the provider's running cost total into each turn's cost
    /// (`turn_usage.Meter`): fresh for a new conversation, seeded with the
    /// saved total for a resumed one.
    cost_meter: agent.turn_usage.Meter = .{},
    /// The running total the last `result` carried, kept in the state file
    /// (`State.cost_usd`) so the next resume can measure from it.
    cost_total: ?f64 = null,
    exit_code: ?i32 = null,
    /// The running spawn used `--resume`.
    resumed: bool = false,
    /// The running spawn opened a new conversation and nothing was said in it.
    /// The CLIs keep one only from its first message, so until then its id is
    /// not saved (`saveState`): resuming it would fail.
    awaiting_first_turn: bool = false,
    /// A failed resume was already replaced by a fresh session once.
    resume_retried: bool = false,
    /// `init` has arrived for the running spawn.
    init_seen: bool = false,
    /// What was sent to a resumed CLI before its `init`: should it turn out
    /// not to have the conversation, the fresh one is sent it (`sendHeld`).
    held_turns: std.ArrayList(HeldTurn) = .empty,
    /// The last failed resume's fresh session was sent those turns, so a turn
    /// is running.
    resent_turns: bool = false,
    /// How many CLIs this session has started, counting every restart: the
    /// chat asks the CLI's own sign-in status once per start
    /// (`ChatPane.checkSignInAtStart`).
    spawns: u32 = 0,
    /// **When the CLI compacts its conversation**, in tokens: the
    /// person's Settings → Coding agents (`settings.agent_compact_tokens`),
    /// handed to the adapter at every spawn; null is Auto, the CLI's own.
    /// `create` reads it from `editor.json`; `followAutoCompact` keeps it in
    /// step with the sheet.
    auto_compact_tokens: ?u32 = settings.default_agent_compact_tokens,
    /// The window the running CLI was started with, so a frame that brings
    /// nothing new restarts nothing (`followAutoCompact`).
    spawned_auto_compact: ?u32 = null,
    /// Set when the last `exited` was a failed resume replaced by a fresh spawn
    /// (read once with `takeResumeFallback`).
    resume_fallback: bool = false,
    /// **A read-only turn is running** (Explain, `api.Turn.read_only`): set by
    /// `send`, cleared by the turn's `result` or the CLI's exit. Read on the MCP
    /// listener thread (`toolGate`, the approve bridge), hence atomic.
    read_only_turn: std.atomic.Value(bool) = .init(false),
    /// **A plan turn's plan is still waiting for the person** (`api.Turn.
    /// plan`): set by `send` beside `read_only_turn`, cleared by `approvePlan`
    /// (which opens the gate), the turn's `result` or the CLI's exit. While it
    /// is set the approve bridge lets exactly one kind of prompt through to a
    /// card — `api.plan_tool_name` — and still denies every other one. Read on
    /// the MCP listener thread, hence atomic.
    plan_turn: std.atomic.Value(bool) = .init(false),
    /// **The agent's edits since its last checkpoint**:
    /// the MCP server counts them and reminds the agent
    /// every 25; `send` starts the count again, since the turn before ended
    /// in the chat pane's own checkpoint.
    checkpoint_reminder: mcp_tools.CheckpointReminder = .{},
    /// Storage for the `--max-turns N` and `--max-budget-usd X` extra
    /// arguments (the host borrows them; `fillExtraArgs`).
    max_turns_text: [12]u8 = undefined,
    budget_text: [24]u8 = undefined,
    extra_args: [4][]const u8 = undefined,
    /// **Turbo mode** (`agent/turbo_run.zig`):
    /// null when off. Set and cleared on the frame thread under
    /// `approvals_mutex`, which the bridge holds while it answers from it.
    turbo: ?*agent.turbo_run.Mode = null,
    /// `turbo` is on: read by `updateBypassShown` without the mutex.
    turbo_on: std.atomic.Value(bool) = .init(false),
    /// The running total the CLI was started at, which its
    /// `--max-budget-usd` counts from (Claude Code); null: not started in
    /// Turbo mode.
    turbo_spawned_base: ?f64 = null,
    /// **Where the person's "Always allow" answers live**
    /// (`project/permissions.zig`): this user's `permissions.json`,
    /// resolved at create — null in a test build (unless `ZIGAME_PERMISSIONS`
    /// names a file) and on a machine that names no config directory, where
    /// an Always allow lasts the session (`session_allowed`). A test points it
    /// at a file of its own with `setPermissionsFile`.
    permissions_file: ?[]u8 = null,
    /// **`--dangerously-skip-permissions`** for this run, from
    /// `Options.skip_permissions`; Turn off clears it. Never written down.
    session_bypass: std.atomic.Value(bool) = .init(false),
    /// **The person picked Ask first, and the file does not say so yet**: this
    /// run asks all the same. Another zigame was writing the file, and a later
    /// frame does it (`saveAsksFirst`), or it cannot be written.
    asks_first: std.atomic.Value(bool) = .init(false),
    saves_asks_first: bool = false,
    /// **Whether every permission prompt is skipped right now**: a
    /// trusted project with the person's switch on, or this run's flag — as
    /// `refreshPolicy` last read it. The composer's agent pill and
    /// `editor_status` show it.
    bypass_shown: std.atomic.Value(bool) = .init(false),
    /// **The running CLI was started in its no-ask mode**, so it asks the
    /// approve bridge nothing: what a plan or Explain turn refuses is refused
    /// by the hooks (`refusesOwnTool`). Kept apart from `bypass_shown`, which
    /// a Turn off clears while that CLI still runs its turn.
    cli_asks_nothing: std.atomic.Value(bool) = .init(false),
    /// The store's answer for this project as last read (`refreshPolicy`):
    /// the switch and every tool the person always denies, for the engine's
    /// door (`toolGate`) and the next spawn. Guarded by `approvals_mutex`.
    policy: permissions.Policy = .{},
    /// `permissions.generation()` when `policy` was read.
    policy_generation: u32 = 0,
    /// What the running CLI was started with (`policySignature`): a change
    /// restarts it once it is idle (`followPermissions`).
    spawned_policy: u64 = 0,
    /// `--disallowedTools` for one spawn, under the CLI's names (the host
    /// borrows them).
    disallowed: std.ArrayList([]const u8) = .empty,
    /// This session's own multi-threaded `Io`, for the store's file and the
    /// approvals mutex: the bridge runs on the MCP listener thread while the
    /// chat pane clicks cards on the frame thread.
    threaded: std.Io.Threaded = undefined,
    /// Guards `approvals`, `session_allowed`, `auto_allowed`, `answers`,
    /// `chosen_applied` and `expired`.
    approvals_mutex: std.Io.Mutex = .init,
    /// The prompts on a card right now, by request id, with what an Always
    /// allow on each would remember (`answerPermission` reads it).
    approvals: std.ArrayList(Asked) = .empty,
    /// "Always allow" answers kept for this session only: there is no store
    /// file, or it could not be written.
    session_allowed: std.ArrayList(Remembered) = .empty,
    /// Tools the bridge answered from the store without a card since the
    /// chat last looked (`takeAutoAllowed`): the chat says so, quietly.
    auto_allowed: std.ArrayList([]u8) = .empty,
    /// **What the person answered on question cards in this session** — the
    /// chosen labels and their own words, each normalised
    /// (`chosen_style.normalize`), newest last, at most `max_answers_kept`.
    /// A `set_art_style` naming a style found here runs without a card
    /// (`handleApprove`); nothing here is ever written to the store.
    answers: std.ArrayList([]u8) = .empty,
    /// Styles the bridge applied without a card because the person chose
    /// them, since the chat last looked (`takeChosenStyles`): their labels
    /// (`art_styles.Look.label`, static).
    chosen_applied: std.ArrayList([]const u8) = .empty,
    /// **How long the bridge waits for a card's answer**: ten minutes
    /// (`answer_timeout_seconds`). A test shortens it to see a card expire.
    answer_wait: std.Io.Duration = .fromSeconds(answer_timeout_seconds),
    /// **The cards the bridge stopped waiting on** since the chat last looked
    /// (`takeExpired`): their request ids, oldest first. A question card
    /// stays answerable and says so; its Submit becomes the person's next
    /// message.
    expired: std.ArrayList([]u8) = .empty,

    /// How many answers `answers` keeps; the oldest goes first.
    pub const max_answers_kept = 64;

    /// What an "Always allow" is for: `permissions.Key` with owned strings.
    pub const Remembered = struct {
        tool: []u8,
        digest: ?u64 = null,

        fn key(self: Remembered) permissions.Key {
            return .{ .tool = self.tool, .digest = self.digest };
        }
    };

    /// A prompt on a card: its request id and what Always allow would remember.
    const Asked = struct {
        id: []u8,
        remembered: Remembered,
        /// The lane the call is for (empty for the main copy): its card says so.
        lane: []u8 = &.{},
        /// The call's own id (empty when the CLI gave none): its subagent's group.
        tool_use_id: []u8 = &.{},
    };

    /// Resolve which provider to use and build the session (heap-allocated: the MCP
    /// thread and the host keep its address). Nothing is spawned yet, and no CLI is
    /// known: `looking` until the setup card's look beside the window brings what is
    /// here (`takeLook`). A look starts each CLI, which takes seconds on a cold disk.
    pub fn create(allocator: Allocator, project: *const Project, options: Options) Allocator.Error!*AgentSession {
        var accounts: SessionAccounts = .init(allocator, options.accounts_place);
        errdefer accounts.deinit();
        _ = try accounts.read(project);
        var found = if (options.look_first) try discover.discoverAll(allocator, accounts.in_use) else notLooked();
        errdefer for (&found) |*one| discover.deinitDiscovery(allocator, one);
        const self = try createFrom(allocator, project, options, accounts, found);
        self.looking = !options.look_first;
        // The first spawn comes before the shell has its settings store.
        self.auto_compact_tokens = settings.readCurrent(allocator).agent_compact_tokens;
        self.live_models = true;
        return self;
    }

    /// Every provider as nobody has looked for it.
    fn notLooked() [provider_count]api.Discovery {
        var out: [provider_count]api.Discovery = undefined;
        for (std.enums.values(api.Provider), &out) |provider, *found| {
            found.* = .{ .provider = provider, .executable = null, .version = null, .install_hint = discover.installHint(provider) };
        }
        return out;
    }

    /// `create` with explicit discovery results (tests). Takes ownership of them.
    pub fn createWithAll(
        allocator: Allocator,
        project: *const Project,
        options: Options,
        discoveries: [provider_count]api.Discovery,
    ) Allocator.Error!*AgentSession {
        var accounts: SessionAccounts = .init(allocator, options.accounts_place);
        errdefer accounts.deinit();
        _ = try accounts.read(project);
        return createFrom(allocator, project, options, accounts, discoveries);
    }

    /// Takes ownership of `accounts` and `discoveries`, unless it fails.
    fn createFrom(
        allocator: Allocator,
        project: *const Project,
        options: Options,
        accounts: SessionAccounts,
        discoveries: [provider_count]api.Discovery,
    ) Allocator.Error!*AgentSession {
        const preferred = offeredChoice(options.provider, "--agent") orelse
            offeredChoice(savedProvider(allocator, project), state_file) orelse
            offeredChoice(manifestProvider(allocator, project), "project.json");
        const provider = preferred orelse discover.pickInstalled(&discoveries, null) orelse
            .claude;

        const self = try allocator.create(AgentSession);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .project = project,
            .host = undefined,
            .provider = provider,
            .accounts = accounts,
            .discoveries = discoveries,
            .options = options,
            .threaded = .init(std.heap.page_allocator, .{}),
        };
        blocking_io.inheritProcessEnviron(&self.threaded);
        errdefer self.threaded.deinit();
        self.permissions_file = permissions.filePath(allocator);
        errdefer if (self.permissions_file) |file| allocator.free(file);
        // A test's is in its project, which is a sandbox: never this person's own.
        self.claude_settings_folder = agent.claude_settings.folder(allocator) orelse
            if (@import("builtin").is_test) project.resolve(allocator, ".zigame/claude") catch null else null;
        errdefer if (self.claude_settings_folder) |folder| allocator.free(folder);
        self.host = try agent.Host.create(allocator, provider);
        self.session_bypass.store(options.skip_permissions, .release);
        self.refreshPolicy();
        if (preferred != null) self.options.provider = preferred;
        self.configureHost();
        try self.restoreChoice();
        try self.refreshModels();

        const found = self.discovery();
        self.status = if (found.executable != null) .stopped else .no_cli;
        if (found.executable) |executable| {
            log.info("agent CLI ({s}): {s} ({s})", .{ providerName(provider), executable, found.version orelse "version unknown" });
        } else {
            log.info("no {s} CLI found; install with: {s}", .{ providerName(provider), found.install_hint });
        }
        return self;
    }

    fn configureHost(self: *AgentSession) void {
        if (self.options.max_turns != null and self.host != .claude)
            log.info("--max-turns is a Claude Code flag; {s} runs uncapped", .{providerName(self.provider)});
        self.fillExtraArgs(null);
    }

    /// Claude Code's extra arguments for the next spawn: the step cap, and in
    /// Turbo mode the run's money limit counted from `base`, the running total
    /// the CLI starts at (`--max-budget-usd` compares the conversation's
    /// total, the figure every result reports).
    fn fillExtraArgs(self: *AgentSession, base: ?f64) void {
        const claude_host = switch (self.host) {
            .claude => |host| host,
            else => return,
        };
        var count: usize = 0;
        if (self.options.max_turns) |max_turns| {
            self.extra_args[count] = "--max-turns";
            self.extra_args[count + 1] = std.fmt.bufPrint(&self.max_turns_text, "{d}", .{max_turns}) catch unreachable;
            count += 2;
        }
        self.turbo_spawned_base = null;
        if (self.turbo) |mode| if (mode.policy.max_cost_usd) |limit| {
            const start = base orelse 0;
            const spent = mode.lastRun().cost_usd;
            const left = @max(0.01, limit - (if (mode.isRunning()) spent else 0));
            self.extra_args[count] = "--max-budget-usd";
            self.extra_args[count + 1] = std.fmt.bufPrint(&self.budget_text, "{d:.2}", .{start + left}) catch unreachable;
            count += 2;
            self.turbo_spawned_base = start;
        };
        claude_host.options.extra_args = self.extra_args[0..count];
    }

    /// `create` with a single provider's discovery (tests). Takes ownership of
    /// it; the other providers are recorded as not installed.
    pub fn createWith(allocator: Allocator, project: *const Project, options: Options, found: api.Discovery) Allocator.Error!*AgentSession {
        var discoveries: [provider_count]api.Discovery = undefined;
        inline for (comptime std.enums.values(api.Provider), 0..) |provider, index| {
            discoveries[index] = if (provider == found.provider) found else .{
                .provider = provider,
                .executable = null,
                .version = null,
                .install_hint = discover.installHint(provider),
            };
        }
        var with_provider = options;
        if (with_provider.provider == null) with_provider.provider = found.provider;
        return createWithAll(allocator, project, with_provider, discoveries);
    }

    /// The active provider's discovery.
    pub fn discovery(self: *const AgentSession) api.Discovery {
        return self.discoveries[@backingInt(self.provider)];
    }

    /// Every provider's discovery, in the first-run card's order (Claude first).
    pub fn allDiscoveries(self: *const AgentSession) []const api.Discovery {
        return &self.discoveries;
    }

    /// What the active provider's CLI can do (`api.Capabilities`).
    pub fn capabilities(self: *const AgentSession) api.Capabilities {
        return self.host.capabilities();
    }

    /// Stop the session and free everything.
    pub fn destroy(self: *AgentSession) void {
        _ = self.stopTurbo();
        self.stop();
        self.saveAsksFirst(true);
        self.host.destroy();
        self.dropClaudeSettings();
        if (self.claude_settings_folder) |folder| self.allocator.free(folder);
        self.accounts.deinit();
        for (&self.discoveries) |*found| discover.deinitDiscovery(self.allocator, found);
        self.dropHeld();
        self.held_turns.deinit(self.allocator);
        if (self.mcp_url) |url| self.allocator.free(url);
        if (self.hooks_url) |url| self.allocator.free(url);
        if (self.session_id) |id| self.allocator.free(id);
        if (self.model) |model| self.allocator.free(model);
        if (self.model_choice) |choice| self.allocator.free(choice);
        if (self.effort_choice) |choice| self.allocator.free(choice);
        if (self.live) |live| live.destroy();
        self.models.deinit();
        if (self.permissions_file) |file| self.allocator.free(file);
        self.policy.deinit(self.allocator);
        self.clearDisallowed();
        self.disallowed.deinit(self.allocator);
        for (self.approvals.items) |asked| self.freeAsked(asked);
        self.approvals.deinit(self.allocator);
        for (self.session_allowed.items) |remembered| self.allocator.free(remembered.tool);
        self.session_allowed.deinit(self.allocator);
        for (self.auto_allowed.items) |name| self.allocator.free(name);
        self.auto_allowed.deinit(self.allocator);
        for (self.answers.items) |answer| self.allocator.free(answer);
        self.answers.deinit(self.allocator);
        self.chosen_applied.deinit(self.allocator);
        for (self.expired.items) |id| self.allocator.free(id);
        self.expired.deinit(self.allocator);
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    fn freeAsked(self: *AgentSession, asked: Asked) void {
        self.allocator.free(asked.id);
        self.allocator.free(asked.remembered.tool);
        self.allocator.free(asked.lane);
        self.allocator.free(asked.tool_use_id);
    }

    // ─── What the person always allows ────────────────────────────────

    /// **Point the store at another file** (a test's own), or at none (an
    /// Always allow then lasts the session). Copies `path`.
    pub fn setPermissionsFile(self: *AgentSession, path: ?[]const u8) Allocator.Error!void {
        const copy: ?[]u8 = if (path) |text| try self.allocator.dupe(u8, text) else null;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        const old = self.permissions_file;
        self.permissions_file = copy;
        self.approvals_mutex.unlock(self.storeIo());
        if (old) |file| self.allocator.free(file);
        self.refreshPolicy();
    }

    // ─── Always denied and skipping every prompt ──────────────────────

    /// **Read the store's policy for this project again**: the switch and
    /// the denied list, for the engine's door and the next spawn.
    fn refreshPolicy(self: *AgentSession) void {
        const generation = permissions.generation();
        self.approvals_mutex.lockUncancelable(self.storeIo());
        var fresh = permissions.policyIn(self.allocator, self.storeIo(), self.permissions_file, self.project.root);
        if (self.asks_first.load(.acquire)) fresh.bypass = false;
        std.mem.swap(permissions.Policy, &self.policy, &fresh);
        self.policy_generation = generation;
        self.approvals_mutex.unlock(self.storeIo());
        fresh.deinit(self.allocator);
        self.updateBypassShown();
    }

    /// Every prompt is skipped only in a trusted project: the person's
    /// switch or this run's flag.
    fn updateBypassShown(self: *AgentSession) void {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        const switched = self.policy.bypass;
        self.approvals_mutex.unlock(self.storeIo());
        // Turbo mode answers every prompt from its policy: never skipped.
        const on = self.trust == .trusted and !self.turbo_on.load(.acquire) and (switched or self.session_bypass.load(.acquire));
        self.bypass_shown.store(on, .release);
    }

    /// **Whether every permission prompt is skipped in this project now**
    ///  — what the composer's agent pill and `editor_status` say.
    pub fn bypassOn(self: *const AgentSession) bool {
        return self.bypass_shown.load(.acquire);
    }

    /// **Turn off** (the agent picker's Ask first): this run's flag and the
    /// project's switch both. The next prompt asks; a running CLI started in
    /// its no-ask mode is restarted on its conversation once its turn ends
    /// (`followPermissions`). Whether that is in the file, comes into it on a
    /// later frame, or holds for this run alone.
    pub fn turnOffBypass(self: *AgentSession) enum { saved, later, this_run } {
        self.session_bypass.store(false, .release);
        // Whatever the file says, for the bridge's thread too.
        self.asks_first.store(true, .release);
        self.saves_asks_first = true;
        self.saveAsksFirst(false);
        self.refreshPolicy();
        log.info("every permission prompt asks again in this project", .{});
        if (!self.asks_first.load(.acquire)) return .saved;
        return if (self.saves_asks_first) .later else .this_run;
    }

    /// Ask first goes into the file, unless it is in it. Only the `last` time waits for another zigame that is writing.
    fn saveAsksFirst(self: *AgentSession, last: bool) void {
        if (!self.saves_asks_first) return;
        if (self.permissions_file) |file| {
            const written = if (last) permissions.setBypassIn(self.allocator, self.storeIo(), file, self.project.root, false) else permissions.setBypassNow(self.allocator, self.storeIo(), file, self.project.root, false);
            written catch |err| {
                if (err == error.AnotherZigameIsWriting and !last) return;
                self.saves_asks_first = false;
                return log.warn("the switch to skip every prompt was not turned off in {s} ({s}); only this run asks again", .{ file, @errorName(err) });
            };
        }
        self.saves_asks_first = false;
        self.asks_first.store(false, .release);
    }

    /// What a CLI is started with: whether every prompt is skipped, and what
    /// is denied. A change restarts a running CLI once it is idle.
    fn policySignature(self: *AgentSession) u64 {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        const listed = self.policy.signature();
        self.approvals_mutex.unlock(self.storeIo());
        var hash = std.hash.Wyhash.init(listed);
        hash.update(if (self.bypassOn()) "skip" else "ask");
        // Turbo mode on or off: the CLI is started out of its no-ask mode,
        // with the run's money limit.
        hash.update(if (self.turbo_on.load(.acquire)) "turbo" else "");
        return hash.final();
    }

    /// **Follow the person's permission lists**: the shell calls this
    /// every frame beside `followAutoCompact`. A change made in this process
    /// (the Permissions page, a `/` command, Turn off) is read at once — the
    /// bridge and the engine's door answer from the next prompt — and a
    /// running CLI that is not in a turn (`busy`) is restarted on its own
    /// conversation, so it starts in the right mode with the right denied
    /// list. A change made by another process is read at the next spawn and
    /// turn, and by the bridge at the next prompt.
    pub fn followPermissions(self: *AgentSession, busy: bool) void {
        self.saveAsksFirst(false);
        if (permissions.generation() != self.policy_generation) self.refreshPolicy() else self.updateBypassShown();
        if (busy or !self.isRunning()) return;
        if (self.policySignature() == self.spawned_policy) return;
        log.info("permission lists changed; restarting {s} on its conversation", .{providerName(self.provider)});
        self.restart() catch |err| log.warn("{s} not restarted for the new permission lists ({s}); they apply at the next start", .{ providerName(self.provider), @errorName(err) });
    }

    /// The engine's own door for a denied tool (`mcp_tools.ToolGate.denied`).
    fn deniesTool(ctx: *anyopaque, tool_name: []const u8) bool {
        const self: *AgentSession = @ptrCast(@alignCast(ctx));
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        return self.policy.denies(tool_name);
    }

    fn clearDisallowed(self: *AgentSession) void {
        for (self.disallowed.items) |name| self.allocator.free(name);
        self.disallowed.clearRetainingCapacity();
    }

    /// `--disallowedTools` for the next spawn: every denied tool under the
    /// CLI's own name — an engine tool (or a project's) under its prefix, the
    /// CLI's own tools as they are.
    fn fillDisallowed(self: *AgentSession, prefix: []const u8) Allocator.Error!void {
        self.clearDisallowed();
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        for (self.policy.denied) |name| {
            const named = if (isEngineTool(name))
                try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ prefix, name })
            else
                try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(named);
            try self.disallowed.append(self.allocator, named);
        }
    }

    /// Whether any denied tool is the CLI's own (a shell, the web): Codex
    /// keeps its approval hook in bypass then, so the bridge can refuse it.
    fn deniesCliTool(self: *AgentSession) bool {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        for (self.policy.denied) |name| if (!isEngineTool(name)) return true;
        return false;
    }

    /// What the bridge answers from the store before any card.
    const StoreAnswer = enum { ask, allow, deny, skip };

    /// **The person's lists, then the switch**: a deny wins, then what is
    /// always allowed (the store, else this session's own answers), then —
    /// in a trusted project with every prompt skipped — allow. The bridge
    /// itself, the plan card and a question are never skipped
    /// (`permissions.skippable`). One read of the file. Thread-safe.
    fn storeAnswer(self: *AgentSession, key: permissions.Key) StoreAnswer {
        // Read before the file, which says so once this is over.
        const asks_first = self.asks_first.load(.acquire);
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        var switched = false;
        if (self.permissions_file) |file| {
            var store = permissions.loadFile(self.allocator, self.storeIo(), file);
            defer store.deinit();
            switch (store.decide(self.project.root, key)) {
                .deny => return .deny,
                .allow => return .allow,
                .ask => {},
            }
            switched = !asks_first and store.bypass(self.project.root);
        }
        if (permissions.isRememberable(key)) for (self.session_allowed.items) |remembered| {
            if (!std.mem.eql(u8, remembered.tool, key.tool)) continue;
            if (!permissions.isProjectTool(key.tool) or remembered.digest == key.digest) return .allow;
        };
        const skip = switched or self.session_bypass.load(.acquire);
        if (skip and self.trust == .trusted and permissions.skippable(key.tool)) return .skip;
        return .ask;
    }

    fn storeIo(self: *AgentSession) std.Io {
        return self.threaded.io();
    }

    /// **Whether the person always allows `key` in this project**: the
    /// per-user store, or this session's own answers when there is none.
    /// Never for the bridge, the plan card or a question
    /// (`permissions.never_remembered`). Thread-safe.
    pub fn alwaysAllows(self: *AgentSession, key: permissions.Key) bool {
        if (!permissions.isRememberable(key)) return false;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        if (permissions.allowsIn(self.allocator, self.storeIo(), self.permissions_file, self.project.root, key)) return true;
        for (self.session_allowed.items) |remembered| {
            if (!std.mem.eql(u8, remembered.tool, key.tool)) continue;
            if (!permissions.isProjectTool(key.tool) or remembered.digest == key.digest) return true;
        }
        return false;
    }

    /// **Whether the open card for `request_id` is now always allowed**: its
    /// prompt still waits and what it asks about was allowed since (Claude
    /// Code's subagents raise several cards for one tool at once).
    /// False for a question, a
    /// slash command's card or a prompt already answered. Thread-safe.
    pub fn alwaysAllowsAsked(self: *AgentSession, request_id: []const u8) bool {
        const asked: Remembered = blk: {
            self.approvals_mutex.lockUncancelable(self.storeIo());
            defer self.approvals_mutex.unlock(self.storeIo());
            for (self.approvals.items) |asked| {
                if (!std.mem.eql(u8, asked.id, request_id)) continue;
                break :blk .{ .tool = self.allocator.dupe(u8, asked.remembered.tool) catch return false, .digest = asked.remembered.digest };
            }
            return false;
        };
        defer self.allocator.free(asked.tool);
        return self.alwaysAllows(asked.key());
    }

    /// Remember an "Always allow" for `key`: in the per-user store, or — with
    /// no store, or a write that failed — for this session. Only a click on
    /// the card reaches here (`answerPermission`); nothing the agent calls does.
    fn rememberAlways(self: *AgentSession, key: permissions.Key) void {
        if (!permissions.isRememberable(key)) return;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        if (self.permissions_file != null and
            permissions.remember(self.allocator, self.storeIo(), self.permissions_file, self.project.root, key)) return;
        const tool = self.allocator.dupe(u8, key.tool) catch return;
        self.session_allowed.append(self.allocator, .{ .tool = tool, .digest = key.digest }) catch self.allocator.free(tool);
    }

    /// The tools the bridge answered from the store without a card since the
    /// last call, oldest first (owned by `allocator`; free each and the slice).
    pub fn takeAutoAllowed(self: *AgentSession, allocator: Allocator) Allocator.Error![][]u8 {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        const out = try allocator.alloc([]u8, self.auto_allowed.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |name| allocator.free(name);
            allocator.free(out);
        }
        for (self.auto_allowed.items) |name| {
            out[filled] = try allocator.dupe(u8, name);
            filled += 1;
        }
        for (self.auto_allowed.items) |name| self.allocator.free(name);
        self.auto_allowed.clearRetainingCapacity();
        return out;
    }

    fn noteAutoAllowed(self: *AgentSession, tool: []const u8) void {
        const copy = self.allocator.dupe(u8, tool) catch return;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        // A turn that calls one tool twenty times is one line, not twenty.
        for (self.auto_allowed.items) |name| {
            if (std.mem.eql(u8, name, tool)) {
                self.allocator.free(copy);
                return;
            }
        }
        self.auto_allowed.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    /// What an Always allow on the card for `request_id` would remember, as
    /// owned copies (null: no such prompt — a question, or one already gone).
    fn takeAsked(self: *AgentSession, request_id: []const u8) ?Remembered {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        for (self.approvals.items, 0..) |asked, index| {
            if (!std.mem.eql(u8, asked.id, request_id)) continue;
            _ = self.approvals.orderedRemove(index);
            self.allocator.free(asked.id);
            self.allocator.free(asked.lane);
            self.allocator.free(asked.tool_use_id);
            return asked.remembered;
        }
        return null;
    }

    // ─── The model picker ─────────────

    /// The saved choice and cost total of the active provider's conversation,
    /// read back at create and after a switch. A saved model name that could
    /// not be a `--model` value is dropped rather than put in an argv.
    fn restoreChoice(self: *AgentSession) Allocator.Error!void {
        var saved = self.loadState();
        defer saved.deinit();
        _ = self.syncChoice();
        self.cost_total = saved.cost_usd;
    }

    /// **Read the person's model and effort choice back from disk**
    /// (`state_file.readChoice`), where every door writes it. Answers whether
    /// it changed.
    fn syncChoice(self: *AgentSession) bool {
        self.choice_generation = agent.state_file.generation();
        const fresh = agent.state_file.readChoiceOf(self.allocator, self.project, self.provider, self.accounts.idOf(self.provider));
        const changed = !sameOptional(self.model_choice, fresh.model) or !sameOptional(self.effort_choice, fresh.effort);
        if (self.model_choice) |old| self.allocator.free(old);
        if (self.effort_choice) |old| self.allocator.free(old);
        self.model_choice = fresh.model;
        self.effort_choice = fresh.effort;
        return changed;
    }

    /// Ask the active provider's CLI which models it takes (`agent.models`:
    /// a static list for Claude Code, one local command for Codex).
    fn refreshModels(self: *AgentSession) Allocator.Error!void {
        const fresh = try agent.models.list(self.allocator, blocking_io.io(), self.provider, self.discovery().executable, self.accounts.of(self.provider));
        self.models.deinit();
        self.models = fresh;
    }

    /// **What the CLI offers**, for the picker: its models (each with the
    /// efforts it takes), its default, and where the list came from.
    pub fn modelList(self: *const AgentSession) agent.models.ModelList {
        return self.models;
    }

    /// **Pick the model** the next spawn passes to the CLI (null: its own
    /// default), keeping the effort when the new model takes it. The caller
    /// restarts a running session so the pick applies from the next turn
    /// (`ChatPane`, or `followChoice`). Returns whether anything changed; a
    /// name that could not be a `--model` value changes nothing.
    pub fn setModelChoice(self: *AgentSession, choice: ?[]const u8) Allocator.Error!bool {
        const effort: ?[]const u8 = if (self.effort_choice) |level|
            (if (self.models.models.len == 0 or self.models.takesEffort(choice, level)) level else null)
        else
            null;
        return self.setChoice(choice, effort);
    }

    /// **Pick the reasoning effort** (null: the CLI's own) for the current
    /// model. Returns whether anything changed.
    pub fn setEffortChoice(self: *AgentSession, effort: ?[]const u8) Allocator.Error!bool {
        return self.setChoice(self.model_choice, effort);
    }

    /// Model and effort at once, through the one writer every door shares
    /// (`state_file.writeChoice`), then read back.
    pub fn setChoice(self: *AgentSession, model: ?[]const u8, effort: ?[]const u8) Allocator.Error!bool {
        if (sameOptional(self.model_choice, model) and sameOptional(self.effort_choice, effort)) return false;
        const model_changed = !sameOptional(self.model_choice, model);
        agent.state_file.writeChoiceOf(self.allocator, self.project, self.provider, self.accounts.idOf(self.provider), model, effort) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("model choice not saved ({s}); the choice is unchanged", .{@errorName(err)});
                return false;
            },
        };
        if (model_changed) {
            // The model the CLI reported was the old choice's: until the next
            // `init` the title bar names what was picked (`titleModel`).
            if (self.model) |old| self.allocator.free(old);
            self.model = null;
        }
        _ = self.syncChoice();
        return true;
    }

    /// The effort the next spawn passes: the choice, unless the list the CLI
    /// gave says the chosen model does not take it.
    pub fn spawnEffort(self: *const AgentSession) ?[]const u8 {
        const level = self.effort_choice orelse return null;
        if (self.models.models.len == 0 and self.models.default == null) return level;
        return if (self.models.takesEffort(self.model_choice, level)) level else null;
    }

    fn choiceSignature(self: *const AgentSession) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(self.model_choice orelse "\x00default");
        hash.update("\x01");
        hash.update(self.spawnEffort() orelse "\x00own");
        return hash.final();
    }

    /// **Follow the person's model and effort choice**, every frame beside
    /// `followPermissions`: a choice made through any door in this process
    /// (the picker, `/agent_model`, the `set_agent_model` tool) is read back,
    /// and a running CLI that is not in a turn (`busy`) is restarted on its
    /// own conversation with it. Answers whether it restarted.
    pub fn followChoice(self: *AgentSession, busy: bool) bool {
        if (agent.state_file.generation() != self.choice_generation) _ = self.syncChoice();
        if (busy or !self.isRunning()) return false;
        if (self.choiceSignature() == self.spawned_choice) return false;
        log.info("model choice changed; restarting {s} on its conversation", .{providerName(self.provider)});
        self.restart() catch |err| {
            log.warn("{s} not restarted for the new model ({s}); it applies at the next start", .{ providerName(self.provider), @errorName(err) });
            return false;
        };
        return true;
    }

    /// Take the models the CLI reported (Claude's `initialize`, Gemini's and
    /// Antigravity's session) or Codex's live catalog, once each arrives.
    fn takeReportedModels(self: *AgentSession) void {
        if (self.host.takeReportedModels()) |reported| {
            self.models.deinit();
            self.models = reported;
        }
        const live = self.live orelse return;
        if (!live.done.load(.acquire) or live.taken) return;
        live.taken = true;
        live.thread.join();
        if (self.provider == .codex and live.list.models.len > 0 and agent.launch.startsTheSame(live.set_up, self.accounts.of(.codex))) {
            self.models.deinit();
            self.models = live.list;
            live.list = .{};
        }
    }

    /// Start asking Codex for its live catalog, once per editor run and account, after
    /// its first session started (`live_models`).
    fn askLiveModels(self: *AgentSession) void {
        if (!self.live_models or self.provider != .codex) return;
        const set_up = self.accounts.of(.codex);
        if (self.live) |live| {
            if (agent.launch.startsTheSame(live.set_up, set_up)) return;
            // Another account's list. One still being asked for is not waited for here.
            if (!live.done.load(.acquire)) return;
            live.destroy();
            self.live = null;
        }
        const executable = self.discovery().executable orelse return;
        self.live = LiveModels.start(self.allocator, executable, set_up) catch |err| blk: {
            log.info("codex live model list not asked ({s}); the bundled one stays", .{@errorName(err)});
            break :blk null;
        };
    }

    /// `codex debug models` on a thread of its own: the CLI asks its provider
    /// over the network, which the frame loop never waits for.
    pub const LiveModels = struct {
        allocator: Allocator,
        executable: []u8,
        /// The account they are of, held as long as this is.
        set_up: ?*agent.launch.SetUp,
        thread: std.Thread,
        done: std.atomic.Value(bool) = .init(false),
        taken: bool = false,
        list: agent.models.ModelList = .{},

        fn start(allocator: Allocator, executable: []const u8, set_up: ?*agent.launch.SetUp) !*LiveModels {
            const self = try allocator.create(LiveModels);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .executable = try allocator.dupe(u8, executable), .set_up = set_up, .thread = undefined };
            errdefer allocator.free(self.executable);
            self.thread = try std.Thread.spawn(.{}, run, .{self});
            if (set_up) |one| _ = one.retain();
            return self;
        }

        fn run(self: *LiveModels) void {
            self.list = agent.models.askCodex(self.allocator, blocking_io.io(), self.executable, self.set_up, true) catch .{};
            self.done.store(true, .release);
        }

        fn destroy(self: *LiveModels) void {
            if (!self.taken) self.thread.join();
            self.list.deinit();
            self.allocator.free(self.executable);
            if (self.set_up) |one| one.release();
            self.allocator.destroy(self);
        }
    };

    /// **The model as the editor names it** ("Opus 5.6"): `titleModel` through
    /// the CLI's own list (`ModelList.nameOf`); with neither a report nor a
    /// pick, what the list says its default runs. Null when none is known. In
    /// `buffer`, or borrowed until the list or the model changes: use it
    /// within the frame.
    pub fn modelName(self: *const AgentSession, buffer: []u8) ?[]const u8 {
        const list = self.modelList();
        const slug = self.titleModel() orelse return list.defaultName(buffer);
        return list.nameOf(buffer, slug);
    }

    /// The slug behind `modelName`: the model the CLI reported, or — between a
    /// pick and the `init` that confirms it — the model that was picked.
    /// Null when neither is known (the CLI's default, before its first `init`).
    pub fn titleModel(self: *const AgentSession) ?[]const u8 {
        return self.model orelse self.model_choice;
    }

    /// The active provider's CLI was found.
    pub fn available(self: *const AgentSession) bool {
        return self.discovery().executable != null;
    }

    /// Any offered provider's CLI was found (a CLI the editor does not offer,
    /// `api.offered_providers`, does not count).
    pub fn anyAvailable(self: *const AgentSession) bool {
        for (self.discoveries) |found| {
            if (found.executable != null and api.isOffered(found.provider)) return true;
        }
        return false;
    }

    /// **What a look at the computer found** (`agent/setup.zig`): its CLIs are the ones
    /// to start from here on. With no choice made (by a flag, the project or a click)
    /// and nothing started, the agent to begin with is the look's: one that works, the
    /// one used last first.
    pub fn takeLook(self: *AgentSession, computer: *const setup.Computer) Allocator.Error!void {
        const fresh = try computer.discoveriesFor(self.allocator);
        for (&self.discoveries) |*found| discover.deinitDiscovery(self.allocator, found);
        self.discoveries = fresh;
        self.looking = false;
        if (self.options.provider == null and !self.isRunning()) {
            const wanted = switch (computer.step(null)) {
                .use, .sign_in => |provider| provider,
                .repair => |what| what.provider,
                .instead, .choose => self.provider,
            };
            if (wanted != self.provider) try self.beginWith(wanted);
        }
        if (self.status == .no_cli and self.available()) self.status = .stopped;
        if (self.status == .stopped and !self.available()) self.status = .no_cli;
        try self.refreshModels();
        if (self.discovery().executable) |executable| log.info("agent CLI ({s}): {s}", .{ providerName(self.provider), executable });
    }

    /// **Why nothing is started**, a sentence for the person: the account they chose for the
    /// active provider can't be used (`session_accounts.zig`). Null when it can.
    pub fn accountStopped(self: *const AgentSession) ?[]const u8 {
        return self.accounts.stopped(self.provider);
    }

    /// **Read the person's accounts again** before a look at the computer: a file mended by
    /// hand, or changed in another window.
    pub fn readAccounts(self: *AgentSession) void {
        if (self.isRunning()) return;
        const program = self.allocator.dupe(u8, self.accounts.programOf(self.provider)) catch return;
        defer self.allocator.free(program);
        const changed = self.accounts.read(self.project) catch |err| {
            log.warn("the accounts are not read again: {s}", .{@errorName(err)});
            return;
        };
        if (changed.contains(self.provider)) self.accountChanged(program);
    }

    /// **Follow the person's accounts**, every frame beside `followChoice`: one that was
    /// changed or removed, in this window (Settings), in another or at a terminal, counts from
    /// the moment its agent is idle (`busy`). A running agent whose start would be another now is ended, and looked for
    /// and started again as when the project opened. Answers whether that is so.
    pub fn followAccounts(self: *AgentSession, busy: bool) bool {
        if (busy or !self.accounts.isBehind()) return false;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const program = arena.dupe(u8, self.accounts.programOf(self.provider)) catch return false;
        const id: ?[]const u8 = if (self.accounts.idOf(self.provider)) |text| arena.dupe(u8, text) catch return false else null;
        const folder = self.accounts.folderOf(arena, self.provider) catch return false;
        const changed = self.accounts.read(self.project) catch |err| {
            log.warn("the accounts are not read again: {s}", .{@errorName(err)});
            return false;
        };
        if (!changed.contains(self.provider)) return false;
        log.info("the account of {s} changed; it starts anew", .{providerName(self.provider)});
        self.stop();
        self.dropStaleEvents();
        if (!sameOptional(id, self.accounts.idOf(self.provider))) {
            // Chosen for this project at another door: a conversation goes along only in
            // the folder it is in (`switchAccount`).
            const now = self.accounts.folderOf(arena, self.provider) catch null;
            if (!session_accounts.sameFolder(folder, now)) self.takeConversation();
            self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
        }
        self.accountChanged(program);
        return true;
    }

    /// The active provider's account is another than before, or was changed: whose program
    /// `program_before` was ("": the one that is found) may not be its. The setup card looks
    /// at it and starts it (`looking`).
    fn accountChanged(self: *AgentSession, program_before: []const u8) void {
        const program = self.accounts.programOf(self.provider);
        if (!std.mem.eql(u8, program, program_before)) {
            const found = &self.discoveries[@backingInt(self.provider)];
            discover.deinitDiscovery(self.allocator, found);
            found.* = .{
                .provider = self.provider,
                .executable = if (program.len > 0) self.allocator.dupe(u8, program) catch null else null,
                .version = null,
                .install_hint = discover.installHint(self.provider),
            };
        }
        self.looking = true;
        self.status = if (self.available()) .stopped else .no_cli;
    }

    /// Another provider's adapter before anything ran: there is no conversation to keep,
    /// and nobody chose it, so nothing is written to the project.
    fn beginWith(self: *AgentSession, provider: api.Provider) Allocator.Error!void {
        const replacement = try agent.Host.create(self.allocator, provider);
        self.host.destroy();
        self.provider = provider;
        self.host = replacement;
        self.configureHost();
        try self.restoreChoice();
    }

    /// Replace the adapter with another provider's. The running session (if any)
    /// is stopped. Each provider resumes only its own saved conversation.
    pub fn switchProvider(self: *AgentSession, provider: api.Provider) Allocator.Error!void {
        if (provider == self.provider) return;
        // Allocate first so a failed allocation leaves the old host valid.
        const replacement = try agent.Host.create(self.allocator, provider);
        self.keepConversation();
        try self.takeOver(provider, replacement, false);
    }

    /// What `switchAccount` did with the conversation.
    pub const Moved = enum {
        /// The account was in use already.
        nothing,
        /// Both accounts work in one folder: the conversation goes on.
        same_conversation,
        /// The account has its own, and goes on with that or begins one.
        its_own,
    };

    /// **Use the account `id` of `provider` in this project from here on** (the agent's bare
    /// name: the usual one), because the person said so. The running agent is ended; the
    /// setup card looks at the other and starts it (`looking`). A conversation is in its
    /// account's folder: only one that shares it goes on with the same. On an error the one
    /// before stays, and so does its agent.
    pub fn switchAccount(self: *AgentSession, provider: api.Provider, id: []const u8) agent.accounts.WriteError!Moved {
        const same_provider = provider == self.provider;
        const now = self.accounts.idOf(provider) orelse providerName(provider);
        if (same_provider and self.accountStopped() == null and std.mem.eql(u8, now, id)) return .nothing;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const folder = try self.accounts.folderOf(arena, provider);
        const program = try arena.dupe(u8, self.accounts.programOf(provider));
        var replacement = try agent.Host.create(self.allocator, provider);
        var taken = false;
        errdefer if (!taken) replacement.destroy();
        self.keepConversation();
        try self.accounts.choose(self.project, provider, id);
        const goes_on = same_provider and self.hasConversation() and
            session_accounts.sameFolder(folder, try self.accounts.folderOf(arena, provider));
        taken = true;
        try self.takeOver(provider, replacement, goes_on);
        self.accountChanged(program);
        return if (goes_on) .same_conversation else .its_own;
    }

    /// Whether something was said in the conversation there is. An agent may name one from
    /// its start, before anybody spoke.
    pub fn hasConversation(self: *const AgentSession) bool {
        return self.session_id != null and !self.awaiting_first_turn;
    }

    /// Write down the conversation of the account in use, before another takes over.
    fn keepConversation(self: *AgentSession) void {
        if (self.session_id != null) {
            self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
        } else {
            // Migrate an older active-only file even when switching before spawn.
            var saved = self.loadState();
            defer saved.deinit();
            if (saved.session_id != null or saved.model_choice != null) self.saveProviderState(.{
                .provider = providerName(self.provider),
                .session_id = saved.session_id,
                .model = saved.model,
                .model_choice = saved.model_choice,
                .effort_choice = self.effort_choice,
                .cost_usd = saved.cost_usd,
                .account = self.accounts.idOf(self.provider),
            }) catch |err| log.warn("agent conversation not saved: {s}", .{@errorName(err)});
        }
    }

    /// The conversation of the account in use, in the place of the one there is, which is
    /// in its own account's file.
    fn takeConversation(self: *AgentSession) void {
        if (self.session_id) |old| self.allocator.free(old);
        if (self.model) |old| self.allocator.free(old);
        const restored = self.loadProviderState();
        if (restored.model_choice) |choice| self.allocator.free(choice);
        self.session_id = restored.session_id;
        self.model = restored.model;
        self.cost_total = restored.cost_usd;
        self.awaiting_first_turn = false;
    }

    /// End what runs, and put `replacement`, `provider`'s adapter, in its place with the
    /// conversation of its account, or with the one there is (`goes_on`).
    fn takeOver(self: *AgentSession, provider: api.Provider, replacement: agent.Host, goes_on: bool) Allocator.Error!void {
        self.stop();
        self.host.destroy();
        self.provider = provider;
        self.options.provider = provider;
        self.host = replacement;
        self.configureHost();
        // A policy decides on exact arguments, so it does not go with the
        // person to a CLI that gives none (`startTurbo`'s rule).
        // Nor does one whose only limit is money go to one that reports none.
        const caps = self.capabilities();
        if (self.turbo) |mode| {
            if (caps.exact_calls and mode.policy.holdsUnder(caps.reports_cost)) {
                mode.setCli(providerName(provider), caps.reports_cost);
            } else _ = self.stopTurbo();
        }
        if (self.model) |old| self.allocator.free(old);
        self.model = null;
        if (!goes_on) self.takeConversation();
        _ = self.syncChoice();
        try self.refreshModels();
        self.status = if (self.available()) .stopped else .no_cli;
        self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
        log.info("agent provider is now {s}", .{providerName(provider)});
    }

    /// Where the running MCP server listens (needed before `spawn`).
    pub fn setMcpUrl(self: *AgentSession, url: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, url);
        if (self.mcp_url) |old| self.allocator.free(old);
        self.mcp_url = copy;
    }

    /// The contract interface over the host.
    pub fn agentHost(self: *AgentSession) api.AgentHost {
        return self.host.interface();
    }

    /// The `approve` bridge for `mcp.Server.Options.approve`.
    pub fn approveHandler(self: *AgentSession) mcp_tools.ApproveHandler {
        return .{ .ctx = self, .call = handleApprove };
    }

    /// The engine's own door for a read-only turn, for `mcp.Server.Options.
    /// gate`: while one runs, every tool that mutates the main copy is
    /// refused, whatever the CLI's permissions let through — except making a
    /// lane and starting a session in it (`api.read_only_turn_lane_tools`);
    /// a call routed to a lane is not the main copy's (`gateRefusal`).
    /// Thread-safe (an atomic load).
    pub fn toolGate(self: *AgentSession) mcp_tools.ToolGate {
        return .{ .ctx = self, .refuses = refusesTool, .denied = deniesTool };
    }

    fn refusesTool(ctx: *anyopaque, tool_name: []const u8) bool {
        const self: *AgentSession = @ptrCast(@alignCast(ctx));
        if (!self.read_only_turn.load(.acquire)) return false;
        if (api.makesLaneInReadOnlyTurn(tool_name)) return false;
        return mcp_tools.mutates(tool_name);
    }

    /// Start a session: writes the instructions file, resumes the saved session
    /// id when `.zigame/agent.json` has one, and spawns the CLI against the MCP
    /// server. `error.NotInstalled` when no CLI was discovered.
    pub fn spawn(self: *AgentSession) api.Error!void {
        var saved = self.loadState();
        defer saved.deinit();
        self.resume_retried = false;
        self.dropHeld();
        try self.spawnWith(saved.session_id, saved.cost_usd);
    }

    /// End the running session (if any) and start a new one, resuming the same
    /// conversation when the provider still has it.
    ///
    /// ⚠ **The stopped process's `exited` is dropped here**, not left in the
    /// host's queue: the next `poll` would read it as the NEW spawn exiting
    /// before its first `init` — a resume the CLI rejected — and replace the
    /// conversation with a fresh one. Found with the model picker, the first
    /// caller that restarts a session that is still RUNNING
    /// (`agent_session_turn_tests.zig`).
    pub fn restart(self: *AgentSession) api.Error!void {
        self.stop();
        self.dropStaleEvents();
        try self.spawn();
    }

    /// **Follow the person's compaction window** (Settings → Coding agents):
    /// the next spawn uses `tokens`, and a running CLI that is not in
    /// a turn (`busy`) is restarted on its own conversation at once, the way
    /// the model picker restarts it. The shell calls this every frame with
    /// the store's value; a frame that brings nothing new does nothing, and a
    /// restart that fails leaves no CLI running, so it is not retried.
    pub fn followAutoCompact(self: *AgentSession, tokens: ?u32, busy: bool) void {
        self.auto_compact_tokens = tokens;
        if (busy or !self.isRunning()) return;
        if (std.meta.eql(self.spawned_auto_compact, tokens)) return;
        log.info("compaction window changed; restarting {s} on its conversation", .{providerName(self.provider)});
        self.restart() catch |err| log.warn("{s} not restarted for the new compaction window ({s}); it applies at the next start", .{ providerName(self.provider), @errorName(err) });
    }

    /// Drain what the stopped process left in the host's queue. Its stderr
    /// still reaches the log; nothing else is news about the next process.
    fn dropStaleEvents(self: *AgentSession) void {
        const stale = self.agentHost().poll(self.allocator) catch return;
        defer self.agentHost().freeEvents(self.allocator, stale);
        for (stale) |event| switch (event) {
            .stderr_line => |line| log.info("{s}", .{line}),
            else => {},
        };
    }

    /// `saved_cost` is the running total `resume_session_id` had reached when
    /// the editor last saw it (null: never seen); a fresh session starts at 0.
    fn spawnWith(self: *AgentSession, resume_session_id: ?[]const u8, saved_cost: ?f64) api.Error!void {
        // Nothing of the folder's may start before the person answers its
        // trust card — the CLI reads the folder's own settings at spawn.
        if (self.trust == .pending) return error.TrustPending;
        // Nor with another account than the one the person chose.
        if (self.accountStopped() != null) return error.AccountStopped;
        const executable = self.discovery().executable orelse return error.NotInstalled;
        // The person's lists as they are now: the mode, the denied
        // tools and the standing instructions all follow them.
        self.refreshPolicy();
        // The person's model and effort as every door last wrote them.
        _ = self.syncChoice();
        const mcp_url = self.mcp_url orelse return error.SpawnFailed;
        self.writeSystemPrompt() catch |err| {
            log.warn("{s} not written ({s}); the agent runs without the editor instructions", .{ system_prompt_file, @errorName(err) });
        };
        const system_prompt_path = self.project.resolve(self.allocator, system_prompt_file) catch return error.OutOfMemory;
        defer self.allocator.free(system_prompt_path);
        const caps = self.capabilities();
        // A provider that cannot resume is always given a fresh session, so it
        // never sees an id it would reject.
        const resume_id = if (caps.supports_resume) resume_session_id else null;
        // Turbo mode's money limit counts from the total the CLI starts at.
        self.fillExtraArgs(if (resume_id != null) saved_cost orelse 0 else 0);
        // **Every prompt skipped**: the CLI starts in its own no-ask
        // mode. The bridge stays wired where the plan card and questions come
        // through it, and where a denied tool is the CLI's own (only the
        // bridge can refuse that one for a CLI whose bridge is a hook).
        const skip = self.bypassOn();
        self.fillDisallowed(caps.tool_name_prefix) catch return error.OutOfMemory;
        const claude_lanes = if (self.provider == .claude) try self.claudeLanes(mcp_url) else null;
        const settings_path = if (self.provider == .claude) try self.writeClaudeSettings(mcp_url, claude_lanes) else null;
        const config: api.SpawnConfig = .{
            .provider = self.provider,
            .executable = executable,
            .cwd = self.project.root,
            .mcp_url = mcp_url,
            .resume_session_id = resume_id,
            .permission_mode = if (skip) .bypass else .default,
            .allowed_tools = self.allowedTools(),
            .disallowed_tools = self.disallowed.items,
            .system_prompt_file = system_prompt_path,
            .settings_file = settings_path,
            .approvals_via_mcp = caps.approvals_via_mcp and (!skip or caps.plan_turns or self.deniesCliTool()),
            // The person's pick; null leaves the CLI on its own default.
            .model = self.model_choice,
            // Their effort, unless the CLI's list says the model takes none.
            .effort = self.spawnEffort(),
            // A folder opened without trusting: the CLI's project settings off.
            .project_settings = self.trust == .trusted,
            .set_up = self.accounts.of(self.provider),
        };
        // The person's compaction window: the adapter decides how its
        // CLI is told, and keeps a window the person set themselves.
        switch (self.host) {
            .claude => |host| {
                host.options.auto_compact_tokens = self.auto_compact_tokens;
                host.options.lanes = claude_lanes;
            },
            .codex => |host| host.options.auto_compact_tokens = self.auto_compact_tokens,
            .gemini, .antigravity => {},
        }
        // A lane's Codex session runs as this one does (`codex_lanes.Base`).
        if (self.codex_lanes) |lanes| try lanes.setBase(if (self.provider == .codex) .{
            .executable = executable,
            .mcp_url = mcp_url,
            .permission_mode = config.permission_mode,
            .model = config.model,
            .system_prompt_file = system_prompt_path,
            .approvals_via_mcp = config.approvals_via_mcp,
            .project_settings = config.project_settings,
            .auto_compact_tokens = self.auto_compact_tokens,
            .set_up = config.set_up,
        } else null);
        self.cli_asks_nothing.store(skip, .release);
        try self.agentHost().spawn(config);
        self.spawned_auto_compact = self.auto_compact_tokens;
        self.spawned_policy = self.policySignature();
        self.spawned_choice = self.choiceSignature();
        self.askLiveModels();
        if (skip) log.warn("every permission prompt is skipped in this project (D49): {s} runs shell commands, edits, downloads and the network without asking", .{providerName(self.provider)});
        // A resumed conversation's CLI continues from the total its transcript
        // saved, so the first turn is measured from what the editor last saw.
        if (resume_id != null) {
            self.cost_meter = .resumed(saved_cost);
            self.cost_total = saved_cost;
        } else {
            self.cost_meter = .fresh();
            self.cost_total = null;
        }
        self.status = .starting;
        self.init_seen = false;
        self.exit_code = null;
        self.resumed = resume_id != null;
        self.awaiting_first_turn = resume_id == null;
        self.resume_fallback = false;
        self.resent_turns = false;
        self.spawns +%= 1;
        if (self.host.sessionId()) |id| self.rememberSessionId(id) catch return error.OutOfMemory;
        if (resume_id) |id| log.info("resuming agent session {s}", .{id});
    }

    /// The tool allowlist under the active provider's own tool-name prefix.
    fn allowedTools(self: *const AgentSession) []const []const u8 {
        return switch (self.provider) {
            .claude => &api.default_allowed_tools,
            .codex => &agent.codex.default_allowed_tools,
            .gemini => &agent.gemini.default_allowed_tools,
            .antigravity => &agent.antigravity.default_allowed_tools,
        };
    }

    /// Drain the host's events (frame loop; free with `freeEvents`), tracking
    /// `init` (session id and model → `agent.json`) and `exited`. A saved session
    /// the CLI could not resume exits before its first `init`; that case starts a
    /// fresh session once and sets `resume_fallback`. A CLI that opened the fresh
    /// one itself says so in its `init` (`started_over`), and one that ended
    /// with a reason (not signed in, say) would only end again.
    pub fn poll(self: *AgentSession, allocator: Allocator) api.Error![]api.Event {
        // Codex's live catalog, once its thread is done.
        self.takeReportedModels();
        const own = try self.agentHost().poll(allocator);
        // The lanes' Codex sessions, each its lane's group, after the main's.
        const events = if (self.codex_lanes) |lanes| lanes.poll(allocator, own) else own;
        const reports_cost = self.capabilities().reports_cost;
        var said_why = false;
        for (events) |*event| switch (event.*) {
            .init => |info| {
                self.init_seen = true;
                self.dropHeld();
                self.status = .ready;
                if (info.started_over) {
                    self.resume_fallback = true;
                    self.cost_meter = .fresh();
                    self.cost_total = null;
                }
                self.remember(info.session_id, info.model) catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
                self.takeReportedModels();
            },
            .result => |*result| {
                // The turn is over: nothing is read-only any more. ⚠ But what
                // Antigravity CLI goes on with by itself is held as its last
                // turn was (`GeminiHost.hasTurn`), and its host leaves the
                // engine's tools to this door: it stays shut until the next
                // message.
                if (self.provider != .antigravity) self.read_only_turn.store(false, .release);
                self.plan_turn.store(false, .release);
                self.noteConversation();
                // What THIS turn cost, from the running total — only where
                // the provider reports money at all.
                if (reports_cost) {
                    result.turn_cost_usd = self.cost_meter.observe(result.cost_usd);
                    self.noteCostTotal(result.cost_usd);
                }
            },
            // A lane subagent's task names its lane (`Hooks.label`).
            .subagent => |news| if (news.what == .started) if (self.lane_hooks) |hooks| hooks.label(news.agent_id, news.text),
            .exited => |exit| {
                self.status = .exited;
                self.exit_code = exit.code;
                said_why = exit.reason.len > 0;
                self.read_only_turn.store(false, .release);
                self.plan_turn.store(false, .release);
            },
            else => {},
        };
        if (self.status == .exited and self.resumed and !self.init_seen and !self.resume_retried and !said_why and !self.closing) {
            log.warn("saved agent session could not be resumed (exit {d}); starting a fresh one", .{self.exit_code orelse -1});
            self.resume_retried = true;
            self.forgetSessionId();
            self.spawnWith(null, null) catch |err| {
                log.warn("fresh agent session not started: {s}", .{@errorName(err)});
                return events;
            };
            self.resume_fallback = true;
            self.sendHeld();
        }
        return events;
    }

    /// Release events from `poll`.
    pub fn freeEvents(self: *AgentSession, allocator: Allocator, events: []api.Event) void {
        self.agentHost().freeEvents(allocator, events);
    }

    /// True once after a failed resume was replaced by a fresh session.
    pub fn takeResumeFallback(self: *AgentSession) bool {
        defer self.resume_fallback = false;
        return self.resume_fallback;
    }

    /// Queue a user turn. A read-only one is marked BEFORE it is sent, so the
    /// gate is closed by the time the CLI can call a tool; a send that fails
    /// leaves it as it was.
    ///
    /// A plan turn is a read-only turn whose plan the person may approve: it is
    /// refused where the CLI has no plan step (`Capabilities.plan_turns`), and
    /// otherwise marked exactly like a read-only one plus `plan_turn`.
    pub fn send(self: *AgentSession, turn: api.Turn) api.Error!void {
        var effective = turn;
        // The engine's door answers from the lists as they are at this turn:
        // a deny made by another process holds from here.
        self.refreshPolicy();
        if (turn.plan) {
            if (!self.capabilities().plan_turns) return error.PlanUnsupported;
            effective.read_only = true;
        }
        const was_read_only = self.read_only_turn.load(.acquire);
        const was_plan = self.plan_turn.load(.acquire);
        if (effective.read_only) self.read_only_turn.store(true, .release);
        if (effective.plan) self.plan_turn.store(true, .release);
        self.agentHost().send(effective) catch |err| {
            self.read_only_turn.store(was_read_only, .release);
            self.plan_turn.store(was_plan, .release);
            return err;
        };
        if (!effective.read_only) self.read_only_turn.store(false, .release);
        self.noteConversation();
        self.checkpoint_reminder.reset();
        if (self.resumed and !self.init_seen and turn.attachments.len == 0) {
            const text = self.allocator.dupe(u8, turn.text) catch return;
            self.held_turns.append(self.allocator, .{ .text = text, .read_only = turn.read_only, .plan = turn.plan }) catch self.allocator.free(text);
        }
    }

    /// Send the fresh session what the one that could not resume was sent.
    fn sendHeld(self: *AgentSession) void {
        defer self.dropHeld();
        for (self.held_turns.items) |turn| {
            self.send(.{ .text = turn.text, .read_only = turn.read_only, .plan = turn.plan }) catch |err| {
                log.warn("the message did not reach the fresh session: {s}", .{@errorName(err)});
                return;
            };
            self.resent_turns = true;
        }
    }

    fn dropHeld(self: *AgentSession) void {
        for (self.held_turns.items) |turn| self.allocator.free(turn.text);
        self.held_turns.clearRetainingCapacity();
    }

    /// Something was said in the running conversation: from now on it can be
    /// resumed, so its id is saved.
    fn noteConversation(self: *AgentSession) void {
        if (!self.awaiting_first_turn) return;
        self.awaiting_first_turn = false;
        self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
    }

    /// **The plan card's Approve**: allow the
    /// CLI to leave plan mode (and tell it to), and open the engine's gate for
    /// the rest of the turn. The gate opens BEFORE the answer is handed over,
    /// so the first write the CLI makes on reading "allow" is not refused; if
    /// the answer cannot be delivered (the request timed out) it closes again,
    /// because then nobody said yes.
    pub fn approvePlan(self: *AgentSession, request_id: []const u8) api.Error!void {
        const was_plan = self.plan_turn.swap(false, .acq_rel);
        const was_read_only = self.read_only_turn.load(.acquire);
        if (was_plan) self.read_only_turn.store(false, .release);
        self.answerPermission(request_id, .{ .allow = .{ .leave_plan_mode = true } }) catch |err| {
            if (was_plan) {
                self.read_only_turn.store(was_read_only, .release);
                self.plan_turn.store(true, .release);
            }
            return err;
        };
    }

    /// **The plan card's Reject or Edit**: the CLI stays in plan mode and the
    /// gate stays shut; `message` is what the agent reads.
    pub fn rejectPlan(self: *AgentSession, request_id: []const u8, message: []const u8) api.Error!void {
        return self.answerPermission(request_id, .{ .deny = .{ .message = message } });
    }

    /// Whether a plan turn's plan is still waiting for the person.
    pub fn planPending(self: *const AgentSession) bool {
        return self.plan_turn.load(.acquire);
    }

    /// Stop the current turn (the session stays).
    pub fn interrupt(self: *AgentSession) api.Error!void {
        return self.agentHost().interrupt();
    }

    /// Answer a `permission_request` event. **Always allow** (`allow.persist`)
    /// writes the per-user store BEFORE the answer is handed over, so the
    /// call the CLI makes next — or its retry — is answered from it; the CLI
    /// itself is sent the same allow as Allow once (no rule for it to keep).
    pub fn answerPermission(self: *AgentSession, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        const asked = self.takeAsked(request_id);
        defer if (asked) |remembered| self.allocator.free(remembered.tool);
        switch (decision) {
            .allow => |allow| if (allow.persist) {
                if (asked) |remembered| self.rememberAlways(remembered.key());
            },
            .deny => {},
        }
        return self.agentHost().answerPermission(request_id, decision);
    }

    /// Answer a `question` event with `{"questions":…,"answers":{…}}`. The
    /// answers are kept (`answers`, the person's choices) BEFORE they are
    /// handed over, like `answerPermission`'s store: the agent's next call —
    /// a `set_art_style` naming the look just picked — may reach the approve
    /// bridge the moment the hand-over lands, and found nothing kept yet, so
    /// the card the person had answered came up again (a gate16 flake on a
    /// loaded machine, 2026-11-12). A hand-over that fails keeps them too:
    /// they are the person's choices all the same.
    pub fn answerQuestion(self: *AgentSession, request_id: []const u8, answers_json: []const u8) api.Error!void {
        self.keepAnswers(answers_json);
        try self.agentHost().answerQuestion(request_id, answers_json);
    }

    /// Keep every answer of an `answers_json` (its `answers` object's
    /// strings), normalised; an unreadable one keeps nothing. The chat calls
    /// it for a card whose answers go as the person's next message (the
    /// bridge had stopped waiting): they are the person's choices all the same.
    pub fn keepAnswers(self: *AgentSession, answers_json: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), answers_json, .{}) catch return;
        if (root != .object) return;
        const given = root.object.get("answers") orelse return;
        if (given != .object) return;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        for (given.object.values()) |value| {
            if (value != .string) continue;
            const kept = chosen_style.normalize(self.allocator, value.string) catch return;
            if (self.answers.items.len == max_answers_kept) self.allocator.free(self.answers.orderedRemove(0));
            self.answers.append(self.allocator, kept) catch {
                self.allocator.free(kept);
                return;
            };
        }
    }

    /// **A `set_art_style` the person already chose**:
    /// the look it names, when
    /// its `style` is found among this session's answers (`chosen_style`).
    fn chosenStyle(self: *AgentSession, tool_name: []const u8, input_json: []const u8) ?*const art_styles.Look {
        if (!std.mem.eql(u8, permissions.toolKey(tool_name), art_style_tool)) return null;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const input = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{}) catch return null;
        if (input != .object) return null;
        const style = input.object.get("style") orelse return null;
        if (style != .string) return null;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        return chosen_style.chosenLook(self.answers.items, style.string);
    }

    /// The tool whose request a person's choice answers.
    const art_style_tool = "set_art_style";

    fn noteChosenStyle(self: *AgentSession, label: []const u8) void {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        self.chosen_applied.append(self.allocator, label) catch {};
    }

    /// The labels of the styles the bridge applied without a card because
    /// the person chose them, since the last call, oldest first (the slice is
    /// `allocator`'s; the labels are static). The chat says each in a line.
    pub fn takeChosenStyles(self: *AgentSession, allocator: Allocator) Allocator.Error![]const []const u8 {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        const out = try allocator.dupe([]const u8, self.chosen_applied.items);
        self.chosen_applied.clearRetainingCapacity();
        return out;
    }

    /// The request ids of the cards the bridge stopped waiting on since the
    /// last call, oldest first (free with `freeExpired`).
    pub fn takeExpired(self: *AgentSession, allocator: Allocator) Allocator.Error![][]u8 {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |id| allocator.free(id);
            out.deinit(allocator);
        }
        for (self.expired.items) |id| {
            const copy = try allocator.dupe(u8, id);
            out.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
        for (self.expired.items) |id| self.allocator.free(id);
        self.expired.clearRetainingCapacity();
        return out.toOwnedSlice(allocator);
    }

    /// The bridge stopped waiting on `request_id`: the chat hears of it at
    /// its next look (`takeExpired`). Lost only when memory is.
    fn noteExpired(self: *AgentSession, request_id: []const u8) void {
        const id = self.allocator.dupe(u8, request_id) catch return;
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        self.expired.append(self.allocator, id) catch self.allocator.free(id);
    }

    /// The child is alive.
    pub fn isRunning(self: *AgentSession) bool {
        return self.agentHost().isRunning();
    }

    /// **The editor is closing**: the CLI is asked to end, its turn with it.
    /// Never waits; `stopBy` does.
    pub fn askToStop(self: *AgentSession, turn_running: bool) void {
        self.closing = true;
        self.host.askToStop(turn_running);
    }

    /// Collect the CLI `askToStop` asked, killing it once `grace` is over.
    pub fn stopBy(self: *AgentSession, grace: agent.process_tree.Grace) void {
        self.closing = true;
        self.host.stopBy(grace);
        if (self.status != .no_cli) self.status = .stopped;
    }

    /// End the session (the state file keeps the id for the next open).
    pub fn stop(self: *AgentSession) void {
        if (!self.agentHost().isRunning()) return;
        self.agentHost().stop();
        if (self.status != .no_cli) self.status = .stopped;
    }

    // ─── Turbo mode: no one at the keyboard (frame thread) ──────────────────

    const HeldTurn = struct { text: []u8, read_only: bool, plan: bool };

    pub const TurboError = error{
        /// The CLI has no approval bridge: nothing could answer.
        NoBridge,
        /// The CLI's prompts do not carry the call's exact arguments (Gemini),
        /// so a policy would decide on words (`api.Capabilities.exact_calls`).
        InexactCalls,
        /// The policy's `projects` do not name this project.
        NotCovered,
        /// Money is its only limit and the CLI reports none (`Policy.holdsUnder`).
        MoneyOnly,
        OutOfMemory,
    };

    /// **Turn Turbo mode on** under `policy`, taking it and `logs_dir` (also
    /// on an error). From the next prompt no card is raised, every prompt
    /// skipped is off, and an idle CLI restarts out of its no-ask mode with
    /// the run's money limit (`followPermissions`). A run starts with the
    /// next message (`beginTurboRun`).
    pub fn startTurbo(self: *AgentSession, policy: agent.turbo.Policy, logs_dir: ?[]u8) TurboError!void {
        var owned = policy;
        errdefer {
            owned.deinit();
            if (logs_dir) |dir| self.allocator.free(dir);
        }
        if (!self.capabilities().approvals_via_mcp) return error.NoBridge;
        if (!self.capabilities().exact_calls) return error.InexactCalls;
        if (!owned.coversProject(self.project.root)) return error.NotCovered;
        const caps = self.capabilities();
        if (!owned.holdsUnder(caps.reports_cost)) return error.MoneyOnly;
        const mode = try agent.turbo_run.Mode.create(self.allocator, self.storeIo(), owned, self.project.root, providerName(self.provider), caps.reports_cost, logs_dir);
        const old = self.swapTurbo(mode);
        if (old) |previous| {
            _ = previous.finish(.turned_off);
            previous.destroy();
        }
        log.info("Turbo mode on under the policy '{s}'", .{policy.name});
    }

    /// **Turn Turbo mode off**: the run going ends (`turned_off`) and is
    /// answered; the next prompt raises a card again.
    pub fn stopTurbo(self: *AgentSession) ?agent.turbo.Run {
        const mode = self.swapTurbo(null) orelse return null;
        defer mode.destroy();
        log.info("Turbo mode off", .{});
        return mode.finish(.turned_off);
    }

    fn swapTurbo(self: *AgentSession, mode: ?*agent.turbo_run.Mode) ?*agent.turbo_run.Mode {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        const old = self.turbo;
        self.turbo = mode;
        self.turbo_on.store(mode != null, .release);
        self.approvals_mutex.unlock(self.storeIo());
        self.updateBypassShown();
        return old;
    }

    /// Turbo mode, when on (frame thread).
    pub fn turboMode(self: *const AgentSession) ?*agent.turbo_run.Mode {
        return self.turbo;
    }

    /// **Start a Turbo run** with the message about to be sent: the project
    /// must be trusted, and a Claude Code that has spent since it started
    /// (an earlier run) is restarted on its conversation first, so its
    /// `--max-budget-usd` counts this run alone. No-op while one is going.
    pub fn beginTurboRun(self: *AgentSession) api.Error!void {
        const mode = self.turbo orelse return;
        if (mode.isRunning()) return;
        if (self.trust != .trusted) return error.TrustPending;
        if (self.isRunning()) {
            // A CLI still in the mode it started in (skip every prompt, the
            // person's lists before Turbo) restarts out of it before the run;
            // so does one whose money limit counts from an older total.
            const total = self.cost_total orelse 0;
            const stale_mode = self.policySignature() != self.spawned_policy;
            const stale_budget = self.host == .claude and mode.policy.max_cost_usd != null and
                (self.turbo_spawned_base == null or self.turbo_spawned_base.? != total);
            if (stale_mode or stale_budget) {
                log.info("restarting {s} on its conversation for the Turbo run", .{providerName(self.provider)});
                try self.restart();
            }
        }
        var notes_buffer: [256]u8 = undefined;
        var notes: std.Io.Writer = .fixed(&notes_buffer);
        self.approvals_mutex.lockUncancelable(self.storeIo());
        const switched = self.policy.bypass;
        self.approvals_mutex.unlock(self.storeIo());
        if (switched or self.session_bypass.load(.acquire)) notes.writeAll("skip every prompt (D49) is off for the run; ") catch {};
        if (!self.capabilities().reports_cost) notes.writeAll("this CLI reports no money: the run is held to its time and token limits; ") catch {};
        mode.begin(std.mem.trimEnd(u8, notes.buffered(), "; "));
    }

    // ─── The approve bridge (MCP listener thread) ───────────────────────────

    fn handleApprove(ctx: *anyopaque, allocator: Allocator, request: mcp_tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *AgentSession = @ptrCast(@alignCast(ctx));
        // Read before the answer: a card can wait for minutes, and the hooks
        // remember only the latest calls.
        const lane_name = try self.stampedLane(allocator, request);
        defer if (lane_name) |name| allocator.free(name);
        const reply = try self.answerApproval(allocator, request);
        return if (lane_name) |name| keepLane(allocator, reply, request.input_json, name) else reply;
    }

    /// The lane the hook stamped on a call of an engine tool (owned), or null:
    /// the main copy's, a tool with no `lane`, or one of Claude Code's own.
    fn stampedLane(self: *AgentSession, allocator: Allocator, request: mcp_tools.ApprovalRequest) error{OutOfMemory}!?[]u8 {
        const hooks = self.lane_hooks orelse return null;
        if (!std.mem.startsWith(u8, request.tool_name, lane_hooks.tool_prefix)) return null;
        if (!lane_route.routable(request.tool_name[lane_hooks.tool_prefix.len..])) return null;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const name = (try hooks.laneOfToolUse(arena_state.allocator(), request.tool_use_id)) orelse return null;
        return try allocator.dupe(u8, name);
    }

    /// **An allowed call stays in its lane.** Claude Code asks with the
    /// arguments the model wrote, not the ones the `PreToolUse` hook stamped
    /// the lane on, and runs the call with what the answer carries: sent back
    /// as asked, a lane subagent's `blender_run` wrote into the main copy.
    /// Takes `reply` and answers it with `lane` in its `updatedInput`; a
    /// refusal is answered as it is.
    fn keepLane(allocator: Allocator, reply: []u8, input_json: []const u8, lane_name: []const u8) error{OutOfMemory}![]u8 {
        errdefer allocator.free(reply);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var answer = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch return reply;
        if (answer != .object) return reply;
        const behavior = answer.object.get("behavior") orelse return reply;
        if (behavior != .string or !std.mem.eql(u8, behavior.string, "allow")) return reply;
        var input = answer.object.get("updatedInput") orelse
            std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{}) catch std.json.Value{ .object = .empty };
        if (input != .object) input = .{ .object = .empty };
        try input.object.put(arena, lane_route.argument, .{ .string = lane_name });
        try answer.object.put(arena, "updatedInput", input);
        const stamped = try std.json.Stringify.valueAlloc(allocator, answer, .{});
        allocator.free(reply);
        return stamped;
    }

    fn answerApproval(self: *AgentSession, allocator: Allocator, request: mcp_tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const tool_name = request.tool_name;
        const input_json = request.input_json;
        log.info("permission prompt: {s} ({s})", .{ tool_name, request.tool_use_id });
        // **A question is never a write**: Claude Code's own AskUserQuestion,
        // and the engine's `ask_person` that every CLI asks through
        // (`ops/ask_ops.zig`), go to the question card in ANY turn — a
        // read-only turn may ask, and a plan turn is exactly when the agent
        // should. Never answered from the store: it is an answer, not a
        // permission. Until 2026-10-15 a plan turn's question was denied.
        const is_question = std.mem.eql(u8, tool_name, ask_ops.card_tool_name);
        // A read-only turn asks for nothing a person could grant on the main
        // copy: anything the CLI needs permission for is a write, and it is
        // denied without a card so nobody can click it through. The exceptions
        // are a question; a plan turn's request to leave plan mode with its
        // plan: that is the plan card, and only the person's Approve opens the
        // gate (`approvePlan`); and a lane's (`laneWork`).
        if (self.read_only_turn.load(.acquire) and !is_question) {
            const plan_exit = self.plan_turn.load(.acquire) and std.mem.eql(u8, tool_name, api.plan_tool_name);
            if (!plan_exit) {
                if (try self.laneWork(request)) {
                    // Claude Code in plan mode asks even for what its allow
                    // list lets through in any other turn (the ask comes
                    // before the list): answered as that turn would be.
                    if (onList(self.allowedTools(), tool_name)) return allowReply(allocator, input_json);
                } else if (self.plan_turn.load(.acquire)) {
                    return denyReply(allocator, "this is a plan turn: nothing may change in the main copy until the person approves your plan (a lane, a copy, may still be made and changed to try things); finish the plan and call ExitPlanMode with it");
                } else {
                    return denyReply(allocator, "this is a read-only turn (Explain): nothing may be changed in the main copy, so the editor denies every tool that asks there (a lane, a copy, may still be made and changed); answer from what you can read");
                }
            }
        }
        // **Turbo mode: no one is at the keyboard**, so no card is raised —
        // the policy answers, after the read-only refusal and the person's
        // Always denied, and every answer is logged.
        if (try self.turboAnswer(allocator, request, is_question)) |reply| return reply;
        // **A style the person chose is already answered**: a
        // `set_art_style` naming a style they picked on a question card this
        // session runs with no card, whichever CLI asks — after the read-only
        // refusal, and never written to the store (the next session asks).
        if (!is_question) {
            if (self.chosenStyle(tool_name, input_json)) |look| {
                log.info("the art style the person chose: {s}", .{look.label});
                self.noteChosenStyle(look.label);
                return allowReply(allocator, input_json);
            }
        }
        const request_id = if (is_question) blk: {
            const questions = (try questionsArrayJson(allocator, input_json)) orelse
                return denyReply(allocator, "AskUserQuestion input has no questions array");
            // The host keeps its own copy; the MCP server's call hands an
            // arena, but a caller with a plain allocator must not leak it.
            defer allocator.free(questions);
            break :blk try self.host.requestQuestion(allocator, questions);
        } else blk: {
            // **What the person always allows is answered here**, with no
            // card — after the read-only refusal above, so a turn that
            // may change nothing still changes nothing. The bridge itself,
            // the plan card and a question are never in the store.
            const key = request.key orelse permissions.Key.of(tool_name);
            // D49: what the person always denies is refused with the
            // reason; with every prompt skipped, the rest is allowed.
            switch (self.storeAnswer(key)) {
                .deny => {
                    log.info("always denied in this project: {s}", .{key.tool});
                    var buffer: [512]u8 = undefined;
                    return denyReply(allocator, alwaysDeniedMessage(&buffer, key.tool));
                },
                .allow => {
                    log.info("always allowed in this project: {s}", .{key.tool});
                    self.noteAutoAllowed(key.tool);
                    return allowReply(allocator, input_json);
                },
                .skip => {
                    log.info("every permission prompt is skipped in this project: {s}", .{key.tool});
                    return allowReply(allocator, input_json);
                },
                // **A call that only looks has nothing to ask about** (a
                // merge's plan): this one call is allowed, with the very
                // arguments that were judged, and nothing is remembered.
                // After the lists, so a tool always denied stays denied.
                .ask => if (permissions.isDryRun(self.allocator, tool_name, input_json)) {
                    log.info("allowed without a card, it changes nothing: {s}", .{key.tool});
                    return allowReply(allocator, input_json);
                },
            }
            break :blk try self.askOnCard(allocator, request, key);
        };
        // A provider without an approval hook answers its own request at once,
        // so `takeAnswer` below returns immediately rather than waiting.
        defer allocator.free(request_id);
        defer if (self.takeAsked(request_id)) |remembered| self.allocator.free(remembered.tool);
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = self.answer_wait, .clock = .awake } };
        return self.host.takeAnswer(allocator, request_id, timeout) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => self.waitEnded(allocator, request_id, is_question),
            error.Canceled => {
                // A restarted CLI's question card stays answerable too: its
                // Submit is the person's next message to the new one.
                self.noteExpired(request_id);
                return denyReply(allocator, "the editor session ended");
            },
            error.UnknownRequest => denyReply(allocator, "unknown permission request"),
        };
    }

    /// **Turbo mode's answer** (`agent/turbo.zig` has the order), or null
    /// when Turbo mode is off. The person's Always denied wins; their Always
    /// allowed and the switch to skip every prompt are not read: everything
    /// a Turbo run may do that asks is in its policy. A question is answered
    /// "decide it yourself and write down why"; the plan is approved.
    fn turboAnswer(self: *AgentSession, allocator: Allocator, request: mcp_tools.ApprovalRequest, is_question: bool) error{OutOfMemory}!?[]u8 {
        if (!self.turbo_on.load(.acquire)) return null;
        var denied_buffer: [512]u8 = undefined;
        const person_denies: ?[]const u8 = if (is_question) null else blk: {
            const key = request.key orelse permissions.Key.of(request.tool_name);
            break :blk if (self.storeAnswer(key) == .deny) alwaysDeniedMessage(&denied_buffer, key.tool) else null;
        };
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        const mode = self.turbo orelse return null;
        var buffer: [1024]u8 = undefined;
        const verdict = mode.answer(request.tool_name, request.input_json, person_denies, &buffer);
        log.info("Turbo: {s} {s} ({s})", .{ request.tool_name, @tagName(verdict.answer), verdict.rule });
        switch (verdict.answer) {
            .allow => return try allowReply(allocator, request.input_json),
            .approve_plan => {
                // What the plan card's Approve does (`approvePlan`): the
                // turn may write from here on.
                if (self.plan_turn.swap(false, .acq_rel)) self.read_only_turn.store(false, .release);
                return try allowReply(allocator, request.input_json);
            },
            .refuse, .decide => return try denyReply(allocator, verdict.message),
        }
    }

    /// **The bridge's wait ended unanswered**.
    /// An answer that landed at the deadline is the
    /// call's after all; otherwise the request is withdrawn — so a click on
    /// its card can no longer vanish into it — and the chat is told which
    /// card it was. A question card stays answerable, and the CLI reads that
    /// the answers come as the person's next message.
    fn waitEnded(self: *AgentSession, allocator: Allocator, request_id: []const u8, is_question: bool) error{OutOfMemory}![]u8 {
        if (try self.host.withdraw(allocator, request_id)) |answer| return answer;
        self.noteExpired(request_id);
        if (is_question) return denyReply(allocator, ask_ops.left_open_message);
        return denyReply(allocator, "no answer from the editor within 10 minutes");
    }

    /// **Raise the card**: the host queues the `permission_request`, and the
    /// table records what an Always allow on it would remember — under the
    /// table's mutex, so no click can be answered before the record exists.
    fn askOnCard(self: *AgentSession, allocator: Allocator, request: mcp_tools.ApprovalRequest, key: permissions.Key) error{OutOfMemory}![]u8 {
        const tool = try self.allocator.dupe(u8, key.tool);
        errdefer self.allocator.free(tool);
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        const lane_name = try self.laneOfCall(request);
        errdefer self.allocator.free(lane_name);
        const tool_use_id = try self.allocator.dupe(u8, request.tool_use_id);
        errdefer self.allocator.free(tool_use_id);
        const id = try self.host.requestPermission(allocator, request.tool_name, request.input_json, request.suggestions_json);
        errdefer allocator.free(id);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        try self.approvals.append(self.allocator, .{
            .id = id_copy,
            .remembered = .{ .tool = tool, .digest = key.digest },
            .lane = lane_name,
            .tool_use_id = tool_use_id,
        });
        return id;
    }

    /// **The lane a call asking for approval is for** (owned; empty for the
    /// main copy): the lane its hook stamped on it (`Hooks.laneOfToolUse`),
    /// else the `lane` its input names. MCP thread.
    fn laneOfCall(self: *AgentSession, request: mcp_tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // A lane's Codex session: the lane its token names.
        if (request.lane.len > 0) return self.allocator.dupe(u8, request.lane);
        if (self.lane_hooks) |hooks| if (try hooks.laneOfToolUse(arena, request.tool_use_id)) |name| return self.allocator.dupe(u8, name);
        // Claude Code's own tool is a lane's only when its hook marked it
        // (`Hooks.ownCall`): a `lane` in its input names nothing.
        if (lane_hooks.ownTool(request.tool_name) != null) return &.{};
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, request.input_json, .{}) catch return &.{};
        if (root != .object) return &.{};
        const named = root.object.get("lane") orelse return &.{};
        if (named != .string or named.string.len == 0 or named.string.len > max_lane_name_len) return &.{};
        return self.allocator.dupe(u8, named.string);
    }

    /// **Whether a prompt is for work in a lane**, which a read-only or plan
    /// turn lets through:
    /// making a lane or starting a session in it (`api.read_only_turn_lane_tools`),
    /// anything a lane's own Codex session asks (it works in its copy's
    /// folder, a session apart from this turn), or an engine call that goes
    /// to a lane — a lane subagent's, or the main agent naming `lane`
    /// (`laneOfCall`). A tool that ignores `lane` (`lane_route.routable`)
    /// acts on the main copy, so it is not a lane's. Claude Code's own
    /// `Edit`, `Bash`… is a lane's only when the `PreToolUse` hook marked it
    /// as a lane subagent's inside its folder (`Hooks.ownCall`).
    /// MCP thread.
    fn laneWork(self: *AgentSession, request: mcp_tools.ApprovalRequest) error{OutOfMemory}!bool {
        if (request.lane.len > 0) return true;
        const key = request.key orelse permissions.Key.of(request.tool_name);
        if (api.makesLaneInReadOnlyTurn(key.tool)) return true;
        const own_tool = lane_hooks.ownTool(key.tool) != null;
        if (!own_tool and (!mcp_tools.isTool(key.tool) or !lane_route.routable(key.tool))) return false;
        const lane_name = try self.laneOfCall(request);
        defer self.allocator.free(lane_name);
        return lane_name.len > 0;
    }

    fn onList(list: []const []const u8, name: []const u8) bool {
        for (list) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }
        return false;
    }

    /// The call behind an approval card: its lane (empty for the main copy's
    /// or one not known here) and its own id.
    pub const ApprovalCall = struct { lane: []const u8, tool_use_id: []const u8 };

    /// **The call the card for `request_id` asks about**, copied into
    /// `arena`; null for no such card (`chat_subagents.laneOfApproval`).
    pub fn approvalCall(self: *AgentSession, arena: Allocator, request_id: []const u8) error{OutOfMemory}!?ApprovalCall {
        self.approvals_mutex.lockUncancelable(self.storeIo());
        defer self.approvals_mutex.unlock(self.storeIo());
        for (self.approvals.items) |asked| {
            if (!std.mem.eql(u8, asked.id, request_id)) continue;
            return .{ .lane = try arena.dupe(u8, asked.lane), .tool_use_id = try arena.dupe(u8, asked.tool_use_id) };
        }
        return null;
    }

    /// **Start a Codex session per lane** through `lanes` (null: no more):
    /// its base follows each spawn, and `poll` adds its sessions' events.
    pub fn useCodexLanes(self: *AgentSession, lanes: ?*codex_lanes.CodexLanes) void {
        self.codex_lanes = lanes;
    }

    /// **Serve Claude Code's subagents as lanes** through `hooks` (null: no
    /// more). Takes effect at the next spawn (`claudeLanes`).
    pub fn useLaneHooks(self: *AgentSession, hooks: ?*lane_hooks.Hooks) void {
        if (self.lane_hooks) |old| old.turn_gate = null;
        self.lane_hooks = hooks;
        if (hooks) |now| now.turn_gate = .{ .ctx = self, .refuses = refusesOwnTool };
    }

    /// Why the running turn refuses the CLI's own `Edit`, `Write`, `Bash`… on
    /// the main copy, or null. Only for a CLI in its no-ask mode: any other
    /// asks the approve bridge, which refuses them there (`answerApproval`)
    /// and lets the shell commands the CLI knows only read run. Any thread.
    fn refusesOwnTool(ctx: *anyopaque) ?[]const u8 {
        const self: *AgentSession = @ptrCast(@alignCast(ctx));
        if (!self.cli_asks_nothing.load(.acquire) or !self.read_only_turn.load(.acquire)) return null;
        return if (self.plan_turn.load(.acquire)) plan_turn_refusal else explain_turn_refusal;
    }

    /// What the agent reads when a plan turn refuses one of its own tools.
    pub const plan_turn_refusal = "this is a plan turn: nothing may change in the main copy until the person approves your plan. Read with Read, Glob, Grep and zigame's own tools (no shell now), then finish the plan and call ExitPlanMode with it";
    /// The same in an Explain turn.
    pub const explain_turn_refusal = "this is a read-only turn (Explain): nothing may be changed in the main copy. Read with Read, Glob, Grep and zigame's own tools (no shell now) and answer from that";

    /// The hooks' address on the MCP server `mcp_url` names: its origin, then
    /// `/hooks/` (`mcp/server.zig`).
    pub fn hooksUrl(allocator: Allocator, mcp_url: []const u8) error{OutOfMemory}![]u8 {
        const scheme_end = if (std.mem.indexOf(u8, mcp_url, "://")) |at| at + 3 else 0;
        const path_at = std.mem.indexOfScalarPos(u8, mcp_url, scheme_end, '/') orelse mcp_url.len;
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ mcp_url[0..path_at], mcp_server.hooks_path });
    }

    /// What Claude Code is given for lanes at a spawn: null without hooks.
    fn claudeLanes(self: *AgentSession, mcp_url: []const u8) error{OutOfMemory}!?agent.claude.Lanes {
        const hooks = self.lane_hooks orelse return null;
        const url = try hooksUrl(self.allocator, mcp_url);
        if (self.hooks_url) |old| self.allocator.free(old);
        self.hooks_url = url;
        return .{ .hooks_url = url, .token = hooks.token() };
    }

    /// Writes Claude Code's settings for a spawn (`agent/claude_settings.zig`) and answers
    /// where. Null when they cannot be written: it is told on its command line then.
    fn writeClaudeSettings(self: *AgentSession, mcp_url: []const u8, lanes: ?agent.claude.Lanes) error{OutOfMemory}!?[]const u8 {
        const wanted = if (self.claude_settings_folder) |folder| try agent.claude_settings.pathFor(self.allocator, folder, mcp_url) else null;
        const path = wanted orelse {
            self.dropClaudeSettings();
            return null;
        };
        // The one from the last start is written over, unless the port is another now.
        if (self.claude_settings_file != null and std.mem.eql(u8, self.claude_settings_file.?, path)) {
            self.allocator.free(self.claude_settings_file.?);
        } else self.dropClaudeSettings();
        self.claude_settings_file = path;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const text = try agent.ClaudeHost.settingsJson(arena_state.allocator(), self.allowedTools(), if (lanes) |given| given.hooks_url else null);
        agent.claude_settings.write(self.storeIo(), path, text) catch |err| {
            log.warn("Claude Code's settings not written ({s}); they go on its command line", .{@errorName(err)});
            self.dropClaudeSettings();
        };
        return self.claude_settings_file;
    }

    /// Removes the settings of a Claude Code that runs no more.
    fn dropClaudeSettings(self: *AgentSession) void {
        const path = self.claude_settings_file orelse return;
        self.claude_settings_file = null;
        defer self.allocator.free(path);
        std.Io.Dir.cwd().deleteFile(self.storeIo(), path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => log.debug("Claude Code's settings stay behind: {s}", .{@errorName(err)}),
        };
    }

    /// Keeps Claude Code's settings in another folder (a test's own), or in none: they are
    /// on its command line then. Copies `folder`.
    pub fn setClaudeSettingsFolder(self: *AgentSession, folder: ?[]const u8) Allocator.Error!void {
        const copy: ?[]u8 = if (folder) |given| try self.allocator.dupe(u8, given) else null;
        if (self.claude_settings_folder) |old| self.allocator.free(old);
        self.claude_settings_folder = copy;
    }

    // ─── State file ─────────────────────────────────────────────────────────

    /// A parsed `agent.json` with owned strings.
    pub const LoadedState = struct {
        allocator: Allocator,
        session_id: ?[]u8 = null,
        model: ?[]u8 = null,
        model_choice: ?[]u8 = null,
        cost_usd: ?f64 = null,

        pub fn deinit(self: *LoadedState) void {
            if (self.session_id) |id| self.allocator.free(id);
            if (self.model) |model| self.allocator.free(model);
            if (self.model_choice) |choice| self.allocator.free(choice);
            self.* = .{ .allocator = self.allocator };
        }
    };

    /// Read `.zigame/agent.json`; a missing or unreadable file is an empty state.
    pub fn loadState(self: *AgentSession) LoadedState {
        // An account's is in its own file, and there alone.
        if (self.accounts.idOf(self.provider) != null) return self.loadProviderState();
        var active = self.readState(state_file);
        if (active.session_id != null or active.model != null or active.model_choice != null) return active;
        active.deinit();
        return self.loadProviderState();
    }

    fn providerStatePath(self: *const AgentSession, buffer: *[agent.state_file.path_len]u8) []const u8 {
        return agent.state_file.statePath(buffer, self.provider, self.accounts.idOf(self.provider));
    }

    fn loadProviderState(self: *AgentSession) LoadedState {
        var buffer: [agent.state_file.path_len]u8 = undefined;
        return self.readState(self.providerStatePath(&buffer));
    }

    fn readState(self: *AgentSession, path: []const u8) LoadedState {
        var loaded: LoadedState = .{ .allocator = self.allocator };
        const bytes = self.project.readFile(self.allocator, path, max_state_bytes) catch |err| {
            if (err != error.FileNotFound) log.warn("{s} not read ({s})", .{ path, @errorName(err) });
            return loaded;
        };
        defer self.allocator.free(bytes);
        var parsed = parseState(self.allocator, bytes) catch |err| {
            log.warn("{s} unreadable ({s}); starting a new session", .{ state_file, @errorName(err) });
            return loaded;
        };
        defer parsed.deinit();
        // A session id belongs to the provider that issued it.
        if (!std.mem.eql(u8, parsed.value.provider, providerName(self.provider))) {
            log.info("{s} was written by {s}; starting a fresh {s} session", .{
                state_file, parsed.value.provider, providerName(self.provider),
            });
            return loaded;
        }
        // Nor is it another account's: that one has its own folder.
        if (!sameOptional(agent.state_file.accountOf(parsed.value, self.provider), self.accounts.idOf(self.provider))) return loaded;
        // The id goes on the CLI's command line (`--resume <id>`): only a word
        // no CLI reads as a flag, the rule the model name already had.
        if (parsed.value.session_id) |id| {
            if (isSessionIdSafe(id)) {
                loaded.session_id = self.allocator.dupe(u8, id) catch null;
            } else log.warn("{s}: the saved session id is not one a CLI issues; starting a new session", .{path});
        }
        if (parsed.value.model) |model| loaded.model = self.allocator.dupe(u8, model) catch null;
        if (parsed.value.model_choice) |choice| loaded.model_choice = self.allocator.dupe(u8, choice) catch null;
        if (parsed.value.cost_usd) |cost| {
            if (std.math.isFinite(cost) and cost >= 0) loaded.cost_usd = cost;
        }
        return loaded;
    }

    /// Write the current session id (once something was said in it), models
    /// and cost total to `.zigame/agent.json` and the provider's own file.
    pub fn saveState(self: *AgentSession) !void {
        // The choice is the one writer's (`state_file.writeChoice`): whatever a
        // door wrote since (this process or `zigame agent-model`) is read back,
        // never written over.
        _ = self.syncChoice();
        const account = self.accounts.idOf(self.provider);
        const state: State = .{
            .session_id = if (self.awaiting_first_turn) null else self.session_id,
            .provider = providerName(self.provider),
            .model = self.model,
            .model_choice = self.model_choice,
            .effort_choice = self.effort_choice,
            .cost_usd = self.cost_total,
            .account = account,
        };
        // The person's own file says whose it is first: the project's is not believed alone.
        if (state.session_id != null) self.accounts.noteConversation(self.project, self.provider);
        try self.saveProviderState(state);
        // An account's conversation is not one an older zigame could go on with.
        const active: State = if (account != null) .{ .provider = state.provider, .account = account } else state;
        const json = try encodeState(self.allocator, active);
        defer self.allocator.free(json);
        try self.project.writeFile(state_file, json);
    }

    /// The project's files name the account in use, for a door that goes by them
    /// (`state_file.activeAccount`): nothing does before the first conversation.
    pub fn nameAccount(self: *AgentSession) void {
        if (self.accounts.idOf(self.provider) == null) return;
        self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
    }

    fn saveProviderState(self: *AgentSession, state: State) !void {
        const json = try encodeState(self.allocator, state);
        defer self.allocator.free(json);
        var buffer: [agent.state_file.path_len]u8 = undefined;
        try self.project.writeFile(self.providerStatePath(&buffer), json);
    }

    fn remember(self: *AgentSession, session_id: []const u8, model: []const u8) !void {
        var changed = false;
        if (session_id.len > 0 and (self.session_id == null or !std.mem.eql(u8, self.session_id.?, session_id))) {
            try self.rememberSessionId(session_id);
            changed = true;
        }
        if (model.len > 0 and (self.model == null or !std.mem.eql(u8, self.model.?, model))) {
            const copy = try self.allocator.dupe(u8, model);
            if (self.model) |old| self.allocator.free(old);
            self.model = copy;
            changed = true;
        }
        if (changed) try self.saveState();
    }

    /// Keep the running total a result carried, for the next resume. A zero is
    /// a crash result's ("may carry zeroed values"), not a new total.
    fn noteCostTotal(self: *AgentSession, total: f64) void {
        if (!std.math.isFinite(total) or total <= 0) return;
        if (self.cost_total) |known| {
            if (known == total) return;
        }
        self.cost_total = total;
        if (self.session_id == null) return;
        self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
    }

    /// Record the provider's session id in memory (the state file is written
    /// by `remember` / `saveState`).
    pub fn rememberSessionId(self: *AgentSession, session_id: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, session_id);
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = copy;
    }

    fn forgetSessionId(self: *AgentSession) void {
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = null;
        self.saveState() catch |err| log.warn("agent state not saved: {s}", .{@errorName(err)});
    }

    fn writeSystemPrompt(self: *AgentSession) !void {
        const text = try renderSystemPrompt(self.allocator, self.project.manifest().name);
        defer self.allocator.free(text);
        // Lanes: when and how to start them, under each CLI.
        const lanes_text: []const u8 = switch (self.provider) {
            .claude => if (self.lane_hooks != null) agent.claude.lane_guide else "",
            .codex => if (self.codex_lanes != null) agent.codex.lane_guide else "",
            .gemini => if (self.codex_lanes != null) agent.gemini.lane_guide else "",
            .antigravity => if (self.codex_lanes != null) agent.antigravity.lane_guide else "",
        };
        // Turbo mode: no one is at the keyboard, and the agent is told so.
        const turbo_text: []u8 = if (self.turbo) |mode| try agent.turbo.instructions(self.allocator, &mode.policy, self.capabilities().reports_cost) else &.{};
        defer self.allocator.free(turbo_text);
        const joined = try std.mem.concat(self.allocator, u8, &.{ text, lanes_text, turbo_text });
        defer self.allocator.free(joined);
        try self.project.writeFile(system_prompt_file, joined);
    }
};

/// `choice` when the editor offers it (`api.offered_providers`); a choice
/// naming a CLI it does not offer is set aside with one log line
/// naming where it came from, and the next source decides.
fn offeredChoice(choice: ?api.Provider, source: []const u8) ?api.Provider {
    const provider = choice orelse return null;
    if (api.isOffered(provider)) return provider;
    log.info("{s} names {s}, which the editor does not offer; choosing another agent CLI", .{ source, providerName(provider) });
    return null;
}

/// The provider recorded in `.zigame/agent.json`, when it names one of ours.
/// Read before the session exists, which is why it is a free function.
pub fn savedProvider(allocator: Allocator, project: *const Project) ?api.Provider {
    const bytes = project.readFile(allocator, state_file, max_state_bytes) catch return null;
    defer allocator.free(bytes);
    var parsed = parseState(allocator, bytes) catch return null;
    defer parsed.deinit();
    return providerFromName(parsed.value.provider);
}

/// `agent.provider` from the project's `project.json`, when it names one of
/// ours. Read as raw JSON on purpose: `project.Manifest` does not model this key
/// and this module does not own `src/project/`.
pub fn manifestProvider(allocator: Allocator, project: *const Project) ?api.Provider {
    const bytes = project.readFile(allocator, "project.json", max_manifest_bytes) catch return null;
    defer allocator.free(bytes);
    return providerFromManifestJson(bytes);
}

/// `agent.provider` out of raw `project.json` text.
pub fn providerFromManifestJson(bytes: []const u8) ?api.Provider {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), bytes, .{}) catch return null;
    if (root != .object) return null;
    const agent_settings = root.object.get("agent") orelse return null;
    if (agent_settings != .object) return null;
    const provider = agent_settings.object.get("provider") orelse return null;
    if (provider != .string) return null;
    return providerFromName(provider.string);
}

/// Whether two optional strings say the same thing (both absent counts).
fn sameOptional(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null and right == null) return true;
    if (left == null or right == null) return false;
    return std.mem.eql(u8, left.?, right.?);
}

/// Largest `project.json` read back for the provider key.
const max_manifest_bytes = 1024 * 1024;

// ─── Pure helpers (tested in agent_session_tests.zig) ───────────────────────

/// The recipe the craft rules send the agent to, by its own title: a renamed
/// or removed recipe is a compile error here, never a dangling pointer in
/// every turn's instructions.
const real_game_recipe = agent_recipes.find("real_game") orelse
    @compileError("the standing instructions point at the real_game recipe (project/agent_recipes.zig)");
const finished_game_recipe = agent_recipes.find("finished_game") orelse
    @compileError("the standing instructions point at the finished_game recipe (project/agent_recipes.zig)");
/// The real-game recipe's own file (`.zigame/recipes/real_game.md`).
const real_game_recipe_path = agent_recipes.pathFor("real_game").?;
const first_look_recipe = agent_recipes.find("first_look") orelse
    @compileError("the standing instructions point at the first_look recipe (project/agent_recipes.zig)");
/// The first-look recipe's own file (`.zigame/recipes/first_look.md`).
const first_look_recipe_path = agent_recipes.pathFor("first_look").?;

/// The standing instructions for a session inside the editor. Caller frees.
///
/// They ride EVERY turn (`agent_session_tests` holds them to a budget), so
/// the craft rules are the short form. A first idea gets a playable first look
/// from the engine's own pieces, then ONE question.
/// The full pass is
/// the "A real game, from a description" recipe in
/// `.zigame/recipes/real_game.md` (docs/GAME_QUALITY.md, the 2026-10-10
/// baseline's shortfall 9): its questions, then the look — the hero and one
/// piece of the world, shown and agreed before any layout (fox run 5,
/// 2026-10-18) — then the passes in the plan's order, a recipe file read when
/// its step comes.
pub fn renderSystemPrompt(allocator: Allocator, project_name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator,
        \\# zigame editor session — {s}
        \\
        \\You are inside the zigame editor: the person sees your replies, your tool calls and a
        \\live preview, and approves or denies what you ask. Rules for every turn:
        \\
        \\- Inspect and change the scene with the `zigame` MCP tools (`list_entities`, `spawn`, …);
        \\  edit files only when no tool does it, and not through the shell: a command may wait
        \\  for their yes.
        \\- How is something done, what can zigame do, where is it? Ask `how_to`, never from memory;
        \\  answer a person in plain words, with where to click.
        \\- After a visual change, look before you describe it: a `screenshot`, or one `play_look`
        \\  for many moments.
        \\- Before saying you are done, call `check` and fix what it reports.
        \\- End real work with `checkpoint`: a one-line summary, your best screenshot as `picture`.
        \\  It saves and commits the scene (Undo reverts it); nothing is on disk before.
        \\- Keep replies short, leading with what changed; the chat pane is narrow.
        \\
        \\## A first idea for a game: a first look in minutes, then ask
        \\
        \\- Build a playable first version at once, without asking (unless the idea is too vague
        \\  to start): follow "{s}" (`{s}`). Only the engine's own pieces — the
        \\  template's entities, primitives, `make_sound`, `make_music`; no web, downloads or shell.
        \\- `play_look` it, `check` and `checkpoint`; show it in three lines.
        \\- Then ONE `ask_person` card: the full art and asset pass (recommended), more gameplay,
        \\  or their own direction.
        \\
        \\## The full pass: chosen after the first look, or a level or a big change
        \\
        \\The person directs it; the bar is a game a player would choose, set beside shipped games
        \\in its genre. Read "{s}" (`{s}`) first, then only
        \\the one recipe a step needs.
        \\
        \\- Ask before building, with `ask_person` (four questions a card, the one you recommend
        \\  first): one level or several, the art style, assets made for this game or a CC0 kit,
        \\  sound and music, camera and controls. Never assume a choice that matters; decide the
        \\  small things. If they say "just build it", don't ask.
        \\- `DESIGN.md`: their answers under "Decisions", the core loop, an art direction (palette,
        \\  real games as references) and the pass plan; show the plan and ask to start. Keep it
        \\  current; re-read it after a compaction.
        \\- Real assets, never primitives as the look: a CC0 kit (`import_assets`) or your own
        \\  (`blender_run`, made sounds); `CREDITS.md` lists the licences.
        \\- First the look: the hero and one piece of the world, shown (`blender_render` or a
        \\  `screenshot`) with `ask_person` "Is this the look?"; lay out the level only after a yes.
        \\- Then the passes in the plan's order — greybox (shown as
        \\  "layout only — the art comes in pass N"), dress, light, score, feel, screens — each
        \\  playable and checkpointed; no sound or screens before the look is approved;
        \\  ask before the next pass.
        \\- Judge every screenshot against the bar; playtest (`run_tests`); make a whole game:
        \\  "{s}".
        \\
    , .{ project_name, first_look_recipe.title, first_look_recipe_path, real_game_recipe.title, real_game_recipe_path, finished_game_recipe.title });
}

/// `agent.json` text for `state`. Caller frees.
pub const encodeState = agent.state_file.encodeState;

/// Whether a saved session id is one a CLI issues — a UUID or a thread id:
/// letters, digits, `-` and `_`, not starting with `-`, at most 128 bytes —
/// and so safe as the word after `--resume`.
pub fn isSessionIdSafe(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or id[0] == '-') return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// Parse `agent.json` (unknown fields ignored).
pub const parseState = agent.state_file.parseState;

/// `{"behavior":"allow","updatedInput":<input>}` — what a tool the person
/// always allows is answered with, no card (Claude Code requires
/// `updatedInput` with an allow; the Codex hook's reply is rewrapped without
/// it). An input that is not an object (a Codex freeform tool's text) gets a
/// bare allow. Caller frees.
pub fn allowReply(allocator: Allocator, input_json: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, input_json, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') return std.fmt.allocPrint(allocator, "{{\"behavior\":\"allow\",\"updatedInput\":{s}}}", .{trimmed});
    return allocator.dupe(u8, "{\"behavior\":\"allow\"}");
}

/// `{"behavior":"deny","message":<message>}`. Caller frees.
pub fn denyReply(allocator: Allocator, message: []const u8) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .behavior = "deny", .message = message }, .{});
}

/// The `questions` array of an `AskUserQuestion` input, re-serialised; null when
/// the input has none. Caller frees.
pub fn questionsArrayJson(allocator: Allocator, input_json: []const u8) Allocator.Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const object = switch (root) {
        .object => |object| object,
        else => return null,
    };
    const questions = object.get("questions") orelse return null;
    if (questions != .array) return null;
    return try std.json.Stringify.valueAlloc(allocator, questions, .{});
}

/// What the setup card says under a CLI whose permission prompts reach the
/// engine (`api.Capabilities.approvals_via_mcp`): the person approves it with
/// the same card whichever CLI it is.
pub const approvals_via_card_sentence = "Asks you in the chat before it does what you have not allowed.";
/// ...and under one with no approval hook at all: it is said in words, not
/// discovered by a refusal.
pub const no_approval_hook_sentence = "Has no approval hook: it runs sandboxed to the project, and anything outside its allowlist is refused instead of asked about.";

/// The setup card's approval sentence for a CLI with `caps`.
pub fn approvalsSentence(caps: api.Capabilities) []const u8 {
    return if (caps.approvals_via_mcp) approvals_via_card_sentence else no_approval_hook_sentence;
}

/// Whether a failed result or a stderr line means the CLI is not signed in.
pub fn isAuthError(text: []const u8) bool {
    // Stems, not phrases: "Failed to authenticate: OAuth session expired and
    // could not be refreshed" (Claude Code 2.1.295, 2026-12-05) matched neither
    // "authentication" nor "oauth token".
    const needles = [_][]const u8{ "not logged in", "please run /login", "/login", "invalid api key", "authenticat", "unauthorized", "sign in", "log in", "oauth" };
    var lower_buffer: [512]u8 = undefined;
    const sample = text[0..@min(text.len, lower_buffer.len)];
    const lower = std.ascii.lowerString(lower_buffer[0..sample.len], sample);
    for (needles) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return true;
    }
    return false;
}

/// The first non-empty line of `text`, trimmed, at most `max_len` bytes (cut at a
/// UTF-8 boundary); "" when there is none.
pub fn firstLine(text: []const u8, max_len: usize) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r#*-`>");
        if (line.len == 0) continue;
        if (line.len <= max_len) return line;
        var cut = max_len;
        while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
        return line[0..cut];
    }
    return "";
}

test {
    _ = @import("agent_session_tests.zig");
    _ = @import("agent_session_turn_tests.zig");
    _ = @import("agent_session_trust_tests.zig");
    _ = @import("agent_session_permissions_tests.zig");
    _ = @import("agent_session_bypass_tests.zig");
    _ = @import("claude_settings_tests.zig");
    _ = @import("agent_session_turbo_tests.zig");
    _ = @import("agent_session_ask_tests.zig");
    _ = @import("agent_session_lane_tools_tests.zig");
    _ = @import("agent_session_chosen_style_tests.zig");
    _ = @import("chosen_style.zig");
    _ = @import("agent_session_compact_tests.zig");
}

/// Free what `AgentSession.takeExpired` returned.
pub fn freeExpired(allocator: Allocator, ids: []const []u8) void {
    for (ids) |id| allocator.free(id);
    allocator.free(ids);
}

/// Whether `name` (the engine's name, `permissions.toolKey`) is one of the
/// engine's tools or a project's own, rather than the CLI's.
fn isEngineTool(name: []const u8) bool {
    if (permissions.isProjectTool(name)) return true;
    for (api.every_engine_tool_name) |tool| {
        if (std.mem.eql(u8, tool, name)) return true;
    }
    return false;
}

/// What the bridge tells the agent about a tool the person always denies,
/// in `buffer`.
fn alwaysDeniedMessage(buffer: []u8, tool: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "the person always denies {s} in this project, so the editor refuses it without asking. Do not try to get the same effect another way; say what you would have done. They can change it with /permissions.", .{tool}) catch
        "the person always denies this tool in this project; they can change it with /permissions";
}
