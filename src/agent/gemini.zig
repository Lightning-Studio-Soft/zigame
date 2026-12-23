//! The Google Gemini CLI adapter of the agent-host contract (`api.AgentHost`).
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
const child_run = @import("../util/child_run.zig");
const blocking_io = @import("../util/blocking_io.zig");
const program_path = @import("../util/program_path.zig");
const api = @import("api.zig");
const StdinWriter = @import("stdin_writer.zig").StdinWriter;
const process_tree = @import("process_tree.zig");
const claude = @import("claude.zig");
const acp = @import("gemini_acp.zig");
const policy = @import("gemini_policy.zig");
const bridge = @import("gemini_bridge.zig");
const stream = @import("stream.zig");
const turn_usage = @import("turn_usage.zig");
const models_mod = @import("models.zig");

const Allocator = std.mem.Allocator;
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
/// How long `stop` then waits for a question still out at the engine's door.
/// One that outlasts it keeps its own mailbox and goes by itself.
pub const question_grace_ms: i64 = 2000;
/// `Event.result.text` of a turn `interrupt` ended (the same words as Codex).
pub const interrupted_text = "interrupted";
/// A CLI that has not opened a session after this long is not going to: it
/// waits for something only a terminal can give it.
pub const open_timeout_ms: i64 = 120_000;

/// What a CLI with no key and no licence says, in the editor's words. It names the
/// fix and keeps the stem `AgentSession.isAuthError` looks for. The key reaches the
/// CLI from the person's environment (`childEnviron`) or from its own `.env`.
// Outside: https://developers.google.com/gemini-code-assist/resources/faqs, checked 2026-12-22
// Outside: https://geminicli.com/docs/get-started/authentication, checked 2026-12-22
pub const sign_in_text = "Gemini CLI is not signed in. Google closed it to personal accounts in June 2026: it needs a paid Gemini API key, or your company's Gemini Code Assist licence. To sign in with one, run `gemini` once in a terminal, or put GEMINI_API_KEY=<your key> in the file .gemini/.env in your home folder. Then click Check again here.";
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
};

pub const Options = struct {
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
    question_grace_ms: i64 = question_grace_ms,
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
    /// The mode the CLI is in, and the request that changes it.
    mode: acp.Mode = .default,
    mode_change: ?ModeChange = null,
    /// The next prompt is the first of a fresh conversation, so it carries the
    /// standing instructions.
    needs_guide: bool = false,
    /// The conversation asked for could not be loaded, and a fresh one opens.
    started_over: bool = false,
    /// The models the last `session/new` answer offered (owned), until the
    /// editor takes them (`takeReportedModels`).
    reported_models: ?models_mod.ModelList = null,

    /// A turn the CLI has not been given yet (its session is still opening, or
    /// changing mode).
    queued: ?OwnedTurn = null,
    turn: ?Turn = null,
    thoughts: u32 = 0,
    /// Why the session is ending, for the `exited` event.
    end_reason: []const u8 = "",

    mailbox: ?*bridge.Mailbox = null,
    pending: PendingAnswers,
    next_request_id: u32 = 1,

    const ModeChange = struct { rpc_id: i64, mode: acp.Mode };

    const OwnedConfig = struct {
        cwd: []u8,
        mcp_url: []u8,
        resume_session_id: ?[]u8,
        system_prompt_file: ?[]u8,
        permission_mode: api.PermissionMode,
        approvals: bool,
        allowed_tools: []const []const u8,
        disallowed_tools: []const []const u8,

        fn make(allocator: Allocator, config: api.SpawnConfig) Allocator.Error!OwnedConfig {
            const folder = try allocator.dupe(u8, config.cwd);
            errdefer allocator.free(folder);
            const mcp_url = try allocator.dupe(u8, config.mcp_url);
            errdefer allocator.free(mcp_url);
            const resume_id = if (config.resume_session_id) |id| try allocator.dupe(u8, id) else null;
            errdefer if (resume_id) |id| allocator.free(id);
            const prompt_file = if (config.system_prompt_file) |path| try allocator.dupe(u8, path) else null;
            errdefer if (prompt_file) |path| allocator.free(path);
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
            };
        }

        fn deinit(self: OwnedConfig, allocator: Allocator) void {
            allocator.free(self.cwd);
            allocator.free(self.mcp_url);
            if (self.resume_session_id) |id| allocator.free(id);
            if (self.system_prompt_file) |path| allocator.free(path);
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

    /// The prompt the CLI is answering.
    const Turn = struct {
        rpc_id: i64,
        started_ms: i64,
        interrupted: bool = false,
        /// Assistant text since the last tool call or thought.
        text: std.ArrayList(u8) = .empty,
        /// The last finished block of text, for the result.
        last_text: []u8 = &.{},
        /// Whether the model did anything at all.
        answered: bool = false,
        /// The calls already shown, each with what a refusal said.
        calls: std.StringHashMapUnmanaged([]u8) = .empty,
        /// The permission requests the CLI waits on.
        asks: std.ArrayList(Ask) = .empty,

        fn deinit(self: *Turn, allocator: Allocator) void {
            self.text.deinit(allocator);
            allocator.free(self.last_text);
            var entries = self.calls.iterator();
            while (entries.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            self.calls.deinit(allocator);
            for (self.asks.items) |ask| ask.deinit(allocator);
            self.asks.deinit(allocator);
        }
    };

    const Ask = struct {
        request_id: []u8,
        call_id: []u8,

        fn deinit(self: Ask, allocator: Allocator) void {
            allocator.free(self.request_id);
            allocator.free(self.call_id);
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
        self.letGo();
    }

    /// Lets go of one of the host's `holds`; the last frees it (`process_tree.Orphan`).
    pub fn letGo(self: *GeminiHost) void {
        if (self.holds.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }

    /// Whether every child given up on has ended, waiting at most `limit_ms`
    /// (a test's, before `destroy`, so its allocator sees nothing left).
    pub fn awaitOrphans(self: *GeminiHost, limit_ms: i64) bool {
        return process_tree.awaitOrphans(self.io, &self.holds, limit_ms);
    }

    /// The contract interface over this host.
    pub fn host(self: *GeminiHost) api.AgentHost {
        return .{ .ctx = self, .vtable = &vtable };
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
        return std.fmt.allocPrint(allocator, "gemini-req-{d}", .{number});
    }

    // ─── Starting ───────────────────────────────────────────────────────────

    /// The child's argv, allocated from `arena`.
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

    /// The child's environment: the person's own, and
    /// - `GEMINI_CLI_NO_RELAUNCH`: the CLI otherwise starts itself a second
    ///   time, and ending the first would leave the second behind;
    /// - `NO_BROWSER`: signed out, it would open a Google page in the person's
    ///   browser at session start; now it prints the address instead, which
    ///   `handleLine` reads as "not signed in".
    fn childEnviron(self: *GeminiHost) Allocator.Error!std.process.Environ.Map {
        var environ = if (self.options.environ) |given|
            try given.clone(self.allocator)
        else
            program_path.readEnviron(self.allocator) catch return error.OutOfMemory;
        errdefer environ.deinit();
        try environ.put("GEMINI_CLI_NO_RELAUNCH", "true");
        try environ.put("NO_BROWSER", "true");
        if (is_windows) try environ.put(program_path.no_cwd_variable, "1");
        return environ;
    }

    /// Starts the CLI and its handshake. What cannot be started safely (a
    /// folder nobody trusted, an administrator's policies) is not an error but
    /// a session that ended at once, with the reason in its `exited` event.
    pub fn spawn(self: *GeminiHost, config: api.SpawnConfig) api.Error!void {
        if (config.provider != .gemini) return error.SpawnFailed;
        self.stop();
        self.dropStale();
        const owned = try OwnedConfig.make(self.allocator, config);
        if (self.config) |old| old.deinit(self.allocator);
        self.config = owned;
        try self.setSessionId(config.resume_session_id);
        self.end_reason = "";
        self.started_over = false;

        if (!config.project_settings) return self.neverStarted(untrusted_text);
        if (policy.systemPolicies(self.io, self.options.system_policies orelse policy.systemFolder())) return self.neverStarted(system_policy_text);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const policy_path = self.writePolicy(arena, config) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s} not written: {s}", .{ policy.file, @errorName(err) });
                return error.SpawnFailed;
            },
        };
        const argv = try buildArgv(arena, config, policy_path, self.options.extra_args);
        var environ = try self.childEnviron();
        defer environ.deinit();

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
        if (self.options.wire == null) try self.startChild(argv, &environ, config.cwd);
        self.mutex.lockUncancelable(self.io);
        self.refusing = false;
        self.mutex.unlock(self.io);
        self.live = true;
        self.mailbox = mailbox;
        self.mode = .default;
        self.mode_change = null;
        self.needs_guide = false;
        self.phase = .greeting;
        self.opened_at_ms = self.nowMs();
        log.info("gemini started (checked with {s})", .{acp.verified_version});
        // A child that is already gone says why on stderr, then ends.
        self.writeStdin(line) catch |err| log.warn("gemini did not take its first line: {s}", .{@errorName(err)});
    }

    fn startChild(self: *GeminiHost, argv: []const []const u8, environ: *const std.process.Environ.Map, folder: []const u8) api.Error!void {
        var child = child_run.start(self.io, .{
            .argv = argv,
            .environ_map = environ,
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

        self.tree = process_tree.ProcessTree.adopt(&child, "gemini");
        self.mutex.lockUncancelable(self.io);
        const generation = self.reader_generation;
        self.mutex.unlock(self.io);

        const writer = StdinWriter.start(self.allocator, child.stdin.?, "gemini") catch {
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
        log.warn("gemini not started: {s}", .{reason});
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
    /// second one.
    pub fn send(self: *GeminiHost, turn: api.Turn) api.Error!void {
        if (turn.plan) return error.PlanUnsupported;
        if (!self.live or self.end_reason.len > 0) return error.NotRunning;
        if (self.turn != null or self.queued != null) return error.WriteFailed;
        self.queued = try OwnedTurn.make(self.allocator, turn);
        return self.advance();
    }

    fn opInterrupt(ctx: *anyopaque) api.Error!void {
        return from(ctx).interrupt();
    }

    /// Ends the running turn and keeps the session. Every open permission
    /// request is answered "no" first, as the protocol asks; the CLI then
    /// answers the prompt with `cancelled`.
    pub fn interrupt(self: *GeminiHost) api.Error!void {
        if (self.queued) |queued| {
            queued.deinit(self.allocator);
            self.queued = null;
            // Never sent: the turn's end comes from here.
            self.turn = .{ .rpc_id = 0, .started_ms = self.nowMs(), .interrupted = true };
            return;
        }
        const turn = if (self.turn) |*running| running else return;
        if (turn.interrupted) return;
        turn.interrupted = true;
        self.pending.cancelAll();
        while (turn.asks.pop()) |ask| {
            defer ask.deinit(self.allocator);
            try self.writePermission(ask.request_id, false);
        }
        const line = try acp.cancelLine(self.allocator, self.session_id orelse return);
        defer self.allocator.free(line);
        return self.writeStdin(line);
    }

    fn opAnswerPermission(ctx: *anyopaque, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        return from(ctx).answerPermission(request_id, decision);
    }

    /// What the approval card said, handed to the bridge thread waiting in
    /// `takeAnswer`. Gemini takes a yes or a no and no edited input, so an
    /// allow that changed the input is a refusal: the edit would not happen.
    pub fn answerPermission(self: *GeminiHost, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        const originals = try self.pending.original(self.allocator, request_id);
        defer self.allocator.free(originals.tool_name);
        defer self.allocator.free(originals.input_json);
        const refusal: ?[]const u8 = switch (decision) {
            .allow => |allow| if (allow.updated_input_json) |changed|
                (if (std.mem.eql(u8, changed, originals.input_json)) null else "the person changed the call, which Gemini CLI cannot run; make the call they want instead")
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
        if (self.turn) |*turn| if (turn.rpc_id == 0) try self.endTurn(&events, .{ .ok = false, .text = interrupted_text });
        if (self.phase != .open and self.phase != .closed and self.end_reason.len == 0 and
            self.nowMs() - self.opened_at_ms > self.options.open_timeout_ms) self.giveUp(open_timeout_text);
        if (both_eof and self.live) {
            const code = self.reap();
            self.phase = .closed;
            try self.closeBlocks(&events);
            try events.exited(code, self.end_reason);
            self.forgetTurn();
        } else {
            self.advance() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The child is going: its pipes say the rest.
                else => log.warn("gemini did not take the next line: {s}", .{@errorName(err)}),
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

    /// Sends the queued turn when the session is open and in its mode,
    /// changing the mode first when it is not.
    fn advance(self: *GeminiHost) api.Error!void {
        if (self.phase != .open or self.turn != null or self.mode_change != null) return;
        const queued = if (self.queued) |*waiting| waiting else return;
        const session_id = self.session_id orelse return;
        const wanted: acp.Mode = if (queued.read_only) .plan else .default;
        if (self.mode != wanted) {
            const rpc_id = self.takeRpcId();
            const line = try acp.setModeLine(self.allocator, rpc_id, session_id, wanted);
            defer self.allocator.free(line);
            try self.writeStdin(line);
            self.mode_change = .{ .rpc_id = rpc_id, .mode = wanted };
            return;
        }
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
        self.turn = .{ .rpc_id = rpc_id, .started_ms = self.nowMs() };
        queued.deinit(self.allocator);
        self.queued = null;
    }

    /// Largest file of instructions that goes into a prompt.
    const max_guide_bytes = 256 * 1024;

    /// The words of one prompt. The first of a conversation starts with the
    /// editor's standing instructions (the CLI has no flag for them) and the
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
                .todo, .subagent => unreachable, // never made here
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
                if (policy.rejected(line)) self.giveUp(policy_rejected_text);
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

    /// What the CLI prints on stdout when it has no account and may not open a
    /// browser: it then reads our first line as the code it asked for, and
    /// waits for ever.
    const sign_in_lines = [_][]const u8{ "Please visit the following URL to authorize", "Enter the authorization code" };

    fn handleLine(self: *GeminiHost, line: []const u8, events: *Events) api.Error!void {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const message = acp.parse(arena, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => {
                if (self.phase == .greeting) for (sign_in_lines) |words| {
                    if (std.mem.indexOf(u8, line, words) != null) self.giveUp(sign_in_text);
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
        if (self.mode_change) |change| if (id == change.rpc_id) {
            self.mode = change.mode;
            self.mode_change = null;
            return;
        };
        if (self.turn) |turn| if (id == turn.rpc_id) return self.onPromptDone(result, events);
        if (id != self.open_rpc_id) return;
        switch (self.phase) {
            .greeting => {
                if (acp.getCount(result, "protocolVersion") != acp.protocol_version) return self.giveUp("This Gemini CLI speaks another version of its protocol than the editor. The editor was checked with Gemini CLI " ++ acp.verified_version ++ ".");
                if (acp.getObject(result, "agentInfo")) |info| log.info("gemini {s}", .{acp.getString(info, "version") orelse "of an unknown version"});
                return self.openSession(if (self.config) |config| config.resume_session_id else null);
            },
            .loading => return self.sessionOpen(result, events),
            .opening => {
                const session_id = acp.getString(result, "sessionId") orelse return self.giveUp("Gemini CLI opened a session and did not say which.");
                try self.setSessionId(session_id);
                self.needs_guide = true;
                return self.sessionOpen(result, events);
            },
            .open, .closed => {},
        }
    }

    fn openSession(self: *GeminiHost, resume_id: ?[]const u8) api.Error!void {
        const config = self.config orelse return;
        const rpc_id = self.takeRpcId();
        const line = if (resume_id) |id|
            try acp.loadSessionLine(self.allocator, rpc_id, id, config.cwd, config.mcp_url)
        else
            try acp.newSessionLine(self.allocator, rpc_id, config.cwd, config.mcp_url);
        defer self.allocator.free(line);
        self.phase = if (resume_id != null) .loading else .opening;
        self.open_rpc_id = rpc_id;
        self.writeStdin(line) catch |err| log.warn("gemini did not take the session line: {s}", .{@errorName(err)});
    }

    fn sessionOpen(self: *GeminiHost, result: ObjectMap, events: *Events) api.Error!void {
        self.phase = .open;
        const models = acp.getObject(result, "models") orelse ObjectMap.empty;
        log.info("gemini session {s}", .{self.session_id orelse ""});
        // What the CLI offers, for the picker (`takeReportedModels`).
        var offered = try models_mod.fromGeminiModels(self.allocator, models);
        if (offered.models.len > 0) {
            if (self.reported_models) |*old| old.deinit();
            self.reported_models = offered;
        } else offered.deinit();
        try events.add(.{
            .init = .{
                .session_id = self.session_id orelse "",
                .model = acp.getString(models, "currentModelId") orelse "",
                // Given to the CLI; it does not say whether it connected.
                .mcp_connected = true,
                .tool_count = 0,
                .started_over = self.started_over,
            },
        });
    }

    fn onFailure(self: *GeminiHost, arena: Allocator, id: i64, failure: acp.RpcError, events: *Events) api.Error!void {
        const signed_out = isSignInFailure(failure);
        if (self.mode_change) |change| if (id == change.rpc_id) {
            self.mode_change = null;
            const queued = self.queued orelse return;
            // A read-only turn that cannot be made read-only does not run, and
            // neither does one that would run in the wrong mode.
            const text = if (queued.read_only)
                "Gemini CLI would not switch to its read-only mode, so nothing was asked of it."
            else
                "Gemini CLI would not leave its read-only mode, so nothing was asked of it.";
            queued.deinit(self.allocator);
            self.queued = null;
            return self.endTurn(events, .{ .ok = false, .text = text });
        };
        if (self.turn) |turn| if (id == turn.rpc_id) {
            if (turn.interrupted) return self.endTurn(events, .{ .ok = false, .text = interrupted_text });
            if (signed_out) return self.endTurn(events, .{ .ok = false, .text = sign_in_text });
            const words = acp.apiErrorText(arena, failure.message);
            const text = if (failure.code == 429)
                try std.fmt.allocPrint(arena, "Google refused the request, its limit is reached: {s}", .{clip(words)})
            else
                try std.fmt.allocPrint(arena, "Gemini CLI could not answer: {s}", .{clip(words)});
            return self.endTurn(events, .{ .ok = false, .text = text });
        };
        if (id != self.open_rpc_id) return;
        switch (self.phase) {
            .loading => {
                // Signed in another way, deleted, or from another machine: a
                // fresh conversation says itself whether signing in is missing.
                log.warn("gemini session {s} could not be loaded: {s}", .{ self.session_id orelse "", clip(failure.message) });
                self.started_over = true;
                return self.openSession(null);
            },
            .greeting, .opening => {
                if (signed_out) return self.giveUp(sign_in_text);
                const words = try std.fmt.allocPrint(arena, "Gemini CLI could not open a session: {s}", .{clip(failure.message)});
                try events.add(.{ .stderr_line = words });
                return self.giveUp("Gemini CLI could not open a session; the log says why.");
            },
            .open, .closed => {},
        }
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
        log.warn("gemini session ended: {s}", .{reason});
        self.end_reason = reason;
        self.refuseEverything();
        self.closeStdin();
        // It may be waiting on a terminal that is not there, so it is not
        // asked twice; `reap` collects it.
        if (self.child) |*child| return endChild(child);
        self.hangUp();
    }

    fn onPromptDone(self: *GeminiHost, result: ObjectMap, events: *Events) api.Error!void {
        const turn = &self.turn.?;
        const tokens = acp.getObject(result, "usage") orelse ObjectMap.empty;
        const counted = turn_usage.readUsage(tokens, turn_usage.gemini_fields);
        const reason = acp.getString(result, "stopReason") orelse "";
        if (turn.interrupted or std.mem.eql(u8, reason, "cancelled")) return self.endTurn(events, .{ .ok = false, .text = interrupted_text, .usage = counted });
        if (std.mem.eql(u8, reason, "end_turn")) {
            if (!turn.answered) return self.endTurn(events, .{ .ok = false, .text = empty_answer_text, .usage = counted });
            return self.endTurn(events, .{ .ok = true, .usage = counted });
        }
        if (std.mem.eql(u8, reason, "max_turn_requests")) return self.endTurn(events, .{ .ok = false, .text = "Gemini CLI stopped at its own limit of steps in one turn.", .usage = counted, .turn_limit = true });
        if (std.mem.eql(u8, reason, "max_tokens")) return self.endTurn(events, .{ .ok = false, .text = "Gemini's answer reached its length limit and was cut off.", .usage = counted });
        return self.endTurn(events, .{ .ok = false, .text = "Gemini stopped before it finished.", .usage = counted });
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
        try events.add(.{ .result = .{
            .ok = ending.ok,
            .text = if (ending.text.len > 0) ending.text else if (self.turn) |turn| turn.last_text else "",
            .num_turns = 1,
            .cost_usd = 0,
            .duration_ms = if (elapsed > 0) @intCast(elapsed) else 0,
            .session_id = self.session_id orelse "",
            .usage = ending.usage,
            .turn_limit = ending.turn_limit,
        } });
        self.forgetTurn();
    }

    fn forgetTurn(self: *GeminiHost) void {
        if (self.turn) |*turn| turn.deinit(self.allocator);
        self.turn = null;
        if (self.live) return;
        if (self.queued) |queued| queued.deinit(self.allocator);
        self.queued = null;
    }

    /// The assistant text streamed so far becomes one whole message.
    fn closeBlocks(self: *GeminiHost, events: *Events) Allocator.Error!void {
        const turn = if (self.turn) |*running| running else return;
        if (turn.text.items.len == 0) return;
        try events.add(.{ .assistant_text = turn.text.items });
        const whole = try self.allocator.dupe(u8, turn.text.items);
        self.allocator.free(turn.last_text);
        turn.last_text = whole;
        turn.text.clearRetainingCapacity();
    }

    fn onUpdate(self: *GeminiHost, arena: Allocator, update: ObjectMap, events: *Events) api.Error!void {
        const kind = acp.getString(update, "sessionUpdate") orelse return;
        // With no turn running this is the old conversation, which a resumed
        // session is sent again before it opens.
        const turn = if (self.turn) |*running| running else return;
        if (std.mem.eql(u8, kind, "agent_message_chunk")) {
            const text = chunkText(update);
            // The CLI's note that the mode changed, said as if by the model.
            if (text.len == 0 or std.mem.startsWith(u8, text, "[MODE_UPDATE] ")) return;
            // A stream that broke starts its answer over.
            if (acp.getObject(update, "_meta")) |meta| if (acp.getFlag(meta, "reset")) try self.closeBlocks(events);
            turn.answered = true;
            try turn.text.appendSlice(self.allocator, text);
            return events.add(.{ .text_delta = text });
        }
        if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
            const text = chunkText(update);
            if (text.len == 0) return;
            if (acp.readRetry(arena, text)) |retry| {
                return events.add(.{ .retry = .{ .attempt = retry.attempt, .max_retries = retry.max, .error_kind = clip(retry.reason) } });
            }
            if (acp.getObject(update, "_meta")) |meta| if (acp.getFlag(meta, "retry")) {
                return events.add(.{ .retry = .{ .attempt = 1, .max_retries = 1, .error_kind = "the answer broke off" } });
            };
            try self.closeBlocks(events);
            self.thoughts +%= 1;
            const id = try std.fmt.allocPrint(arena, "thought-{d}", .{self.thoughts});
            return events.add(.{ .thinking = .{ .id = id, .text = text } });
        }
        if (std.mem.eql(u8, kind, "tool_call")) {
            turn.answered = true;
            const call = (try acp.readCall(arena, update, self.cwd())) orelse return;
            return self.showCall(call, events);
        }
        if (std.mem.eql(u8, kind, "tool_call_update")) {
            const status = acp.getString(update, "status") orelse return;
            const failed = std.mem.eql(u8, status, "failed");
            if (!failed and !std.mem.eql(u8, status, "completed")) return;
            const call = (try acp.readCall(arena, update, self.cwd())) orelse return;
            try self.showCall(call, events);
            const refusal = turn.calls.get(call.id) orelse "";
            const said = try acp.contentText(arena, update);
            return events.add(.{
                .tool_result = .{
                    .tool_use_id = call.id,
                    // "Tool … was canceled by the user" says less than the reason.
                    .content = if (failed and refusal.len > 0) refusal else said,
                    .is_error = failed,
                },
            });
        }
    }

    fn chunkText(update: ObjectMap) []const u8 {
        const content = acp.getObject(update, "content") orelse return "";
        return acp.getString(content, "text") orelse "";
    }

    /// A tool's card, the first time anything names the call.
    fn showCall(self: *GeminiHost, call: acp.Call, events: *Events) Allocator.Error!void {
        const turn = if (self.turn) |*running| running else return;
        if (turn.calls.contains(call.id)) return;
        try self.closeBlocks(events);
        const id = try self.allocator.dupe(u8, call.id);
        errdefer self.allocator.free(id);
        try turn.calls.putNoClobber(self.allocator, id, &.{});
        try events.add(.{ .tool_use = .{ .id = call.id, .name = call.name, .input_json = call.input_json } });
    }

    // ─── Permissions ────────────────────────────────────────────────────────

    fn onRequest(self: *GeminiHost, arena: Allocator, request_id: []const u8, method: []const u8, params: ObjectMap, events: *Events) api.Error!void {
        if (!std.mem.eql(u8, method, "session/request_permission")) {
            const line = try acp.notSupportedLine(self.allocator, request_id);
            defer self.allocator.free(line);
            return self.writeStdin(line) catch |err| log.warn("gemini did not take an answer: {s}", .{@errorName(err)});
        }
        const turn = if (self.turn) |*running| running else return self.refuse(request_id, "", "no turn is running");
        if (turn.interrupted or !self.isOurs(params)) return self.refuse(request_id, "", interrupted_text);
        const tool_call = acp.getObject(params, "toolCall") orelse return self.refuse(request_id, "", "the request named no tool");
        const call = (try acp.readCall(arena, tool_call, self.cwd())) orelse return self.refuse(request_id, "", "the request named no tool");
        turn.answered = true;
        try self.showCall(call, events);
        switch (self.decide(call)) {
            .allow => return self.writePermission(request_id, true) catch |err| log.warn("gemini did not take an allow: {s}", .{@errorName(err)}),
            .refuse => |why| return self.refuse(request_id, call.id, why),
            .ask => {},
        }
        const mailbox = self.mailbox orelse return self.refuse(request_id, call.id, "nobody is here to ask");
        const config = self.config orelse return self.refuse(request_id, call.id, "nobody is here to ask");
        try turn.asks.ensureUnusedCapacity(self.allocator, 1);
        const id_copy = try self.allocator.dupe(u8, request_id);
        errdefer self.allocator.free(id_copy);
        turn.asks.appendAssumeCapacity(.{ .request_id = id_copy, .call_id = try self.allocator.dupe(u8, call.id) });
        mailbox.ask(config.mcp_url, request_id, call) catch |err| {
            log.warn("a permission question could not be asked: {s}", .{@errorName(err)});
            turn.asks.pop().?.deinit(self.allocator);
            return self.refuse(request_id, call.id, "the editor could not ask about it");
        };
    }

    pub const Decision = union(enum) {
        allow,
        ask,
        refuse: []const u8,
    };

    /// What the host answers by itself, before the engine's door is asked.
    ///
    /// ⚠ The engine's own project tools (`project_…`, `call_project_tool`)
    /// pass here because the engine asks about them itself when the call
    /// arrives, with the arguments this protocol never shows
    /// (`mcp/package_tools.zig`).
    pub fn decide(self: *const GeminiHost, call: acp.Call) Decision {
        const config = self.config orelse return .{ .refuse = "no session" };
        if (claude.ClaudeHost.isBridge(call.name)) return .{ .refuse = "approve is the editor's permission bridge, not a tool to call" };
        if (isOn(config.disallowed_tools, call.name)) return .{ .refuse = "the person always denies this tool in this project" };
        if (isProjectTool(call.name)) return .allow;
        if (call.unreadable) return .{ .refuse = "Gemini CLI did not say what this call would do, so nobody could be asked about it" };
        if (isOn(config.allowed_tools, call.name) and !touchesAgentFiles(call)) return .allow;
        if (!config.approvals and config.permission_mode != .bypass) return .{ .refuse = "nobody is here to ask" };
        return .ask;
    }

    fn isOn(list: []const []const u8, name: []const u8) bool {
        for (list) |entry| if (std.mem.eql(u8, entry, name)) return true;
        return false;
    }

    fn isProjectTool(name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, tool_name_prefix)) return false;
        const bare = name[tool_name_prefix.len..];
        return std.mem.eql(u8, bare, "call_project_tool") or std.mem.startsWith(u8, bare, "project_");
    }

    /// A file an agent CLI or Git runs things from: writing one is asked
    /// about although writing in the project is not (Claude Code does the
    /// same for its own folder).
    fn touchesAgentFiles(call: acp.Call) bool {
        if (!std.mem.eql(u8, call.name, "Write") and !std.mem.eql(u8, call.name, "Edit")) return false;
        for ([_][]const u8{ ".gemini", ".claude", ".codex", ".git", ".mcp.json" }) |name| {
            var from_index: usize = 0;
            while (std.ascii.findIgnoreCasePos(call.input_json, from_index, name)) |at| {
                from_index = at + name.len;
                const before = if (at == 0) '/' else call.input_json[at - 1];
                const after = if (from_index >= call.input_json.len) '"' else call.input_json[from_index];
                if ((before == '/' or before == '\\') and (after == '/' or after == '\\' or after == '"')) return true;
            }
        }
        return false;
    }

    /// Answers "no" and keeps why, for the call's card.
    fn refuse(self: *GeminiHost, request_id: []const u8, call_id: []const u8, why: []const u8) api.Error!void {
        log.info("gemini: a call was refused: {s}", .{why});
        try self.noteRefusal(call_id, why);
        self.writePermission(request_id, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => log.warn("gemini did not take a refusal: {s}", .{@errorName(err)}),
        };
    }

    fn noteRefusal(self: *GeminiHost, call_id: []const u8, why: []const u8) Allocator.Error!void {
        const turn = if (self.turn) |*running| running else return;
        const entry = turn.calls.getPtr(call_id) orelse return;
        const copy = try self.allocator.dupe(u8, why);
        self.allocator.free(entry.*);
        entry.* = copy;
    }

    fn writePermission(self: *GeminiHost, request_id: []const u8, allowed: bool) api.Error!void {
        const line = try acp.permissionReplyLine(self.allocator, request_id, allowed);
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
        defer for (answers.items) |answer| answer.deinit(mailbox.allocator);
        const turn = if (self.turn) |*running| running else return;
        for (answers.items) |answer| {
            const index = for (turn.asks.items, 0..) |ask, at| {
                if (std.mem.eql(u8, ask.request_id, answer.request_id)) break at;
            } else continue;
            const ask = turn.asks.orderedRemove(index);
            defer ask.deinit(self.allocator);
            if (!answer.allowed) {
                try self.refuse(ask.request_id, ask.call_id, if (answer.message.len > 0) answer.message else "refused");
                continue;
            }
            self.writePermission(ask.request_id, true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => log.warn("gemini did not take an allow: {s}", .{@errorName(err)}),
            };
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
    /// child to exit, then kills it; queues the `exited` event.
    pub fn stop(self: *GeminiHost) void {
        self.askToStop(true);
        if (self.live) {
            var code: i32 = -1;
            if (self.waitForPipes(self.options.stop_grace_ms)) {
                code = self.reap();
            } else {
                log.warn("gemini did not exit within {d} ms of stdin closing; killing it with what it started", .{self.options.stop_grace_ms});
                code = self.killTree();
            }
            self.pushExited(code, "") catch |err| log.warn("the end of the gemini session was not queued: {s}", .{@errorName(err)});
        }
        self.endSession();
    }

    /// Asks the child to end: every question is refused, a running turn is
    /// cancelled and stdin closes. Never waits; `stop` and `stopBy` do.
    pub fn askToStop(self: *GeminiHost, turn_running: bool) void {
        // The host knows its own turn.
        _ = turn_running;
        self.refuseEverything();
        if (!self.live) return;
        if (self.turn != null and self.phase == .open) self.interrupt() catch |err| log.debug("gemini was not told to stop its turn: {s}", .{@errorName(err)});
        self.closeStdin();
        if (self.child == null) self.hangUp();
    }

    /// **The editor is closing**: waits for the child `askToStop` asked,
    /// until `grace` is over; then it is killed. What is left in its tree is
    /// killed either way: nothing it started outlives the editor.
    pub fn stopBy(self: *GeminiHost, grace: process_tree.Grace) void {
        self.askToStop(true);
        if (self.live) {
            if (!self.waitForPipesUntil(grace.ask)) if (self.child) |*child| self.tree.ask(child);
            if (!self.waitForPipesUntil(grace.kill)) log.warn("gemini still ran when the editor closed; killing it with what it started", .{});
            const code = self.killTree();
            self.pushExited(code, "") catch |err| log.warn("the end of the gemini session was not queued: {s}", .{@errorName(err)});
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
            if (!mailbox.settle(self.options.question_grace_ms)) log.warn("a permission question outlived its gemini session", .{});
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
            .label = "gemini",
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
                log.warn("waiting for gemini failed: {s}", .{@errorName(err)});
                break :blk std.process.Child.Term{ .unknown = 0 };
            };
            code = switch (term) {
                .exited => |exit| @intCast(exit),
                else => -1,
            };
            log.info("gemini exited ({f})", .{term});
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

    fn cwd(self: *const GeminiHost) []const u8 {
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
                log.warn("gemini no longer reads its stdin", .{});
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

/// Ends a child that will not end by itself, without collecting it: `reap`
/// does once its pipes have closed.
fn endChild(child: *std.process.Child) void {
    const id = child.id orelse return;
    switch (@import("builtin").os.tag) {
        .windows => _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1)),
        else => std.posix.kill(id, .KILL) catch |err| log.debug("gemini was already gone: {s}", .{@errorName(err)}),
    }
}

/// The first line of `text`, short enough for a sentence.
fn clip(text: []const u8) []const u8 {
    const first = std.mem.trim(u8, std.mem.sliceTo(std.mem.trim(u8, text, " \t\r\n"), '\n'), " \t\r");
    if (first.len <= 300) return first;
    var end: usize = 300;
    while (end > 0 and first[end] & 0xC0 == 0x80) end -= 1;
    return first[0..end];
}

test {
    _ = acp;
    _ = policy;
    _ = bridge;
    _ = @import("gemini_tests.zig");
}
