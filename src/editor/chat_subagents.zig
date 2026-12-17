//! **A subagent's work, folded under its `Agent` call**.
//! One chat, however many subagents: each one's
//! calls, words and end are one group, which is the main agent's `Agent`
//! call card itself, collapsed until opened.
//!
//! - The card's name is `lane <name>` for a `lane` subagent (its copy,
//!   `lanes/hooks.zig`), else the call's own; its summary says `working`,
//!   `done` or `failed`, then the task and, while it works, its last tool.
//! - Opened, it shows the group's log: the subagent's words, each call with
//!   the first line of its answer, and how it ended.
//! - The `Agent` call's own answer ("Async agent launched") keeps the card
//!   working: the subagent goes on in the background, and its end comes in
//!   its own turn.
//! - A `lane` subagent's group opens with its `Agent` call, so one whose
//!   copy is never made still says so: failed, and why (`Hooks.failureOf`).
//! - **Codex's sub-agents** are the same cards (`agent/codex.zig`
//!   `appendCollab`): its `spawn_agent` call is the card, and the main
//!   agent's `wait_agent` / `send_input` on an agent are steps of that
//!   agent's card. A follow-up wakes an agent that had ended (`resumed`):
//!   its card works again until its next end.
//! - **Joined with the lane views** (`joinViews`, each frame): a lane's
//!   group wears its view's colour (`Groups.colours`), sets its view's label
//!   (waiting for you while one of its cards is open, done, failed), its
//!   **View** link focuses that view, and the view's **Ask about this copy**
//!   puts `@<name> ` in the composer.
//!
//! The log is the group's own buffer, which the card's `details` points at
//! after every change; it keeps its last `max_log_bytes`.

const std = @import("std");
const agent_api = @import("../agent/api.zig");
const claude = @import("../agent/claude.zig");
const conversation = @import("conversation.zig");
const drawable_text = @import("drawable_text.zig");
const chat_pane = @import("chat_pane.zig");
const chat_fold = @import("chat_fold.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const codex_lanes = @import("../lanes/codex_lanes.zig");
const AgentSession = @import("agent_session.zig").AgentSession;
const lane_hooks = @import("../lanes/hooks.zig");
const LaneViews = @import("lane_views.zig").LaneViews;
const lane_colour = @import("lane_colour.zig");
const ChatPane = chat_pane.ChatPane;
const Allocator = std.mem.Allocator;
const Event = agent_api.Event;

/// The most of one group's log kept: older lines give way, after an ellipsis.
pub const max_log_bytes = 64 * 1024;
/// How much of a call's answer its line keeps.
pub const answer_line_max_len = 160;
/// How much of the task its card's summary says.
pub const task_max_len = 80;

/// Each lane group's **View** link, by the group's place: what a test and
/// `ui dump` find it by. A link past the last one has no tag: two widgets
/// with one tag are an error dvui logs and outlines in red every frame.
pub const view_tags = blk: {
    var names: [16][]const u8 = undefined;
    for (&names, 0..) |*name, index| name.* = std.fmt.comptimePrint("chat-lane-view-{d}", .{index});
    break :blk names;
};

/// How a subagent stands.
pub const State = enum {
    working,
    done,
    failed,

    pub fn text(self: State) []const u8 {
        return @tagName(self);
    }
};

/// **One subagent's group**: keyed by its `Agent` call.
pub const Group = struct {
    /// The main agent's `Agent` call: the card the group is.
    parent_id: []u8,
    agent_id: []u8 = &.{},
    /// Its subagent type (`lane`, `Explore`, …).
    kind: []u8 = &.{},
    /// The lane's name; empty for a subagent that is no lane, or while
    /// its lane is not known yet.
    lane: []u8 = &.{},
    /// The task, as the main agent described it.
    task: []u8 = &.{},
    /// The last tool it used, while it works.
    last_tool: []u8 = &.{},
    state: State = .working,
    log: std.ArrayList(u8) = .empty,
    /// Why it failed, when zigame knows (a lane's copy not made); else empty.
    why: []u8 = &.{},

    fn deinit(self: *Group, allocator: Allocator) void {
        for ([_][]u8{ self.parent_id, self.agent_id, self.kind, self.lane, self.task, self.last_tool, self.why }) |field| allocator.free(field);
        self.log.deinit(allocator);
    }

    /// Whether it is one of zigame's lanes (`claude.lane_agent_type`).
    pub fn isLane(self: *const Group) bool {
        return std.mem.eql(u8, self.kind, claude.lane_agent_type);
    }
};

/// **Every group of this chat**, held by the chat pane.
pub const Groups = struct {
    items: std.ArrayList(*Group) = .empty,
    /// A subagent's own call id → its group's index (keys owned).
    calls: std.StringHashMapUnmanaged(usize) = .empty,
    /// The approval cards a lane asked, while they may be open: what makes
    /// its view say "waiting for you" (`joinViews`).
    asking: std.ArrayList(Asking) = .empty,
    /// A group's **View** click, for `joinViews` to hand on (the lane, owned).
    view_wanted: []u8 = &.{},
    /// Each lane's colour as its view shows it (`joinViews`): its group's
    /// dot and its merge's in History.
    colours: lane_colour.Known = .{},

    pub const Asking = struct { request_id: []u8, lane: []u8 };

    pub fn deinit(self: *Groups, allocator: Allocator) void {
        for (self.items.items) |group| {
            group.deinit(allocator);
            allocator.destroy(group);
        }
        self.items.deinit(allocator);
        var keys = self.calls.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.calls.deinit(allocator);
        for (self.asking.items) |asked| freeAsking(allocator, asked);
        self.asking.deinit(allocator);
        allocator.free(self.view_wanted);
        self.* = .{};
    }

    fn freeAsking(allocator: Allocator, asked: Asking) void {
        allocator.free(asked.request_id);
        allocator.free(asked.lane);
    }

    /// The lane whose group is the card `tool_id` (an `Agent` call), once
    /// its copy is known, and the group's place (its View link's tag);
    /// null for any other card.
    pub fn laneOfCard(self: *const Groups, tool_id: []const u8) ?LaneCard {
        if (tool_id.len == 0) return null;
        for (self.items.items, 0..) |group, index| {
            if (!std.mem.eql(u8, group.parent_id, tool_id)) continue;
            if (!group.isLane() or group.lane.len == 0) return null;
            return .{ .lane = group.lane, .view_tag = if (index < view_tags.len) view_tags[index] else null };
        }
        return null;
    }

    pub const LaneCard = struct { lane: []const u8, view_tag: ?[]const u8 };

    /// The person clicked a group's **View**: `joinViews` focuses the view.
    pub fn wantView(self: *Groups, allocator: Allocator, lane: []const u8) void {
        const copy = allocator.dupe(u8, lane) catch return;
        allocator.free(self.view_wanted);
        self.view_wanted = copy;
    }

    /// The group under the `Agent` call `parent_id`.
    pub fn byParent(self: *const Groups, parent_id: []const u8) ?*Group {
        if (parent_id.len == 0) return null;
        for (self.items.items) |group| if (std.mem.eql(u8, group.parent_id, parent_id)) return group;
        return null;
    }

    /// The group a subagent's call `tool_use_id` belongs to.
    pub fn ofCall(self: *const Groups, tool_use_id: []const u8) ?*Group {
        const index = self.calls.get(tool_use_id) orelse return null;
        return self.items.items[index];
    }

    /// How many subagents still work.
    pub fn working(self: *const Groups) usize {
        var count: usize = 0;
        for (self.items.items) |group| count += @intFromBool(group.state == .working);
        return count;
    }

    fn open(self: *Groups, allocator: Allocator, parent_id: []const u8) error{OutOfMemory}!*Group {
        if (self.byParent(parent_id)) |group| return group;
        const group = try allocator.create(Group);
        errdefer allocator.destroy(group);
        group.* = .{ .parent_id = try allocator.dupe(u8, parent_id) };
        errdefer allocator.free(group.parent_id);
        try self.items.append(allocator, group);
        return group;
    }

    fn noteCall(self: *Groups, allocator: Allocator, tool_use_id: []const u8, group: *const Group) error{OutOfMemory}!void {
        if (tool_use_id.len == 0 or self.calls.contains(tool_use_id)) return;
        const index = std.mem.indexOfScalar(*Group, self.items.items, @constCast(group)) orelse return;
        const key = try allocator.dupe(u8, tool_use_id);
        errdefer allocator.free(key);
        try self.calls.put(allocator, key, index);
    }
};

/// **Fold one event that is a subagent's** (true: done here, `chat_fold`
/// does nothing more with it). Its news, its own calls and their answers,
/// and the `Agent` call's answer once the call is a group. An exit stops
/// every group still working and goes on to the usual exit card.
pub fn fold(self: *ChatPane, agent: *AgentSession, event: Event) !bool {
    switch (event) {
        .subagent => |news| {
            try onNews(self, agent, news);
            return true;
        },
        .tool_use => |use| {
            if (use.parent_id.len == 0) return false;
            try onCall(self, agent, use.parent_id, use.id, use.name, use.input_json);
            return true;
        },
        .tool_result => |result| {
            if (result.parent_id.len > 0) {
                try onAnswer(self, agent, result.parent_id, result.tool_use_id, result.content, result.is_error);
                return true;
            }
            const group = self.subagents.byParent(result.tool_use_id) orelse return false;
            try onAgentAnswer(self, agent, group, result.content, result.is_error, result.async_launched);
            return true;
        },
        .exited => {
            for (self.subagents.items.items) |group| if (group.state == .working) {
                group.state = .failed;
                try say(self, group, "\n— stopped: the agent exited —\n");
                try refresh(self, agent, group);
            };
            return false;
        },
        else => return false,
    }
}

/// **The main agent's `Agent` call** (its card just made by `chat_fold`): a
/// `lane` subagent's group opens now, with its task, so a copy never made
/// (no subagent, no news) still shows as its group, failed and why.
pub fn onAgentCall(self: *ChatPane, agent: *AgentSession, id: []const u8, raw_name: []const u8, input_json: []const u8) !void {
    // Under Codex, `lane_agent` is the call (`lanes/codex_lanes.zig`).
    const codex_lane = std.mem.eql(u8, raw_name, codex_lanes.call_name);
    if (!(codex_lane or lane_hooks.isAgentTool(raw_name)) or id.len == 0) return;
    const Input = struct { subagent_type: []const u8 = "", description: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Input, self.allocator, input_json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (!codex_lane and !std.mem.eql(u8, parsed.value.subagent_type, claude.lane_agent_type)) return;
    const group = try self.subagents.open(self.allocator, id);
    if (group.kind.len == 0) group.kind = try self.allocator.dupe(u8, claude.lane_agent_type);
    if (group.task.len == 0) group.task = try self.allocator.dupe(u8, std.mem.trim(u8, parsed.value.description, " \t\r\n"));
    try refresh(self, agent, group);
}

fn onNews(self: *ChatPane, agent: *AgentSession, news: agent_api.Subagent) !void {
    const group = try self.subagents.open(self.allocator, news.parent_id);
    if (group.agent_id.len == 0 and news.agent_id.len > 0) group.agent_id = try self.allocator.dupe(u8, news.agent_id);
    switch (news.what) {
        .started => {
            if (group.kind.len == 0) group.kind = try self.allocator.dupe(u8, news.kind);
            if (group.task.len == 0) group.task = try self.allocator.dupe(u8, std.mem.trim(u8, news.text, " \t\r\n"));
            try sayFmt(self, group, "{s}\n", .{group.task});
        },
        .said => {
            const words = std.mem.trim(u8, news.text, " \t\r\n");
            if (words.len > 0) try sayFmt(self, group, "\n{s}\n", .{words});
        },
        .working => {
            self.allocator.free(group.last_tool);
            group.last_tool = &.{};
            group.last_tool = try self.allocator.dupe(u8, chat_pane.displayToolName(self.toolPrefix(), news.text));
        },
        .resumed => {
            // A follow-up woke an agent that had ended (Codex's `send_input`).
            group.state = .working;
            const words = std.mem.trim(u8, news.text, " \t\r\n");
            try sayFmt(self, group, "\n— {s} —\n", .{if (words.len > 0) words else "working again"});
        },
        .done, .failed => {
            group.state = if (news.what == .done) .done else .failed;
            const words = std.mem.trim(u8, news.text, " \t\r\n");
            try sayFmt(self, group, "\n— {s} —\n{s}{s}", .{ group.state.text(), words, if (words.len > 0) "\n" else "" });
        },
    }
    try refresh(self, agent, group);
}

fn onCall(self: *ChatPane, agent: *AgentSession, parent_id: []const u8, id: []const u8, raw_name: []const u8, input_json: []const u8) !void {
    const group = try self.subagents.open(self.allocator, parent_id);
    try self.subagents.noteCall(self.allocator, id, group);
    // A lane's calls change its own copy, never the main one: no window
    // of the main copy's edit trail (docs/HISTORY.md → "The edit trail").
    if (!group.isLane()) _ = self.session.edit_trail.agentBegin(chat_fold.toolWindowKey(id), edit_trail_ops.nowMs(self.session.io));
    const name = chat_pane.displayToolName(self.toolPrefix(), raw_name);
    const summary = try self.toolSummary(raw_name, input_json);
    try sayFmt(self, group, "▶ {s} {s}\n", .{ name, summary });
    self.allocator.free(group.last_tool);
    group.last_tool = &.{};
    group.last_tool = try self.allocator.dupe(u8, name);
    try refresh(self, agent, group);
}

fn onAnswer(self: *ChatPane, agent: *AgentSession, parent_id: []const u8, id: []const u8, content: []const u8, is_error: bool) !void {
    const group = self.subagents.ofCall(id) orelse self.subagents.byParent(parent_id) orelse return;
    if (!group.isLane()) self.session.edit_trail.agentEnd(chat_fold.toolWindowKey(id), edit_trail_ops.nowMs(self.session.io));
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const first = firstLine(content);
    const line = try chat_pane.clipLine(arena_state.allocator(), first, answer_line_max_len);
    try sayFmt(self, group, "  → {s}{s}\n", .{ if (is_error) "failed: " else "", if (line.len > 0) line else "done" });
    try refresh(self, agent, group);
}

fn onAgentAnswer(self: *ChatPane, agent: *AgentSession, group: *Group, content: []const u8, is_error: bool, async_launched: bool) !void {
    // The main agent's `Agent` call is over (`chat_fold` began its window).
    self.session.edit_trail.agentEnd(chat_fold.toolWindowKey(group.parent_id), edit_trail_ops.nowMs(self.session.io));
    if (is_error and group.isLane() and group.why.len == 0) {
        // Codex's `lane_agent` says why itself.
        if (codex_lanes.CodexLanes.whyNoLane(content)) |why| {
            group.why = try self.allocator.dupe(u8, why);
            try sayFmt(self, group, "\n— failed: no copy of the project was made: {s} —\nNothing ran on the main copy.\n", .{why});
        } else if (agent.lane_hooks) |hooks| {
            // The CLI says only "WorktreeCreate hook failed: … HTTP 500"; the
            // hook kept why.
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            if (try hooks.failureOf(arena_state.allocator(), group.parent_id)) |why| {
                group.why = try self.allocator.dupe(u8, why);
                try sayFmt(self, group, "\n— failed: no copy of the project was made: {s} —\nNothing ran on the main copy.\n", .{why});
            }
        }
    }
    if (async_launched and !is_error) {
        // Its end comes later, in a turn of its own.
        try say(self, group, "(working in the background)\n");
        try refresh(self, agent, group);
        return;
    }
    const words = chat_pane.clipBytes(std.mem.trim(u8, content, " \t\r\n"), chat_pane.tool_result_max_len);
    if (is_error) {
        group.state = .failed;
    } else if (group.state == .working) {
        group.state = .done;
    }
    if (words.len > 0) try sayFmt(self, group, "\n— result{s} —\n{s}\n", .{ if (is_error) " (error)" else "", words });
    try refresh(self, agent, group);
}

/// **The card the group is**, said again from the group: its name, state,
/// task and last tool, and its log as the details.
fn refresh(self: *ChatPane, agent: *AgentSession, group: *Group) !void {
    if (group.isLane() and group.lane.len == 0) try learnLane(self, agent, group);
    const tool = self.convo.toolById(group.parent_id) orelse return;
    if (group.isLane()) {
        const lane = if (group.lane.len > 0) group.lane else if (group.state == .failed) "(no copy)" else "(starting)";
        if (!std.mem.endsWith(u8, tool.name, lane)) tool.name = try self.convo.ownFmt("lane {s}", .{lane});
    }
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task = try chat_pane.clipLine(arena, firstLine(group.task), task_max_len);
    const working_on = group.state == .working and group.last_tool.len > 0;
    const why = if (group.state == .failed) group.why else "";
    tool.summary = try self.convo.ownFmt("{s}{s}{s}{s}{s}{s}{s}", .{
        group.state.text(),
        if (task.len > 0) " · " else "",
        task,
        if (working_on) " · " else "",
        if (working_on) group.last_tool else "",
        if (why.len > 0) " · no copy: " else "",
        why,
    });
    tool.status = switch (group.state) {
        .working => .running,
        .done => .ok,
        .failed => .failed,
    };
    tool.details = group.log.items;
}

/// The lane `group`'s subagent works in: the one its `WorktreeCreate` made,
/// by its agent id (`Hooks.laneOfAgent`) or its `Agent` call
/// (`Hooks.laneOfAgentCall`, known before the subagent's first news);
/// unknown until then.
fn learnLane(self: *ChatPane, agent: *AgentSession, group: *Group) !void {
    // A lane's Codex session names its lane in its agent id.
    if (codex_lanes.laneOfAgentId(group.agent_id)) |name| {
        group.lane = try self.allocator.dupe(u8, name);
        return;
    }
    const hooks = agent.lane_hooks orelse return;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const by_agent = if (group.agent_id.len > 0) try hooks.laneOfAgent(arena, group.agent_id) else null;
    const name = by_agent orelse try hooks.laneOfAgentCall(arena, group.parent_id) orelse return;
    group.lane = try self.allocator.dupe(u8, name);
}

/// **The lane an approval card is for**, copied into the conversation
/// (null: the main copy's): the one the session noted when the call asked
/// (`AgentSession.approvalCall`), else the group the call belongs to.
pub fn laneOfApproval(self: *ChatPane, agent: *AgentSession, request_id: []const u8) !?[]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const call = try agent.approvalCall(arena_state.allocator(), request_id) orelse return null;
    if (call.lane.len > 0) return try self.convo.own(call.lane);
    const group = self.subagents.ofCall(call.tool_use_id) orelse return null;
    if (!group.isLane()) return null;
    if (group.lane.len == 0) try learnLane(self, agent, group);
    if (group.lane.len == 0) return null;
    return try self.convo.own(group.lane);
}

/// **An approval card that says its lane**: the title names it, and Always
/// allow says it covers every copy, since it is the project's (`chat_followups.answerCoveredCards`).
pub fn markLane(self: *ChatPane, approval: *conversation.Approval, lane: []const u8) !void {
    const asked = std.mem.trimEnd(u8, approval.title, "?");
    approval.title = try self.convo.ownFmt("{s} (lane {s})?", .{ asked, lane });
    if (approval.always.len > 0) approval.always = try self.convo.ownFmt("{s}, in the main copy and every lane", .{approval.always});
}

/// Lane `lane` asked the card `request_id`: its view says "waiting for you"
/// until the card is answered (`joinViews`).
pub fn noteAsking(self: *ChatPane, request_id: []const u8, lane: []const u8) !void {
    if (request_id.len == 0) return;
    const request_copy = try self.allocator.dupe(u8, request_id);
    errdefer self.allocator.free(request_copy);
    const lane_copy = try self.allocator.dupe(u8, lane);
    errdefer self.allocator.free(lane_copy);
    try self.subagents.asking.append(self.allocator, .{ .request_id = request_copy, .lane = lane_copy });
}

/// **The chat and the lane views, joined** (`shell.zig`, every frame): each
/// lane group's state on its view's label (`LaneViews.mark`: waiting for
/// you while one of its cards is open, else done, failed or the worker's
/// own word), a group's View click focusing its view, and the views' Ask
/// about this copy putting the lane's name in the composer.
pub fn joinViews(self: *ChatPane, views: *LaneViews) void {
    // Cards answered (or gone with their conversation) stop waiting.
    var index: usize = 0;
    while (index < self.subagents.asking.items.len) {
        const asked = self.subagents.asking.items[index];
        if (openApproval(self, asked.request_id)) {
            index += 1;
            continue;
        }
        Groups.freeAsking(self.allocator, asked);
        _ = self.subagents.asking.orderedRemove(index);
    }
    // Each lane's colour, as its view shows it.
    for (views.rows.items) |*row| self.subagents.colours.learn(row.name.slice(), row.colour);
    for (self.subagents.items.items) |group| {
        if (!group.isLane() or group.lane.len == 0) continue;
        views.mark(group.lane, switch (group.state) {
            .working => if (waiting(self, group.lane)) .waiting else .working,
            .done => .done,
            .failed => .failed,
        });
    }
    if (self.subagents.view_wanted.len > 0) {
        if (!views.focusLane(self.subagents.view_wanted)) {
            self.convo.appendSystemFmt("lane {s} has no view now (it was removed?)", .{self.subagents.view_wanted}) catch {};
        }
        self.allocator.free(self.subagents.view_wanted);
        self.subagents.view_wanted = &.{};
    }
    if (views.takeAskAbout()) |lane| {
        var buffer: [96]u8 = undefined;
        // `@<name>`, as the person would name it;
        // the main agent's lane guide says what it means.
        self.insertIntoComposer(std.fmt.bufPrint(&buffer, "@{s}", .{lane}) catch return);
    }
}

/// Whether one of lane `lane`'s cards is open.
fn waiting(self: *ChatPane, lane: []const u8) bool {
    for (self.subagents.asking.items) |asked| if (std.mem.eql(u8, asked.lane, lane)) return true;
    return false;
}

/// Whether the approval card `request_id` is still unanswered.
fn openApproval(self: *ChatPane, request_id: []const u8) bool {
    var at = self.convo.entries.items.len;
    while (at > 0) {
        at -= 1;
        switch (self.convo.entries.items[at]) {
            .approval => |*approval| if (std.mem.eql(u8, approval.request_id, request_id)) return approval.choice == .none,
            else => {},
        }
    }
    return false;
}

fn say(self: *ChatPane, group: *Group, text: []const u8) !void {
    try drawable_text.append(self.allocator, &group.log, text);
    try keepLast(self.allocator, &group.log);
}

fn sayFmt(self: *ChatPane, group: *Group, comptime format: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(self.allocator, format, args);
    defer self.allocator.free(text);
    try say(self, group, text);
}

/// The log's last `max_log_bytes` or so, from a whole line, after an ellipsis.
fn keepLast(allocator: Allocator, log: *std.ArrayList(u8)) !void {
    if (log.items.len <= max_log_bytes) return;
    var cut = log.items.len - max_log_bytes / 2;
    if (std.mem.indexOfScalarPos(u8, log.items, cut, '\n')) |newline| cut = newline + 1;
    try log.replaceRange(allocator, 0, cut, "…\n");
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

test {
    _ = @import("chat_subagents_tests.zig");
    _ = @import("chat_glyph_tests.zig");
}
