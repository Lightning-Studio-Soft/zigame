//! The Google Gemini CLI adapter of the agent-host contract (`api.AgentHost`),
//! and the host of every CLI that speaks the Agent Client Protocol. What
//! Antigravity CLI does its own way is a table of its own (`acp_cli.Cli`,
//! `antigravity.zig`); what is said below of Gemini's rules, its flags and its
//! prompt is Gemini's table, at the end of this file.
//!
//! **Read from and checked with the published `@google/gemini-cli` 0.73.0
//! package; no turn has run with a real key or licence**.
//! The real CLI ran
//! whole turns against a scripted model on this machine, with no network and
//! no account (`tools/agent/gemini_fake_model.mjs`), and the fixtures are
//! those captures. The editor offers it after Claude Code and Codex and
//! never picks it ahead of them by itself (`api.offered_providers`).
//!
//! Shape:
//! - **One process per session**: `gemini --acp`, the Agent Client Protocol —
//!   JSON-RPC, one object per line over stdin and stdout (`gemini_acp.zig`).
//!   Its headless `-p --output-format stream-json` mode is not used: there a
//!   tool that needs permission is refused without asking anyone.
//! - **Permissions**: `.zigame/gemini-policy.toml` makes everything that
//!   writes, runs or reaches the network ask (`gemini_policy.zig`), the CLI
//!   asks the host, and the host asks the engine's own `approve` door
//!   (`gemini_bridge.zig`). Whatever is not a plain yes is a no.
//! - **A folder the person did not trust starts nothing**: Gemini has no
//!   switch that leaves a project's `.gemini/` out and still connects the
//!   engine.
//! - Resume is `session/load`; when the CLI cannot, the same process opens a
//!   fresh session and its `init` says so (`started_over`).
//!
//! Threading: the reader threads only queue lines. The protocol runs on the
//! frame loop (`poll`, `send`, `interrupt`, `stop`), the only one to queue lines
//! for the child's stdin, which a thread of its own writes (`stdin_writer.zig`:
//! the frame never waits for the CLI to read); a permission question waits on
//! its own thread. `stop` kills the CLI with everything it started and
//! never waits on the frame for it (`process_tree.zig`: npm's `gemini.cmd`
//! is cmd.exe running node, and a kill of cmd.exe alone left node holding
//! the pipes, and the editor waiting).
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const StdinWriter = @import("stdin_writer.zig").StdinWriter;
const process_tree = @import("process_tree.zig");
const secret_words = @import("../util/secret_words.zig");
const claude = @import("claude.zig");
const acp = @import("gemini_acp.zig");
const policy = @import("gemini_policy.zig");
const bridge = @import("gemini_bridge.zig");
const stream = @import("stream.zig");
const turn_usage = @import("turn_usage.zig");
const models_mod = @import("models.zig");
const acp_cli = @import("acp_cli.zig");
const project_file = @import("project_file.zig");

const Allocator = std.mem.Allocator;
const Cli = acp_cli.Cli;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const log = @import("../util/log.zig").scoped(.agent);

/// The permission rules written at every start, under the project folder.
pub const policy_file = policy.file;
/// How the chat names the engine's tools for this provider.
pub const tool_name_prefix = acp.tool_name_prefix;
/// Tools the host answers "this once" itself, under Gemini's prefix.
pub const default_allowed_tools = api.allowedToolsFor(tool_name_prefix);
/// What the standing instructions say of lanes: the tools that start an agent
/// in one are for the other two CLIs.
pub const lane_guide =
    \\
    \\## Lanes
    \\
    \\- `lane_agent` does not run under Gemini CLI. For another take on something, `lane_new`
    \\  makes a copy of the project: pass its name as `lane` to any zigame tool to work in it
    \\  yourself. The person picks what to keep (`merge_lane`).
    \\
;
/// How long `stop` waits for the child after closing its stdin.
pub const stop_grace_ms: i64 = 5000;
/// How long `stop` then waits for a child it has asked again, by a signal.
pub const signal_grace_ms: i64 = process_tree.Grace.kill_ms - process_tree.Grace.ask_ms;
/// How long `stop` then waits for a question still out at the engine's door.
/// One that outlasts it keeps its own mailbox and goes by itself.
pub const question_grace_ms: i64 = 2000;
/// `Event.result.text` of a turn `interrupt` ended (the same words as Codex).
pub const interrupted_text = "interrupted";
/// A CLI that has not opened a session after this long is not going to: it
/// waits for something only a terminal can give it.
pub const open_timeout_ms: i64 = 120_000;
/// **How long a silence ends work the CLI went on with by itself**
/// (`GeminiHost.endQuietTurn`): after the model's words, and after a thought or
/// a tool's answer, when more is bound to come.
pub const quiet_after_words_ms: i64 = 4_000;
pub const quiet_after_work_ms: i64 = 180_000;

/// What a CLI with no key and no licence says, in the editor's words. It names the
/// fix and keeps the stem `AgentSession.isAuthError` looks for. The key reaches the
/// CLI from the person's environment (`childEnviron`) or from its own `.env`.
// Outside: https://developers.google.com/gemini-code-assist/resources/faqs, checked 2026-12-22
// Outside: https://geminicli.com/docs/get-started/authentication, checked 2026-12-22
pub const sign_in_text = "Gemini CLI is not signed in. Google closed it to personal accounts in June 2026: it needs a paid Gemini API key, or your company's Gemini Code Assist licence. To sign in with one, run `gemini` once in a terminal, or put GEMINI_API_KEY=<your key> in the file .gemini/.env in your home folder. Then press Look again here.";
pub const untrusted_text = "Gemini CLI starts only in a project you trust: it has no way to leave the folder's own .gemini settings out. Reopen the project and choose Trust, or use another agent.";
pub const system_policy_text = "Gemini CLI has policy files set by this machine's administrator, and it ignores the editor's while they are there, so nothing would ask you first. The editor does not start it.";
pub const policy_rejected_text = "This Gemini CLI did not accept the editor's permission rules, so nothing would ask you first. The editor stopped it. The editor was checked with Gemini CLI " ++ acp.verified_version ++ ".";
pub const open_timeout_text = "Gemini CLI did not open a session within two minutes. Run `gemini` once in a terminal to see what it asks for.";
pub const empty_answer_text = "Gemini answered with nothing. Its safety filter may have stopped the answer: try saying it another way.";

pub const capabilities: api.Capabilities = .{
    .supports_resume = true,
    .supports_interrupt = true,
    // The CLI asks the host, and the host asks the same `approve` door.
    .approvals_via_mcp = true,
    // A title and a diff, never the call's own arguments.
    .exact_calls = false,
    .tool_name_prefix = tool_name_prefix,
    // The session says nothing about its servers' health.
    .reports_mcp_status = false,
    .streams_text = true,
    // Token counts, no money.
    .reports_cost = false,
    // Through the engine's `ask_person`, like Codex.
    .supports_questions = true,
    .display_name = "Gemini CLI",
    .read_only_turns = true,
    // Its plan step ends in a screen of its own that the protocol shows as an
    // ordinary yes or no; not offered.
    .plan_turns = false,
    .starts_own_turns = false,
    .needs_trust = true,
};

pub const Options = struct {
    /// Which program the host runs.
    cli: *const Cli = &gemini_cli,
    /// Every raw stdout line is appended here, newline-terminated.
    capture: ?std.Io.File = null,
    /// Extra arguments appended to the argv (dev runs).
    extra_args: []const []const u8 = &.{},
    /// The environment the child's is made from; null: this process's own.
    environ: ?*const std.process.Environ.Map = null,
    /// Where this machine's administrator keeps Gemini policies; null: the
    /// CLI's own place for this system.
    system_policies: ?[]const u8 = null,
    open_timeout_ms: i64 = open_timeout_ms,
    stop_grace_ms: i64 = stop_grace_ms,
    signal_grace_ms: i64 = signal_grace_ms,
    question_grace_ms: i64 = question_grace_ms,
    quiet_after_words_ms: i64 = quiet_after_words_ms,
    quiet_after_work_ms: i64 = quiet_after_work_ms,
    /// Tests replay a capture with no process: the host's own lines go here,
    /// and `pushLine` is the CLI's side.
    wire: ?*std.Io.Writer.Allocating = null,
};

/// The generic request-id → answer hand-off, shared with the Claude adapter.
pub const PendingAnswers = claude.PendingAnswers;
pub const TakeError = claude.TakeError;

/// What the other threads queue for the frame loop.
const Incoming = union(enum) {
    stdout_line: []u8,
    stderr_line: []u8,
    permission_request: struct { id: []u8, tool_name: []u8, input_json: []u8 },
    question: struct { id: []u8, questions_json: []u8 },
    /// The session is over, and why in plain words ("" when nobody knows).
    exited: struct { code: i32, reason: []u8 },
};

/// Where the protocol stands.
const Phase = enum {
    /// No child.
    closed,
    /// `initialize` is out.
    greeting,
    /// `session/load` is out: every update until its answer is old news.
    loading,
    /// `session/new` is out.
    opening,
    open,
};

pub const GeminiHost = struct {
    allocator: Allocator,
    options: Options,
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    incoming: std.ArrayList(Incoming) = .empty,
    /// Set (under `mutex`) while no session runs: a permission question that
    /// arrives late is refused instead of waiting for a card nobody sees.
    refusing: bool = true,

    child: ?std.process.Child = null,
    /// The child's stdin, written by a thread of its own: a line past the
    /// pipe's buffer never holds the frame (`stdin_writer.zig`).
    stdin_writer: ?*StdinWriter = null,
    /// A CLI is on the other end (its child, or `Options.wire`).
    live: bool = false,
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    /// The child's whole process tree, for the kill (`process_tree.zig`).
    tree: process_tree.ProcessTree = .{},
    /// Bumped when a killed child is given up on (`leaveChild`): its readers'
    /// late lines and ends are dropped (under `mutex`).
    reader_generation: u32 = 0,
    /// The host's hold on itself (until `destroy`) and one for each child
    /// given up on whose thread (`process_tree.Orphan`) still runs: their
    /// readers use the host's mutex and `Io`. The last frees it (`letGo`).
    holds: std.atomic.Value(u32) = .init(1),

    config: ?OwnedConfig = null,
    phase: Phase = .closed,
    opened_at_ms: i64 = 0,
    next_rpc_id: i64 = 1,
    /// The request the phase waits on.
    open_rpc_id: i64 = 0,
    session_id: ?[]u8 = null,
    /// The mode the CLI is in; null while nobody can say.
    mode: ?acp.Mode = null,
    /// The setting on its way to the CLI, one at a time.
    change: ?Change = null,
    /// The chosen model and its level are still to be set, by a CLI that takes
    /// them in its open session (`Cli.settingLine`).
    model_due: bool = false,
    effort_due: bool = false,
    /// The CLI would not take a setting: it is asked again with the next turn.
    change_refused: bool = false,
    /// How often the CLI left the mode it was put in since the last message.
    mode_slips: u32 = 0,
    /// The next prompt is the first of a fresh conversation, so it carries the
    /// standing instructions.
    needs_guide: bool = false,
    /// The conversation asked for could not be loaded, and a fresh one opens.
    started_over: bool = false,
    /// The models the last `session/new` answer offered (owned), until the
    /// editor takes them (`takeReportedModels`).
    reported_models: ?models_mod.ModelList = null,

    /// A turn the CLI has not been given yet (its session is still opening, or
    /// changing a setting).
    queued: ?OwnedTurn = null,
    turn: ?Turn = null,
    /// The calls that have a card: the running turn's, and from a CLI that
    /// goes on by itself (`Cli.starts_own_turns`) those a turn left running.
    calls: std.ArrayList(Shown) = .empty,
    /// The last turn sent was a read-only one: so is what comes of it later.
    last_read_only: bool = false,
    /// Until then, words with no turn running are the rest of work the person
    /// stopped.
    deaf_until_ms: i64 = 0,
    /// Numbers the cards the CLI gives no id. With `born_ms` in it, a card of
    /// an earlier host in the same chat is never taken for one of this one's.
    cards: u32 = 0,
    born_ms: i64 = 0,
    /// Why the session is ending, for the `exited` event.
    end_reason: []const u8 = "",
    /// When a child that was given up on is killed, if it still runs.
    kill_at_ms: ?i64 = null,

    mailbox: ?*bridge.Mailbox = null,
    pending: PendingAnswers,
    next_request_id: u32 = 1,

    const Change = struct {
        what: enum { mode, model, effort },
        /// The mode it asks for.
        mode: acp.Mode = .default,
        rpc_id: i64 = 0,
    };

    /// A CLI that leaves its mode more often than this between two messages
    /// is not asked to go back again.
    const max_mode_slips = 3;

    /// How often a turn is sent on after a refused call (`sendOn`) while no
    /// call runs in between: hearing it once more helps an agent no further
    /// that only asks for what it may not do, and each time costs a request.
    pub const max_sent_on = 5;

    /// The `rpc_id` of a turn no request of the host's began.
    const own_rpc_id: i64 = -1;

    const OwnedConfig = struct {
        cwd: []u8,
        mcp_url: []u8,
        resume_session_id: ?[]u8,
        system_prompt_file: ?[]u8,
        permission_mode: api.PermissionMode,
        approvals: bool,
        allowed_tools: []const []const u8,
        disallowed_tools: []const []const u8,
        model: ?[]u8,
        effort: ?[]u8,

        fn make(allocator: Allocator, config: api.SpawnConfig) Allocator.Error!OwnedConfig {
            const folder = try allocator.dupe(u8, config.cwd);
            errdefer allocator.free(folder);
            const mcp_url = try allocator.dupe(u8, config.mcp_url);
            errdefer allocator.free(mcp_url);
            const resume_id = if (config.resume_session_id) |id| try allocator.dupe(u8, id) else null;
            errdefer if (resume_id) |id| allocator.free(id);
            const prompt_file = if (config.system_prompt_file) |path| try allocator.dupe(u8, path) else null;
            errdefer if (prompt_file) |path| allocator.free(path);
            const model = if (config.model) |name| try allocator.dupe(u8, name) else null;
            errdefer if (model) |name| allocator.free(name);
            const effort = if (config.effort) |level| try allocator.dupe(u8, level) else null;
            errdefer if (effort) |level| allocator.free(level);
            const allowed = try dupeAll(allocator, config.allowed_tools);
            errdefer freeAll(allocator, allowed);
            return .{
                .cwd = folder,
                .mcp_url = mcp_url,
                .resume_session_id = resume_id,
                .system_prompt_file = prompt_file,
                .permission_mode = config.permission_mode,
                .approvals = config.approvals_via_mcp,
                .allowed_tools = allowed,
                .disallowed_tools = try dupeAll(allocator, config.disallowed_tools),
                .model = model,
                .effort = effort,
            };
        }

        fn deinit(self: OwnedConfig, allocator: Allocator) void {
            allocator.free(self.cwd);
            allocator.free(self.mcp_url);
            if (self.resume_session_id) |id| allocator.free(id);
            if (self.system_prompt_file) |path| allocator.free(path);
            if (self.model) |name| allocator.free(name);
            if (self.effort) |level| allocator.free(level);
            freeAll(allocator, self.allowed_tools);
            freeAll(allocator, self.disallowed_tools);
        }
    };

    const OwnedTurn = struct {
        text: []u8,
        read_only: bool,
        attachments: []api.Attachment,

        fn make(allocator: Allocator, turn: api.Turn) Allocator.Error!OwnedTurn {
            const text = try allocator.dupe(u8, turn.text);
            errdefer allocator.free(text);
            const attachments = try allocator.alloc(api.Attachment, turn.attachments.len);
            var made: usize = 0;
            errdefer {
                for (attachments[0..made]) |attachment| freeAttachment(allocator, attachment);
                allocator.free(attachments);
            }
            for (turn.attachments) |attachment| {
                const mime_type = try allocator.dupe(u8, attachment.mime_type);
                errdefer allocator.free(mime_type);
                attachments[made] = .{ .mime_type = mime_type, .path = try allocator.dupe(u8, attachment.path) };
                made += 1;
            }
            return .{ .text = text, .read_only = turn.read_only, .attachments = attachments };
        }

        fn freeAttachment(allocator: Allocator, attachment: api.Attachment) void {
            allocator.free(attachment.mime_type);
            allocator.free(attachment.path);
        }

        fn deinit(self: OwnedTurn, allocator: Allocator) void {
            for (self.attachments) |attachment| freeAttachment(allocator, attachment);
            allocator.free(self.attachments);
            allocator.free(self.text);
        }
    };

    /// The prompt the CLI is answering, or work it went on with by itself.
    const Turn = struct {
        /// 0: no prompt of it is with the CLI (never sent, or a refused call
        /// ended it and `advance` sends it on).
        rpc_id: i64,
        started_ms: i64,
        /// The CLI began it: nobody sent a message, and no answer will say
        /// that it is over (`endQuietTurn`).
        own: bool = false,
        read_only: bool = false,
        interrupted: bool = false,
        /// Why the editor stopped it (a literal), "" when the person did.
        stopped_for: []const u8 = "",
        /// When the CLI last said anything.
        heard_ms: i64 = 0,
        /// Assistant text since the last tool call or thought.
        text: std.ArrayList(u8) = .empty,
        /// The message `text` is part of, from a CLI that numbers them.
        message_id: []u8 = &.{},
        /// **A message held back**: it reads like the CLI's own word that the
        /// turn failed (`Cli.isNotice`), and is one when nothing follows it.
        notice: []u8 = &.{},
        /// The thought being written, all of it so far, its number and its card.
        thought: std.ArrayList(u8) = .empty,
        thought_id: []u8 = &.{},
        thought_card: u32 = 0,
        /// The checklist's card, 0 before there is one.
        steps_card: u32 = 0,
        /// The last finished block of text, for the result.
        last_text: []u8 = &.{},
        /// Whether the model did anything at all since it was last sent words.
        answered: bool = false,
        /// The permission requests the CLI waits on.
        asks: std.ArrayList(Ask) = .empty,
        /// The calls refused since the CLI was last sent words, a line each
        /// with the reason, when a refusal ends its turn (`Cli.refused_words`).
        refused: std.ArrayList(u8) = .empty,
        /// How often it was sent on for one since a call last ran.
        sent_on: u32 = 0,
        /// What its prompts before the one that runs now used.
        usage: ?api.Usage = null,

        fn deinit(self: *Turn, allocator: Allocator) void {
            self.refused.deinit(allocator);
            self.text.deinit(allocator);
            self.thought.deinit(allocator);
            allocator.free(self.message_id);
            allocator.free(self.notice);
            allocator.free(self.thought_id);
            allocator.free(self.last_text);
            for (self.asks.items) |ask| ask.deinit(allocator);
            self.asks.deinit(allocator);
        }
    };

    /// A tool call that has a card.
    const Shown = struct {
        id: []u8,
        /// What a refusal said, "" while there is none.
        refusal: []u8 = &.{},
        /// The CLI asked about it.
        asked: bool = false,
        finished: bool = false,
        /// It belongs to the turn that runs now.
        in_turn: bool = true,

        fn deinit(self: Shown, allocator: Allocator) void {
            allocator.free(self.id);
            allocator.free(self.refusal);
        }
    };

    /// A permission request, as the CLI made it.
    const Request = struct {
        /// The raw JSON of its id.
        id: []const u8,
        choices: acp_cli.Choices = .{},
        /// The call as its own model knows it, "" when it is no call of the
        /// running turn's.
        call: []const u8 = "",
    };

    /// One that waits for its answer.
    const Ask = struct {
        request_id: []u8,
        call_id: []u8,
        call: []u8,
        once: []u8,
        no: []u8,

        fn make(allocator: Allocator, asked: Request, call_id: []const u8) Allocator.Error!Ask {
            const request_id = try allocator.dupe(u8, asked.id);
            errdefer allocator.free(request_id);
            const call_copy = try allocator.dupe(u8, call_id);
            errdefer allocator.free(call_copy);
            const call = try allocator.dupe(u8, asked.call);
            errdefer allocator.free(call);
            const once = try allocator.dupe(u8, asked.choices.once);
            errdefer allocator.free(once);
            return .{ .request_id = request_id, .call_id = call_copy, .call = call, .once = once, .no = try allocator.dupe(u8, asked.choices.no) };
        }

        fn request(self: Ask) Request {
            return .{ .id = self.request_id, .choices = .{ .once = self.once, .no = self.no }, .call = self.call };
        }

        fn deinit(self: Ask, allocator: Allocator) void {
            allocator.free(self.request_id);
            allocator.free(self.call_id);
            allocator.free(self.call);
            allocator.free(self.once);
            allocator.free(self.no);
        }
    };

    fn dupeAll(allocator: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
        const copies = try allocator.alloc([]const u8, names.len);
        var made: usize = 0;
        errdefer {
            for (copies[0..made]) |name| allocator.free(name);
            allocator.free(copies);
        }
        for (names) |name| {
            copies[made] = try allocator.dupe(u8, name);
            made += 1;
        }
        return copies;
    }

    fn freeAll(allocator: Allocator, names: []const []const u8) void {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }

    /// Heap-allocates the host (threads keep its address).
    pub fn create(allocator: Allocator, options: Options) Allocator.Error!*GeminiHost {
        const self = try allocator.create(GeminiHost);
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
        self.born_ms = self.nowMs();
        return self;
    }

    pub fn destroy(self: *GeminiHost) void {
        self.stop();
        self.pending.deinit();
        for (self.incoming.items) |item| self.freeIncoming(item);
        self.incoming.deinit(self.allocator);
        if (self.session_id) |session_id| self.allocator.free(session_id);
        if (self.config) |config| config.deinit(self.allocator);
        if (self.reported_models) |*list| list.deinit();
        self.calls.deinit(self.allocator);
        process_tree.awaitInTest(self.io, &self.holds);
        self.letGo();
    }

    /// Lets go of one of the host's `holds`; the last frees it (`process_tree.Orphan`).
    pub fn letGo(self: *GeminiHost) void {
        if (self.holds.fetchSub(1, .acq_rel) != 1) return;
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// Whether every child given up on has ended, waiting at most `limit_ms`
    /// (a test's, before `destroy`, so its allocator sees nothing left).
    pub fn awaitOrphans(self: *GeminiHost, limit_ms: i64) bool {
        return process_tree.awaitOrphans(self.io, &self.holds, limit_ms);
    }

    /// The contract interface over this host.
    pub fn host(self: *GeminiHost) api.AgentHost {
        return .{ .ctx = self, .vtable = &self.options.cli.vtable };
    }

    /// The CLI's session id once it opened one (the one being resumed before).
    pub fn sessionId(self: *const GeminiHost) ?[]const u8 {
        return self.session_id;
    }

    /// **The models the CLI's session offered**, once: the caller owns (and
    /// deinits) the list. Null when none arrived since the last take.
    pub fn takeReportedModels(self: *GeminiHost) ?models_mod.ModelList {
        const list = self.reported_models orelse return null;
        self.reported_models = null;
        return list;
    }

    // ─── The engine's side of a permission (MCP thread) ─────────────────────

    /// Queues the approval card for `tool_name` and returns the request's id
    /// (allocated with `allocator`); follow with `takeAnswer`. The call that
    /// asked came from this host's own bridge thread.
    pub fn requestPermission(self: *GeminiHost, allocator: Allocator, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8) Allocator.Error![]u8 {
        _ = suggestions_json;
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, tool_name, input_json, "[]");
        if (claude.ClaudeHost.isBridge(tool_name)) {
            self.answerNow(id, claude.ClaudeHost.bridge_reply);
            return id;
        }
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const tool_copy = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tool_copy);
        const input_copy = try self.allocator.dupe(u8, input_json);
        errdefer self.allocator.free(input_copy);
        try self.queueAsked(id, .{ .permission_request = .{ .id = id_copy, .tool_name = tool_copy, .input_json = input_copy } });
        return id;
    }

    /// Queues the question card (`ask_person`), answered like a permission.
    pub fn requestQuestion(self: *GeminiHost, allocator: Allocator, questions_json: []const u8) Allocator.Error![]u8 {
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, "", questions_json, "[]");
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const questions_copy = try self.allocator.dupe(u8, questions_json);
        errdefer self.allocator.free(questions_copy);
        try self.queueAsked(id, .{ .question = .{ .id = id_copy, .questions_json = questions_copy } });
        return id;
    }

    /// Blocks until the frame loop answers `request_id`, or the host stops.
    pub fn takeAnswer(self: *GeminiHost, allocator: Allocator, request_id: []const u8, timeout: std.Io.Timeout) TakeError![]u8 {
        return self.pending.take(allocator, request_id, timeout);
    }

    const stopped_reply = "{\"behavior\":\"deny\",\"message\":\"the editor session ended\"}";

    /// Shows `item`, or refuses it when no session runs any more. `stop` sets
    /// `refusing` before it cancels what waits, so nothing slips between.
    fn queueAsked(self: *GeminiHost, id: []const u8, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        const refusing = self.refusing;
        if (!refusing) self.incoming.append(self.allocator, item) catch {
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.mutex.unlock(self.io);
        if (!refusing) return;
        self.freeIncoming(item);
        self.answerNow(id, stopped_reply);
    }

    fn answerNow(self: *GeminiHost, id: []const u8, reply: []const u8) void {
        self.pending.answer(id, reply) catch |err| log.warn("a permission request could not be refused at once: {s}", .{@errorName(err)});
    }

    fn newRequestId(self: *GeminiHost, allocator: Allocator) Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        const number = self.next_request_id;
        self.next_request_id += 1;
        self.mutex.unlock(self.io);
        return std.fmt.allocPrint(allocator, "{s}-req-{d}", .{ self.program(), number });
    }

    // ─── Starting ───────────────────────────────────────────────────────────

    /// Gemini CLI's argv, allocated from `arena`.
    ///
    /// - `--skip-trust`: the person answered zigame's trust card for this
    ///   folder (`spawn` refuses any other); Gemini's own list of trusted
    ///   folders is left alone.
    /// - `--allowed-mcp-server-names`: the engine is the only server of the
    ///   session, whatever the person's own settings add (Claude Code's
    ///   `--strict-mcp-config`).
    pub fn buildArgv(arena: Allocator, config: api.SpawnConfig, policy_path: []const u8, extra_args: []const []const u8) Allocator.Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            config.executable,
            "--acp",
            "--approval-mode",
            "default",
            "--skip-trust",
            "--admin-policy",
            policy_path,
            "--allowed-mcp-server-names",
            acp.mcp_server_name,
        });
        if (config.model) |model| try argv.appendSlice(arena, &.{ "-m", model });
        try argv.appendSlice(arena, extra_args);
        return argv.toOwnedSlice(arena);
    }

    /// The environment every CLI gets: `set_up`'s, in `arena`.
    pub fn childEnviron(self: *GeminiHost, arena: Allocator, set_up: ?*const launch.SetUp) Allocator.Error!launch.Environ {
        return launch.environ(arena, self.options.environ, set_up);
    }

    /// Starts the CLI and its handshake. What cannot be started safely (a
    /// folder nobody trusted, an administrator's policies) is not an error but
    /// a session that ended at once, with the reason in its `exited` event.
    pub fn spawn(self: *GeminiHost, config: api.SpawnConfig) api.Error!void {
        const cli = self.options.cli;
        if (config.provider != cli.provider) return error.SpawnFailed;
        self.stop();
        self.dropStale();
        const owned = try OwnedConfig.make(self.allocator, config);
        if (self.config) |old| old.deinit(self.allocator);
        self.config = owned;
        try self.setSessionId(config.resume_session_id);
        self.end_reason = "";
        self.kill_at_ms = null;
        self.started_over = false;

        if (!config.project_settings) return self.neverStarted(cli.words.untrusted);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        var ready = switch (try cli.prepare(self, arena_state.allocator(), config)) {
            .refused => |why| return self.neverStarted(why),
            .run => |run| run,
        };
        defer ready.environ.deinit();

        self.open_rpc_id = self.takeRpcId();
        const line = try acp.initializeLine(self.allocator, self.open_rpc_id);
        defer self.allocator.free(line);
        const mailbox = try bridge.Mailbox.create(self.allocator);
        errdefer mailbox.release();
        // Before the readers start: each sets its own at the end.
        self.mutex.lockUncancelable(self.io);
        self.stdout_eof = false;
        self.stderr_eof = false;
        self.mutex.unlock(self.io);
        if (self.options.wire == null) try self.startChild(ready.argv, &ready.environ, config.cwd);
        self.mutex.lockUncancelable(self.io);
        self.refusing = false;
        self.mutex.unlock(self.io);
        self.live = true;
        self.mailbox = mailbox;
        // On Gemini's command line; another is told once its session is open.
        self.mode = if (cli.read_only == .cli_mode) .default else null;
        self.change = null;
        self.model_due = cli.settingLine != null and config.model != null;
        self.effort_due = cli.settingLine != null and config.effort != null;
        self.change_refused = false;
        self.mode_slips = 0;
        self.last_read_only = false;
        self.deaf_until_ms = 0;
        self.needs_guide = false;
        self.phase = .greeting;
        self.opened_at_ms = self.nowMs();
        log.info("{s} started (checked with {s})", .{ self.program(), cli.checked_with });
        // A child that is already gone says why on stderr, then ends.
        self.writeStdin(line) catch |err| log.warn("{s} did not take its first line: {s}", .{ self.program(), @errorName(err) });
    }

    fn startChild(self: *GeminiHost, argv: []const []const u8, environ: *const launch.Environ, folder: []const u8) api.Error!void {
        var child = launch.start(self.io, environ, .{
            .argv = argv,
            .cwd = .{ .path = folder },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
            // The whole tree, for a kill (`process_tree.zig`).
            .pgid = process_tree.spawn_pgid,
            .start_suspended = process_tree.start_suspended,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.InvalidExe, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir => {
                log.warn("cannot start {s}: {s}", .{ argv[0], @errorName(err) });
                return error.NotInstalled;
            },
            else => {
                log.warn("spawn of {s} failed: {s}", .{ argv[0], @errorName(err) });
                return error.SpawnFailed;
            },
        };

        self.tree = process_tree.ProcessTree.adopt(&child, self.program());
        self.mutex.lockUncancelable(self.io);
        const generation = self.reader_generation;
        self.mutex.unlock(self.io);

        const writer = StdinWriter.start(self.allocator, child.stdin.?, self.program()) catch {
            self.killUnread(&child);
            return error.SpawnFailed;
        };
        child.stdin = null;
        self.stdout_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stdout.?, StreamKind.stdout, generation }) catch {
            self.killUnread(&child);
            writer.finish();
            return error.SpawnFailed;
        };
        self.stderr_thread = std.Thread.spawn(.{}, readLines, .{ self, child.stderr.?, StreamKind.stderr, generation }) catch {
            // The stdout reader ends once the whole tree is gone; then the
            // pipes may close.
            self.tree.kill(&child, true);
            self.stdout_thread.?.join();
            self.stdout_thread = null;
            self.killUnread(&child);
            writer.finish();
            return error.SpawnFailed;
        };
        self.child = child;
        self.stdin_writer = writer;
    }

    /// Lines of the session before (its `exited` included) are not this one's.
    fn dropStale(self: *GeminiHost) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.incoming.items) |item| self.freeIncoming(item);
        self.incoming.clearRetainingCapacity();
    }

    fn neverStarted(self: *GeminiHost, reason: []const u8) Allocator.Error!void {
        log.warn("{s} not started: {s}", .{ self.program(), reason });
        try self.pushExited(-1, reason);
    }

    fn writePolicy(self: *GeminiHost, arena: Allocator, config: api.SpawnConfig) ![]const u8 {
        const path = try std.fs.path.join(arena, &.{ config.cwd, policy.file });
        const text = try policy.text(arena, config.disallowed_tools);
        if (std.fs.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(self.io, folder);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = text });
        return path;
    }

    // ─── The vtable ─────────────────────────────────────────────────────────

    /// The contract's table for a CLI that can do what `able` says.
    pub fn vtableOf(comptime able: api.Capabilities) api.AgentHost.VTable {
        return .{
            .capabilities = able,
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
    }

    fn from(ctx: *anyopaque) *GeminiHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn opSpawn(ctx: *anyopaque, config: api.SpawnConfig) api.Error!void {
        return from(ctx).spawn(config);
    }

    fn opSend(ctx: *anyopaque, turn: api.Turn) api.Error!void {
        return from(ctx).send(turn);
    }

    /// Queues the turn; it goes out as soon as the session is open and in the
    /// right mode. One at a time: the CLI would cancel a running prompt for a
    /// second one. Work the CLI went on with by itself makes way for it.
    pub fn send(self: *GeminiHost, turn: api.Turn) api.Error!void {
        if (turn.plan) return error.PlanUnsupported;
        if (!self.live or self.end_reason.len > 0) return error.NotRunning;
        if (self.queued != null) return error.WriteFailed;
        if (self.turn) |running| if (!running.own) return error.WriteFailed;
        self.queued = try OwnedTurn.make(self.allocator, turn);
        self.change_refused = false;
        self.mode_slips = 0;
        return self.advance();
    }

    fn opInterrupt(ctx: *anyopaque) api.Error!void {
        return from(ctx).interrupt();
    }

    /// Ends the running turn and keeps the session. Every open permission
    /// request is answered "no" first, as the protocol asks; the CLI then
    /// answers the prompt with `cancelled` (or nothing, for a turn it began
    /// itself: `poll` ends that one).
    pub fn interrupt(self: *GeminiHost) api.Error!void {
        if (self.queued) |queued| {
            queued.deinit(self.allocator);
            self.queued = null;
            if (self.turn == null) {
                // Never sent: the turn's end comes from here.
                self.turn = .{ .rpc_id = 0, .started_ms = self.nowMs(), .interrupted = true };
                return;
            }
        }
        const turn = if (self.turn) |*running| running else return;
        if (turn.interrupted) return;
        turn.interrupted = true;
        self.pending.cancelAll();
        while (turn.asks.pop()) |ask| {
            defer ask.deinit(self.allocator);
            try self.writeAnswer(ask.request(), .cancel);
        }
        const line = try acp.cancelLine(self.allocator, self.session_id orelse return);
        defer self.allocator.free(line);
        return self.writeStdin(line);
    }

    fn opAnswerPermission(ctx: *anyopaque, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        return from(ctx).answerPermission(request_id, decision);
    }

    /// Stops the running turn for a reason of the editor's own (a literal).
    fn stopTurnFor(self: *GeminiHost, why: []const u8) api.Error!void {
        const turn = if (self.turn) |*running| running else return;
        if (turn.interrupted) return;
        log.warn("{s}: the turn is stopped: {s}", .{ self.program(), why });
        turn.stopped_for = why;
        return self.interrupt();
    }

    /// What the approval card said, handed to the bridge thread waiting in
    /// `takeAnswer`. The protocol takes a yes or a no and no edited input, so
    /// an allow that changed the input is a refusal: the edit would not happen.
    pub fn answerPermission(self: *GeminiHost, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        const originals = try self.pending.original(self.allocator, request_id);
        defer self.allocator.free(originals.tool_name);
        defer self.allocator.free(originals.input_json);
        const refusal: ?[]const u8 = switch (decision) {
            .allow => |allow| if (allow.updated_input_json) |changed|
                (if (std.mem.eql(u8, changed, originals.input_json)) null else self.options.cli.words.changed_call)
            else
                null,
            .deny => |deny| deny.message,
        };
        const reply = if (refusal) |message|
            std.json.Stringify.valueAlloc(self.allocator, .{ .behavior = "deny", .message = message }, .{}) catch return error.OutOfMemory
        else
            try self.allocator.dupe(u8, "{\"behavior\":\"allow\"}");
        defer self.allocator.free(reply);
        return self.pending.answer(request_id, reply);
    }

    /// The question card's answers, in the shape `ask_person` reads for every
    /// provider (`ask_ops.readReply`).
    fn opAnswerQuestion(ctx: *anyopaque, request_id: []const u8, answers_json: []const u8) api.Error!void {
        const self = from(ctx);
        const reply = try std.fmt.allocPrint(self.allocator, "{{\"behavior\":\"allow\",\"updatedInput\":{s}}}", .{answers_json});
        defer self.allocator.free(reply);
        return self.pending.answer(request_id, reply);
    }

    fn opPoll(ctx: *anyopaque, allocator: Allocator) api.Error![]api.Event {
        return from(ctx).poll(allocator);
    }

    /// One frame of the protocol: what the CLI said, what the bridge answered,
    /// what may be sent now.
    pub fn poll(self: *GeminiHost, allocator: Allocator) api.Error![]api.Event {
        self.mutex.lockUncancelable(self.io);
        var batch = self.incoming;
        self.incoming = .empty;
        const both_eof = self.stdout_eof and self.stderr_eof;
        self.mutex.unlock(self.io);
        defer batch.deinit(self.allocator);

        var events: Events = .{ .allocator = allocator };
        errdefer events.deinit();
        for (batch.items, 0..) |item, index| {
            self.handle(item, &events) catch |err| {
                // Put the rest back so nothing is lost.
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.incoming.insertSlice(self.allocator, 0, batch.items[index + 1 ..]) catch {
                    for (batch.items[index + 1 ..]) |rest| self.freeIncoming(rest);
                };
                return err;
            };
        }
        try self.passAnswersOn();
        // Never sent, or the CLI's own: nobody else says that it is over.
        if (self.turn) |*turn| if (turn.interrupted and (turn.rpc_id == 0 or turn.own)) {
            if (turn.own) self.deaf_until_ms = self.nowMs() + self.options.quiet_after_words_ms;
            try self.endTurn(&events, .{ .ok = false, .text = stopText(turn) });
        };
        try self.endQuietTurn(&events);
        if (self.phase != .open and self.phase != .closed and self.end_reason.len == 0 and
            self.nowMs() - self.opened_at_ms > self.options.open_timeout_ms) self.giveUp(self.options.cli.words.open_timeout);
        if (self.kill_at_ms) |moment| if (self.live and (both_eof or self.nowMs() >= moment)) {
            // Its whole tree, also when it has ended itself by now.
            if (self.child) |*child| self.tree.kill(child, true);
            self.kill_at_ms = null;
        };
        if (both_eof and self.live) {
            const early = self.phase == .greeting and self.end_reason.len == 0;
            const code = self.reap();
            self.phase = .closed;
            try self.closeBlocks(&events);
            try events.exited(code, if (early) self.options.cli.words.ended_early else self.end_reason);
            self.forgetTurn();
        } else {
            self.advance() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The child is going: its pipes say the rest.
                else => log.warn("{s} did not take the next line: {s}", .{ self.program(), @errorName(err) }),
            };
        }
        return events.list.toOwnedSlice(allocator);
    }

    fn opFreeEvents(ctx: *anyopaque, allocator: Allocator, events: []api.Event) void {
        _ = ctx;
        stream.freeEvents(allocator, events);
    }

    fn opIsRunning(ctx: *anyopaque) bool {
        const self = from(ctx);
        if (!self.live) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !(self.stdout_eof and self.stderr_eof);
    }

    fn opStop(ctx: *anyopaque) void {
        from(ctx).stop();
    }

    // ─── What may be sent now ───────────────────────────────────────────────

    /// Sends the queued turn when the session is open and set up for it,
    /// putting one setting right first when it is not.
    fn advance(self: *GeminiHost) api.Error!void {
        if (self.phase != .open or self.change != null) return;
        const session_id = self.session_id orelse return;
        if (self.nextChange()) |wanted| {
            var change = wanted;
            change.rpc_id = self.takeRpcId();
            const line = try self.changeLine(change, session_id);
            defer self.allocator.free(line);
            try self.writeStdin(line);
            self.change = change;
            return;
        }
        if (self.turn) |*turn| {
            // One a refused call ended goes on, in the mode that asks.
            const ended = turn.rpc_id == 0 and !turn.interrupted and turn.refused.items.len > 0;
            if (ended and self.isIn(.default)) try self.sendOn(turn, session_id);
            return;
        }
        // One a CLI refused keeps the turn back (`changeRefused` ends it).
        if (self.change_refused) return;
        const queued = if (self.queued) |*waiting| waiting else return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = try self.promptText(arena, queued.*);
        const pictures = try self.readPictures(arena, queued.attachments);
        const rpc_id = self.takeRpcId();
        const line = try acp.promptLine(self.allocator, rpc_id, session_id, text, pictures);
        defer self.allocator.free(line);
        try self.writeStdin(line);
        self.needs_guide = false;
        const now = self.nowMs();
        self.turn = .{ .rpc_id = rpc_id, .started_ms = now, .heard_ms = now, .read_only = queued.read_only };
        self.last_read_only = queued.read_only;
        queued.deinit(self.allocator);
        self.queued = null;
    }

    /// **The turn goes on after a refused call** although the CLI ended it
    /// there (`Cli.refused_words`): its model hears what was refused and why,
    /// which is where the words are that a person wrote with their no. It
    /// stays one turn for the chat.
    fn sendOn(self: *GeminiHost, turn: *Turn, session_id: []const u8) api.Error!void {
        const words = try std.mem.concat(self.allocator, u8, &.{ self.options.cli.refused_words, turn.refused.items });
        defer self.allocator.free(words);
        const rpc_id = self.takeRpcId();
        const line = try acp.promptLine(self.allocator, rpc_id, session_id, words, &.{});
        defer self.allocator.free(line);
        try self.writeStdin(line);
        log.info("{s}: the turn is sent on after a refused call", .{self.program()});
        turn.rpc_id = rpc_id;
        turn.sent_on += 1;
        turn.answered = false;
        turn.heard_ms = self.nowMs();
        turn.refused.clearRetainingCapacity();
    }

    /// The next setting of the open session that is not as it has to be.
    fn nextChange(self: *const GeminiHost) ?Change {
        switch (self.options.cli.read_only) {
            // Two modes, changed only for a turn that needs the other one.
            .cli_mode => {
                if (self.turn != null) return null;
                const queued = self.queued orelse return null;
                const wanted: acp.Mode = if (queued.read_only) .plan else .default;
                return if (self.isIn(wanted)) null else .{ .what = .mode, .mode = wanted };
            },
            // One mode, the one that asks, before anything else and at any
            // time: nothing runs in another.
            .host => {
                if (self.change_refused) return null;
                if (!self.isIn(.default)) return .{ .what = .mode, .mode = .default };
                if (self.model_due) return .{ .what = .model };
                if (self.effort_due) return .{ .what = .effort };
                return null;
            },
        }
    }

    fn isIn(self: *const GeminiHost, mode: acp.Mode) bool {
        const now = self.mode orelse return false;
        return now == mode;
    }

    fn changeLine(self: *GeminiHost, change: Change, session_id: []const u8) Allocator.Error![]u8 {
        const setting: acp_cli.Setting = switch (change.what) {
            .mode => return acp.setModeLine(self.allocator, change.rpc_id, session_id, change.mode),
            .model => .model,
            .effort => .thought_level,
        };
        return self.options.cli.settingLine.?(self.allocator, change.rpc_id, session_id, setting, self.chosen(setting));
    }

    /// What the person chose for `setting` ("" for nothing).
    fn chosen(self: *const GeminiHost, setting: acp_cli.Setting) []const u8 {
        const config = self.config orelse return "";
        const value: ?[]const u8 = switch (setting) {
            .model => config.model,
            .thought_level => config.effort,
        };
        return value orelse "";
    }

    /// Largest file of instructions that goes into a prompt.
    pub const max_guide_bytes = 256 * 1024;

    /// The words of one prompt. The first of a conversation starts with the
    /// editor's standing instructions (Gemini has no flag for them) and the
    /// project's `AGENTS.md`, which Gemini does not read by itself: its own
    /// file is `GEMINI.md`.
    fn promptText(self: *GeminiHost, arena: Allocator, turn: OwnedTurn) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (self.needs_guide) if (self.config) |config| {
            if (config.system_prompt_file) |path| {
                if (std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_guide_bytes))) |text| {
                    try out.appendSlice(arena, text);
                    try out.appendSlice(arena, "\n\n---\n\n");
                } else |err| log.warn("{s} not read ({s}); Gemini runs without the editor instructions", .{ path, @errorName(err) });
            }
            if (try self.projectGuide(arena, config.cwd)) |guide| {
                try out.print(arena, "The project's AGENTS.md:\n\n{s}\n\n---\n\n", .{guide});
            }
        };
        if (turn.read_only) try out.appendSlice(arena, self.options.cli.read_only_words);
        // A prompt that starts with "/" or "$" is a command of the CLI's own.
        const first = std.mem.trimStart(u8, turn.text, " \t\r\n");
        if (out.items.len == 0 and first.len > 0 and (first[0] == '/' or first[0] == '$')) try out.appendSlice(arena, "Message: ");
        try out.appendSlice(arena, turn.text);
        for (turn.attachments) |attachment| try out.print(arena, "\n\nAttached file: {s}", .{attachment.path});
        return out.items;
    }

    /// `AGENTS.md`, unless there is none or the project's `GEMINI.md` already
    /// brings it in.
    fn projectGuide(self: *GeminiHost, arena: Allocator, folder: []const u8) Allocator.Error!?[]const u8 {
        const own = try std.fs.path.join(arena, &.{ folder, "GEMINI.md" });
        if (std.Io.Dir.cwd().readFileAlloc(self.io, own, arena, .limited(max_guide_bytes))) |text| {
            if (std.mem.indexOf(u8, text, "AGENTS.md") != null) return null;
        } else |_| {}
        const path = try std.fs.path.join(arena, &.{ folder, "AGENTS.md" });
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_guide_bytes)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => null,
            else => "It is too long to bring here. Read AGENTS.md before you start.",
        };
    }

    fn readPictures(self: *GeminiHost, arena: Allocator, attachments: []const api.Attachment) Allocator.Error![]const acp.Picture {
        var pictures: std.ArrayList(acp.Picture) = .empty;
        for (attachments) |attachment| {
            if (!std.mem.startsWith(u8, attachment.mime_type, "image/")) continue;
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, attachment.path, arena, .limited(claude.ClaudeHost.max_attachment_bytes)) catch |err| {
                log.warn("{s} not attached: {s}", .{ attachment.path, @errorName(err) });
                continue;
            };
            const encoder = std.base64.standard.Encoder;
            const encoded = try arena.alloc(u8, encoder.calcSize(bytes.len));
            try pictures.append(arena, .{ .mime_type = attachment.mime_type, .data = encoder.encode(encoded, bytes) });
        }
        return pictures.items;
    }

    // ─── What the CLI says ──────────────────────────────────────────────────

    /// The events of one poll, with the caller's allocator.
    const Events = struct {
        allocator: Allocator,
        list: std.ArrayList(api.Event) = .empty,

        fn deinit(self: *Events) void {
            for (self.list.items) |event| stream.freeEvent(self.allocator, event);
            self.list.deinit(self.allocator);
        }

        /// Appends `event`, whose strings are still the caller's: each is
        /// copied. Only the kinds this adapter makes.
        fn add(self: *Events, event: api.Event) Allocator.Error!void {
            try self.list.ensureUnusedCapacity(self.allocator, 1);
            var copies: [4][]u8 = undefined;
            var made: usize = 0;
            errdefer for (copies[0..made]) |owned| self.allocator.free(owned);
            const strings: [4][]const u8 = switch (event) {
                .init => |info| .{ info.session_id, info.model, "", "" },
                .text_delta, .assistant_text, .stderr_line => |text| .{ text, "", "", "" },
                .tool_use => |call| .{ call.id, call.name, call.input_json, "" },
                .tool_result => |result| .{ result.tool_use_id, result.content, "", "" },
                .permission_request => |request| .{ request.id, request.tool_name, request.input_json, request.suggestions_json },
                .question => |question| .{ question.id, question.questions_json, "", "" },
                .result => |result| .{ result.text, result.session_id, "", "" },
                .retry => |retry| .{ retry.error_kind, "", "", "" },
                .thinking => |thinking| .{ thinking.id, thinking.text, "", "" },
                .exited => |exit| .{ exit.reason, "", "", "" },
                .todo, .subagent => unreachable, // `checklist`; never made here
            };
            // An empty copy takes no memory, so the unused ones need no free.
            for (strings) |text| {
                copies[made] = try self.allocator.dupe(u8, text);
                made += 1;
            }
            var owned = event;
            switch (owned) {
                .init => |*info| {
                    info.session_id = copies[0];
                    info.model = copies[1];
                },
                .text_delta, .assistant_text, .stderr_line => |*text| text.* = copies[0],
                .tool_use => |*call| {
                    call.id = copies[0];
                    call.name = copies[1];
                    call.input_json = copies[2];
                },
                .tool_result => |*result| {
                    result.tool_use_id = copies[0];
                    result.content = copies[1];
                },
                .permission_request => |*request| {
                    request.id = copies[0];
                    request.tool_name = copies[1];
                    request.input_json = copies[2];
                    request.suggestions_json = copies[3];
                },
                .question => |*question| {
                    question.id = copies[0];
                    question.questions_json = copies[1];
                },
                .result => |*result| {
                    result.text = copies[0];
                    result.session_id = copies[1];
                },
                .retry => |*retry| retry.error_kind = copies[0],
                .thinking => |*thinking| {
                    thinking.id = copies[0];
                    thinking.text = copies[1];
                },
                .exited => |*exit| exit.reason = copies[0],
                .todo, .subagent => unreachable,
            }
            self.list.appendAssumeCapacity(owned);
        }

        /// The whole of the checklist `id`, copied.
        fn checklist(self: *Events, id: []const u8, steps: []const api.TodoItem) Allocator.Error!void {
            try self.list.ensureUnusedCapacity(self.allocator, 1);
            const card = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(card);
            const items = try self.allocator.alloc(api.TodoItem, steps.len);
            var made: usize = 0;
            errdefer {
                for (items[0..made]) |item| self.allocator.free(item.text);
                self.allocator.free(items);
            }
            for (steps) |step| {
                items[made] = .{ .text = try self.allocator.dupe(u8, step.text), .done = step.done };
                made += 1;
            }
            self.list.appendAssumeCapacity(.{ .todo = .{ .id = card, .items = items } });
        }

        fn exited(self: *Events, code: i32, reason: []const u8) Allocator.Error!void {
            return self.add(.{ .exited = .{ .code = code, .reason = reason } });
        }
    };

    /// One queued item; frees it.
    fn handle(self: *GeminiHost, item: Incoming, events: *Events) api.Error!void {
        defer self.freeIncoming(item);
        switch (item) {
            .stdout_line => |line| try self.handleLine(line, events),
            .stderr_line => |line| {
                if (self.options.cli.fatalLine(line)) |why| self.giveUp(why);
                try events.add(.{ .stderr_line = line });
            },
            .permission_request => |request| try events.add(.{
                .permission_request = .{
                    .id = request.id,
                    .tool_name = request.tool_name,
                    .input_json = request.input_json,
                    // The protocol offers no rules of its own to suggest.
                    .suggestions_json = "[]",
                },
            }),
            .question => |question| try events.add(.{ .question = .{ .id = question.id, .questions_json = question.questions_json } }),
            .exited => |exit| try events.exited(exit.code, exit.reason),
        }
    }

    fn handleLine(self: *GeminiHost, line: []const u8, events: *Events) api.Error!void {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const message = acp.parse(arena, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => {
                if (self.phase == .greeting) for (self.options.cli.sign_in_lines) |words| {
                    if (std.mem.indexOf(u8, line, words) != null) self.giveUp(self.options.cli.words.sign_in);
                };
                // Anything else that is not the protocol goes to the log drawer.
                return events.add(.{ .stderr_line = line });
            },
        };
        if (self.end_reason.len > 0) return;
        switch (message) {
            .result => |answer| try self.onResult(answer.id, answer.result, events),
            .failure => |answer| try self.onFailure(arena, answer.id, answer.failure, events),
            .request => |request| try self.onRequest(arena, request.id, request.method, request.params, events),
            .notification => |note| {
                if (!std.mem.eql(u8, note.method, "session/update")) return;
                const update = acp.getObject(note.params, "update") orelse return;
                if (self.isOurs(note.params)) try self.onUpdate(arena, update, events);
            },
        }
    }

    fn isOurs(self: *const GeminiHost, params: ObjectMap) bool {
        const given = acp.getString(params, "sessionId") orelse return false;
        return std.mem.eql(u8, given, self.session_id orelse return false);
    }

    fn onResult(self: *GeminiHost, id: i64, result: ObjectMap, events: *Events) api.Error!void {
        const cli = self.options.cli;
        if (self.change) |change| if (id == change.rpc_id) {
            self.change = null;
            switch (change.what) {
                .mode => self.mode = change.mode,
                .model => self.model_due = false,
                .effort => self.effort_due = false,
            }
            return;
        };
        if (self.turn) |turn| if (id == turn.rpc_id) return self.onPromptDone(result, events);
        if (id != self.open_rpc_id) return;
        switch (self.phase) {
            .greeting => {
                if (acp.getCount(result, "protocolVersion") != acp.protocol_version) return self.giveUp(cli.words.other_protocol);
                if (acp.getObject(result, "agentInfo")) |info| log.info("{s} {s}", .{ self.program(), acp.getString(info, "version") orelse "of an unknown version" });
                if (cli.tooOld) |tooOld| if (tooOld(result)) |why| return self.giveUp(why);
                return self.openSession(if (self.config) |config| config.resume_session_id else null);
            },
            .loading => return self.sessionOpen(result, events),
            .opening => {
                const session_id = acp.getString(result, "sessionId") orelse return self.giveUp(cli.words.nameless_session);
                try self.setSessionId(session_id);
                self.needs_guide = cli.guide_in_prompt;
                return self.sessionOpen(result, events);
            },
            .open, .closed => {},
        }
    }

    fn openSession(self: *GeminiHost, resume_id: ?[]const u8) api.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const rpc_id = self.takeRpcId();
        const line = try self.options.cli.sessionLine(self, arena_state.allocator(), rpc_id, resume_id);
        self.phase = if (resume_id != null) .loading else .opening;
        self.open_rpc_id = rpc_id;
        self.writeStdin(line) catch |err| log.warn("{s} did not take the session line: {s}", .{ self.program(), @errorName(err) });
    }

    fn sessionOpen(self: *GeminiHost, result: ObjectMap, events: *Events) api.Error!void {
        self.phase = .open;
        log.info("{s} session {s}", .{ self.program(), self.session_id orelse "" });
        // What the CLI offers, for the picker (`takeReportedModels`).
        var offer = try self.options.cli.readSession(self.allocator, result);
        if (offer.models.models.len > 0) {
            if (self.reported_models) |*old| old.deinit();
            self.reported_models = offer.models;
        } else offer.models.deinit();
        try events.add(.{
            .init = .{
                .session_id = self.session_id orelse "",
                // The one it is about to be given, when the person chose one.
                .model = if (self.model_due) self.chosen(.model) else offer.current,
                // Given to the CLI; it does not say whether it connected.
                .mcp_connected = true,
                .tool_count = 0,
                .started_over = self.started_over,
            },
        });
    }

    fn onFailure(self: *GeminiHost, arena: Allocator, id: i64, failure: acp.RpcError, events: *Events) api.Error!void {
        const signed_out = isSignInFailure(failure);
        const words = &self.options.cli.words;
        if (self.change) |change| if (id == change.rpc_id) return self.changeRefused(arena, change, failure, events);
        if (self.turn) |*turn| if (id == turn.rpc_id) {
            if (turn.interrupted) return self.endTurn(events, .{ .ok = false, .text = stopText(turn) });
            if (signed_out) return self.endTurn(events, .{ .ok = false, .text = words.sign_in });
            const said = acp.apiErrorText(arena, failure.message);
            const text = if (failure.code == 429)
                try std.fmt.allocPrint(arena, "Google refused the request, its limit is reached: {s}", .{clip(said)})
            else
                try std.fmt.allocPrint(arena, "{s} could not answer: {s}", .{ words.name, clip(said) });
            return self.endTurn(events, .{ .ok = false, .text = text });
        };
        if (id != self.open_rpc_id) return;
        switch (self.phase) {
            .loading => {
                // Signed in another way, deleted, or from another machine: a
                // fresh conversation says itself whether signing in is missing.
                log.warn("{s} session {s} could not be gone on with: {s}", .{ self.program(), self.session_id orelse "", clip(failure.message) });
                self.started_over = true;
                return self.openSession(null);
            },
            .greeting, .opening => {
                if (signed_out) return self.giveUp(words.sign_in);
                const text = try std.fmt.allocPrint(arena, "{s} could not open a session: {s}", .{ words.name, clip(failure.message) });
                try events.add(.{ .stderr_line = text });
                return self.giveUp(words.not_opened);
            },
            .open, .closed => {},
        }
    }

    /// **A setting the CLI would not take.** The turn that waits for it does
    /// not run: neither one that may change nothing in a mode that writes, nor
    /// one with another model than the person chose. The next message asks again.
    fn changeRefused(self: *GeminiHost, arena: Allocator, change: Change, failure: acp.RpcError, events: *Events) api.Error!void {
        const cli = self.options.cli;
        self.change = null;
        log.warn("{s} would not change its {t}: {s}", .{ self.program(), change.what, clip(failure.message) });
        const setting: acp_cli.Setting = switch (change.what) {
            .mode => {
                const reads = if (self.queued) |queued| queued.read_only else false;
                return self.holdBack(if (reads and cli.read_only == .cli_mode) cli.words.read_only_refused else cli.words.mode_refused, events);
            },
            .model => .model,
            .effort => .thought_level,
        };
        if (isSignInFailure(failure)) return self.holdBack(cli.words.sign_in, events);
        return self.holdBack(try cli.settingRefused.?(arena, setting, self.chosen(setting), clip(failure.message)), events);
    }

    /// The CLI is not set up as it has to be: the turn that waits ends with
    /// `text`, and one that runs in a mode in which nobody is asked is stopped.
    fn holdBack(self: *GeminiHost, text: []const u8, events: *Events) api.Error!void {
        const cli = self.options.cli;
        self.change_refused = cli.read_only == .host;
        const queued = self.queued orelse {
            if (cli.read_only == .host and !self.isIn(.default)) return self.stopTurnFor(cli.words.mode_refused);
            return;
        };
        queued.deinit(self.allocator);
        self.queued = null;
        return self.endTurn(events, .{ .ok = false, .text = text });
    }

    /// "Authentication required", "Gemini API key is missing or not
    /// configured." and their kin: the protocol's code for it is -32000.
    fn isSignInFailure(failure: acp.RpcError) bool {
        if (failure.code == -32000 or failure.code == 401) return true;
        for ([_][]const u8{ "Authentication required", "API key is missing", "API key not valid", "Failed to authenticate" }) |words| {
            if (std.ascii.findIgnoreCase(failure.message, words) != null) return true;
        }
        return false;
    }

    /// Ends a session that cannot go on, with `reason` (a literal) for the
    /// chat. The pipes close when the child is gone, and `poll` reports it.
    fn giveUp(self: *GeminiHost, reason: []const u8) void {
        if (self.end_reason.len > 0 or !self.live) return;
        log.warn("{s} session ended: {s}", .{ self.program(), reason });
        self.end_reason = reason;
        self.refuseEverything();
        self.closeStdin();
        const child = if (self.child) |*running| running else return self.hangUp();
        // It may be waiting on a terminal that is not there, so it is asked
        // by a signal right away, on which it ends what it runs; `poll` kills
        // it when it does not go, and holds no frame until then.
        self.tree.ask(child);
        self.kill_at_ms = self.nowMs() + if (is_windows) 0 else self.options.signal_grace_ms;
    }

    fn onPromptDone(self: *GeminiHost, result: ObjectMap, events: *Events) api.Error!void {
        const turn = &self.turn.?;
        const cli = self.options.cli;
        const tokens = acp.getObject(result, "usage") orelse ObjectMap.empty;
        const counted = turn_usage.readUsage(tokens, cli.usage_fields);
        const reason = acp.getString(result, "stopReason") orelse "";
        if (turn.interrupted or std.mem.eql(u8, reason, "cancelled")) return self.endTurn(events, .{ .ok = false, .text = stopText(turn), .usage = counted });
        if (std.mem.eql(u8, reason, "end_turn")) {
            if (turn.notice.len > 0) return self.endFailed(events, counted);
            if (turn.refused.items.len > 0) {
                if (turn.sent_on == max_sent_on) return self.endTurn(events, .{ .ok = false, .text = cli.words.refused_often, .usage = counted });
                // No prompt of its runs now; `advance` sends the next one.
                turn.rpc_id = 0;
                turn.usage = turn_usage.together(turn.usage, counted);
                return;
            }
            if (!turn.answered) return self.endTurn(events, .{ .ok = false, .text = cli.words.empty_answer, .usage = counted });
            return self.endTurn(events, .{ .ok = true, .usage = counted });
        }
        if (std.mem.eql(u8, reason, "max_turn_requests")) return self.endTurn(events, .{ .ok = false, .text = cli.words.step_limit, .usage = counted, .turn_limit = true });
        if (std.mem.eql(u8, reason, "max_tokens")) return self.endTurn(events, .{ .ok = false, .text = cli.words.length_limit, .usage = counted });
        return self.endTurn(events, .{ .ok = false, .text = cli.words.stopped_early, .usage = counted });
    }

    /// The turn's last message was the CLI's own word that it failed.
    fn endFailed(self: *GeminiHost, events: *Events, counted: ?api.Usage) api.Error!void {
        const turn = &self.turn.?;
        const notice = turn.notice;
        turn.notice = &.{};
        defer self.allocator.free(notice);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const text = if (self.options.cli.noticeText) |noticeText| try noticeText(arena_state.allocator(), notice) else notice;
        return self.endTurn(events, .{ .ok = false, .text = text, .usage = counted });
    }

    /// Why a turn that was stopped ended.
    fn stopText(turn: *const Turn) []const u8 {
        return if (turn.stopped_for.len > 0) turn.stopped_for else interrupted_text;
    }

    /// **Ends a turn the CLI began by itself.** No line says that such work is
    /// over, so silence does; a question on the screen keeps it open, and a
    /// message the person sends meanwhile ends it at once.
    fn endQuietTurn(self: *GeminiHost, events: *Events) api.Error!void {
        const turn = if (self.turn) |*running| running else return;
        if (!turn.own) return;
        if (self.queued == null) {
            if (turn.asks.items.len > 0) return;
            const spoke_last = (turn.text.items.len > 0 or turn.notice.len > 0) and !self.hasOpenCall();
            const limit = if (spoke_last) self.options.quiet_after_words_ms else self.options.quiet_after_work_ms;
            if (self.nowMs() - turn.heard_ms < limit) return;
        }
        if (turn.asks.items.len > 0) self.pending.cancelAll();
        while (turn.asks.pop()) |ask| {
            defer ask.deinit(self.allocator);
            try self.refuse(ask.request(), ask.call_id, "the person sent another message instead");
        }
        if (turn.notice.len > 0) return self.endFailed(events, null);
        return self.endTurn(events, .{ .ok = true });
    }

    fn hasOpenCall(self: *const GeminiHost) bool {
        for (self.calls.items) |call| {
            if (call.in_turn and !call.finished) return true;
        }
        return false;
    }

    /// **Whether a turn runs that news from the CLI belongs to.** Work it goes
    /// on with after a turn is over (a command it had left running has ended
    /// and woke it) opens one of its own, held as the last one was.
    fn hasTurn(self: *GeminiHost) bool {
        if (self.turn != null) return true;
        if (!self.options.cli.starts_own_turns or self.phase != .open) return false;
        const now = self.nowMs();
        if (now < self.deaf_until_ms) return false;
        log.info("{s} goes on by itself", .{self.program()});
        self.turn = .{ .rpc_id = own_rpc_id, .started_ms = now, .own = true, .read_only = self.last_read_only, .heard_ms = now };
        return true;
    }

    const Ending = struct {
        ok: bool,
        /// Empty on success: the last words the model said.
        text: []const u8 = "",
        usage: ?api.Usage = null,
        turn_limit: bool = false,
    };

    fn endTurn(self: *GeminiHost, events: *Events, ending: Ending) Allocator.Error!void {
        try self.closeBlocks(events);
        const elapsed = if (self.turn) |turn| self.nowMs() - turn.started_ms else 0;
        const used_before = if (self.turn) |turn| turn.usage else null;
        try events.add(.{ .result = .{
            .ok = ending.ok,
            .text = if (ending.text.len > 0) ending.text else if (self.turn) |turn| turn.last_text else "",
            .num_turns = 1,
            .cost_usd = 0,
            .duration_ms = if (elapsed > 0) @intCast(elapsed) else 0,
            .session_id = self.session_id orelse "",
            .usage = turn_usage.together(used_before, ending.usage),
            .turn_limit = ending.turn_limit,
            .background = if (self.turn) |turn| turn.own else false,
        } });
        self.forgetTurn();
    }

    fn forgetTurn(self: *GeminiHost) void {
        if (self.turn) |*turn| turn.deinit(self.allocator);
        self.turn = null;
        self.forgetCalls();
        if (self.live) return;
        if (self.queued) |queued| queued.deinit(self.allocator);
        self.queued = null;
    }

    /// Drops the calls of the turn that is over. One that still runs keeps its
    /// card when the CLI says later how it ended.
    fn forgetCalls(self: *GeminiHost) void {
        const keeps = self.live and self.options.cli.starts_own_turns;
        var kept: usize = 0;
        for (self.calls.items) |call| {
            if (!keeps or call.finished) {
                call.deinit(self.allocator);
                continue;
            }
            self.calls.items[kept] = call;
            self.calls.items[kept].in_turn = false;
            kept += 1;
        }
        self.calls.shrinkRetainingCapacity(kept);
    }

    /// The assistant text streamed so far becomes one whole message.
    fn closeBlocks(self: *GeminiHost, events: *Events) Allocator.Error!void {
        const turn = if (self.turn) |*running| running else return;
        try self.showNotice(turn, events);
        if (turn.text.items.len == 0) return;
        try events.add(.{ .assistant_text = turn.text.items });
        const whole = try self.allocator.dupe(u8, turn.text.items);
        self.allocator.free(turn.last_text);
        turn.last_text = whole;
        turn.text.clearRetainingCapacity();
    }

    fn onUpdate(self: *GeminiHost, arena: Allocator, update: ObjectMap, events: *Events) api.Error!void {
        const kind = acp.getString(update, "sessionUpdate") orelse return;
        if (self.turn) |*turn| turn.heard_ms = self.nowMs();
        if (self.options.cli.modeIn) |modeIn| if (modeIn(update)) |mode| return self.onMode(mode, events);
        if (std.mem.eql(u8, kind, "tool_call_update")) return self.onCallUpdate(arena, update, events);
        const speaks = std.mem.eql(u8, kind, "agent_message_chunk");
        const thinks = std.mem.eql(u8, kind, "agent_thought_chunk");
        const text = if (speaks or thinks) chunkText(update) else "";
        // The CLI's note that the mode changed, said as if by the model.
        if ((speaks or thinks) and (text.len == 0 or (speaks and std.mem.startsWith(u8, text, "[MODE_UPDATE] ")))) return;
        if (!speaks and !thinks and !std.mem.eql(u8, kind, "tool_call")) return;
        // With no turn running this is the old conversation, which a resumed
        // session is sent again before it opens, or work the CLI goes on with.
        if (!self.hasTurn()) return;
        const turn = &self.turn.?;
        if (speaks) return self.onText(turn, update, text, events);
        if (thinks) return self.onThought(arena, turn, update, text, events);
        turn.answered = true;
        if (try self.showSteps(arena, turn, update, events)) return;
        const call = (try self.options.cli.readCall(self, arena, update)) orelse return;
        try self.showCall(call, events);
        // One that could not even start comes with its end in the same line.
        return self.onCallUpdate(arena, update, events);
    }

    /// The CLI says which mode it is in. Only the editor sets one, so another
    /// than the one that asks is put back, a few times.
    fn onMode(self: *GeminiHost, mode: []const u8, events: *Events) api.Error!void {
        if (std.mem.eql(u8, mode, @tagName(acp.Mode.default))) return;
        // Two updates tell of one change.
        if (self.mode != null) self.mode_slips +|= 1;
        self.mode = null;
        if (self.mode_slips > max_mode_slips) return self.holdBack(self.options.cli.words.mode_refused, events);
    }

    fn onText(self: *GeminiHost, turn: *Turn, update: ObjectMap, text: []const u8, events: *Events) api.Error!void {
        // A stream that broke starts its answer over.
        if (acp.getObject(update, "_meta")) |meta| if (acp.getFlag(meta, "reset")) try self.closeBlocks(events);
        turn.answered = true;
        if (self.options.cli.numbered_messages) {
            const message_id = acp.getString(update, "messageId") orelse "";
            if (!std.mem.eql(u8, message_id, turn.message_id)) {
                try self.closeBlocks(events);
                const copy = try self.allocator.dupe(u8, message_id);
                self.allocator.free(turn.message_id);
                turn.message_id = copy;
            }
        }
        // More of the message that was held back: the model wrote it.
        try self.showNotice(turn, events);
        if (self.options.cli.isNotice) |isNotice| if (turn.text.items.len == 0 and isNotice(text)) {
            turn.notice = try self.allocator.dupe(u8, text);
            return;
        };
        return self.addText(turn, text, events);
    }

    fn addText(self: *GeminiHost, turn: *Turn, text: []const u8, events: *Events) Allocator.Error!void {
        // Every message after a CLI's first may open with blank lines.
        const shown = if (self.options.cli.numbered_messages and turn.text.items.len == 0) std.mem.trimStart(u8, text, "\r\n") else text;
        if (shown.len == 0) return;
        try turn.text.appendSlice(self.allocator, shown);
        // Each piece came through `readLines` alone, and a secret may stand in two.
        secret_words.hideAdded(turn.text.items, shown.len);
        return events.add(.{ .text_delta = shown });
    }

    /// What was held back as the CLI's word that the turn failed is an
    /// ordinary message after all: something follows it.
    fn showNotice(self: *GeminiHost, turn: *Turn, events: *Events) Allocator.Error!void {
        if (turn.notice.len == 0) return;
        const text = turn.notice;
        turn.notice = &.{};
        defer self.allocator.free(text);
        return self.addText(turn, text, events);
    }

    fn onThought(self: *GeminiHost, arena: Allocator, turn: *Turn, update: ObjectMap, text: []const u8, events: *Events) api.Error!void {
        if (acp.readRetry(arena, text)) |retry| {
            return events.add(.{ .retry = .{ .attempt = retry.attempt, .max_retries = retry.max, .error_kind = clip(retry.reason) } });
        }
        if (acp.getObject(update, "_meta")) |meta| if (acp.getFlag(meta, "retry")) {
            return events.add(.{ .retry = .{ .attempt = 1, .max_retries = 1, .error_kind = "the answer broke off" } });
        };
        const thought_id = if (self.options.cli.numbered_messages) acp.getString(update, "messageId") orelse "" else "";
        // A numbered thought comes in pieces: one card, its text whole each time.
        if (thought_id.len == 0 or turn.thought_card == 0 or !std.mem.eql(u8, thought_id, turn.thought_id)) {
            try self.closeBlocks(events);
            const copy = try self.allocator.dupe(u8, thought_id);
            self.allocator.free(turn.thought_id);
            turn.thought_id = copy;
            turn.thought.clearRetainingCapacity();
            turn.thought_card = self.takeCard();
        }
        try turn.thought.appendSlice(self.allocator, text);
        secret_words.hideAdded(turn.thought.items, text.len);
        return events.add(.{ .thinking = .{ .id = try self.cardId(arena, "thought", turn.thought_card), .text = turn.thought.items } });
    }

    /// The CLI's checklist tool is the chat's checklist: one card a turn, the
    /// whole list each time, and no tool card. False for any other call.
    fn showSteps(self: *GeminiHost, arena: Allocator, turn: *Turn, update: ObjectMap, events: *Events) api.Error!bool {
        const readSteps = self.options.cli.readSteps orelse return false;
        const steps = (try readSteps(arena, update)) orelse return false;
        if (turn.steps_card == 0) {
            try self.closeBlocks(events);
            turn.steps_card = self.takeCard();
        }
        try events.checklist(try self.cardId(arena, "steps", turn.steps_card), steps);
        return true;
    }

    fn takeCard(self: *GeminiHost) u32 {
        self.cards += 1;
        return self.cards;
    }

    /// An id for a card the CLI gives none.
    fn cardId(self: *const GeminiHost, arena: Allocator, kind: []const u8, number: u32) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}-{d}-{d}", .{ kind, self.born_ms, number });
    }

    /// How a call ended. Only one that has a card can end with no turn running.
    fn onCallUpdate(self: *GeminiHost, arena: Allocator, update: ObjectMap, events: *Events) api.Error!void {
        const cli = self.options.cli;
        const status = acp.getString(update, "status") orelse return;
        const failed = std.mem.eql(u8, status, "failed");
        if (!failed and !std.mem.eql(u8, status, "completed")) return;
        if (cli.readSteps) |readSteps| if ((try readSteps(arena, update)) != null) return;
        const call = (try cli.readCall(self, arena, update)) orelse return;
        try self.showCall(call, events);
        const shown = self.findCall(call.id) orelse return;
        shown.finished = true;
        const asked = shown.asked;
        try events.add(.{
            .tool_result = .{
                .tool_use_id = call.id,
                // "Tool … was canceled by the user" says less than the reason.
                .content = if (failed and shown.refusal.len > 0) shown.refusal else try cli.resultText(arena, update),
                .is_error = failed,
            },
        });
        if (failed) return;
        if (self.turn) |*turn| turn.sent_on = 0;
        if (asked) return;
        if (cli.ranUnasked) |ranUnasked| if (ranUnasked(self, call)) |why| return self.stopTurnFor(why);
    }

    fn chunkText(update: ObjectMap) []const u8 {
        const content = acp.getObject(update, "content") orelse return "";
        return acp.getString(content, "text") orelse "";
    }

    fn findCall(self: *GeminiHost, id: []const u8) ?*Shown {
        for (self.calls.items) |*call| {
            if (std.mem.eql(u8, call.id, id)) return call;
        }
        return null;
    }

    /// A tool's card, the first time anything names the call.
    fn showCall(self: *GeminiHost, call: acp.Call, events: *Events) Allocator.Error!void {
        if (self.turn == null or self.findCall(call.id) != null) return;
        try self.closeBlocks(events);
        try self.calls.ensureUnusedCapacity(self.allocator, 1);
        const id = try self.allocator.dupe(u8, call.id);
        errdefer self.allocator.free(id);
        try events.add(.{ .tool_use = .{ .id = call.id, .name = call.name, .input_json = call.input_json } });
        self.calls.appendAssumeCapacity(.{ .id = id });
    }

    // ─── Permissions ────────────────────────────────────────────────────────

    fn onRequest(self: *GeminiHost, arena: Allocator, request_id: []const u8, method: []const u8, params: ObjectMap, events: *Events) api.Error!void {
        if (!std.mem.eql(u8, method, "session/request_permission")) {
            const line = try acp.notSupportedLine(self.allocator, request_id);
            defer self.allocator.free(line);
            return self.writeStdin(line) catch |err| log.warn("{s} did not take an answer: {s}", .{ self.program(), @errorName(err) });
        }
        var request: Request = .{ .id = request_id, .choices = acp_cli.readChoices(params) };
        if (!self.isOurs(params)) return self.refuse(request, "", "it is another session's");
        if (!self.hasTurn()) return self.refuse(request, "", "no turn is running");
        const turn = &self.turn.?;
        turn.heard_ms = self.nowMs();
        if (turn.interrupted) return self.respond(request, .cancel);
        request.call = "a call without a name";
        const tool_call = acp.getObject(params, "toolCall") orelse return self.refuse(request, "", "the request named no tool");
        const call = (try self.options.cli.readCall(self, arena, tool_call)) orelse return self.refuse(request, "", "the request named no tool");
        request.call = try nameForModel(arena, tool_call, call.name);
        turn.answered = true;
        try self.showCall(call, events);
        if (self.findCall(call.id)) |shown| shown.asked = true;
        switch (self.decide(call)) {
            .allow => return self.respond(request, .allow),
            .refuse => |why| return self.refuse(request, call.id, why),
            .ask => {},
        }
        const mailbox = self.mailbox orelse return self.refuse(request, call.id, "nobody is here to ask");
        const config = self.config orelse return self.refuse(request, call.id, "nobody is here to ask");
        try turn.asks.ensureUnusedCapacity(self.allocator, 1);
        turn.asks.appendAssumeCapacity(try Ask.make(self.allocator, request, call.id));
        mailbox.ask(config.mcp_url, request_id, call) catch |err| {
            log.warn("a permission question could not be asked: {s}", .{@errorName(err)});
            turn.asks.pop().?.deinit(self.allocator);
            return self.refuse(request, call.id, "the editor could not ask about it");
        };
    }

    /// A call by the name its model gave it and what the CLI says it does:
    /// `run_command (echo hi > made.txt)`.
    fn nameForModel(arena: Allocator, tool_call: ObjectMap, shown_name: []const u8) Allocator.Error![]const u8 {
        const name = acp.getString(tool_call, "name") orelse shown_name;
        const title = clip(acp.getString(tool_call, "title") orelse "");
        if (title.len == 0) return name;
        return try std.fmt.allocPrint(arena, "{s} ({s})", .{ name, title });
    }

    pub const Decision = union(enum) {
        allow,
        ask,
        refuse: []const u8,
    };

    /// What the host answers by itself, before the engine's door is asked.
    pub fn decide(self: *const GeminiHost, call: acp.Call) Decision {
        return self.options.cli.decide(self, call);
    }

    pub const bridge_refusal = "approve is the editor's permission bridge, not a tool to call";
    pub const denied_refusal = "the person always denies this tool in this project";
    pub const alone_refusal = "nobody is here to ask";

    /// `decide` for Gemini CLI.
    ///
    /// ⚠ The engine's own project tools (`project_…`, `call_project_tool`)
    /// pass here because the engine asks about them itself when the call
    /// arrives, with the arguments this CLI never shows
    /// (`mcp/package_tools.zig`).
    fn decideGemini(self: *const GeminiHost, call: acp.Call) Decision {
        const config = self.config orelse return .{ .refuse = "no session" };
        if (claude.ClaudeHost.isBridge(call.name)) return .{ .refuse = bridge_refusal };
        if (isOn(config.disallowed_tools, call.name)) return .{ .refuse = denied_refusal };
        if (isProjectTool(call.name)) return .allow;
        if (call.unreadable) return .{ .refuse = self.options.cli.words.unreadable_call };
        if (isOn(config.allowed_tools, call.name) and !self.writesStarter(call)) return .allow;
        if (!config.approvals and config.permission_mode != .bypass) return .{ .refuse = alone_refusal };
        return .ask;
    }

    pub fn isOn(list: []const []const u8, name: []const u8) bool {
        for (list) |entry| if (std.mem.eql(u8, entry, name)) return true;
        return false;
    }

    fn isProjectTool(name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, tool_name_prefix)) return false;
        const bare = name[tool_name_prefix.len..];
        return std.mem.eql(u8, bare, "call_project_tool") or std.mem.startsWith(u8, bare, "project_");
    }

    /// Whether a call writes what an agent CLI or Git runs things from. A
    /// file outside the project is the CLI's to refuse.
    fn writesStarter(self: *const GeminiHost, call: acp.Call) bool {
        if (!std.mem.eql(u8, call.name, "Write") and !std.mem.eql(u8, call.name, "Edit")) return false;
        const input = std.json.parseFromSlice(struct { file_path: []const u8 }, self.allocator, call.input_json, .{ .ignore_unknown_fields = true }) catch return true;
        defer input.deinit();
        return project_file.placeOf(self.io, self.allocator, self.cwd(), input.value.file_path).starts;
    }

    /// Answers "no" and keeps why: for the call's card, and for the model of a
    /// CLI that ends its turn here (`sendOn`).
    fn refuse(self: *GeminiHost, request: Request, call_id: []const u8, why: []const u8) api.Error!void {
        log.info("{s}: a call was refused: {s}", .{ self.program(), why });
        if (self.findCall(call_id)) |shown| {
            const copy = try self.allocator.dupe(u8, why);
            self.allocator.free(shown.refusal);
            shown.refusal = copy;
        }
        if (self.options.cli.refused_words.len > 0 and request.call.len > 0) if (self.turn) |*turn| {
            try turn.refused.print(self.allocator, "- {s}: {s}\n", .{ request.call, why });
        };
        return self.respond(request, .refuse);
    }

    /// `writeAnswer` to a CLI that may be gone: its pipes say the rest.
    fn respond(self: *GeminiHost, request: Request, given: acp_cli.Answer) api.Error!void {
        self.writeAnswer(request, given) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => log.warn("{s} did not take an answer: {s}", .{ self.program(), @errorName(err) }),
        };
    }

    fn writeAnswer(self: *GeminiHost, request: Request, given: acp_cli.Answer) api.Error!void {
        const line = try self.options.cli.replyLine(self.allocator, request.id, request.choices, given);
        defer self.allocator.free(line);
        return self.writeStdin(line);
    }

    /// What the bridge threads brought back, each handed to the CLI. An answer
    /// for a request that is gone (the turn was stopped) is dropped: it was
    /// already answered "no".
    fn passAnswersOn(self: *GeminiHost) api.Error!void {
        const mailbox = self.mailbox orelse return;
        var answers = mailbox.take();
        defer answers.deinit(mailbox.allocator);
        defer for (answers.items) |given| given.deinit(mailbox.allocator);
        const turn = if (self.turn) |*running| running else return;
        for (answers.items) |given| {
            const index = for (turn.asks.items, 0..) |ask, at| {
                if (std.mem.eql(u8, ask.request_id, given.request_id)) break at;
            } else continue;
            const ask = turn.asks.orderedRemove(index);
            defer ask.deinit(self.allocator);
            turn.heard_ms = self.nowMs();
            if (given.allowed) {
                try self.respond(ask.request(), .allow);
            } else {
                try self.refuse(ask.request(), ask.call_id, if (given.message.len > 0) given.message else "refused");
            }
        }
    }

    // ─── Ending ─────────────────────────────────────────────────────────────

    /// Nothing that waits for a person goes on waiting, and nothing new does.
    fn refuseEverything(self: *GeminiHost) void {
        self.mutex.lockUncancelable(self.io);
        self.refusing = true;
        self.mutex.unlock(self.io);
        self.pending.cancelAll();
    }

    /// Cancels the turn, closes stdin, waits up to `stop_grace_ms` for the
    /// child to exit, asks it again by a signal, then kills it; queues the
    /// `exited` event.
    pub fn stop(self: *GeminiHost) void {
        self.askToStop(true);
        if (self.live) {
            var code: i32 = -1;
            if (self.waitForPipes(self.options.stop_grace_ms)) {
                code = self.reap();
            } else {
                log.warn("{s} did not exit within {d} ms of stdin closing; killing it with what it started", .{ self.program(), self.options.stop_grace_ms });
                self.askBySignal();
                code = self.killTree();
            }
            self.pushExited(code, "") catch |err| log.warn("the end of the {s} session was not queued: {s}", .{ self.program(), @errorName(err) });
        }
        self.endSession();
    }

    /// Asks the child to end: every question is refused, a running turn is
    /// cancelled, what it could leave behind is ended (`Cli.endHelpers`) and
    /// stdin closes. Never waits; `stop` and `stopBy` do.
    pub fn askToStop(self: *GeminiHost, turn_running: bool) void {
        // The host knows its own turn.
        _ = turn_running;
        self.refuseEverything();
        if (!self.live) return;
        if (self.turn != null and self.phase == .open) self.interrupt() catch |err| log.debug("{s} was not told to stop its turn: {s}", .{ self.program(), @errorName(err) });
        if (self.options.cli.endHelpers) |endHelpers| if (self.child) |*child| endHelpers(self.io, child);
        self.closeStdin();
        if (self.child == null) self.hangUp();
    }

    /// Asks a child that is about to be killed by a signal first, and waits
    /// for it a little. It ends its own commands then: they lead sessions of
    /// their own, which a kill of its tree does not reach (`ProcessTree.ask`).
    fn askBySignal(self: *GeminiHost) void {
        if (is_windows) return; // no such signal, and the job object holds them all
        self.tree.ask(if (self.child) |*child| child else return);
        _ = self.waitForPipes(self.options.signal_grace_ms);
    }

    /// **The editor is closing**: waits for the child `askToStop` asked,
    /// until `grace` is over; then it is killed. What is left in its tree is
    /// killed either way: nothing it started outlives the editor.
    pub fn stopBy(self: *GeminiHost, grace: process_tree.Grace) void {
        self.askToStop(true);
        if (self.live) {
            if (!self.waitForPipesUntil(grace.ask)) if (self.child) |*child| self.tree.ask(child);
            if (!self.waitForPipesUntil(grace.kill)) log.warn("{s} still ran when the editor closed; killing it with what it started", .{self.program()});
            const code = self.killTree();
            self.pushExited(code, "") catch |err| log.warn("the end of the {s} session was not queued: {s}", .{ self.program(), @errorName(err) });
        }
        self.endSession();
    }

    /// What `stop` and `stopBy` leave once the child is gone.
    fn endSession(self: *GeminiHost) void {
        self.phase = .closed;
        self.forgetTurn();
        if (self.mailbox) |mailbox| {
            // What waited was cancelled above, so this is the time one
            // loopback answer takes.
            if (!mailbox.settle(self.options.question_grace_ms)) log.warn("a permission question outlived its {s} session", .{self.program()});
            mailbox.release();
            self.mailbox = null;
        }
    }

    fn pushExited(self: *GeminiHost, code: i32, reason: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(copy);
        try self.push(.{ .exited = .{ .code = code, .reason = copy } });
    }

    /// Closes the child's stdin once what is queued is written; never waits.
    fn closeStdin(self: *GeminiHost) void {
        if (self.stdin_writer) |writer| writer.close();
        const child = &(self.child orelse return);
        if (child.stdin) |stdin| {
            stdin.close(self.io);
            child.stdin = null;
        }
    }

    /// The child is gone or killed: the stdin writer's thread ends (`StdinWriter.finish`).
    fn finishWriter(self: *GeminiHost) void {
        if (self.stdin_writer) |writer| writer.finish();
        self.stdin_writer = null;
    }

    /// Waits at most `limit_ms` for both pipes to reach their end; true when
    /// they have.
    fn waitForPipes(self: *GeminiHost, limit_ms: i64) bool {
        return self.waitForPipesUntil((std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } }).toDeadline(self.io));
    }

    /// `waitForPipes`, until a moment several hosts may share.
    fn waitForPipesUntil(self: *GeminiHost, deadline: std.Io.Timeout) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!(self.stdout_eof and self.stderr_eof)) {
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch break;
        }
        return self.stdout_eof and self.stderr_eof;
    }

    /// **Kills the child's whole tree and never holds the frame.**
    /// `std.process.Child.kill` ended only npm's cmd.exe, and node, still
    /// holding the pipes, kept the frame in `joinReaders` until it ended by
    /// itself. The pipes closed within `process_tree.kill_drain_ms`, the
    /// child is reaped; still open, it is left to a thread of its own
    /// (`leaveChild`).
    fn killTree(self: *GeminiHost) i32 {
        if (self.child) |*child| self.tree.kill(child, true);
        if (self.waitForPipes(process_tree.kill_drain_ms)) return self.reap();
        self.leaveChild();
        return -1;
    }

    /// **Gives up on a killed child whose pipes stay open** (something it
    /// started left the tree and holds them): a thread of its own
    /// (`process_tree.Orphan`) joins the readers when the pipes close, then
    /// reaps it; their late lines are dropped (`reader_generation`).
    fn leaveChild(self: *GeminiHost) void {
        self.refuseEverything();
        const child = self.child orelse return;
        self.mutex.lockUncancelable(self.io);
        self.reader_generation +%= 1;
        self.stdout_eof = true;
        self.stderr_eof = true;
        self.mutex.unlock(self.io);
        const orphan: process_tree.Orphan(GeminiHost) = .{
            .host = self,
            .label = self.program(),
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
        self.live = false;
        orphan.handOff();
    }

    /// A child no reader reads yet (a start that failed half way): its whole
    /// tree ends and it is reaped.
    fn killUnread(self: *GeminiHost, child: *std.process.Child) void {
        self.tree.kill(child, true);
        _ = child.wait(self.io) catch {};
        self.tree.release();
    }

    /// Both pipes are closed: join the readers, collect the process.
    fn reap(self: *GeminiHost) i32 {
        self.refuseEverything();
        self.joinReaders();
        self.closeStdin();
        self.finishWriter();
        var code: i32 = -1;
        if (self.child) |*child| {
            const term = child.wait(self.io) catch |err| blk: {
                log.warn("waiting for {s} failed: {s}", .{ self.program(), @errorName(err) });
                break :blk std.process.Child.Term{ .unknown = 0 };
            };
            code = switch (term) {
                .exited => |exit| @intCast(exit),
                else => -1,
            };
            log.info("{s} exited ({f})", .{ self.program(), term });
        }
        self.child = null;
        self.tree.release();
        self.live = false;
        return code;
    }

    fn joinReaders(self: *GeminiHost) void {
        if (self.stdout_thread) |thread| {
            thread.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |thread| {
            thread.join();
            self.stderr_thread = null;
        }
    }

    // ─── Small things ───────────────────────────────────────────────────────

    /// The CLI's name in the log.
    fn program(self: *const GeminiHost) []const u8 {
        return self.options.cli.label;
    }

    pub fn cwd(self: *const GeminiHost) []const u8 {
        return if (self.config) |config| config.cwd else "";
    }

    fn nowMs(self: *const GeminiHost) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn takeRpcId(self: *GeminiHost) i64 {
        defer self.next_rpc_id += 1;
        return self.next_rpc_id;
    }

    fn setSessionId(self: *GeminiHost, session_id: ?[]const u8) Allocator.Error!void {
        const copy = if (session_id) |id| try self.allocator.dupe(u8, id) else null;
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = copy;
    }

    fn writeStdin(self: *GeminiHost, bytes: []const u8) api.Error!void {
        if (self.options.wire) |wire| {
            if (!self.live) return error.NotRunning;
            return wire.writer.writeAll(bytes) catch error.WriteFailed;
        }
        if (self.child == null) return error.NotRunning;
        // Queued for a thread of its own: never waits on the pipe (`stdin_writer.zig`).
        const writer = self.stdin_writer orelse return error.NotRunning;
        if (writer.isClosing()) return error.NotRunning;
        writer.write(bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed => {
                log.warn("{s} no longer reads its stdin", .{self.program()});
                return error.WriteFailed;
            },
            // The writer said why.
            error.Full => return error.WriteFailed,
        };
    }

    // ─── Reader threads ─────────────────────────────────────────────────────

    const StreamKind = enum { stdout, stderr };

    /// A reader thread: queues each line of `file` until its end.
    /// `generation` is `reader_generation` when the child started: once the
    /// host has given it up (`leaveChild`), its lines and its end are dropped.
    fn readLines(self: *GeminiHost, file: std.Io.File, kind: StreamKind, generation: u32) void {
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
            // What the program was given to keep, it may print.
            secret_words.hide(line.written());
            const text = std.mem.trimEnd(u8, line.written(), "\r");
            if (kind == .stdout and self.isCurrent(generation)) if (self.options.capture) |capture| {
                capture.writeStreamingAll(self.io, text) catch {};
                capture.writeStreamingAll(self.io, "\n") catch {};
            };
            const copy = self.allocator.dupe(u8, text) catch break;
            self.pushFrom(generation, switch (kind) {
                .stdout => .{ .stdout_line = copy },
                .stderr => .{ .stderr_line = copy },
            }) catch {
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

    /// Whether the reader of the child `generation` still reads the host's
    /// child (`leaveChild` has not given it up).
    fn isCurrent(self: *GeminiHost, generation: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return generation == self.reader_generation;
    }

    /// `push` for a reader thread of the child `generation`: a line of a
    /// child the host gave up on is freed instead.
    fn pushFrom(self: *GeminiHost, generation: u32, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (generation != self.reader_generation) {
            self.freeIncoming(item);
            return;
        }
        try self.incoming.append(self.allocator, item);
        self.changed.broadcast(self.io);
    }

    fn push(self: *GeminiHost, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.incoming.append(self.allocator, item);
        self.changed.broadcast(self.io);
    }

    fn freeIncoming(self: *GeminiHost, item: Incoming) void {
        switch (item) {
            .stdout_line, .stderr_line => |line| self.allocator.free(line),
            .permission_request => |request| {
                self.allocator.free(request.id);
                self.allocator.free(request.tool_name);
                self.allocator.free(request.input_json);
            },
            .question => |question| {
                self.allocator.free(question.id);
                self.allocator.free(question.questions_json);
            },
            .exited => |exit| self.allocator.free(exit.reason),
        }
    }

    /// Ends the CLI's side of a `wire` session, as its pipes closing would.
    pub fn hangUp(self: *GeminiHost) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stdout_eof = true;
        self.stderr_eof = true;
    }

    /// Hands the host one line as if the CLI had printed it: the seam the
    /// tests put a capture through, with no process at all.
    pub fn pushLine(self: *GeminiHost, line: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(copy);
        try self.push(.{ .stdout_line = copy });
    }

    /// `pushLine` for a line on the CLI's stderr.
    pub fn pushErrorLine(self: *GeminiHost, line: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(copy);
        try self.push(.{ .stderr_line = copy });
    }
};

const is_windows = @import("builtin").os.tag == .windows;

/// The first line of `text`, short enough for a sentence.
fn clip(text: []const u8) []const u8 {
    const first = std.mem.trim(u8, std.mem.sliceTo(std.mem.trim(u8, text, " \t\r\n"), '\n'), " \t\r");
    if (first.len <= 300) return first;
    var end: usize = 300;
    while (end > 0 and first[end] & 0xC0 == 0x80) end -= 1;
    return first[0..end];
}

// ─── Gemini CLI's own way ───────────────────────────────────────────────────

/// What Gemini CLI does its own way (`acp_cli.Cli`).
pub const gemini_cli: Cli = .{
    .provider = .gemini,
    .label = "gemini",
    .checked_with = acp.verified_version,
    .vtable = GeminiHost.vtableOf(capabilities),
    .words = acp_cli.Words.of("Gemini CLI", "Gemini", acp.verified_version, .{
        .sign_in = sign_in_text,
        .untrusted = untrusted_text,
        .open_timeout = open_timeout_text,
        .empty_answer = empty_answer_text,
        .read_only_refused = "Gemini CLI would not switch to its read-only mode, so nothing was asked of it.",
        .mode_refused = "Gemini CLI would not leave its read-only mode, so nothing was asked of it.",
    }),
    .usage_fields = turn_usage.gemini_fields,
    .guide_in_prompt = true,
    .read_only = .cli_mode,
    // It has no account and may not open a browser: it then reads our first
    // line as the code it asked for, and waits for ever.
    .sign_in_lines = &.{ "Please visit the following URL to authorize", "Enter the authorization code" },
    .prepare = prepareGemini,
    .sessionLine = geminiSessionLine,
    .readSession = readGeminiSession,
    .readCall = readGeminiCall,
    .resultText = acp.contentText,
    .decide = GeminiHost.decideGemini,
    .replyLine = geminiReplyLine,
    .fatalLine = geminiFatalLine,
};

/// The rules file, the command line and the environment, unless the machine's
/// administrator has rules of their own. The environment gets
/// - `GEMINI_CLI_NO_RELAUNCH`: the CLI otherwise starts itself a second time,
///   and ending the first would leave the second behind;
/// - `NO_BROWSER`: signed out, it would open a Google page in the person's
///   browser at session start; now it prints the address instead, which
///   `handleLine` reads as "not signed in".
fn prepareGemini(host: *GeminiHost, arena: Allocator, config: api.SpawnConfig) api.Error!acp_cli.Start {
    if (policy.systemPolicies(host.io, host.options.system_policies orelse policy.systemFolder())) return .{ .refused = system_policy_text };
    const policy_path = host.writePolicy(arena, config) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("{s} not written: {s}", .{ policy.file, @errorName(err) });
            return error.SpawnFailed;
        },
    };
    var environ = try host.childEnviron(arena, config.set_up);
    try environ.put("GEMINI_CLI_NO_RELAUNCH", "true");
    try environ.put("NO_BROWSER", "true");
    const argv = try GeminiHost.buildArgv(arena, config, policy_path, try launch.sessionArguments(arena, config.set_up, host.options.extra_args));
    return .{ .run = .{ .argv = argv, .environ = environ } };
}

fn geminiSessionLine(host: *GeminiHost, arena: Allocator, rpc_id: i64, resume_id: ?[]const u8) Allocator.Error![]const u8 {
    const mcp_url = if (host.config) |config| config.mcp_url else "";
    const id = resume_id orelse return try acp.newSessionLine(arena, rpc_id, host.cwd(), mcp_url);
    return try acp.loadSessionLine(arena, rpc_id, id, host.cwd(), mcp_url);
}

fn readGeminiSession(allocator: Allocator, result: ObjectMap) Allocator.Error!acp_cli.Offer {
    const models = acp.getObject(result, "models") orelse ObjectMap.empty;
    return .{ .models = try models_mod.fromGeminiModels(allocator, models), .current = acp.getString(models, "currentModelId") orelse "" };
}

fn readGeminiCall(host: *const GeminiHost, arena: Allocator, tool_call: ObjectMap) Allocator.Error!?acp.Call {
    return acp.readCall(arena, tool_call, host.cwd());
}

fn geminiReplyLine(allocator: Allocator, request_id: []const u8, choices: acp_cli.Choices, answer: acp_cli.Answer) Allocator.Error![]u8 {
    _ = choices;
    return acp.permissionReplyLine(allocator, request_id, answer == .allow);
}

fn geminiFatalLine(line: []const u8) ?[]const u8 {
    return if (policy.rejected(line)) policy_rejected_text else null;
}

test {
    _ = acp;
    _ = policy;
    _ = bridge;
    _ = project_file;
    _ = @import("gemini_tests.zig");
}
