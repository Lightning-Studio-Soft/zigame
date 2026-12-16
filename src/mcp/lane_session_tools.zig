//! **Codex's lanes**:
//! under Codex the main agent asks the editor for a lane with a task
//! (`lane_agent`), and the editor starts a separate Codex session in that
//! lane's copy (`lanes/codex_lanes.zig`). `lane_wait` waits for one to end and
//! reads its result.
//!
//! A lane's session reaches the editor's own server with its own token
//! (`codex.lane_token_variable`), which pins every call it makes to its lane
//! (`Context.lane_session`, `callPinned`): an engine tool goes to that lane's
//! worker whatever `lane` it names, its approvals and questions reach the
//! person's cards saying the lane, and the tools about the lanes themselves
//! are the main agent's. Without the editor (`zigame mcp`, a lane's worker)
//! both tools say only the editor starts lane sessions.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const lane_route = @import("lane_route.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeErrorText = tool_args.writeErrorText;

/// `lane_agent`'s request, as the main agent sent it.
pub const StartRequest = struct {
    /// A few words: the group's name in the chat and the lane's label.
    description: []const u8,
    /// The task, standing alone: the session's whole first message.
    prompt: []const u8,
    /// The lane's name; null names it from the description.
    name: ?[]const u8 = null,
    /// Asked limits; the editor holds each to its own (`codex_lanes.Limits`).
    max_minutes: ?u32 = null,
    max_tokens: ?u64 = null,
};

/// The editor's answer, in words for the agent.
pub const Reply = struct {
    text: []const u8,
    is_error: bool = false,
};

/// **The editor's lane sessions** (`lanes/codex_lanes.zig`). Every entry is
/// called on the MCP listener's threads; strings go in `arena`.
pub const LaneSessions = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The lane a session's token pins its calls to; null for a token
        /// no running session holds.
        laneOfToken: *const fn (ctx: *anyopaque, arena: Allocator, token: []const u8) error{OutOfMemory}!?[]const u8,
        /// Make the lane and start its session (blocks while the lane is made).
        start: *const fn (ctx: *anyopaque, arena: Allocator, request: StartRequest) error{OutOfMemory}!Reply,
        /// Wait up to `wait_ms` for lane `name`'s session (null: every one) to
        /// end, then say how each stands; what it says is told.
        wait: *const fn (ctx: *anyopaque, arena: Allocator, name: ?[]const u8, wait_ms: u32) error{OutOfMemory}!Reply,
        /// The sessions that ended and were not told yet, as one note for
        /// the main agent's next answer (null: none); they are told by it.
        takeNote: *const fn (ctx: *anyopaque, arena: Allocator) error{OutOfMemory}!?[]const u8,
    };

    pub fn laneOfToken(self: LaneSessions, arena: Allocator, token: []const u8) error{OutOfMemory}!?[]const u8 {
        return self.vtable.laneOfToken(self.ctx, arena, token);
    }
    pub fn start(self: LaneSessions, arena: Allocator, request: StartRequest) error{OutOfMemory}!Reply {
        return self.vtable.start(self.ctx, arena, request);
    }
    pub fn wait(self: LaneSessions, arena: Allocator, name: ?[]const u8, wait_ms: u32) error{OutOfMemory}!Reply {
        return self.vtable.wait(self.ctx, arena, name, wait_ms);
    }
    pub fn takeNote(self: LaneSessions, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        return self.vtable.takeNote(self.ctx, arena);
    }
};

/// What both tools answer where no editor starts sessions.
pub const no_sessions_sentence = "Only the zigame editor starts lane sessions, for the Codex session it hosts. Here, lane_new makes a lane, and any engine tool called with its name as \"lane\" acts on its copy.";

/// How long one `lane_wait` may block: under Codex's own limit for one MCP
/// call (`codex.tool_timeout_seconds`).
pub const max_wait_seconds: u32 = 600;
/// `lane_wait` without `wait_seconds`.
pub const default_wait_seconds: u32 = 300;

/// `lane_agent`: the request handed to the editor.
pub fn laneAgent(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const sessions = ctx.lane_sessions orelse return writeErrorText(out, no_sessions_sentence);
    const minutes = try args.optionalU64("max_minutes");
    const request: StartRequest = .{
        .description = try args.requiredString("description"),
        .prompt = try args.requiredString("prompt"),
        .name = try args.optionalString("name"),
        .max_minutes = if (minutes) |value| @intCast(@min(value, std.math.maxInt(u32))) else null,
        .max_tokens = try args.optionalU64("max_tokens"),
    };
    const reply = try sessions.start(ctx.arena, request);
    if (reply.is_error) return writeErrorText(out, reply.text);
    return writeTextResult(out, reply.text);
}

/// `lane_wait`: blocks this call (and only it) until the session ends or the
/// wait is up.
pub fn laneWait(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const sessions = ctx.lane_sessions orelse return writeErrorText(out, no_sessions_sentence);
    const seconds: u32 = @min(try args.optionalU32("wait_seconds", default_wait_seconds), max_wait_seconds);
    const reply = try sessions.wait(ctx.arena, try args.optionalString("name"), seconds * std.time.ms_per_s);
    if (reply.is_error) return writeErrorText(out, reply.text);
    return writeTextResult(out, reply.text);
}

/// The tools a lane's session calls on the main copy rather than its lane:
/// the person's cards, through the same bridge as the main agent's.
fn toTheEditor(name: []const u8) bool {
    return std.mem.eql(u8, name, "approve") or std.mem.eql(u8, name, "ask_person");
}

/// **A call from lane `lane`'s session** (`Context.lane_session`): its engine
/// tools go to its worker, `lane` stamped over whatever it named; `approve`
/// and `ask_person` to the editor (`call_main`), which says the lane on the
/// card; the tools about the lanes themselves are refused.
pub fn callPinned(
    ctx: Context,
    lane: []const u8,
    name: []const u8,
    arguments: ?std.json.ObjectMap,
    out: *Stringify,
    problem: *[]const u8,
    call_main: *const fn (Context, []const u8, ?std.json.ObjectMap, *Stringify, *[]const u8) CallError!void,
) CallError!void {
    const split = try lane_route.split(ctx.arena, name, arguments, problem);
    if (toTheEditor(name)) return call_main(ctx, name, split.rest, out, problem);
    if (!lane_route.routable(name)) {
        return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "lane {s}'s session works on its own copy only: {s} is the main agent's, about the lanes themselves. Every engine tool you call acts on lane {s}.", .{ lane, name, lane }));
    }
    return lane_route.route(ctx, name, lane, split.rest, out, problem);
}

test {
    _ = @import("lane_session_tools_tests.zig");
}
