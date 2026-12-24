//! **A Codex session per lane**. Under Codex the
//! main agent calls `lane_agent` with a task; this makes the lane
//! (`lane_new`) and starts a separate Codex process in the lane's folder,
//! whose only zigame server is the editor's, reached with a token that pins
//! every call to that lane (`mcp/lane_session_tools.zig`). The token is in
//! the child's environment only (`codex.Options.lane_token`).
//!
//! - Same as the main session: the executable, model, approval mode, project
//!   settings (trust) and MCP URL (`setBase`, at each spawn of the main CLI);
//!   its approvals go to the person's cards, and Turbo answers them the same.
//! - Its events become that lane's group in the one chat (`poll`), the same
//!   group Claude Code's subagents make (`editor/chat_subagents.zig`): kind
//!   `lane`, agent id `codex:<lane>`, under the main agent's `lane_agent`
//!   call (or a card of its own when that call is not seen in time).
//! - When it ends its lane is checkpointed, as Claude Code's SubagentStop
//!   does (`agent: <its description>`), off the frame; the main agent hears
//!   how it ended on its next zigame answer (`takeNote`) or from `lane_wait`.
//! - Held to time (checked every frame: the process is killed) and tokens
//!   (Codex reports them only when its turn ends, so they are checked then).
//! - Stop and Remove in a lane's view stop its session (`laneWorkers`).
//!
//! Threads: `start`, `laneOfToken`, `wait` and `takeNote` run on the MCP
//! listener's threads; `poll`, `stopSession` and `destroy` on the frame's.
//! A session's host is touched by `start` until it is `working`, by the
//! frame after; `mutex` guards the list and every field both read.
const std = @import("std");
const agent_api = @import("../agent/api.zig");
const claude = @import("../agent/claude.zig");
const codex = @import("../agent/codex.zig");
const launch = @import("../agent/launch.zig");
const process_tree = @import("../agent/process_tree.zig");
const stream = @import("../agent/stream.zig");
const ops_api = @import("../ops/api.zig");
const lane_route = @import("../mcp/lane_route.zig");
const lane_session_tools = @import("../mcp/lane_session_tools.zig");
const server = @import("../mcp/server.zig");
const log = @import("../util/log.zig").scoped(.lanes);

const Allocator = std.mem.Allocator;
const Event = agent_api.Event;
const Reply = lane_session_tools.Reply;

/// The group's kind: Claude Code's `lane` subagent type, so the chat folds a
/// Codex lane session exactly as it folds one of those.
pub const kind = claude.lane_agent_type;
/// A session's agent id in its group: `codex:<lane>` (`laneOfAgentId`).
pub const agent_id_prefix = "codex:";
/// How the main Codex stream names a `lane_agent` call (`server__tool`).
pub const call_name = codex.tool_name_prefix ++ "lane_agent";
/// How much of the description the checkpoint's caption keeps (as
/// `lanes/hooks.zig`'s SubagentStop does).
pub const max_summary_len = 120;
/// **The Turbo run's next turn once its lane sessions ended** (Claude Code
/// starts that turn itself when a subagent ends; Codex does not).
pub const ended_turn_text = "Go on (Turbo run): every lane session you started has ended. lane_wait says how each did; merge_lane takes a lane's work into the main copy. Pick up where you stopped, without asking anything.";
/// How much of a session's last words a note or `lane_wait` says.
pub const max_words_len = 600;
/// **What the main agent is asked in the turn the chat starts** when
/// sessions ended outside Turbo (`takeEndedTurn`).
pub const ended_turn_ask = "Act on the result now: look at what each lane made, merge_lane what belongs in the main copy, lane_agent again where one fell short, then tell the person in a few words what you did.";

/// **What a session may spend**; null is no limit. Outside a Turbo run a
/// session has none but what `lane_agent` asks;
/// in a run, what the run has left (`setRun`).
pub const Limits = struct {
    max_minutes: ?u32 = null,
    max_tokens: ?u64 = null,

    /// What `lane_agent` asked, held to `self`.
    pub fn capped(self: Limits, max_minutes: ?u32, max_tokens: ?u64) Limits {
        return .{
            .max_minutes = capOne(u32, self.max_minutes, max_minutes),
            .max_tokens = capOne(u64, self.max_tokens, max_tokens),
        };
    }

    fn capOne(comptime T: type, limit: ?T, asked: ?T) ?T {
        const value = if (limit) |held| @min(held, asked orelse held) else asked orelse return null;
        return @max(1, value);
    }
};

/// The tokens a Turbo run whose policy names none holds each session to.
pub const run_default_tokens: u64 = 5_000_000;

/// The lane of a group whose agent id is a Codex lane session's.
pub fn laneOfAgentId(agent_id: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, agent_id, agent_id_prefix)) return null;
    const lane = agent_id[agent_id_prefix.len..];
    return if (lane.len == 0) null else lane;
}

/// How a session ended.
pub const End = enum {
    done,
    failed,
    /// Its time limit.
    time,
    /// Its token limit.
    tokens,
    /// The person: Stop or Remove in its lane's view, `lane_stop`.
    stopped,
    /// The editor closed, or the main session went away.
    editor,
    /// The Turbo run it was part of ended.
    run_ended,

    fn ok(self: End) bool {
        return self == .done;
    }

    /// It ended on its own (done, failed, a limit), not by the person, the
    /// editor or a run: the main agent's turn is started for it.
    fn byItself(self: End) bool {
        return switch (self) {
            .done, .failed, .time, .tokens => true,
            .stopped, .editor, .run_ended => false,
        };
    }

    /// How it ended in a few words, for the transcript's line.
    fn short(self: End) []const u8 {
        return switch (self) {
            .done => "done",
            .failed => "failed",
            .time => "stopped at its time limit",
            .tokens => "stopped at its token limit",
            .stopped => "stopped by you",
            .editor => "stopped",
            .run_ended => "stopped with the Turbo run",
        };
    }
};

const Phase = enum { starting, working, checkpointing, ended };

/// The main session's CLI, as a lane's session copies it (`setBase`).
pub const Base = struct {
    executable: []const u8,
    mcp_url: []const u8,
    permission_mode: agent_api.PermissionMode = .default,
    model: ?[]const u8 = null,
    system_prompt_file: ?[]const u8 = null,
    approvals_via_mcp: bool = true,
    project_settings: bool = true,
    auto_compact_tokens: ?u32 = null,
    /// The person's account the main CLI runs with: a lane's session is its too.
    set_up: ?*launch.SetUp = null,

    fn release(self: Base) void {
        if (self.set_up) |one| one.release();
    }
};

pub const Options = struct {
    /// `lane_new`, from the MCP thread (the Session's `threadSafeOps`).
    ops: ops_api.Ops,
    /// Where a session's checkpoint goes: its lane's worker.
    router: lane_route.Router,
    project_root: []const u8,
    /// The lanes' workers this wraps (`laneWorkers`); null wraps none.
    workers: ?ops_api.LaneWorkers = null,
    /// One minute of a limit, in milliseconds (a test's short clock).
    minute_ms: i64 = 60 * std.time.ms_per_s,
    /// Extra arguments for every lane session's CLI (a test's stand-in).
    extra_args: []const []const u8 = &.{},
    /// How long a session's group waits to find the main agent's
    /// `lane_agent` call before it gets a card of its own.
    parent_wait_ms: i64 = 3000,
    /// How long after the last session ended the main agent's turn waits
    /// for others ending close by (`takeEndedTurn`), so they make one turn.
    end_settle_ms: i64 = 3000,
};

const Session = struct {
    name: []u8,
    description: []u8,
    token: [64]u8,
    host: *codex.CodexHost,
    limits: Limits,
    /// Started in a Turbo run: the run's end stops it (`stopRun`).
    in_run: bool = false,
    phase: Phase = .starting,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    end: ?End = null,
    end_words: []u8 = &.{},
    stop_asked: ?End = null,
    tokens: u64 = 0,
    last_words: []u8 = &.{},
    /// The main agent's call the group is (frame only).
    parent_id: []u8 = &.{},
    announced: bool = false,
    /// Its events while its group has no card yet (frame only).
    held: std.ArrayList(Event) = .empty,
    checkpoint_thread: ?std.Thread = null,
    checkpoint_done: std.atomic.Value(bool) = .init(false),
    checkpoint_words: []u8 = &.{},
    told: bool = false,

    fn deinit(self: *Session, allocator: Allocator) void {
        self.host.destroy();
        for (self.held.items) |event| stream.freeEvent(allocator, event);
        self.held.deinit(allocator);
        for ([_][]u8{ self.name, self.description, self.end_words, self.last_words, self.parent_id, self.checkpoint_words }) |field| allocator.free(field);
    }
};

/// A `lane_agent` call the main stream showed (frame only).
const Call = struct {
    id: []u8,
    description: []u8,
    claimed: bool = false,
};

pub const CodexLanes = struct {
    allocator: Allocator,
    io: std.Io,
    options: Options,
    /// Added to the clock: a test moves time on without waiting for it.
    clock_offset_ms: std.atomic.Value(i64) = .init(0),
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    /// What a new session runs (`setBase`); null: the main CLI is not Codex.
    base: ?Base = null,
    base_arena: std.heap.ArenaAllocator,
    /// The Turbo run a new session is part of, with what it has left; null:
    /// none (`setRun`).
    run: ?Limits = null,
    calls: std.ArrayList(Call) = .empty,
    /// Tokens the sessions spent since the last `takeSpent` (frame only).
    spent: u64 = 0,

    pub fn create(allocator: Allocator, io: std.Io, options: Options) Allocator.Error!*CodexLanes {
        const self = try allocator.create(CodexLanes);
        self.* = .{ .allocator = allocator, .io = io, .options = options, .base_arena = .init(allocator) };
        return self;
    }

    /// **The editor is closing**: every session is asked to end, all at
    /// once. Never waits; `stopBy` does. Both after the listener stopped.
    pub fn askToStop(self: *CodexLanes) void {
        for (self.sessions.items) |session| session.host.askToStop(session.phase == .working);
    }

    /// Collect every session `askToStop` asked, in one `grace`.
    pub fn stopBy(self: *CodexLanes, grace: process_tree.Grace) void {
        for (self.sessions.items) |session| session.host.stopBy(grace);
    }

    /// Every session stopped (and its lane left as it is), then freed.
    pub fn destroy(self: *CodexLanes) void {
        for (self.sessions.items) |session| {
            if (session.phase == .working) session.host.interrupt() catch {};
            if (session.checkpoint_thread) |thread| thread.join();
            session.deinit(self.allocator);
            self.allocator.destroy(session);
        }
        self.sessions.deinit(self.allocator);
        for (self.calls.items) |call| {
            self.allocator.free(call.id);
            self.allocator.free(call.description);
        }
        self.calls.deinit(self.allocator);
        if (self.base) |old| old.release();
        self.base_arena.deinit();
        self.allocator.destroy(self);
    }

    /// **The main session's CLI** (each spawn of it): a lane's session runs
    /// the same. Null when the main CLI is not Codex: `lane_agent` then says
    /// what to use instead.
    pub fn setBase(self: *CodexLanes, base: ?Base) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.base) |old| old.release();
        self.base = null;
        _ = self.base_arena.reset(.retain_capacity);
        const new = base orelse return;
        const arena = self.base_arena.allocator();
        var copy = new;
        copy.executable = try arena.dupe(u8, new.executable);
        copy.mcp_url = try arena.dupe(u8, new.mcp_url);
        copy.model = if (new.model) |value| try arena.dupe(u8, value) else null;
        copy.system_prompt_file = if (new.system_prompt_file) |value| try arena.dupe(u8, value) else null;
        if (new.set_up) |one| _ = one.retain();
        self.base = copy;
    }

    /// **The Turbo run a new session is part of** (each frame, `chat_turbo`):
    /// what the run has left, and its end stops the session (`stopRun`);
    /// null, no run: no limit but what `lane_agent` asks.
    pub fn setRun(self: *CodexLanes, run: ?Limits) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.run = run;
    }

    /// The editor's server's view of these sessions.
    pub fn sessionsHandler(self: *CodexLanes) lane_session_tools.LaneSessions {
        return .{ .ctx = self, .vtable = &sessions_vtable };
    }

    const sessions_vtable: lane_session_tools.LaneSessions.VTable = .{
        .laneOfToken = opLaneOfToken,
        .start = opStart,
        .wait = opWait,
        .takeNote = opTakeNote,
    };

    fn from(ctx: *anyopaque) *CodexLanes {
        return @ptrCast(@alignCast(ctx));
    }

    fn nowMs(self: *const CodexLanes) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + self.clock_offset_ms.load(.monotonic);
    }

    /// **Tokens the sessions spent** since the last call (frame): what a
    /// Turbo run counts toward its own limit.
    pub fn takeSpent(self: *CodexLanes) u64 {
        defer self.spent = 0;
        return self.spent;
    }

    /// Sessions not ended yet (starting, working or being checkpointed).
    pub fn working(self: *CodexLanes) u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: u32 = 0;
        for (self.sessions.items) |session| count += @intFromBool(session.phase != .ended);
        return count;
    }

    /// **Stop lane `name`'s session** (the person's Stop or Remove; the
    /// frame acts on it at its next `poll`). False: none works there.
    pub fn stopSession(self: *CodexLanes, name: []const u8, why: End) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var any = false;
        for (self.sessions.items) |session| {
            if (session.phase == .ended or !std.mem.eql(u8, session.name, name)) continue;
            if (session.stop_asked == null) session.stop_asked = why;
            any = true;
        }
        return any;
    }

    /// **The Turbo run ended**: every session started in it and still
    /// working is stopped; one started outside it goes on.
    pub fn stopRun(self: *CodexLanes) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |session| {
            if (session.in_run and session.phase != .ended and session.stop_asked == null) session.stop_asked = .run_ended;
        }
    }

    // ─── The MCP side ────────────────────────────────────────────────────────

    fn opLaneOfToken(ctx: *anyopaque, arena: Allocator, token: []const u8) error{OutOfMemory}!?[]const u8 {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |session| {
            if (session.phase == .ended) continue;
            if (server.tokenMatches(&session.token, token)) return try arena.dupe(u8, session.name);
        }
        return null;
    }

    fn opStart(ctx: *anyopaque, arena: Allocator, request: lane_session_tools.StartRequest) error{OutOfMemory}!Reply {
        return from(ctx).start(arena, request);
    }

    /// **`lane_agent`**: the lane made (or kept), then its session started.
    pub fn start(self: *CodexLanes, arena: Allocator, request: lane_session_tools.StartRequest) error{OutOfMemory}!Reply {
        const limits, const in_run, const base_now = try self.baseCopy(arena, request);
        const base = base_now orelse return .{ .is_error = true, .text = not_codex_sentence };
        defer base.release();
        if (std.mem.trim(u8, request.description, " \t\r\n").len == 0) return .{ .is_error = true, .text = "lane_agent needs a description: a few words that name the task" };

        // A new lane named from its task (`make-the-fox-pack`, `-2` when that
        // is taken), as a subagent's is; a call that names its lane gets that
        // one, made or kept (`lane_ops.planNew`).
        const made = self.options.ops.laneNew(arena, .{ .name = request.name, .label = request.description }) catch |err| {
            return .{ .is_error = true, .text = try std.fmt.allocPrint(arena, no_lane_prefix ++ "{s}.", .{@errorName(err)}) };
        };
        defer made.deinit();
        if (made.refused.len > 0) return .{ .is_error = true, .text = try std.fmt.allocPrint(arena, no_lane_prefix ++ "{s}.", .{made.refused}) };
        const row = made.lane orelse return .{ .is_error = true, .text = "No lane." };
        if (self.busy(row.name)) return .{ .is_error = true, .text = try std.fmt.allocPrint(arena, "lane {s} already has a Codex session working; lane_wait name={s} waits for it, or pick another name.", .{ row.name, row.name }) };

        const folder = try std.fs.path.join(arena, &.{ self.options.project_root, row.folder });
        const session = self.newSession(row.name, request.description, limits, in_run, base.auto_compact_tokens) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoRandom => return .{ .is_error = true, .text = "No session: no random bytes for its token." },
        };
        session.host.spawn(.{
            .provider = .codex,
            .executable = base.executable,
            .cwd = folder,
            .mcp_url = base.mcp_url,
            .permission_mode = base.permission_mode,
            .model = base.model,
            .system_prompt_file = base.system_prompt_file,
            .approvals_via_mcp = base.approvals_via_mcp,
            .project_settings = base.project_settings,
            .set_up = base.set_up,
        }) catch |err| return self.failedStart(arena, session, err);
        // Its token answers from here: the process calls as soon as it starts.
        self.mutex.lockUncancelable(self.io);
        self.sessions.append(self.allocator, session) catch |err| {
            self.mutex.unlock(self.io);
            session.deinit(self.allocator);
            self.allocator.destroy(session);
            return err;
        };
        self.mutex.unlock(self.io);

        const prompt = try firstMessage(arena, row.name, request.description, request.prompt);
        session.host.send(.{ .text = prompt }) catch |err| return self.failedStart(arena, session, err);
        self.mutex.lockUncancelable(self.io);
        session.phase = .working;
        session.started_ms = self.nowMs();
        self.mutex.unlock(self.io);
        log.info("lane {s}: a Codex session started in {s}", .{ row.name, row.folder });
        var answer: std.Io.Writer.Allocating = .init(arena);
        const w = &answer.writer;
        w.print("Started a Codex session in lane {s} ({s}): \"{s}\". Its zigame calls act on lane {s} only. ", .{ row.name, row.folder, request.description, row.name }) catch return error.OutOfMemory;
        writeLimits(w, limits) catch return error.OutOfMemory;
        w.print(" When it ends, zigame tells you: in your next zigame answer, or in a turn it starts for you when you are idle. lane_wait name={s} waits for it; merge_lane name={s} takes its work into the main copy.", .{ row.name, row.name }) catch return error.OutOfMemory;
        return .{ .text = answer.written() };
    }

    /// The limits for `request` and the base, its strings copied into `arena`
    /// (a respawn of the main CLI may `setBase` meanwhile). The caller `release`s it.
    fn baseCopy(self: *CodexLanes, arena: Allocator, request: lane_session_tools.StartRequest) Allocator.Error!struct { Limits, bool, ?Base } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const run_limits: Limits = self.run orelse .{};
        const limits = run_limits.capped(request.max_minutes, request.max_tokens);
        const in_run = self.run != null;
        const base = self.base orelse return .{ limits, in_run, null };
        var copy = base;
        copy.executable = try arena.dupe(u8, base.executable);
        copy.mcp_url = try arena.dupe(u8, base.mcp_url);
        copy.model = if (base.model) |value| try arena.dupe(u8, value) else null;
        copy.system_prompt_file = if (base.system_prompt_file) |value| try arena.dupe(u8, value) else null;
        if (base.set_up) |one| _ = one.retain();
        return .{ limits, in_run, copy };
    }

    /// How `lane_agent` begins when no copy was made, then why.
    pub const no_lane_prefix = "No lane: ";

    /// Why no copy was made, from `lane_agent`'s answer (null: it was not
    /// that), for the chat's group (`chat_subagents.onAgentAnswer`).
    pub fn whyNoLane(answer: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        if (!std.mem.startsWith(u8, trimmed, no_lane_prefix)) return null;
        const why = std.mem.trimEnd(u8, trimmed[no_lane_prefix.len..], ".");
        return if (why.len > 0) why else null;
    }

    /// Where no Codex session runs the editor's agent.
    pub const not_codex_sentence = "lane_agent starts a Codex session, and this editor's agent is not Codex. Under Claude Code, a lane subagent is the way: Agent with subagent_type \"lane\".";

    fn busy(self: *CodexLanes, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |session| {
            if (session.phase != .ended and std.mem.eql(u8, session.name, name)) return true;
        }
        return false;
    }

    fn newSession(self: *CodexLanes, name: []const u8, description: []const u8, limits: Limits, in_run: bool, auto_compact_tokens: ?u32) error{ OutOfMemory, NoRandom }!*Session {
        var bytes: [32]u8 = undefined;
        self.io.randomSecure(&bytes) catch return error.NoRandom;
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const description_copy = try self.allocator.dupe(u8, std.mem.trim(u8, description, " \t\r\n"));
        errdefer self.allocator.free(description_copy);
        session.* = .{
            .name = name_copy,
            .description = description_copy,
            .token = std.fmt.bytesToHex(bytes, .lower),
            .host = undefined,
            .limits = limits,
            .in_run = in_run,
        };
        session.host = try codex.CodexHost.create(self.allocator, .{
            .lane_token = &session.token,
            .extra_args = self.options.extra_args,
            .auto_compact_tokens = auto_compact_tokens,
            // A lane's group shows its steps and its words, never a reply as
            // it is written (`take`), so its turns stay on `codex exec`.
            .transport = .exec,
        });
        return session;
    }

    /// A session that did not start: said in `lane_agent`'s answer, and
    /// ended (told) so its token answers nothing.
    fn failedStart(self: *CodexLanes, arena: Allocator, session: *Session, err: anyerror) error{OutOfMemory}!Reply {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const listed = std.mem.indexOfScalar(*Session, self.sessions.items, session) != null;
        session.phase = .ended;
        session.end = .failed;
        session.told = true;
        const text = try std.fmt.allocPrint(arena, "lane {s} is there, but its Codex session did not start ({s}); the lane stays, and lane_agent with name={s} tries again.", .{ session.name, @errorName(err), session.name });
        if (!listed) {
            session.deinit(self.allocator);
            self.allocator.destroy(session);
        }
        return .{ .is_error = true, .text = text };
    }

    fn opWait(ctx: *anyopaque, arena: Allocator, name: ?[]const u8, wait_ms: u32) error{OutOfMemory}!Reply {
        return from(ctx).wait(arena, name, wait_ms);
    }

    /// **`lane_wait`**: until lane `name`'s session (null: every one not
    /// told yet) has ended, or `wait_ms` is up; then how each stands.
    pub fn wait(self: *CodexLanes, arena: Allocator, name: ?[]const u8, wait_ms: u32) error{OutOfMemory}!Reply {
        const deadline = self.nowMs() + wait_ms;
        while (true) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var wanted: usize = 0;
                var open: usize = 0;
                for (self.sessions.items) |session| {
                    if (!self.waitedFor(session, name)) continue;
                    wanted += 1;
                    open += @intFromBool(session.phase != .ended);
                }
                if (wanted == 0) return .{ .text = if (name) |lane|
                    try std.fmt.allocPrint(arena, "No Codex session in lane {s} (lane_agent starts one; lane_ls lists the lanes).", .{lane})
                else
                    "No lane sessions are working or waiting to be read (lane_agent starts one)." };
                if (open == 0 or self.nowMs() >= deadline) return .{ .text = try self.standings(arena, name) };
            }
            self.io.sleep(.fromMilliseconds(100), .awake) catch return .{ .text = try self.locked(arena, name) };
        }
    }

    fn locked(self: *CodexLanes, arena: Allocator, name: ?[]const u8) error{OutOfMemory}![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.standings(arena, name);
    }

    /// Whether `lane_wait` with `name` is about `session`: the named one, or
    /// every one still working or not told yet.
    fn waitedFor(self: *const CodexLanes, session: *const Session, name: ?[]const u8) bool {
        _ = self;
        if (name) |lane| return std.mem.eql(u8, session.name, lane);
        return session.phase != .ended or !session.told;
    }

    /// One line per session `wait` is about; the ended ones are told by it.
    /// Called with `mutex` held.
    fn standings(self: *CodexLanes, arena: Allocator, name: ?[]const u8) error{OutOfMemory}![]const u8 {
        var text: std.Io.Writer.Allocating = .init(arena);
        const now = self.nowMs();
        for (self.sessions.items) |session| {
            if (!self.waitedFor(session, name)) continue;
            if (text.written().len > 0) text.writer.writeAll("\n") catch return error.OutOfMemory;
            try writeStanding(&text.writer, session, now);
            if (session.phase == .ended) session.told = true;
        }
        return text.written();
    }

    fn opTakeNote(ctx: *anyopaque, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        return from(ctx).takeNote(arena);
    }

    /// **The news for the main agent's next answer**: every session that
    /// ended and was not told, once.
    pub fn takeNote(self: *CodexLanes, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var text: std.Io.Writer.Allocating = .init(arena);
        const now = self.nowMs();
        for (self.sessions.items) |session| {
            if (session.phase != .ended or session.told) continue;
            text.writer.writeAll(if (text.written().len == 0) "zigame: a lane session ended.\n" else "\n") catch return error.OutOfMemory;
            try writeStanding(&text.writer, session, now);
            session.told = true;
        }
        if (text.written().len == 0) return null;
        return text.written();
    }

    /// The main agent's turn the chat starts for sessions that ended.
    pub const EndedTurn = struct {
        /// The transcript's line for it, as the person's ("Go on (lane
        /// sessions ended: fox done, …)").
        shown: []const u8,
        /// The prompt: zigame started it, how each lane stands, what to do.
        text: []const u8,
    };

    /// **A turn of its own for sessions that ended**, outside Turbo.
    /// Null
    /// while `turn_running`, while a session is being checkpointed, until the
    /// last one ended `end_settle_ms` ago (so several ending close together
    /// make one turn), and when none of those not yet told ended by itself
    /// (the person's own Stop starts none). The sessions it names are told:
    /// no note repeats them.
    pub fn takeEndedTurn(self: *CodexLanes, arena: Allocator, turn_running: bool) error{OutOfMemory}!?EndedTurn {
        if (turn_running) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now = self.nowMs();
        var latest: i64 = 0;
        var ended: usize = 0;
        var by_itself = false;
        for (self.sessions.items) |session| {
            if (session.phase == .checkpointing) return null;
            if (session.phase != .ended or session.told) continue;
            ended += 1;
            latest = @max(latest, session.ended_ms);
            by_itself = by_itself or (session.end orelse End.done).byItself();
        }
        if (!by_itself or now - latest < self.options.end_settle_ms) return null;

        var shown: std.Io.Writer.Allocating = .init(arena);
        var text: std.Io.Writer.Allocating = .init(arena);
        shown.writer.writeAll(if (ended == 1) "Go on (lane session ended: " else "Go on (lane sessions ended: ") catch return error.OutOfMemory;
        text.writer.writeAll("zigame started this turn: lane sessions you started ended while no turn was running.\n") catch return error.OutOfMemory;
        var named: usize = 0;
        for (self.sessions.items) |session| {
            if (session.phase != .ended or session.told) continue;
            if (named > 0) shown.writer.writeAll(", ") catch return error.OutOfMemory;
            shown.writer.print("{s} {s}", .{ session.name, (session.end orelse End.done).short() }) catch return error.OutOfMemory;
            named += 1;
            try writeStanding(&text.writer, session, now);
            text.writer.writeAll("\n") catch return error.OutOfMemory;
            session.told = true;
        }
        shown.writer.writeAll(")") catch return error.OutOfMemory;
        for (self.sessions.items) |session| {
            if (session.phase == .ended) continue;
            try writeStanding(&text.writer, session, now);
            text.writer.writeAll("\n") catch return error.OutOfMemory;
        }
        text.writer.writeAll(ended_turn_ask) catch return error.OutOfMemory;
        return .{ .shown = shown.written(), .text = text.written() };
    }

    // ─── The frame side ──────────────────────────────────────────────────────

    /// **The frame's turn**: `main` (the main session's events, owned) with
    /// every session's own after them, as one slice to free with
    /// `stream.freeEvents`. Notes the main agent's `lane_agent` calls (their
    /// answers keep their groups working, and a turn that ends with sessions
    /// working says so in `result.subagents`), then for each session: a stop
    /// asked for or a limit reached, its events as its group's, and its end
    /// (checkpointed off the frame). On no memory, `main` alone.
    pub fn poll(self: *CodexLanes, allocator: Allocator, main: []Event) []Event {
        self.noteMain(main);
        var extra: std.ArrayList(Event) = .empty;
        self.pumpAll(allocator, &extra) catch |err| log.warn("lane sessions not polled: {s}", .{@errorName(err)});
        if (extra.items.len == 0) {
            extra.deinit(allocator);
            return main;
        }
        const joined = std.mem.concat(allocator, Event, &.{ main, extra.items }) catch {
            for (extra.items) |event| stream.freeEvent(allocator, event);
            extra.deinit(allocator);
            return main;
        };
        extra.deinit(allocator);
        allocator.free(main);
        return joined;
    }

    fn noteMain(self: *CodexLanes, main: []Event) void {
        for (main) |*event| switch (event.*) {
            .tool_use => |use| if (use.parent_id.len == 0 and std.mem.eql(u8, use.name, call_name)) {
                self.noteCall(use.id, use.input_json) catch {};
            },
            .tool_result => |*result| if (result.parent_id.len == 0 and self.isCall(result.tool_use_id)) {
                if (result.is_error) {
                    // No session came of it: none claims its card.
                    self.claimId(result.tool_use_id);
                } else {
                    // The call started a session: its group goes on working.
                    result.async_launched = true;
                }
            },
            .result => |*result| result.subagents +|= self.working(),
            else => {},
        };
    }

    fn noteCall(self: *CodexLanes, id: []const u8, input_json: []const u8) Allocator.Error!void {
        if (self.isCall(id)) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{}) catch return;
        if (parsed != .object) return;
        const value = parsed.object.get("description") orelse return;
        if (value != .string) return;
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const description = try self.allocator.dupe(u8, std.mem.trim(u8, value.string, " \t\r\n"));
        errdefer self.allocator.free(description);
        try self.calls.append(self.allocator, .{ .id = id_copy, .description = description });
    }

    fn claimId(self: *CodexLanes, id: []const u8) void {
        for (self.calls.items) |*call| {
            if (std.mem.eql(u8, call.id, id)) call.claimed = true;
        }
    }

    fn isCall(self: *const CodexLanes, id: []const u8) bool {
        for (self.calls.items) |call| if (std.mem.eql(u8, call.id, id)) return true;
        return false;
    }

    fn pumpAll(self: *CodexLanes, allocator: Allocator, extra: *std.ArrayList(Event)) !void {
        // The list as it is now: `start` may append while the frame works.
        self.mutex.lockUncancelable(self.io);
        const snapshot = self.allocator.dupe(*Session, self.sessions.items) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.mutex.unlock(self.io);
        defer self.allocator.free(snapshot);
        for (snapshot) |session| try self.pump(allocator, session, extra);
    }

    fn pump(self: *CodexLanes, allocator: Allocator, session: *Session, extra: *std.ArrayList(Event)) !void {
        self.mutex.lockUncancelable(self.io);
        const phase = session.phase;
        const stop_asked = session.stop_asked;
        self.mutex.unlock(self.io);
        switch (phase) {
            .starting, .ended => return,
            .working => {
                const now = self.nowMs();
                const past_time = if (session.limits.max_minutes) |minutes| now - session.started_ms >= @as(i64, minutes) * self.options.minute_ms else false;
                const why: ?End = stop_asked orelse if (past_time) .time else null;
                const stopping = why != null and session.end == null;
                if (stopping) {
                    self.setEnd(session, why.?, "");
                    session.host.interrupt() catch {};
                }
                const events = try session.host.host().poll(allocator);
                defer stream.freeEvents(allocator, events);
                for (events) |event| try self.take(allocator, session, event);
                // A killed turn ends at most with an `interrupted` result
                // (`CodexHost.interrupt`), which keeps the end set above.
                if (stopping) try self.finish(session);
            },
            .checkpointing => if (session.checkpoint_done.load(.acquire)) {
                if (session.checkpoint_thread) |thread| thread.join();
                session.checkpoint_thread = null;
                try session.held.append(allocator, try self.endEvent(allocator, session));
                self.mutex.lockUncancelable(self.io);
                session.phase = .ended;
                session.ended_ms = self.nowMs();
                self.mutex.unlock(self.io);
                log.info("lane {s}: its Codex session ended ({s})", .{ session.name, @tagName(session.end orelse .done) });
            },
        }
        try self.flush(allocator, session, extra);
    }

    /// One of a session's own events, as its group's (held until the group
    /// has its card).
    fn take(self: *CodexLanes, allocator: Allocator, session: *Session, event: Event) !void {
        switch (event) {
            .assistant_text => |words| {
                const trimmed = std.mem.trim(u8, words, " \t\r\n");
                if (trimmed.len == 0) return;
                const copy = try self.allocator.dupe(u8, trimmed);
                self.mutex.lockUncancelable(self.io);
                self.allocator.free(session.last_words);
                session.last_words = copy;
                self.mutex.unlock(self.io);
                try self.hold(allocator, session, .{ .subagent = .{ .parent_id = &.{}, .agent_id = &.{}, .what = .said, .text = try allocator.dupe(u8, trimmed), .kind = &.{} } });
            },
            .tool_use => |use| {
                const id = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ session.name, use.id });
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, use.name);
                errdefer allocator.free(name);
                const input = try allocator.dupe(u8, use.input_json);
                errdefer allocator.free(input);
                try self.hold(allocator, session, .{ .tool_use = .{ .id = id, .name = name, .input_json = input } });
            },
            .tool_result => |result| {
                const id = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ session.name, result.tool_use_id });
                errdefer allocator.free(id);
                const content = try allocator.dupe(u8, result.content);
                errdefer allocator.free(content);
                try self.hold(allocator, session, .{ .tool_result = .{ .tool_use_id = id, .content = content, .is_error = result.is_error } });
            },
            .result => |result| {
                const used: u64 = if (result.usage) |usage| usage.total() else 0;
                self.mutex.lockUncancelable(self.io);
                session.tokens +|= used;
                self.spent +|= used;
                const over = if (session.limits.max_tokens) |limit| session.tokens >= limit else false;
                self.mutex.unlock(self.io);
                if (session.end == null) {
                    if (!result.ok) {
                        self.setEnd(session, .failed, result.text);
                    } else if (over) {
                        self.setEnd(session, .tokens, "");
                    } else {
                        self.setEnd(session, .done, "");
                    }
                }
                try self.finish(session);
            },
            .exited => {
                if (session.end == null) self.setEnd(session, .failed, "its Codex process ended");
                try self.finish(session);
            },
            .stderr_line => |line| log.info("lane {s}: {s}", .{ session.name, line }),
            else => {},
        }
    }

    fn setEnd(self: *CodexLanes, session: *Session, end: End, words: []const u8) void {
        const copy: []u8 = self.allocator.dupe(u8, words) catch &.{};
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (session.end != null) {
            self.allocator.free(copy);
            return;
        }
        session.end = end;
        session.end_words = copy;
    }

    /// The session's turn is over: its lane checkpointed off the frame (a
    /// person's stop takes none: the worker is going away).
    fn finish(self: *CodexLanes, session: *Session) !void {
        if (session.phase != .working) return;
        self.mutex.lockUncancelable(self.io);
        session.phase = .checkpointing;
        self.mutex.unlock(self.io);
        if (session.end == .stopped or session.end == .editor) {
            session.checkpoint_words = try self.allocator.dupe(u8, "no checkpoint: it was stopped");
            session.checkpoint_done.store(true, .release);
            return;
        }
        session.checkpoint_thread = std.Thread.spawn(.{}, checkpointMain, .{ self, session }) catch blk: {
            session.checkpoint_words = try self.allocator.dupe(u8, "no checkpoint: its thread did not start");
            session.checkpoint_done.store(true, .release);
            break :blk null;
        };
    }

    /// **The lane's checkpoint**, as SubagentStop takes one (`agent: <its
    /// description>`), from its worker.
    fn checkpointMain(self: *CodexLanes, session: *Session) void {
        defer session.checkpoint_done.store(true, .release);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const words = checkpointWords(arena, self.options.router, session.name, session.description) catch "no checkpoint: out of memory";
        session.checkpoint_words = self.allocator.dupe(u8, words) catch &.{};
    }

    fn endEvent(self: *CodexLanes, allocator: Allocator, session: *Session) Allocator.Error!Event {
        _ = self;
        const end = session.end orelse .done;
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const w = &text.writer;
        writeEndWords(w, session) catch return error.OutOfMemory;
        if (session.last_words.len > 0 and end.ok()) w.print("\n{s}", .{clip(session.last_words, max_words_len)}) catch return error.OutOfMemory;
        if (session.checkpoint_words.len > 0) w.print("\n{s}", .{session.checkpoint_words}) catch return error.OutOfMemory;
        return .{ .subagent = .{ .parent_id = &.{}, .agent_id = &.{}, .what = if (end.ok()) .done else .failed, .text = try text.toOwnedSlice(), .kind = &.{} } };
    }

    fn hold(self: *CodexLanes, allocator: Allocator, session: *Session, event: Event) !void {
        _ = self;
        session.held.append(allocator, event) catch |err| {
            stream.freeEvent(allocator, event);
            return err;
        };
    }

    /// The session's held events, its group's once it has a card: the main
    /// agent's `lane_agent` call with its description, or a card of its own
    /// when none was seen within `Options.parent_wait_ms`.
    fn flush(self: *CodexLanes, allocator: Allocator, session: *Session, extra: *std.ArrayList(Event)) !void {
        if (session.parent_id.len == 0) {
            if (self.claimCall(session.description)) |id| {
                session.parent_id = try self.allocator.dupe(u8, id);
            } else if (self.nowMs() - session.started_ms >= self.options.parent_wait_ms or session.phase == .ended) {
                session.parent_id = try std.fmt.allocPrint(self.allocator, "lane-session:{s}", .{session.name});
                const input = try std.json.Stringify.valueAlloc(allocator, .{ .description = session.description }, .{});
                errdefer allocator.free(input);
                const id = try allocator.dupe(u8, session.parent_id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, call_name);
                errdefer allocator.free(name);
                try extra.append(allocator, .{ .tool_use = .{ .id = id, .name = name, .input_json = input } });
            } else return;
        }
        try extra.ensureUnusedCapacity(allocator, session.held.items.len + 1);
        if (!session.announced) {
            session.announced = true;
            extra.appendAssumeCapacity(try self.stamped(allocator, session, .{ .subagent = .{ .parent_id = "", .what = .started, .text = session.description, .kind = kind } }, true));
        }
        // Each held event moves into `extra`; on no memory the rest are freed.
        defer session.held.clearRetainingCapacity();
        for (session.held.items, 0..) |event, index| {
            const moved = self.stamped(allocator, session, event, false) catch |err| {
                for (session.held.items[index..]) |rest| stream.freeEvent(allocator, rest);
                return err;
            };
            extra.appendAssumeCapacity(moved);
        }
    }

    /// `event` with the session's group stamped on it. A held event's own
    /// strings move into the result; `fresh` copies the rest from borrowed ones.
    fn stamped(self: *CodexLanes, allocator: Allocator, session: *Session, event: Event, fresh: bool) Allocator.Error!Event {
        _ = self;
        const parent = try allocator.dupe(u8, session.parent_id);
        errdefer allocator.free(parent);
        switch (event) {
            .subagent => |news| {
                const agent_id = try std.fmt.allocPrint(allocator, agent_id_prefix ++ "{s}", .{session.name});
                errdefer allocator.free(agent_id);
                const kind_copy = try allocator.dupe(u8, kind);
                errdefer allocator.free(kind_copy);
                const text = if (fresh) try allocator.dupe(u8, news.text) else news.text;
                return .{ .subagent = .{ .parent_id = parent, .agent_id = agent_id, .what = news.what, .text = text, .kind = kind_copy } };
            },
            .tool_use => |use| {
                var copy = use;
                copy.parent_id = parent;
                return .{ .tool_use = copy };
            },
            .tool_result => |result| {
                var copy = result;
                copy.parent_id = parent;
                return .{ .tool_result = copy };
            },
            else => {
                allocator.free(parent);
                return event;
            },
        }
    }

    fn claimCall(self: *CodexLanes, description: []const u8) ?[]const u8 {
        for (self.calls.items) |*call| {
            if (call.claimed or !std.mem.eql(u8, call.description, description)) continue;
            call.claimed = true;
            return call.id;
        }
        return null;
    }

    // ─── The lanes' workers, wrapped ─────────────────────────────────────────

    /// **The lanes' workers, with Stop and Remove stopping a session too**:
    /// what the Session's `lanes.workers` is, so a lane's view's ⋯ Stop or
    /// Remove (`lane_stop`, `lane_rm`) ends its Codex session as well as its
    /// worker.
    pub fn laneWorkers(self: *CodexLanes) ops_api.LaneWorkers {
        return .{ .ctx = self, .vtable = &workers_vtable };
    }

    const workers_vtable: ops_api.LaneWorkers.VTable = .{
        .start = workerStart,
        .stop = workerStop,
        .status = workerStatus,
        .picture = workerPicture,
        .camera = workerCamera,
        .person = workerPerson,
        .said = workerSaid,
    };

    comptime {
        // Every call the lanes' workers answer is passed on: one left out
        // would go quiet only where Codex lanes wrap the workers.
        const info = @typeInfo(ops_api.LaneWorkers.VTable).@"struct";
        for (info.field_names, info.field_types) |name, field_type| {
            if (@typeInfo(field_type) == .optional and @field(workers_vtable, name) == null)
                @compileError("CodexLanes.laneWorkers does not pass on `" ++ name ++ "`");
        }
    }

    fn workerStart(ctx: *anyopaque, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void {
        const inner = from(ctx).options.workers orelse return;
        return inner.start(name, folder, trusted);
    }
    fn workerStop(ctx: *anyopaque, name: []const u8) bool {
        const self = from(ctx);
        const session = self.stopSession(name, .stopped);
        const inner = self.options.workers orelse return session;
        return inner.stop(name) or session;
    }
    fn workerStatus(ctx: *anyopaque, allocator: Allocator, name: []const u8) error{OutOfMemory}!ops_api.LaneWorkerStatus {
        const inner = from(ctx).options.workers orelse return .{};
        return inner.status(allocator, name);
    }
    fn workerPicture(ctx: *anyopaque, name: []const u8, request: ops_api.LanePicture) bool {
        const inner = from(ctx).options.workers orelse return false;
        return inner.picture(name, request);
    }
    fn workerCamera(ctx: *anyopaque, name: []const u8, pose: ?ops_api.CameraPose) bool {
        const inner = from(ctx).options.workers orelse return false;
        return inner.camera(name, pose);
    }
    fn workerPerson(ctx: *anyopaque, name: []const u8, line: []const u8) bool {
        const inner = from(ctx).options.workers orelse return false;
        return inner.person(name, line);
    }
    fn workerSaid(ctx: *anyopaque, allocator: Allocator, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
        const inner = from(ctx).options.workers orelse return;
        return inner.said(allocator, name, out);
    }
};

/// **A lane session's first message**: where it works, what is the main
/// agent's, and the task, which stands alone.
pub fn firstMessage(arena: Allocator, lane: []const u8, description: []const u8, prompt: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\You are a lane session in the zigame editor: you work in lane {s}, a copy of the project (your working folder), beside the main agent. Every zigame tool you call acts on lane {s} only; lane_agent, lane_wait and the other lane tools are the main agent's. Do the task below, check your work, and end with a short summary of what you made: the editor checkpoints the lane when you end, and the person picks what to keep.
        \\
        \\Task: {s}
        \\
        \\{s}
    , .{ lane, lane, description, prompt });
}

/// The checkpoint's answer in a line (or why there is none).
fn checkpointWords(arena: Allocator, router: lane_route.Router, lane: []const u8, description: []const u8) Allocator.Error![]const u8 {
    const summary = clip(description, max_summary_len);
    const arguments = try std.json.Stringify.valueAlloc(arena, .{ .summary = summary }, .{});
    const forwarded = try router.forward(arena, lane, "checkpoint", arguments);
    return switch (forwarded) {
        .result => |raw| try std.fmt.allocPrint(arena, "its checkpoint: {s}", .{firstLine(resultText(arena, raw))}),
        .rpc_error => |failure| try std.fmt.allocPrint(arena, "no checkpoint: {s}", .{failure.message}),
        .not_running => "no checkpoint: its worker is not running",
        .failed => |words| try std.fmt.allocPrint(arena, "no checkpoint: {s}", .{words}),
    };
}

/// The first text block of a tool result object.
fn resultText(arena: Allocator, raw: []const u8) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return raw;
    if (parsed != .object) return raw;
    const content = parsed.object.get("content") orelse return raw;
    if (content != .array or content.array.items.len == 0) return raw;
    const block = content.array.items[0];
    if (block != .object) return raw;
    const text = block.object.get("text") orelse return raw;
    return if (text == .string) text.string else raw;
}

/// How a session stands, in a line or two (`lane_wait`, the main agent's note).
fn writeStanding(w: *std.Io.Writer, session: *const Session, now_ms: i64) error{OutOfMemory}!void {
    writeStandingWords(w, session, now_ms) catch return error.OutOfMemory;
}

fn writeStandingWords(w: *std.Io.Writer, session: *const Session, now_ms: i64) std.Io.Writer.Error!void {
    if (session.phase != .ended) {
        const seconds = @divFloor(@max(0, now_ms - session.started_ms), std.time.ms_per_s);
        try w.print("lane {s}: still working ({d} s so far, ", .{ session.name, seconds });
        if (session.limits.max_minutes) |minutes| try w.print("limit {d} min", .{minutes}) else try w.writeAll("no time limit");
        try w.print(") on \"{s}\".", .{session.description});
        return;
    }
    try w.print("lane {s}: ", .{session.name});
    try writeEndWords(w, session);
    try w.print(" (\"{s}\", {d} tokens)", .{ session.description, session.tokens });
    if (session.checkpoint_words.len > 0) try w.print("; {s}", .{session.checkpoint_words});
    if (session.last_words.len > 0) try w.print("; its last words: \"{s}\"", .{clip(session.last_words, max_words_len)});
    try w.print(". merge_lane name={s} takes its work into the main copy.", .{session.name});
}

/// What a session may spend, in `lane_agent`'s answer.
fn writeLimits(w: *std.Io.Writer, limits: Limits) std.Io.Writer.Error!void {
    if (limits.max_minutes == null and limits.max_tokens == null) {
        try w.writeAll("No time or token limit: it runs until it ends or the person stops it.");
        return;
    }
    try w.writeAll("Limits: ");
    if (limits.max_minutes) |minutes| try w.print("{d} min", .{minutes}) else try w.writeAll("no time limit");
    if (limits.max_tokens) |tokens| try w.print(", {d} tokens.", .{tokens}) else try w.writeAll(", no token limit.");
}

/// How it ended, in words.
fn writeEndWords(w: *std.Io.Writer, session: *const Session) std.Io.Writer.Error!void {
    switch (session.end orelse .done) {
        .done => try w.writeAll("done"),
        .failed => try w.print("failed: {s}", .{if (session.end_words.len > 0) clip(session.end_words, 300) else "its turn did not finish"}),
        .time => try w.print("stopped: its time limit ({d} min) was reached", .{session.limits.max_minutes orelse 0}),
        .tokens => try w.print("stopped: it went over its token limit ({d} of {d} tokens)", .{ session.tokens, session.limits.max_tokens orelse 0 }),
        .stopped => try w.writeAll("stopped by the person"),
        .editor => try w.writeAll("stopped: the editor closed"),
        .run_ended => try w.writeAll("stopped: the Turbo run it was part of ended"),
    }
}

fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

test {
    _ = @import("codex_lanes_tests.zig");
}
