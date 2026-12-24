//! The Claude Code adapter of the agent-host contract (`api.AgentHost`,
//! docs/ARCHITECTURE.md "Agent host", the verified shapes).
//! `ClaudeHost.spawn` starts `claude -p --input-format
//! stream-json --output-format stream-json …` as a child process with piped
//! stdio; two reader threads turn its stdout lines and stderr lines into a
//! mutex-guarded queue; `poll` (frame loop) parses the queued stdout lines with
//! `stream.parseLine` into `api.Event`s owned by the caller's allocator; `send`
//! queues a user turn as one JSON line for the stdin writer's thread (it never
//! waits for the CLI to read: `stdin_writer.zig`); `interrupt` writes the in-band
//! `control_request`; `stop` closes stdin, waits up to five seconds, then kills
//! the CLI with everything it started and never waits on the frame for it
//! (`process_tree.zig`: npm's `claude.cmd` is cmd.exe running node, and a
//! kill of cmd.exe alone left node holding the pipes, and the editor waiting).
//!
//! Approvals do not travel over stdio: the CLI calls the engine's MCP
//! `approve` tool (`--permission-prompt-tool mcp__zigame__approve`) from its
//! own HTTP connection, on the MCP listener thread. That thread calls
//! `requestPermission` / `requestQuestion` (which queue a `permission_request`
//! / `question` event for the chat pane and register the id) and then blocks
//! in `takeAnswer` until the frame loop answers with `answerPermission` /
//! `answerQuestion`. `PendingAnswers` is that hand-off.
const std = @import("std");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const builtin = @import("builtin");
const api = @import("api.zig");
const stream = @import("stream.zig");
const StdinWriter = @import("stdin_writer.zig").StdinWriter;
const process_tree = @import("process_tree.zig");
const models_mod = @import("models.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.agent);

/// The MCP tool name the CLI routes permission prompts to.
pub const permission_prompt_tool = "mcp__zigame__approve";
/// The MCP server name the CLI sees (`mcp__zigame__*`).
pub const mcp_server_name = "zigame";
/// How long `stop` waits for the child to exit after closing stdin before it kills it.
pub const stop_grace_ms: i64 = 5000;
/// How long between two `mcp_status` requests while the CLI connects, and how
/// many are sent before its server counts as not connected (5 s in all).
const mcp_ask_every_ms: i64 = 250;
const mcp_ask_limit: u32 = 20;

pub const Options = struct {
    /// Every raw stdout line is appended here, newline-terminated (the probe's
    /// fixture capture). The host does not close it.
    capture: ?std.Io.File = null,
    /// Extra arguments appended to the CLI's argv (dev runs: `--max-turns 2`).
    extra_args: []const []const u8 = &.{},
    /// **The auto-compact window** the editor asks for, in tokens:
    /// `auto_compact_variable` in the child's environment at every spawn —
    /// unless the person already chose one (`compactWindowFor`). Null is
    /// Auto: the CLI's own window, nothing passed.
    auto_compact_tokens: ?u32 = null,
    /// The environment the child inherits, in place of this process's (a
    /// test's stand-in for the person's). Borrowed; null reads the process's.
    environ: ?*const std.process.Environ.Map = null,
    /// The person's own Claude Code settings file, read for a window of
    /// theirs (`auto_compact_setting`). Null finds it from the environment
    /// (`userSettingsPath`) — and reads nothing in a test build, which never
    /// opens the person's files.
    user_settings_path: ?[]const u8 = null,
    /// **Lanes**: when set, the CLI starts with the `lane`
    /// subagent type, the editor's three hooks and the subagents' own text
    /// (`laneArgs`), and the hooks' token in its environment only.
    lanes: ?Lanes = null,
};

/// What the editor gives the CLI for lanes (`Options.lanes`).
pub const Lanes = struct {
    /// Where the hooks post, the event's name appended:
    /// `http://127.0.0.1:<port>/hooks/` (`mcp/server.zig` → `hooks_path`).
    hooks_url: []const u8,
    /// The hooks' secret (`lanes/hooks.zig`): in the child's environment as
    /// `hooks_token_variable`, never on its command line or in a file.
    token: []const u8,
};

/// The child's environment variable holding the hooks' token; the settings
/// name it in `allowedEnvVars`, so Claude Code puts it in the header itself.
pub const hooks_token_variable = "ZIGAME_HOOKS_TOKEN";
/// The header the hooks carry it in (`mcp/server.zig` → `hook_token_header`).
pub const hooks_token_header = "X-Zigame-Hooks-Token";

/// **What `PreToolUse` posts for** (`lanes/hooks.zig`): zigame's tools (a
/// lane subagent's get its lane), the main agent's `Agent` call (a lane's
/// task), and Claude Code's own tools that ask (`hooks.own_tools`: a lane
/// subagent's inside its copy is its lane's, which a plan turn lets through).
pub const pre_tool_use_matcher = "mcp__" ++ mcp_server_name ++ "__.*|Agent|Edit|Write|MultiEdit|NotebookEdit|Bash|PowerShell|WebFetch|WebSearch";

/// **The `lane` subagent type** (`--agents`): what the main agent reads when
/// choosing it, and what the subagent is told. `isolation: worktree` makes
/// Claude Code call `WorktreeCreate`, which zigame answers with the lane's
/// folder; the tools are the main agent's, less those below.
pub const lane_agent_type = "lane";
pub const lane_agent_description = "Works on one task in its own copy of the project (a lane: a git worktree on its own branch, with its own engine), which the person watches live beside the main copy. Use one lane per take when trying several versions of one thing, or one per part when building separate parts side by side; give each a short task-like description. Its zigame calls reach its own copy by themselves. When it finishes, its copy is saved as a checkpoint on its branch; the main copy is unchanged until the work is merged.";
pub const lane_agent_prompt = "You work in a lane: your own copy of the project (a git worktree on its own branch, under .claude/worktrees/), which the person watches live beside the main copy. Your working folder is your copy: read and write files only there, never in the main project folder above .claude/ or in another lane. Every zigame tool you call acts on your copy, because zigame fills in its `lane` argument for you: leave it out. Do only the task you were given, and start no agents or lanes of your own. Check your work the way the project's guide says (check, a screenshot of your copy). When you finish, zigame saves your copy as a checkpoint named after your task, so end with a short report: what you made, what you decided, what is left.";
/// A lane makes no subagents and no lanes of its own (the CLI's subagent
/// tool has been `Agent`, and `Task` before it).
pub const lane_disallowed_tools = [_][]const u8{ "Agent", "Task", "mcp__zigame__lane_new", "mcp__zigame__lane_stop" };
/// **When to use lanes**, appended to the editor's standing instructions
/// (`.zigame/agent-system.md`) while Claude Code's subagents are lanes. It
/// rides every turn: `lane_guide_budget_bytes` holds it short.
pub const lane_guide =
    \\
    \\## Lanes: work side by side
    \\
    \\- For several takes on one thing, or parts that can be built apart, start one `lane`
    \\  subagent each (Agent, `subagent_type: "lane"`, in the background): its own copy of the
    \\  project. The person picks the take to keep.
    \\- Full pass, look approved: layout, scenery and props, sound and music, menus and screens
    \\  go to lanes at once (the recipe says when not to). Say what runs where; `merge_lane`
    \\  each when done.
    \\- Give each a short description (its name in the chat) and a prompt that stands alone.
    \\- `@<name>` in the person's message means that lane.
    \\- A small change is yours, on the main copy.
    \\
;
pub const lane_guide_budget_bytes = 640;

/// How long each hook may take, in seconds: making a lane waits on git and a
/// worker's start, and a checkpoint on its save.
const worktree_hook_timeout_s = 120;
const tool_hook_timeout_s = 30;
const stop_hook_timeout_s = 120;

/// The variable Claude Code reads its auto-compact window from: a plain
/// integer of tokens, 100k to 1M, capped by the model's own window (claude
/// 2.1.301: "CLAUDE_CODE_AUTO_COMPACT_WINDOW is set and takes precedence").
pub const auto_compact_variable = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";

/// The key in a Claude Code settings file that names a window too — top
/// level, or per model under `modelSettings`, where `/autocompact` saves it.
/// The variable would override it, so a person's file that names it keeps
/// their choice.
pub const auto_compact_setting = "autoCompactWindow";

/// Largest settings file read for `auto_compact_setting`.
const max_user_settings_bytes = 1024 * 1024;

const is_windows = builtin.os.tag == .windows;

/// The window to put in the child's environment: `asked`, unless the person
/// already chose one — `auto_compact_variable` in their environment, or
/// `auto_compact_setting` anywhere in their own settings file
/// (`user_settings`, its text) — which the editor's must never override.
pub fn compactWindowFor(asked: ?u32, inherited: *const std.process.Environ.Map, user_settings: ?[]const u8) ?u32 {
    const tokens = asked orelse return null;
    if (inherited.contains(auto_compact_variable)) return null;
    if (user_settings) |text| {
        if (std.mem.indexOf(u8, text, "\"" ++ auto_compact_setting ++ "\"") != null) return null;
    }
    return tokens;
}

/// The child's environment: everything in `inherited`, Windows' switch that
/// keeps a cmd.exe shim from searching the working directory
/// (`program_path.no_cwd_variable`) and, when `window` is set,
/// `auto_compact_variable`. Caller deinits.
pub fn childEnviron(allocator: Allocator, inherited: *const std.process.Environ.Map, window: ?u32) Allocator.Error!std.process.Environ.Map {
    var environ = try inherited.clone(allocator);
    errdefer environ.deinit();
    if (is_windows) try environ.put(program_path.no_cwd_variable, "1");
    if (window) |tokens| {
        var text: [16]u8 = undefined;
        try environ.put(auto_compact_variable, std.fmt.bufPrint(&text, "{d}", .{tokens}) catch unreachable);
    }
    return environ;
}

/// The person's Claude Code settings file: `settings.json` in
/// `CLAUDE_CONFIG_DIR`, else in `.claude` under their home (`USERPROFILE`
/// on Windows, `HOME` elsewhere); null with neither. Caller frees.
pub fn userSettingsPath(allocator: Allocator, environ: *const std.process.Environ.Map) Allocator.Error!?[]u8 {
    if (environ.get("CLAUDE_CONFIG_DIR")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    }
    const home = environ.get(if (is_windows) "USERPROFILE" else "HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(allocator, &.{ home, ".claude", "settings.json" });
}

/// This process's environment as a map — the PEB on Windows, libc's
/// `environ` when linked — or null where library code cannot read it (POSIX
/// without libc), when a child must simply inherit it. Caller deinits.
pub fn processEnvironMap(allocator: Allocator) Allocator.Error!?std.process.Environ.Map {
    const block: std.process.Environ = if (is_windows) .{ .block = .global } else if (builtin.link_libc) blk: {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        break :blk .{ .block = .{ .slice = slice } };
    } else return null;
    return block.createMap(allocator) catch return error.OutOfMemory;
}

pub const TakeError = error{
    /// No answer arrived within the timeout.
    Timeout,
    /// The host stopped (or the session ended) while waiting.
    Canceled,
    UnknownRequest,
    OutOfMemory,
};

/// Request id → answer JSON, with a blocking `take` for the MCP thread. Ids
/// are registered with `open` before the chat pane can see them, so an answer
/// for an id nobody opened is `error.UnknownRequest`.
pub const PendingAnswers = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    answered: std.Io.Condition = .init,
    entries: std.ArrayList(Entry) = .empty,
    /// Threads inside `take` right now. `deinit` waits for this to reach zero:
    /// a woken waiter still reads `entries` and frees its own entry, so freeing
    /// the list under it was a use-after-free and a double free on every
    /// shutdown with an approval card open.
    waiters: usize = 0,

    const Entry = struct {
        id: []u8,
        /// Which tool asked. Empty for an `AskUserQuestion`, which is not a
        /// permission at all.
        tool_name: []u8,
        /// The tool input as the CLI sent it; `allow` without an edit echoes it.
        input_json: []u8,
        /// The CLI's suggested permission rules. Kept for the record and for the
        /// card to show; never echoed back: an "Always allow" is the engine's
        /// to remember, not the CLI's.
        suggestions_json: []u8,
        answer: ?[]u8 = null,
        canceled: bool = false,
    };

    pub fn init(allocator: Allocator, io: std.Io) PendingAnswers {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *PendingAnswers) void {
        self.cancelAll();
        // Every waiter wakes to `canceled`, removes its entry and leaves; wait
        // for the last one before the list (and this mutex) go away.
        self.mutex.lockUncancelable(self.io);
        while (self.waiters > 0) self.answered.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        for (self.entries.items) |entry| self.freeEntry(entry);
        self.entries.deinit(self.allocator);
    }

    fn freeEntry(self: *PendingAnswers, entry: Entry) void {
        self.allocator.free(entry.id);
        self.allocator.free(entry.tool_name);
        self.allocator.free(entry.input_json);
        self.allocator.free(entry.suggestions_json);
        if (entry.answer) |stored| self.allocator.free(stored);
    }

    /// Registers an outstanding request (copies its strings).
    pub fn open(self: *PendingAnswers, id: []const u8, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8) Allocator.Error!void {
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const tool_copy = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tool_copy);
        const input_copy = try self.allocator.dupe(u8, input_json);
        errdefer self.allocator.free(input_copy);
        const suggestions_copy = try self.allocator.dupe(u8, suggestions_json);
        errdefer self.allocator.free(suggestions_copy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.entries.append(self.allocator, .{
            .id = id_copy,
            .tool_name = tool_copy,
            .input_json = input_copy,
            .suggestions_json = suggestions_copy,
        });
    }

    /// Stores the answer for `id` (copied) and wakes the thread waiting in `take`.
    pub fn answer(self: *PendingAnswers, id: []const u8, answer_json: []const u8) error{ UnknownRequest, OutOfMemory }!void {
        const copy = try self.allocator.dupe(u8, answer_json);
        errdefer self.allocator.free(copy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.find(id) orelse return error.UnknownRequest;
        if (entry.answer) |old| self.allocator.free(old);
        entry.answer = copy;
        self.answered.broadcast(self.io);
    }

    /// The tool name and the original input of an outstanding request, as owned
    /// copies (`answerPermission` builds the CLI's reply from them).
    pub fn original(self: *PendingAnswers, allocator: Allocator, id: []const u8) error{ UnknownRequest, OutOfMemory }!struct { tool_name: []u8, input_json: []u8 } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.find(id) orelse return error.UnknownRequest;
        const tool_name = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tool_name);
        const input_json = try allocator.dupe(u8, entry.input_json);
        return .{ .tool_name = tool_name, .input_json = input_json };
    }

    /// Blocks until `id` is answered (or `timeout` passes / the request is
    /// canceled), removes the entry and returns the answer JSON allocated with
    /// `allocator`.
    pub fn take(self: *PendingAnswers, allocator: Allocator, id: []const u8, timeout: std.Io.Timeout) TakeError![]u8 {
        const deadline = timeout.toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.waiters += 1;
        defer {
            self.waiters -= 1;
            // `deinit` may be waiting for the last one out.
            self.answered.broadcast(self.io);
        }
        while (true) {
            const index = self.findIndex(id) orelse return error.UnknownRequest;
            const entry = self.entries.items[index];
            if (entry.answer) |answer_json| {
                const copy = try allocator.dupe(u8, answer_json);
                _ = self.entries.orderedRemove(index);
                self.freeEntry(entry);
                return copy;
            }
            if (entry.canceled) {
                _ = self.entries.orderedRemove(index);
                self.freeEntry(entry);
                return error.Canceled;
            }
            self.answered.waitTimeout(self.io, &self.mutex, deadline) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// **Withdraw a request whose wait ended** (`take`'s `Timeout`): an answer
    /// that arrived meanwhile is handed back (allocated with `allocator`);
    /// otherwise null. Either way the request is gone, so an answer after it
    /// is `error.UnknownRequest` — never kept where nobody reads it.
    pub fn withdraw(self: *PendingAnswers, allocator: Allocator, id: []const u8) Allocator.Error!?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.findIndex(id) orelse return null;
        const entry = self.entries.items[index];
        const answer_copy = if (entry.answer) |answer_json| try allocator.dupe(u8, answer_json) else null;
        _ = self.entries.orderedRemove(index);
        self.freeEntry(entry);
        return answer_copy;
    }

    /// Fails every outstanding `take` with `error.Canceled` (session ended).
    pub fn cancelAll(self: *PendingAnswers) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |*entry| entry.canceled = true;
        self.answered.broadcast(self.io);
    }

    /// Outstanding requests (tests and diagnostics).
    pub fn count(self: *PendingAnswers) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.entries.items.len;
    }

    fn find(self: *PendingAnswers, id: []const u8) ?*Entry {
        const index = self.findIndex(id) orelse return null;
        return &self.entries.items[index];
    }

    fn findIndex(self: *PendingAnswers, id: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.id, id)) return index;
        }
        return null;
    }
};

/// What the reader threads and the MCP thread queue for the frame loop.
const Incoming = union(enum) {
    stdout_line: []u8,
    stderr_line: []u8,
    permission_request: struct { id: []u8, tool_name: []u8, input_json: []u8, suggestions_json: []u8 },
    question: struct { id: []u8, questions_json: []u8 },
    /// Queued by `stop` once the child is gone (a child that exits on its own
    /// is reaped in `poll`, which appends the event directly).
    exited: i32,
};

/// **How long Claude Code lets one call to zigame's MCP server run**, in
/// milliseconds: longer than an approval card waits for the person
/// (`AgentSession.answer_timeout_seconds`, ten minutes) and than a long
/// `blender_run` or `run_tests`. The CLI's default is 60 s — run 3 of the
/// dogfood game lost four tool calls to it while their cards still waited
/// (docs/GAME_QUALITY.md).
pub const tool_timeout_ms: u32 = 15 * 60 * 1000;

pub const ClaudeHost = struct {
    allocator: Allocator,
    options: Options,
    /// Own blocking `Io` (the reader threads and the frame loop share it; on
    /// Windows process spawn allocates, hence the real allocator).
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Broadcast when a reader thread hits end of stream.
    changed: std.Io.Condition = .init,
    incoming: std.ArrayList(Incoming) = .empty,
    child: ?std.process.Child = null,
    /// The child's stdin, written by a thread of its own: a message past the
    /// pipe's buffer never holds the frame (`stdin_writer.zig`).
    stdin_writer: ?*StdinWriter = null,
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    /// The child's whole process tree, for the kill (`process_tree.zig`).
    tree: process_tree.ProcessTree = .{},
    /// Bumped when a killed child is given up on (`giveUp`): its readers'
    /// late lines and ends are dropped (under `mutex`).
    reader_generation: u32 = 0,
    /// The host's hold on itself (until `destroy`) and one for each child
    /// given up on whose thread (`process_tree.Orphan`) still runs: their
    /// readers use the host's mutex and `Io`. The last frees it (`letGo`).
    holds: std.atomic.Value(u32) = .init(1),
    /// Set once the child has been reaped (`poll` after both pipes closed, or `stop`).
    exit_code: ?i32 = null,
    session_id: ?[]u8 = null,
    next_request_id: u32 = 1,
    next_control_id: u32 = 1,
    pending: PendingAnswers,
    /// The permission mode the CLI was spawned in, which a read-only turn
    /// returns it to.
    spawned_mode: api.PermissionMode = .default,
    /// A read-only turn is running: its `result` switches the mode back.
    restore_mode_after_turn: bool = false,
    /// The `--model` this session was started with (owned), which the
    /// answer to `stream.startup_requests` resolves to a model's id.
    chosen_model: ?[]u8 = null,
    /// The model the CLI's `initialize` answer named (owned).
    startup_model: ?[]u8 = null,
    /// The models the last `initialize` answer offered (owned), until the
    /// editor takes them (`takeReportedModels`).
    reported_models: ?models_mod.ModelList = null,
    /// The `init` built from the startup answers was handed out this spawn.
    startup_init_sent: bool = false,
    /// When to ask `mcp_status` again (`askMcpAgain`), while the CLI is still
    /// connecting to the engine's server.
    mcp_ask_at_ms: ?i64 = null,
    /// How often it was asked again this spawn.
    mcp_asked_again: u32 = 0,

    /// Heap-allocates the host (threads keep its address).
    pub fn create(allocator: Allocator, options: Options) Allocator.Error!*ClaudeHost {
        const self = try allocator.create(ClaudeHost);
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
    pub fn destroy(self: *ClaudeHost) void {
        self.stop();
        self.pending.deinit();
        for (self.incoming.items) |item| self.freeIncoming(item);
        self.incoming.deinit(self.allocator);
        if (self.session_id) |session_id| self.allocator.free(session_id);
        self.forgetStartup();
        if (self.reported_models) |*list| list.deinit();
        self.letGo();
    }

    /// Lets go of one of the host's `holds`; the last frees it (`process_tree.Orphan`).
    pub fn letGo(self: *ClaudeHost) void {
        if (self.holds.fetchSub(1, .acq_rel) != 1) return;
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// Whether every child given up on has ended, waiting at most `limit_ms`
    /// (a test's, before `destroy`, so its allocator sees nothing left).
    pub fn awaitOrphans(self: *ClaudeHost, limit_ms: i64) bool {
        return process_tree.awaitOrphans(self.io, &self.holds, limit_ms);
    }

    /// The contract interface over this host.
    pub fn host(self: *ClaudeHost) api.AgentHost {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The session id from `system/init` (or the one passed to `spawn`), for
    /// the editor to persist and `--resume` later. Valid until the next `spawn`.
    pub fn sessionId(self: *const ClaudeHost) ?[]const u8 {
        return self.session_id;
    }

    /// **The models the CLI's `initialize` answer offered**, once: the caller
    /// owns (and deinits) the list. Null when none arrived since the last take.
    pub fn takeReportedModels(self: *ClaudeHost) ?models_mod.ModelList {
        const list = self.reported_models orelse return null;
        self.reported_models = null;
        return list;
    }

    // ─── Approval bridge (called from the MCP thread) ───────────────────────

    /// Queues a `permission_request` event for the chat pane and registers the
    /// request; returns its id (allocated with `allocator`). Follow with `takeAnswer`.
    ///
    /// What the person ALWAYS allows never gets here: the editor's session
    /// answers it from the per-user store before any card (`editor/agent_session.zig`), whichever CLI asked — this host keeps no
    /// set of its own, so a Remove in Settings is honoured on the next call.
    pub fn requestPermission(self: *ClaudeHost, allocator: Allocator, tool_name: []const u8, input_json: []const u8, suggestions_json: []const u8) Allocator.Error![]u8 {
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, tool_name, input_json, suggestions_json);
        // The model calling the bridge itself (`mcp__zigame__approve`) would put
        // up a card that looks like a real permission request — and an "Always
        // allow" on it would grant the tool it names. Denied without a card,
        // the rule `CodexHost` already had.
        if (isBridge(tool_name)) {
            self.pending.answer(id, bridge_reply) catch {};
            return id;
        }
        const item: Incoming = .{ .permission_request = .{
            .id = try self.allocator.dupe(u8, id),
            .tool_name = try self.allocator.dupe(u8, tool_name),
            .input_json = try self.allocator.dupe(u8, input_json),
            .suggestions_json = try self.allocator.dupe(u8, suggestions_json),
        } };
        try self.push(item);
        return id;
    }

    /// What a permission request for the bridge itself is answered with.
    pub const bridge_reply = "{\"behavior\":\"deny\",\"message\":\"approve is the editor's permission bridge, not a tool to call\"}";

    /// Whether `tool_name` is the `approve` bridge (`mcp__zigame__approve`).
    pub fn isBridge(tool_name: []const u8) bool {
        return std.mem.endsWith(u8, tool_name, "__approve") and
            std.mem.indexOf(u8, tool_name, mcp_server_name) != null;
    }

    /// Queues a `question` event (AskUserQuestion) and registers the request;
    /// returns its id (allocated with `allocator`). Follow with `takeAnswer`.
    pub fn requestQuestion(self: *ClaudeHost, allocator: Allocator, questions_json: []const u8) Allocator.Error![]u8 {
        const id = try self.newRequestId(allocator);
        errdefer allocator.free(id);
        try self.pending.open(id, "", questions_json, "[]");
        const item: Incoming = .{ .question = .{
            .id = try self.allocator.dupe(u8, id),
            .questions_json = try self.allocator.dupe(u8, questions_json),
        } };
        try self.push(item);
        return id;
    }

    /// Blocks until the frame loop answers `request_id`; returns the JSON the
    /// `approve` tool must return as its text content (`{"behavior":…}`),
    /// allocated with `allocator`.
    pub fn takeAnswer(self: *ClaudeHost, allocator: Allocator, request_id: []const u8, timeout: std.Io.Timeout) TakeError![]u8 {
        return self.pending.take(allocator, request_id, timeout);
    }

    fn newRequestId(self: *ClaudeHost, allocator: Allocator) Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        const number = self.next_request_id;
        self.next_request_id += 1;
        self.mutex.unlock(self.io);
        return std.fmt.allocPrint(allocator, "req-{d}", .{number});
    }

    // ─── The argv ───────────────────────────────────────────────────────────

    /// The child's argv for `config`, allocated from `arena` (free it as a whole).
    /// `session_id` is the generated v4 UUID used when `config.resume_session_id`
    /// is null. Exactly the shape.
    pub fn buildArgv(arena: Allocator, config: api.SpawnConfig, session_id: []const u8, extra_args: []const []const u8) Allocator.Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            config.executable,
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--include-partial-messages",
            "--replay-user-messages",
            "--verbose",
            "--mcp-config",
            try mcpConfigJson(arena, config.mcp_url),
            "--strict-mcp-config",
            "--permission-mode",
            permissionModeName(config.permission_mode),
        });
        // An untrusted folder: the person's own settings only. `-p` skips the
        // CLI's workspace-trust dialog, and without this a cloned project's
        // `.claude/settings.json` hooks ran at spawn (measured).
        if (!config.project_settings) try argv.appendSlice(arena, &.{ "--setting-sources", "user" });
        if (config.allowed_tools.len > 0) {
            const joined = try std.mem.join(arena, ",", config.allowed_tools);
            try argv.appendSlice(arena, &.{ "--allowedTools", joined });
        }
        // What the person always denies: Claude Code applies it in
        // every permission mode, `bypassPermissions` included.
        if (config.disallowed_tools.len > 0) {
            const joined = try std.mem.join(arena, ",", config.disallowed_tools);
            try argv.appendSlice(arena, &.{ "--disallowedTools", joined });
        }
        if (config.approvals_via_mcp) {
            try argv.appendSlice(arena, &.{ "--permission-prompt-tool", permission_prompt_tool });
        }
        if (config.system_prompt_file) |path| {
            try argv.appendSlice(arena, &.{ "--append-system-prompt-file", path });
        }
        if (config.resume_session_id) |id| {
            try argv.appendSlice(arena, &.{ "--resume", id });
        } else {
            try argv.appendSlice(arena, &.{ "--session-id", session_id });
        }
        if (config.model) |model| {
            try argv.appendSlice(arena, &.{ "--model", model });
        }
        if (config.effort) |level| {
            try argv.appendSlice(arena, &.{ "--effort", level });
        }
        try argv.appendSlice(arena, extra_args);
        return argv.toOwnedSlice(arena);
    }

    /// The argv `spawn` starts: `buildArgv` with the lanes' arguments
    /// (`laneArgs`) before the dev's own `extra_args`.
    pub fn spawnArgv(arena: Allocator, config: api.SpawnConfig, session_id: []const u8, options: Options) Allocator.Error![]const []const u8 {
        const lanes = options.lanes orelse return buildArgv(arena, config, session_id, options.extra_args);
        const lane_args = try laneArgs(arena, lanes.hooks_url);
        const extra = try std.mem.concat(arena, []const u8, &.{ lane_args, options.extra_args });
        return buildArgv(arena, config, session_id, extra);
    }

    /// **Lanes' arguments**: the
    /// subagents' own text in the stream, the hooks as `--settings` (a layer
    /// over the person's own, whose hooks still run) and the `lane` type as
    /// `--agents`, both inline JSON. The token is named, never written.
    pub fn laneArgs(arena: Allocator, hooks_url: []const u8) Allocator.Error![]const []const u8 {
        const args = try arena.alloc([]const u8, 5);
        args[0] = "--forward-subagent-text";
        args[1] = "--settings";
        args[2] = try laneSettingsJson(arena, hooks_url);
        args[3] = "--agents";
        args[4] = try laneAgentsJson(arena);
        return args;
    }

    /// `{"hooks":{"WorktreeCreate":[…],"PreToolUse":[{"matcher":pre_tool_use_matcher,…}],"SubagentStop":[…],
    /// "PostToolUseFailure":[{"matcher":"Agent",…}]}}`, each an HTTP hook to
    /// `<hooks_url><event>` with the token's header. `PreToolUse` sees the
    /// main agent's `Agent` call (a lane's task, its name) before
    /// `WorktreeCreate`, which names only the agent; `PostToolUseFailure`
    /// sees that call fail (`lanes/hooks.zig`).
    pub fn laneSettingsJson(arena: Allocator, hooks_url: []const u8) Allocator.Error![]u8 {
        const Hook = struct {
            type: []const u8 = "http",
            url: []const u8,
            timeout: u32,
            headers: std.json.ArrayHashMap([]const u8),
            allowedEnvVars: []const []const u8 = &.{hooks_token_variable},
        };
        const Group = struct { hooks: []const Hook };
        const Matched = struct { matcher: []const u8, hooks: []const Hook };
        var headers: std.json.ArrayHashMap([]const u8) = .{};
        try headers.map.put(arena, hooks_token_header, "$" ++ hooks_token_variable);
        const url = struct {
            fn of(a: Allocator, base: []const u8, event: []const u8) Allocator.Error![]const u8 {
                return std.fmt.allocPrint(a, "{s}{s}", .{ base, event });
            }
        };
        return std.json.Stringify.valueAlloc(arena, .{ .hooks = .{
            .WorktreeCreate = &[_]Group{.{ .hooks = &.{.{ .url = try url.of(arena, hooks_url, "WorktreeCreate"), .timeout = worktree_hook_timeout_s, .headers = headers }} }},
            .PreToolUse = &[_]Matched{.{ .matcher = pre_tool_use_matcher, .hooks = &.{.{ .url = try url.of(arena, hooks_url, "PreToolUse"), .timeout = tool_hook_timeout_s, .headers = headers }} }},
            .SubagentStop = &[_]Group{.{ .hooks = &.{.{ .url = try url.of(arena, hooks_url, "SubagentStop"), .timeout = stop_hook_timeout_s, .headers = headers }} }},
            .PostToolUseFailure = &[_]Matched{.{ .matcher = "Agent", .hooks = &.{.{ .url = try url.of(arena, hooks_url, "PostToolUseFailure"), .timeout = stop_hook_timeout_s, .headers = headers }} }},
        } }, .{});
    }

    /// `{"lane":{"description":…,"prompt":…,"isolation":"worktree","disallowedTools":[…]}}`.
    pub fn laneAgentsJson(arena: Allocator) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(arena, .{ .lane = .{
            .description = lane_agent_description,
            .prompt = lane_agent_prompt,
            .isolation = "worktree",
            .disallowedTools = &lane_disallowed_tools,
        } }, .{});
    }

    /// `{"mcpServers":{"zigame":{"type":"http","url":"<mcp_url>","timeout":<ms>,
    /// "headers":{"x-zigame-approvals":"card"}}}}`.
    /// The `timeout` is Claude Code's per-server tool-call limit
    /// (`tool_timeout_ms`): without it every call — the `approve` bridge
    /// waiting on a card included — fails after the CLI's default of 60 s.
    /// The header tells the server this agent's approvals are the editor's
    /// cards, so its tool list leaves out the `requiresUserInteraction` mark
    /// that Claude Code refuses under `--permission-prompt-tool`
    /// (`mcp/tools.zig` → `Context.approvals_by_card`).
    pub fn mcpConfigJson(allocator: Allocator, mcp_url: []const u8) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{
            .mcpServers = .{ .zigame = .{
                .type = "http",
                .url = mcp_url,
                .timeout = tool_timeout_ms,
                .headers = .{ .@"x-zigame-approvals" = "card" },
            } },
        }, .{});
    }

    /// The CLI's `--permission-mode` spelling.
    pub fn permissionModeName(mode: api.PermissionMode) []const u8 {
        return switch (mode) {
            .default => "default",
            .accept_edits => "acceptEdits",
            .plan => "plan",
            .dont_ask => "dontAsk",
            .bypass => "bypassPermissions",
        };
    }

    /// A random v4 UUID in the canonical lowercase form (`--session-id` must be a valid UUID).
    pub fn generateSessionId(io: std.Io, out: *[36]u8) void {
        var bytes: [16]u8 = undefined;
        io.random(&bytes);
        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(bytes, .lower);
        out.* = (hex[0..8] ++ "-" ++ hex[8..12] ++ "-" ++ hex[12..16] ++ "-" ++ hex[16..20] ++ "-" ++ hex[20..32]).*;
    }

    // ─── The stdin messages ─────────────────────────────────────────────────

    /// The JSON line for a user turn: text first, then one base64 image block
    /// per image attachment (other attachments and unreadable files are
    /// mentioned by path in the text). Newline-terminated.
    pub fn userMessageJson(self: *ClaudeHost, allocator: Allocator, turn: api.Turn) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        writeUserMessage(self, allocator, &json, turn) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn writeUserMessage(self: *ClaudeHost, allocator: Allocator, json: *std.json.Stringify, turn: api.Turn) !void {
        try json.beginObject();
        try json.objectField("type");
        try json.write("user");
        try json.objectField("message");
        try json.beginObject();
        try json.objectField("role");
        try json.write("user");
        try json.objectField("content");
        try json.beginArray();

        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try text.writer.writeAll(turn.text);
        var images: std.ArrayList(api.Attachment) = .empty;
        defer images.deinit(allocator);
        for (turn.attachments) |attachment| {
            if (std.mem.startsWith(u8, attachment.mime_type, "image/")) {
                try images.append(allocator, attachment);
            } else {
                try text.writer.print("\n\nAttached file: {s}", .{attachment.path});
            }
        }
        var encoded_images: std.ArrayList([]u8) = .empty;
        defer {
            for (encoded_images.items) |encoded| allocator.free(encoded);
            encoded_images.deinit(allocator);
        }
        var image_types: std.ArrayList([]const u8) = .empty;
        defer image_types.deinit(allocator);
        for (images.items) |attachment| {
            const encoded = self.readBase64(allocator, attachment.path) catch |err| {
                log.warn("attachment {s} not sent: {s}", .{ attachment.path, @errorName(err) });
                try text.writer.print("\n\n(attachment {s} could not be read)", .{attachment.path});
                continue;
            };
            try encoded_images.append(allocator, encoded);
            try image_types.append(allocator, attachment.mime_type);
        }

        try json.beginObject();
        try json.objectField("type");
        try json.write("text");
        try json.objectField("text");
        try json.write(text.written());
        try json.endObject();
        for (encoded_images.items, image_types.items) |data, mime_type| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("image");
            try json.objectField("source");
            try json.beginObject();
            try json.objectField("type");
            try json.write("base64");
            try json.objectField("media_type");
            try json.write(mime_type);
            try json.objectField("data");
            try json.write(data);
            try json.endObject();
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
        try json.endObject();
    }

    /// Largest attachment `send` embeds.
    pub const max_attachment_bytes = 32 * 1024 * 1024;

    fn readBase64(self: *ClaudeHost, allocator: Allocator, path: []const u8) ![]u8 {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(max_attachment_bytes));
        defer allocator.free(bytes);
        const encoder = std.base64.standard.Encoder;
        const encoded = try allocator.alloc(u8, encoder.calcSize(bytes.len));
        _ = encoder.encode(encoded, bytes);
        return encoded;
    }

    /// The in-band interrupt: `{"type":"control_request","request_id":"<n>","request":{"subtype":"interrupt"}}`.
    pub fn interruptJson(allocator: Allocator, request_id: u32) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"type\":\"control_request\",\"request_id\":\"{d}\",\"request\":{{\"subtype\":\"interrupt\"}}}}\n", .{request_id});
    }

    /// The `approve` tool's reply for a decision on `request_id`:
    /// `{"behavior":"allow","updatedInput":<input>[,"updatedPermissions":[<setMode>]]}`
    /// or `{"behavior":"deny","message":"…"}`.
    ///
    /// ⚠ **"Always allow" sends the CLI no rule**: until 2026-09-27 it
    /// appended an `addRules` entry with `destination: localSettings`, which
    /// Claude Code wrote into the PROJECT's `.claude/settings.local.json` — a
    /// file a clone could ship pre-filled, and one an untrusted folder's
    /// `--setting-sources user` never reads, so the answer was lost at the
    /// next start. The engine remembers it now (`project/permissions.zig`);
    /// the CLI is sent exactly what Allow once sends.
    pub fn permissionReplyJson(self: *ClaudeHost, allocator: Allocator, request_id: []const u8, decision: api.PermissionDecision) error{ UnknownRequest, OutOfMemory }![]u8 {
        switch (decision) {
            .deny => |deny| return std.json.Stringify.valueAlloc(allocator, .{ .behavior = "deny", .message = deny.message }, .{}),
            .allow => |allow| {
                const originals = try self.pending.original(allocator, request_id);
                defer allocator.free(originals.tool_name);
                defer allocator.free(originals.input_json);
                const input_json = allow.updated_input_json orelse originals.input_json;
                var out: std.Io.Writer.Allocating = .init(allocator);
                errdefer out.deinit();
                out.writer.print("{{\"behavior\":\"allow\",\"updatedInput\":{s}", .{input_json}) catch return error.OutOfMemory;
                // The one permission update the CLI is ever sent: the plan
                // card's Approve takes it out of plan mode. (`allow.persist`
                // is the editor's to remember; nothing here.)
                var mode_buffer: [96]u8 = undefined;
                const mode_update: ?[]const u8 = if (allow.leave_plan_mode)
                    setModeUpdateJson(&mode_buffer, self.spawned_mode) catch null
                else
                    null;
                if (mode_update) |text| {
                    out.writer.writeAll(",\"updatedPermissions\":[") catch return error.OutOfMemory;
                    out.writer.writeAll(text) catch return error.OutOfMemory;
                    out.writer.writeByte(']') catch return error.OutOfMemory;
                }
                out.writer.writeByte('}') catch return error.OutOfMemory;
                return out.toOwnedSlice();
            },
        }
    }

    /// `{"type":"setMode","mode":"<mode>","destination":"session"}` — the
    /// permission update that takes the session out of plan mode when the
    /// person approves the plan. The shape is the CLI's own `PermissionUpdate`
    /// schema (read from 2.1.283's binary); `ExitPlanMode`'s own call also
    /// restores the mode the session had before plan mode, so this is the
    /// belt to that brace.
    pub fn setModeUpdateJson(buffer: []u8, mode: api.PermissionMode) error{NoSpace}![]const u8 {
        return std.fmt.bufPrint(buffer, "{{\"type\":\"setMode\",\"mode\":\"{s}\",\"destination\":\"session\"}}", .{permissionModeName(mode)}) catch error.NoSpace;
    }

    // ─── The vtable ─────────────────────────────────────────────────────────

    const vtable = api.AgentHost.VTable{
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

    fn from(ctx: *anyopaque) *ClaudeHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn opSpawn(ctx: *anyopaque, config: api.SpawnConfig) api.Error!void {
        return from(ctx).spawn(config);
    }

    /// Starts the child. A running session is stopped first.
    pub fn spawn(self: *ClaudeHost, config: api.SpawnConfig) api.Error!void {
        if (config.provider != .claude) return error.SpawnFailed;
        if (self.child != null) self.stop();

        var uuid: [36]u8 = undefined;
        generateSessionId(self.io, &uuid);
        const session_id = try self.allocator.dupe(u8, config.resume_session_id orelse &uuid);
        errdefer self.allocator.free(session_id);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const argv = try spawnArgv(arena_state.allocator(), config, session_id, self.options);

        // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
        // working directory first unless told not to (util/program_path.zig);
        // and the window the editor asks for.
        var child_environ = try self.startEnviron();
        defer if (child_environ) |*map| map.deinit();
        var child = child_run.start(self.io, .{
            .argv = argv,
            .environ_map = if (child_environ) |*map| map else null,
            .cwd = .{ .path = config.cwd },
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
                log.warn("cannot start {s}: {s}", .{ config.executable, @errorName(err) });
                return error.NotInstalled;
            },
            else => {
                log.warn("spawn of {s} failed: {s}", .{ config.executable, @errorName(err) });
                return error.SpawnFailed;
            },
        };

        self.tree = process_tree.ProcessTree.adopt(&child, "claude");

        self.mutex.lockUncancelable(self.io);
        self.stdout_eof = false;
        self.stderr_eof = false;
        self.exit_code = null;
        const generation = self.reader_generation;
        self.mutex.unlock(self.io);

        const writer = StdinWriter.start(self.allocator, child.stdin.?, "claude") catch {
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
        self.spawned_mode = config.permission_mode;
        self.restore_mode_after_turn = false;
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = session_id;
        log.info("claude started (session {s})", .{session_id});
        self.forgetStartup();
        self.chosen_model = if (config.model) |model| try self.allocator.dupe(u8, model) else null;
        // Claude Code says nothing until it is spoken to; these two answers
        // are what tells the editor the session is up (`startupAnswer`).
        self.writeStdin(stream.startup_requests) catch |err| log.warn("could not ask claude for its startup answers: {s}", .{@errorName(err)});
    }

    /// Drops what the last spawn's startup answers left (`startupAnswer`).
    fn forgetStartup(self: *ClaudeHost) void {
        if (self.chosen_model) |model| self.allocator.free(model);
        if (self.startup_model) |model| self.allocator.free(model);
        self.chosen_model = null;
        self.startup_model = null;
        self.startup_init_sent = false;
        self.mcp_ask_at_ms = null;
        self.mcp_asked_again = 0;
    }

    /// Claude Code answers `mcp_status` before it has connected its servers,
    /// so a `.pending` answer is asked again every `mcp_ask_every_ms`, and
    /// counts as not connected after `mcp_ask_limit` of them.
    fn askMcpAgain(self: *ClaudeHost) void {
        const at = self.mcp_ask_at_ms orelse return;
        if (self.nowMs() < at) return;
        self.mcp_ask_at_ms = null;
        self.writeStdin(stream.mcp_status_request) catch |err| log.warn("could not ask claude for its MCP status: {s}", .{@errorName(err)});
    }

    fn nowMs(self: *ClaudeHost) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    /// **The answer to one of `stream.startup_requests`**, if `line` is one
    /// (true: the line is used up). `initialize`'s keeps the model; then
    /// `mcp_status`'s is the session's `init`, with the session id this host
    /// gave the CLI. Claude Code's own `system/init` comes only once a turn
    /// starts, and says the same again.
    fn startupAnswer(self: *ClaudeHost, allocator: Allocator, line: []const u8, events: *std.ArrayList(api.Event)) api.Error!bool {
        const answer = try stream.parseStartupAnswer(self.allocator, line, self.chosen_model) orelse return false;
        switch (answer) {
            .initialized => |initialized| {
                if (self.startup_model) |old| self.allocator.free(old);
                self.startup_model = initialized.model;
                // What the CLI offers, for the picker (`takeReportedModels`).
                if (initialized.models.models.len > 0 or initialized.models.default != null) {
                    if (self.reported_models) |*old| old.deinit();
                    self.reported_models = initialized.models;
                } else {
                    var empty = initialized.models;
                    empty.deinit();
                }
            },
            .mcp_status => |status| {
                if (self.startup_init_sent) return true;
                if (status == .pending and self.mcp_asked_again < mcp_ask_limit) {
                    self.mcp_asked_again += 1;
                    self.mcp_ask_at_ms = self.nowMs() + mcp_ask_every_ms;
                    return true;
                }
                self.startup_init_sent = true;
                const session_id = try allocator.dupe(u8, self.session_id orelse "");
                errdefer allocator.free(session_id);
                const model = try allocator.dupe(u8, self.startup_model orelse self.chosen_model orelse "");
                errdefer allocator.free(model);
                try events.append(allocator, .{ .init = .{
                    .session_id = session_id,
                    .model = model,
                    .mcp_connected = status == .connected,
                    .tool_count = 0,
                } });
            },
        }
        return true;
    }

    /// The environment the child starts with, or null to inherit this
    /// process's unchanged (POSIX with nothing to add, or no way to read it).
    fn startEnviron(self: *ClaudeHost) Allocator.Error!?std.process.Environ.Map {
        var owned: ?std.process.Environ.Map = null;
        defer if (owned) |*map| map.deinit();
        const inherited: *const std.process.Environ.Map = if (self.options.environ) |given| given else blk: {
            owned = try processEnvironMap(self.allocator) orelse {
                if (self.options.auto_compact_tokens != null) log.info("no environment to read here; the CLI keeps its own auto-compact window", .{});
                if (self.options.lanes != null) log.warn("no environment to read here; the lane hooks carry no token and are refused", .{});
                return null;
            };
            break :blk &owned.?;
        };
        const user_settings = self.readUserSettings(inherited);
        defer if (user_settings) |text| self.allocator.free(text);
        const window = compactWindowFor(self.options.auto_compact_tokens, inherited, user_settings);
        if (self.options.auto_compact_tokens != null and window == null) log.info("the person chose their own auto-compact window; the editor passes none", .{});
        if (!is_windows and window == null and self.options.environ == null and self.options.lanes == null) return null;
        var environ = try childEnviron(self.allocator, inherited, window);
        errdefer environ.deinit();
        // The hooks' token: here only, never on the command line (`laneArgs`).
        if (self.options.lanes) |lanes| try environ.put(hooks_token_variable, lanes.token);
        return environ;
    }

    /// The text of the person's Claude Code settings file, or null (none, an
    /// unreadable one, or a test build without `Options.user_settings_path`).
    fn readUserSettings(self: *ClaudeHost, inherited: *const std.process.Environ.Map) ?[]u8 {
        if (self.options.auto_compact_tokens == null) return null;
        const found = if (self.options.user_settings_path) |given|
            self.allocator.dupe(u8, given) catch return null
        else if (builtin.is_test)
            return null
        else
            (userSettingsPath(self.allocator, inherited) catch return null) orelse return null;
        defer self.allocator.free(found);
        return std.Io.Dir.cwd().readFileAlloc(self.io, found, self.allocator, .limited(max_user_settings_bytes)) catch null;
    }

    fn opSend(ctx: *anyopaque, turn: api.Turn) api.Error!void {
        const self = from(ctx);
        const line = try self.userMessageJson(self.allocator, turn);
        defer self.allocator.free(line);
        // A plan turn starts exactly like a read-only one; approving its plan
        // is what leaves plan mode (`PermissionDecision.allow.leave_plan_mode`).
        if (turn.read_only or turn.plan) {
            // **Plan mode for this turn, by the CLI's own permission system**:
            // Claude Code will not run a tool that writes while it is in plan
            // mode, whatever the allowlist says. Switched before the message,
            // on the same stdin, so the CLI has it before the turn starts; the
            // `result` that ends the turn switches it back (`convert`).
            try self.writeMode(.plan);
            self.restore_mode_after_turn = true;
        }
        return self.writeStdin(line);
    }

    /// `{"type":"control_request","request_id":"<n>","request":{"subtype":"set_permission_mode","mode":"plan"}}`
    /// — the Agent SDK's `setPermissionMode` as a line on stdin (the same
    /// in-band channel as the interrupt).
    pub fn permissionModeJson(allocator: Allocator, request_id: u32, mode: api.PermissionMode) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"type\":\"control_request\",\"request_id\":\"{d}\",\"request\":{{\"subtype\":\"set_permission_mode\",\"mode\":\"{s}\"}}}}\n", .{ request_id, permissionModeName(mode) });
    }

    fn writeMode(self: *ClaudeHost, mode: api.PermissionMode) api.Error!void {
        const request_id = self.next_control_id;
        self.next_control_id += 1;
        const line = try permissionModeJson(self.allocator, request_id, mode);
        defer self.allocator.free(line);
        return self.writeStdin(line);
    }

    fn opInterrupt(ctx: *anyopaque) api.Error!void {
        const self = from(ctx);
        const request_id = self.next_control_id;
        self.next_control_id += 1;
        const line = try interruptJson(self.allocator, request_id);
        defer self.allocator.free(line);
        return self.writeStdin(line);
    }

    /// Queues `bytes` for the child's stdin; never waits on the pipe
    /// (`stdin_writer.zig`).
    fn writeStdin(self: *ClaudeHost, bytes: []const u8) api.Error!void {
        if (self.child == null) return error.NotRunning;
        const writer = self.stdin_writer orelse return error.NotRunning;
        if (writer.isClosing()) return error.NotRunning;
        writer.write(bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed => {
                log.warn("claude no longer reads its stdin", .{});
                return error.WriteFailed;
            },
            // The writer said why.
            error.Full => return error.WriteFailed,
        };
    }

    fn opAnswerPermission(ctx: *anyopaque, request_id: []const u8, decision: api.PermissionDecision) api.Error!void {
        const self = from(ctx);
        const reply = self.permissionReplyJson(self.allocator, request_id, decision) catch |err| switch (err) {
            error.UnknownRequest => return error.UnknownRequest,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.allocator.free(reply);
        self.pending.answer(request_id, reply) catch |err| switch (err) {
            error.UnknownRequest => return error.UnknownRequest,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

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
            for (events.items) |event| stream.freeEvent(allocator, event);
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
        if (!both_eof) self.askMcpAgain();
        if (both_eof and self.child != null) {
            const code = self.reap();
            try events.append(allocator, .{ .exited = .{ .code = code } });
        }
        return events.toOwnedSlice(allocator);
    }

    /// One queued item → events with the caller's allocator; frees the item.
    fn convert(self: *ClaudeHost, allocator: Allocator, item: Incoming, events: *std.ArrayList(api.Event)) api.Error!void {
        defer self.freeIncoming(item);
        switch (item) {
            .stdout_line => |line| {
                if (try self.startupAnswer(allocator, line, events)) return;
                const before = events.items.len;
                stream.parseLine(allocator, line, events) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidJson => {
                        // Non-JSON stdout (a warning printed by the CLI) goes to the log drawer.
                        const copy = try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
                        errdefer allocator.free(copy);
                        try events.append(allocator, .{ .stderr_line = copy });
                        return;
                    },
                };
                for (events.items[before..]) |event| {
                    if (event == .init) {
                        // A turn started first: the CLI's own `init` says it all.
                        self.startup_init_sent = true;
                        self.mcp_ask_at_ms = null;
                        if (event.init.session_id.len > 0) try self.setSessionId(event.init.session_id);
                    }
                    // A read-only turn ended: the session goes back to the
                    // mode it was spawned in before anything else is sent.
                    if (event == .result and self.restore_mode_after_turn) {
                        self.restore_mode_after_turn = false;
                        self.writeMode(self.spawned_mode) catch |err| log.warn("could not leave plan mode after a read-only turn: {s}", .{@errorName(err)});
                    }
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
                const suggestions_json = try allocator.dupe(u8, request.suggestions_json);
                errdefer allocator.free(suggestions_json);
                try events.append(allocator, .{ .permission_request = .{ .id = id, .tool_name = tool_name, .input_json = input_json, .suggestions_json = suggestions_json } });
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

    fn setSessionId(self: *ClaudeHost, session_id: []const u8) Allocator.Error!void {
        if (self.session_id) |current| {
            if (std.mem.eql(u8, current, session_id)) return;
            self.allocator.free(current);
            self.session_id = null;
        }
        self.session_id = try self.allocator.dupe(u8, session_id);
    }

    fn opFreeEvents(ctx: *anyopaque, allocator: Allocator, events: []api.Event) void {
        _ = ctx;
        stream.freeEvents(allocator, events);
    }

    fn opIsRunning(ctx: *anyopaque) bool {
        const self = from(ctx);
        if (self.child == null) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !(self.stdout_eof and self.stderr_eof);
    }

    fn opStop(ctx: *anyopaque) void {
        from(ctx).stop();
    }

    /// Closes stdin, waits up to `stop_grace_ms` for the child to exit, then
    /// kills it with everything it started (`killTree`); queues the `exited`
    /// event.
    pub fn stop(self: *ClaudeHost) void {
        if (self.child == null) return;
        self.closeStdin();
        var code: i32 = -1;
        if (self.waitForPipes(stop_grace_ms)) {
            code = self.reap();
        } else {
            log.warn("claude did not exit within {d} ms of stdin closing; killing it with what it started", .{stop_grace_ms});
            code = self.killTree();
        }
        self.pending.cancelAll();
        self.push(.{ .exited = code }) catch {};
    }

    /// **The editor is closing**: a running turn is told to stop, as the
    /// Stop button tells it (the CLI goes on with its turn after its stdin
    /// closed), and stdin closes, so it ends by itself. Never waits;
    /// `stopBy` does.
    pub fn askToStop(self: *ClaudeHost, turn_running: bool) void {
        if (self.child == null) return;
        if (turn_running) opInterrupt(self) catch |err| log.debug("claude was not told to stop its turn: {s}", .{@errorName(err)});
        self.closeStdin();
        self.pending.cancelAll();
    }

    /// Waits for the child `askToStop` asked, until `grace` is over; then it
    /// is killed. What is left in its tree is killed either way: nothing it
    /// started outlives the editor.
    pub fn stopBy(self: *ClaudeHost, grace: process_tree.Grace) void {
        if (self.child == null) return;
        self.askToStop(false);
        if (!self.waitForPipesUntil(grace.ask)) if (self.child) |*child| self.tree.ask(child);
        if (!self.waitForPipesUntil(grace.kill)) log.warn("claude still ran when the editor closed; killing it with what it started", .{});
        const code = self.killTree();
        self.push(.{ .exited = code }) catch {};
    }

    /// Waits at most `limit_ms` for both pipes to reach their end; true when
    /// they have.
    fn waitForPipes(self: *ClaudeHost, limit_ms: i64) bool {
        return self.waitForPipesUntil((std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } }).toDeadline(self.io));
    }

    /// `waitForPipes`, until a moment several hosts may share.
    fn waitForPipesUntil(self: *ClaudeHost, deadline: std.Io.Timeout) bool {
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
    /// (`giveUp`).
    fn killTree(self: *ClaudeHost) i32 {
        if (self.child) |*child| self.tree.kill(child, true);
        if (self.waitForPipes(process_tree.kill_drain_ms)) return self.reap();
        self.giveUp();
        return -1;
    }

    /// **Gives up on a killed child whose pipes stay open** (something it
    /// started left the tree and holds them): a thread of its own
    /// (`process_tree.Orphan`) joins the readers when the pipes close, then
    /// reaps it; their late lines are dropped (`reader_generation`).
    fn giveUp(self: *ClaudeHost) void {
        const child = self.child orelse return;
        self.mutex.lockUncancelable(self.io);
        self.reader_generation +%= 1;
        self.stdout_eof = true;
        self.stderr_eof = true;
        self.mutex.unlock(self.io);
        const orphan: process_tree.Orphan(ClaudeHost) = .{
            .host = self,
            .label = "claude",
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
        self.exit_code = -1;
        orphan.handOff();
    }

    /// A child no reader reads yet (a start that failed half way): its whole
    /// tree ends and it is reaped.
    fn killUnread(self: *ClaudeHost, child: *std.process.Child) void {
        self.tree.kill(child, true);
        _ = child.wait(self.io) catch {};
        self.tree.release();
    }

    /// Closes the child's stdin once what is queued is written; never waits.
    fn closeStdin(self: *ClaudeHost) void {
        if (self.stdin_writer) |writer| writer.close();
        const child = &(self.child orelse return);
        if (child.stdin) |stdin| {
            stdin.close(self.io);
            child.stdin = null;
        }
    }

    /// The child is gone or killed: the stdin writer's thread ends (`StdinWriter.finish`).
    fn finishWriter(self: *ClaudeHost) void {
        if (self.stdin_writer) |writer| writer.finish();
        self.stdin_writer = null;
    }

    /// Both pipes are closed: join the readers, wait for the process, record the code.
    fn reap(self: *ClaudeHost) i32 {
        self.joinReaders();
        self.closeStdin();
        self.finishWriter();
        var code: i32 = -1;
        if (self.child) |*child| {
            const term = child.wait(self.io) catch |err| blk: {
                log.warn("waiting for claude failed: {s}", .{@errorName(err)});
                break :blk std.process.Child.Term{ .unknown = 0 };
            };
            code = switch (term) {
                .exited => |exit| @intCast(exit),
                else => -1,
            };
            log.info("claude exited ({f})", .{term});
        }
        self.child = null;
        self.tree.release();
        self.exit_code = code;
        self.pending.cancelAll();
        return code;
    }

    fn joinReaders(self: *ClaudeHost) void {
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

    /// A reader thread: queues each line of `file` until its end.
    /// `generation` is `reader_generation` when the child started: once the
    /// host has given it up (`giveUp`), its lines and its end are dropped.
    fn readLines(self: *ClaudeHost, file: std.Io.File, kind: StreamKind, generation: u32) void {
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
            const copy = self.allocator.dupe(u8, text) catch break;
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

    /// Whether the reader of the child `generation` still reads the host's
    /// child (`giveUp` has not given it up).
    fn isCurrent(self: *ClaudeHost, generation: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return generation == self.reader_generation;
    }

    /// `push` for a reader thread of the child `generation`: a line of a
    /// child the host gave up on is freed instead.
    fn pushFrom(self: *ClaudeHost, generation: u32, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (generation != self.reader_generation) {
            self.freeIncoming(item);
            return;
        }
        try self.incoming.append(self.allocator, item);
    }

    fn push(self: *ClaudeHost, item: Incoming) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.incoming.append(self.allocator, item);
    }

    fn freeIncoming(self: *ClaudeHost, item: Incoming) void {
        switch (item) {
            .stdout_line => |line| self.allocator.free(line),
            .stderr_line => |line| self.allocator.free(line),
            .permission_request => |request| {
                self.allocator.free(request.id);
                self.allocator.free(request.tool_name);
                self.allocator.free(request.input_json);
                self.allocator.free(request.suggestions_json);
            },
            .question => |question| {
                self.allocator.free(question.id);
                self.allocator.free(question.questions_json);
            },
            .exited => {},
        }
    }
};

test {
    _ = @import("claude_tests.zig");
}
