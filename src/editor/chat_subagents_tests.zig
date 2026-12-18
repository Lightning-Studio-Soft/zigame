//! Subagents in the chat (`chat_subagents.zig`): each one's group under its
//! `Agent` call, named by its lane, and the approval card that says its lane.
//! The events are the ones the Claude stream parser makes from L0's capture
//! (`agent/stream_tests.zig`); the lanes are real worktrees made through the
//! editor's own hooks (`lanes/hooks.zig`), with no workers.

const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const git_mod = @import("../history/git.zig");
const hooks_mod = @import("../lanes/hooks.zig");
const codex_lanes = @import("../lanes/codex_lanes.zig");
const conversation = @import("conversation.zig");
const chat_pane = @import("chat_pane.zig");
const chat_subagents = @import("chat_subagents.zig");
const server_mod = @import("../mcp/server.zig");
const lane_views = @import("lane_views.zig");
const demo_mod = @import("lane_views_demo.zig");
const preview_scene = @import("preview_scene.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const math = @import("../math/vec.zig");
const Patience = @import("../harness/patience.zig").Patience;
const FlyCamera = preview_scene.FlyCamera;

const ChatPane = chat_pane.ChatPane;
const Event = agent_mod.api.Event;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_agent = "aaa111";
const sky_agent = "bbb222";

const NoWorkers = struct {
    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };
    fn workers(self: *NoWorkers) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {}
    fn stop(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn status(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return .{};
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    hooks: *hooks_mod.Hooks,
    workers: NoWorkers = .{},
    pane: ChatPane,
    arena_state: std.heap.ArenaAllocator,

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "fox" });
        errdefer allocator.free(self.root);
        var project = try ops.Project.createWithOptions(allocator, self.root, "empty", "Fox", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try ops.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        self.workers = .{};
        self.session.lanes = .{ .workers = self.workers.workers() };
        self.hooks = try hooks_mod.Hooks.create(allocator, io, .{ .project_root = self.root, .ops = self.session.ops(), .router = null });
        errdefer self.hooks.destroy();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .claude) try allocator.dupe(u8, "C:/fake/zigame-subagents-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        self.agent = try session_mod.AgentSession.createWithAll(allocator, &self.session.project, .{ .provider = .claude }, discoveries);
        errdefer self.agent.destroy();
        self.agent.useLaneHooks(self.hooks);
        self.pane = ChatPane.initLive(allocator, self.session, self.agent);
        self.arena_state = .init(allocator);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.arena_state.deinit();
        self.pane.deinit();
        self.agent.destroy();
        self.hooks.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn fold(self: *Fixture, event: Event) !void {
        try self.pane.foldEventForTest(event);
    }

    /// Claude Code's `WorktreeCreate` for a subagent: its lane, made.
    fn makeLane(self: *Fixture, agent_id: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const body = try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":\"{s}\",\"hook_event_name\":\"WorktreeCreate\",\"name\":\"agent-{s}\"}}", .{ "x", agent_id });
        const reply = try self.hooks.answer(arena, "WorktreeCreate", body);
        try expectEqual(std.http.Status.ok, reply.status);
        return (try self.hooks.laneOfAgent(arena, agent_id)) orelse error.NoLane;
    }

    fn tool(self: *Fixture, id: []const u8) !*conversation.Tool {
        return self.pane.convo.toolById(id) orelse error.NoCard;
    }

    fn cards(self: *Fixture) usize {
        var count: usize = 0;
        for (self.pane.convo.entries.items) |entry| count += @intFromBool(entry == .tool);
        return count;
    }
};

fn news(parent: []const u8, agent_id: []const u8, what: agent_mod.api.SubagentWhat, text: []const u8) Event {
    return .{ .subagent = .{ .parent_id = parent, .agent_id = agent_id, .what = what, .text = text, .kind = if (what == .started) "lane" else "" } };
}

test "two lane subagents are two groups under their Agent calls, each named by its lane and its state, their calls and words inside, collapsed" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const fox_lane = try fixture.makeLane(fox_agent);
    const sky_lane = try fixture.makeLane(sky_agent);

    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox", .name = "Agent", .input_json = "{\"description\":\"Make the fox pack\",\"subagent_type\":\"lane\",\"prompt\":\"Work in your copy.\"}" } });
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_sky", .name = "Agent", .input_json = "{\"description\":\"Paint the sky\",\"subagent_type\":\"lane\",\"prompt\":\"Work in your copy.\"}" } });
    try fixture.fold(news("toolu_sky", sky_agent, .started, "Paint the sky"));
    // Each went on in the background: still working.
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fox", .content = "Async agent launched successfully.", .is_error = false, .async_launched = true } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_sky", .content = "Async agent launched successfully.", .is_error = false, .async_launched = true } });
    try expectEqual(@as(usize, 2), fixture.pane.subagents.working());
    {
        const fox = try fixture.tool("toolu_fox");
        try expectEqual(conversation.ToolStatus.running, fox.status);
        try expect(std.mem.startsWith(u8, fox.summary, "working · Make the fox pack"));
    }

    // Their own calls and words fold inside, never as cards of their own.
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox_1", .name = "mcp__zigame__spawn", .input_json = "{\"name\":\"fox\",\"lane\":\"x\"}", .parent_id = "toolu_fox" } });
    {
        const fox = try fixture.tool("toolu_fox");
        try expect(std.mem.endsWith(u8, fox.summary, " · spawn"));
    }
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fox_1", .content = "spawned entity 7 'fox'\nmore lines", .is_error = false, .parent_id = "toolu_fox" } });
    try fixture.fold(news("toolu_sky", sky_agent, .said, "Looking at the level first."));
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_sky_1", .name = "mcp__zigame__run_lua", .input_json = "{\"code\":\"x()\"}", .parent_id = "toolu_sky" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_sky_1", .content = "attempt to call a nil value (global 'x')", .is_error = true, .parent_id = "toolu_sky" } });
    try fixture.fold(news("toolu_fox", fox_agent, .done, "Made three foxes in the den."));
    try fixture.fold(news("toolu_sky", sky_agent, .failed, "Could not paint it."));
    try expectEqual(@as(usize, 2), fixture.cards());
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());

    const arena = fixture.arena_state.allocator();
    const fox = try fixture.tool("toolu_fox");
    try expectEqualStrings(try std.fmt.allocPrint(arena, "lane {s}", .{fox_lane}), fox.name);
    try expectEqual(conversation.ToolStatus.ok, fox.status);
    try expectEqualStrings("done · Make the fox pack", fox.summary);
    try expect(!fox.expanded);
    try expect(std.mem.indexOf(u8, fox.details, "▶ spawn ") != null);
    try expect(std.mem.indexOf(u8, fox.details, "  → spawned entity 7 'fox'\n") != null);
    try expect(std.mem.indexOf(u8, fox.details, "more lines") == null);
    try expect(std.mem.indexOf(u8, fox.details, "— done —\nMade three foxes in the den.") != null);

    const sky = try fixture.tool("toolu_sky");
    try expectEqualStrings(try std.fmt.allocPrint(arena, "lane {s}", .{sky_lane}), sky.name);
    try expectEqual(conversation.ToolStatus.failed, sky.status);
    try expectEqualStrings("failed · Paint the sky", sky.summary);
    try expect(std.mem.indexOf(u8, sky.details, "Looking at the level first.") != null);
    try expect(std.mem.indexOf(u8, sky.details, "  → failed: attempt to call a nil value") != null);
    try expect(!std.mem.eql(u8, fox_lane, sky_lane));
}

test "an agent that exits stops its groups still working, and a foreground subagent's answer ends its group" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    _ = try fixture.makeLane(fox_agent);
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fg", .name = "Agent", .input_json = "{\"description\":\"Check\",\"subagent_type\":\"Explore\",\"prompt\":\"Look.\"}" } });
    try fixture.fold(.{ .subagent = .{ .parent_id = "toolu_fg", .agent_id = "ccc333", .what = .started, .text = "Check the scene", .kind = "Explore" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fg", .content = "The scene has a fox.", .is_error = false } });
    const fg = try fixture.tool("toolu_fg");
    // Not a lane: the call keeps its own name.
    try expectEqualStrings("Agent", fg.name);
    try expectEqual(conversation.ToolStatus.ok, fg.status);
    try expect(std.mem.indexOf(u8, fg.details, "— result —\nThe scene has a fox.") != null);

    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox", .name = "Agent", .input_json = "{}" } });
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fox", .content = "Async agent launched successfully.", .is_error = false, .async_launched = true } });
    try fixture.fold(.{ .exited = .{ .code = 1 } });
    const fox = try fixture.tool("toolu_fox");
    try expectEqual(conversation.ToolStatus.failed, fox.status);
    try expect(std.mem.indexOf(u8, fox.details, "stopped: the agent exited") != null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
}

test "a tool's answer with tabs and colour codes shows neither in its own card nor in its lane's log" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    _ = try fixture.makeLane(fox_agent);
    const answer = "\x1b[32m1\tpassed\x1b[0m\r\n2\tskipped";
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_test", .name = "Bash", .input_json = "{\"command\":\"make test\"}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_test", .content = answer, .is_error = false } });
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_write", .name = "Write", .input_json = "{\"file_path\":\"Makefile\",\"content\":\"all:\\n\\techo\"}" } });
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox", .name = "Agent", .input_json = "{}" } });
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    try fixture.fold(news("toolu_fox", fox_agent, .said, answer));
    try expect(std.mem.endsWith(u8, (try fixture.tool("toolu_test")).details, "— result —\n1  passed\n2  skipped"));
    try expect(std.mem.endsWith(u8, (try fixture.tool("toolu_write")).details, "all:\n  echo"));
    try expect(std.mem.endsWith(u8, (try fixture.tool("toolu_fox")).details, "\n1  passed\n2  skipped\n"));
}

/// One call on the approve bridge, on its own thread (it waits for the card).
const BridgeCall = struct {
    agent: *session_mod.AgentSession,
    tool_name: []const u8,
    input_json: []const u8,
    tool_use_id: []const u8,
    /// The lane the bridge's connection belongs to (a Codex lane session's).
    lane: []const u8 = "",
    reply: ?[]u8 = null,
    /// The bridge answered (or refused) the call.
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BridgeCall) void {
        defer self.done.store(true, .release);
        const handler = self.agent.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool_name, .input_json = self.input_json, .tool_use_id = self.tool_use_id, .lane = self.lane }) catch null;
    }
};

/// Ask on the bridge, fold the card the chat gets, answer it no, and return
/// the card's title and Always words (in the fixture's arena).
const Asked = struct { title: []const u8, always: []const u8 };

fn askOnCard(fixture: *Fixture, call: *BridgeCall) !Asked {
    const thread = try std.Thread.spawn(.{}, BridgeCall.run, .{call});
    var answered = false;
    defer {
        // A test that failed before the answer lets the bridge go.
        if (!answered) switch (fixture.agent.host) {
            inline else => |host| host.pending.cancelAll(),
        };
        thread.join();
        if (call.reply) |reply| allocator.free(reply);
    }
    // The card however long the bridge's thread takes; a call that ends
    // without one fails.
    var patience: Patience = .start(io, "the approval card on the bridge");
    while (true) {
        const ended = call.done.load(.acquire);
        const events = try fixture.agent.poll(allocator);
        defer fixture.agent.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| {
                try fixture.fold(event);
                const entries = fixture.pane.convo.entries.items;
                const approval = entries[entries.len - 1].approval;
                const arena = fixture.arena_state.allocator();
                const said: Asked = .{ .title = try arena.dupe(u8, approval.title), .always = try arena.dupe(u8, approval.always) };
                try fixture.agent.answerPermission(request.id, .{ .deny = .{ .message = "not now" } });
                answered = true;
                return said;
            },
            else => {},
        };
        if (ended) return error.NoCard;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

test "an approval for a lane's call says which lane, and Always allow says it covers every copy" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const fox_lane = try fixture.makeLane(fox_agent);
    const sky_lane = try fixture.makeLane(sky_agent);
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox", .name = "Agent", .input_json = "{}" } });
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    const arena = fixture.arena_state.allocator();

    // A call of the fox lane's own (its Bash, which no hook stamps).
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox_bash", .name = "Bash", .input_json = "{\"command\":\"ls\"}", .parent_id = "toolu_fox" } });
    var bash: BridgeCall = .{ .agent = fixture.agent, .tool_name = "Bash", .input_json = "{\"command\":\"ls\"}", .tool_use_id = "toolu_fox_bash" };
    const asked_bash = try askOnCard(fixture, &bash);
    try expect(std.mem.indexOf(u8, asked_bash.title, try std.fmt.allocPrint(arena, "(lane {s})?", .{fox_lane})) != null);
    try expect(std.mem.startsWith(u8, asked_bash.title, "Allow "));

    // A zigame call the PreToolUse hook stamped for the sky lane.
    const pre = try std.fmt.allocPrint(arena, "{{\"agent_id\":\"{s}\",\"agent_type\":\"lane\",\"tool_name\":\"mcp__zigame__spawn\",\"tool_input\":{{\"name\":\"cloud\"}},\"tool_use_id\":\"toolu_sky_spawn\"}}", .{sky_agent});
    _ = try fixture.hooks.answer(arena, "PreToolUse", pre);
    var spawn: BridgeCall = .{ .agent = fixture.agent, .tool_name = "mcp__zigame__spawn", .input_json = "{\"name\":\"cloud\"}", .tool_use_id = "toolu_sky_spawn" };
    const asked_spawn = try askOnCard(fixture, &spawn);
    try expect(std.mem.indexOf(u8, asked_spawn.title, try std.fmt.allocPrint(arena, "(lane {s})?", .{sky_lane})) != null);
    try expect(std.mem.endsWith(u8, asked_spawn.always, ", in the main copy and every lane"));

    // The main copy's own call names no lane.
    var main_call: BridgeCall = .{ .agent = fixture.agent, .tool_name = "mcp__zigame__spawn", .input_json = "{\"name\":\"rock\"}", .tool_use_id = "toolu_main" };
    const asked_main = try askOnCard(fixture, &main_call);
    try expect(std.mem.indexOf(u8, asked_main.title, "(lane ") == null);
    try expect(std.mem.indexOf(u8, asked_main.always, "every lane") == null);
}

test "an approval asked on a Codex lane session's own connection says its lane" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    // The session's PermissionRequest hook calls `approve` with its lane's
    // token: the server names the lane, nothing in the chat has to.
    var spawn: BridgeCall = .{ .agent = fixture.agent, .tool_name = "zigame__spawn", .input_json = "{\"name\":\"cloud\"}", .tool_use_id = "call_sky", .lane = "sky" };
    const asked = try askOnCard(fixture, &spawn);
    try expect(std.mem.indexOf(u8, asked.title, "(lane sky)?") != null);
    try expect(std.mem.endsWith(u8, asked.always, ", in the main copy and every lane"));
}

test "under Codex, a lane_agent call is its lane's group from the call on, and one that made no copy fails it, saying why" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.fold(.{ .tool_use = .{ .id = "call_sky", .name = codex_lanes.call_name, .input_json = "{\"description\":\"Paint the sky\",\"prompt\":\"Paint it.\"}" } });
    {
        const sky = try fixture.tool("call_sky");
        try expectEqualStrings("lane (starting)", sky.name);
        try expectEqualStrings("working · Paint the sky", sky.summary);
    }
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "call_sky", .content = "No lane: the project has no checkpoint yet, and a lane is made from the last one.", .is_error = true } });
    const sky = try fixture.tool("call_sky");
    try expectEqualStrings("lane (no copy)", sky.name);
    try expectEqual(conversation.ToolStatus.failed, sky.status);
    try expect(std.mem.startsWith(u8, sky.summary, "failed · Paint the sky · no copy: the project has no checkpoint yet"));
    try expect(std.mem.indexOf(u8, sky.details, "Nothing ran on the main copy.") != null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
}

// ─── Names from the task, a copy not made, and the lane views (lanechat) ───

/// The main agent's `Agent` call for a `lane` subagent, as its card's input.
fn laneInput(arena: std.mem.Allocator, task: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"description\":{f},\"subagent_type\":\"lane\",\"prompt\":\"Work in your copy.\",\"run_in_background\":true}}", .{std.json.fmt(task, .{})});
}

/// The same call through the hooks (`PreToolUse`, then `WorktreeCreate` for
/// subagent `agent_id`), as Claude Code posts them: the reply to the second.
fn startLane(fixture: *Fixture, id: []const u8, task: []const u8, agent_id: []const u8) !server_mod.HookReply {
    const arena = fixture.arena_state.allocator();
    // Every string JSON-quoted: a Windows root (`D:\Dev\...`) is not JSON
    // between bare quotes.
    const pre = try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":{f},\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Agent\",\"tool_input\":{s},\"tool_use_id\":{f}}}", .{ std.json.fmt(fixture.root, .{}), try laneInput(arena, task), std.json.fmt(id, .{}) });
    _ = try fixture.hooks.answer(arena, "PreToolUse", pre);
    try fixture.fold(.{ .tool_use = .{ .id = id, .name = "Agent", .input_json = try laneInput(arena, task) } });
    const body = try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":{f},\"hook_event_name\":\"WorktreeCreate\",\"name\":\"agent-{s}\"}}", .{ std.json.fmt(fixture.root, .{}), agent_id });
    return fixture.hooks.answer(arena, "WorktreeCreate", body);
}

test "a lane's group opens with its Agent call and is named from its task's copy before any news; a copy never made leaves it failed, saying why" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const arena = fixture.arena_state.allocator();
    // A copy zigame cannot make: where the copies go is a file.
    const worktrees = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(worktrees).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = worktrees, .data = "not a folder" });
    const refused = try startLane(fixture, "toolu_sky", "Paint the sky", sky_agent);
    try expectEqual(std.http.Status.internal_server_error, refused.status);
    {
        // Its group, from the call on: no subagent news will ever come.
        const sky = try fixture.tool("toolu_sky");
        try expectEqualStrings("lane (starting)", sky.name);
        try expectEqualStrings("working · Paint the sky", sky.summary);
    }
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_sky", .content = "WorktreeCreate hook failed: http://127.0.0.1:1/hooks/WorktreeCreate: HTTP 500 from http://127.0.0.1:1/hooks/WorktreeCreate", .is_error = true } });
    const sky = try fixture.tool("toolu_sky");
    try expectEqualStrings("lane (no copy)", sky.name);
    try expectEqual(conversation.ToolStatus.failed, sky.status);
    try expect(std.mem.startsWith(u8, sky.summary, "failed · Paint the sky · no copy: "));
    try expect(std.mem.indexOf(u8, sky.summary, "git could not do it") != null);
    try expect(std.mem.indexOf(u8, sky.details, "— failed: no copy of the project was made: ") != null);
    try expect(std.mem.indexOf(u8, sky.details, "Nothing ran on the main copy.") != null);
    // The CLI's own words stay under it.
    try expect(std.mem.indexOf(u8, sky.details, "HTTP 500") != null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
    try expect(fixture.pane.subagents.laneOfCard("toolu_sky") == null);

    // A folder again: the next copy is made, and its group knows it by its
    // call before the subagent's first news.
    try std.Io.Dir.deleteFileAbsolute(io, worktrees);
    const made = try startLane(fixture, "toolu_fox", "Make the fox pack", fox_agent);
    try expectEqual(std.http.Status.ok, made.status);
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fox", .content = "Async agent launched successfully.", .is_error = false, .async_launched = true } });
    try expectEqualStrings("lane make-the-fox-pack", (try fixture.tool("toolu_fox")).name);
    try expectEqualStrings("make-the-fox-pack", fixture.pane.subagents.laneOfCard("toolu_fox").?.lane);
    try expectEqualStrings(chat_subagents.view_tags[1], fixture.pane.subagents.laneOfCard("toolu_fox").?.view_tag.?);
}

/// Ask on the bridge and fold the card the chat gets, leaving it open: its
/// request id, and the thread waiting for the answer.
const OpenCard = struct { thread: std.Thread, request_id: []const u8 };

fn openOnCard(fixture: *Fixture, call: *BridgeCall) !OpenCard {
    const thread = try std.Thread.spawn(.{}, BridgeCall.run, .{call});
    errdefer {
        switch (fixture.agent.host) {
            inline else => |host| host.pending.cancelAll(),
        }
        thread.join();
        if (call.reply) |reply| allocator.free(reply);
        call.reply = null;
    }
    // The card however long the bridge's thread takes; a call that ends
    // without one fails.
    var patience: Patience = .start(io, "the approval card on the bridge");
    while (true) {
        const ended = call.done.load(.acquire);
        const events = try fixture.agent.poll(allocator);
        defer fixture.agent.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| {
                try fixture.fold(event);
                return .{ .thread = thread, .request_id = try fixture.arena_state.allocator().dupe(u8, request.id) };
            },
            else => {},
        };
        if (ended) return error.NoCard;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

test "joined with the lane views: a group's card open marks its view waiting for you, then done or failed; View focuses its view; Ask about this copy fills the composer" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const arena = fixture.arena_state.allocator();
    const named = [_]demo_mod.Lane{ .{ .name = "make-the-fox-pack" }, .{ .name = "paint-the-sky" } };
    const views = try demo_mod.uiDumpViewsWith(allocator, io, fixture.root, &named);
    defer views.destroy(null);
    views.sync(null, 0, FlyCamera.lookingAt(math.vec3(4, 3, 6), math.vec3(0, 0, 0)));
    try expectEqual(@as(usize, 3), views.viewCount());

    try expectEqual(std.http.Status.ok, (try startLane(fixture, "toolu_fox", "Make the fox pack", fox_agent)).status);
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    try expectEqual(std.http.Status.ok, (try startLane(fixture, "toolu_sky", "Paint the sky", sky_agent)).status);
    try fixture.fold(news("toolu_sky", sky_agent, .started, "Paint the sky"));
    fixture.pane.joinLaneViews(views);
    // Working, whether or not a call runs right now.
    try expectEqual(@as(?lane_views.grid.Mark, .working), views.marks.get("make-the-fox-pack"));

    // The fox lane's call waits on a card.
    const pre = try std.fmt.allocPrint(arena, "{{\"agent_id\":\"{s}\",\"agent_type\":\"lane\",\"tool_name\":\"mcp__zigame__set_art_style\",\"tool_input\":{{\"style\":\"toon\"}},\"tool_use_id\":\"toolu_fox_style\"}}", .{fox_agent});
    _ = try fixture.hooks.answer(arena, "PreToolUse", pre);
    var style: BridgeCall = .{ .agent = fixture.agent, .tool_name = "mcp__zigame__set_art_style", .input_json = "{\"style\":\"toon\",\"lane\":\"make-the-fox-pack\"}", .tool_use_id = "toolu_fox_style" };
    const card = try openOnCard(fixture, &style);
    fixture.pane.joinLaneViews(views);
    try expectEqual(@as(?lane_views.grid.Mark, .waiting), views.marks.get("make-the-fox-pack"));
    try expectEqual(lane_views.grid.State.waiting, views.stateOf(views.rowOf(1).?));
    try expectEqual(@as(?lane_views.grid.Mark, .working), views.marks.get("paint-the-sky"));
    // Answered: no longer waiting.
    for (fixture.pane.convo.entries.items) |*entry| switch (entry.*) {
        .approval => |*approval| if (std.mem.eql(u8, approval.request_id, card.request_id)) {
            approval.choice = .deny;
        },
        else => {},
    };
    try fixture.agent.answerPermission(card.request_id, .{ .deny = .{ .message = "not now" } });
    card.thread.join();
    if (style.reply) |reply| allocator.free(reply);
    fixture.pane.joinLaneViews(views);
    try expectEqual(@as(?lane_views.grid.Mark, .working), views.marks.get("make-the-fox-pack"));
    try expectEqual(@as(usize, 0), fixture.pane.subagents.asking.items.len);

    try fixture.fold(news("toolu_fox", fox_agent, .done, "Three foxes."));
    try fixture.fold(news("toolu_sky", sky_agent, .failed, "No sky."));
    fixture.pane.joinLaneViews(views);
    try expectEqual(@as(?lane_views.grid.Mark, .done), views.marks.get("make-the-fox-pack"));
    try expectEqual(@as(?lane_views.grid.Mark, .failed), views.marks.get("paint-the-sky"));

    // View: the group's lane's view takes the focus; a lane with none says so.
    fixture.pane.subagents.wantView(allocator, "paint-the-sky");
    fixture.pane.joinLaneViews(views);
    try expectEqual(@as(usize, 2), views.focus);
    fixture.pane.subagents.wantView(allocator, "gone");
    fixture.pane.joinLaneViews(views);
    try expectEqual(@as(usize, 2), views.focus);
    const last = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1];
    try expectEqualStrings("lane gone has no view now (it was removed?)", last.system.text);

    // Ask about this copy (the views' ⋯), once.
    views.ask_about.set("paint-the-sky");
    views.ask_fresh = true;
    fixture.pane.joinLaneViews(views);
    try expectEqualStrings("@paint-the-sky ", std.mem.sliceTo(&fixture.pane.composer_buffer, 0));
    fixture.pane.joinLaneViews(views);
    try expectEqualStrings("@paint-the-sky ", std.mem.sliceTo(&fixture.pane.composer_buffer, 0));
}

/// A new 3-D project in `tmp`, open, with its scene loaded.
pub fn sandboxSession(tmp: *std.testing.TmpDir) !*ops.Session {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Groups", .{ .git = false });
    project.deinit();
    const session = try ops.Session.open(allocator, blocking_io.io(), root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    return session;
}

/// A lane's group as the chat holds it once its copy is known.
fn seedGroup(pane: *ChatPane, id: []const u8, lane: []const u8, task: []const u8, state: chat_subagents.State, summary: []const u8) !void {
    const owner = pane.allocator;
    const group = try owner.create(chat_subagents.Group);
    group.* = .{ .parent_id = try owner.dupe(u8, id), .kind = try owner.dupe(u8, "lane"), .lane = try owner.dupe(u8, lane), .task = try owner.dupe(u8, task), .state = state };
    try pane.subagents.items.append(owner, group);
    try pane.convo.append(.{ .tool = .{
        .name = try pane.convo.ownFmt("lane {s}", .{lane}),
        .raw_name = "Agent",
        .id = id,
        .summary = summary,
        .status = switch (state) {
            .working => .running,
            .done => .ok,
            .failed => .failed,
        },
    } });
}

test "a lane set to work again by a message is working until it ends, and the turn Claude Code starts itself then is a running one" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const lane = try fixture.makeLane(fox_agent);
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_fox", .name = "Agent", .input_json = "{\"description\":\"Make the fox pack\",\"subagent_type\":\"lane\",\"prompt\":\"Work in your copy.\"}" } });
    try fixture.fold(news("toolu_fox", fox_agent, .started, "Make the fox pack"));
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_fox", .content = "Async agent launched successfully.", .is_error = false, .async_launched = true } });
    const ended: Event = .{ .result = .{ .ok = true, .text = "", .num_turns = 1, .cost_usd = 0.1, .duration_ms = 5, .session_id = "s" } };
    try fixture.fold(ended);
    try expect(!fixture.pane.isBusy());
    try fixture.fold(news("toolu_fox", fox_agent, .done, "The pack is made."));
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
    // Its news is the lane's, not a turn of the main agent's.
    try expect(!fixture.pane.isBusy());

    // The turn nobody sent: its first call says it runs.
    try fixture.fold(.{ .tool_use = .{ .id = "toolu_send", .name = "SendMessage", .input_json = "{\"to\":\"" ++ fox_agent ++ "\",\"summary\":\"Dress the pack\",\"message\":\"Go on.\"}" } });
    try expect(fixture.pane.isBusy());
    try fixture.fold(news("toolu_send", fox_agent, .started, "Make the fox pack"));
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "toolu_send", .content = "Resuming agent", .is_error = false, .async_launched = true } });
    try expectEqual(@as(usize, 1), fixture.pane.subagents.working());
    const card = try fixture.tool("toolu_send");
    try expectEqual(conversation.ToolStatus.running, card.status);
    try expect(std.mem.endsWith(u8, card.name, lane));
    try fixture.fold(ended);
    try expect(!fixture.pane.isBusy());
}

test "a long session's lane groups, more than there are tags for, never share a View tag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();
    var run = try ui_dump.Run.openWith(allocator, session, .chat, .{ .scale = 1 });
    defer run.deinit();
    try run.settle(ui_dump.Run.settle_frames);
    const pane = &run.scene.chat;
    // The last ones are in view (the chat follows its end).
    for (0..chat_subagents.view_tags.len + 4) |index| {
        const id = try pane.convo.ownFmt("toolu_lane_{d}", .{index});
        try seedGroup(pane, id, "make-the-fox-pack", "Make the fox pack", .done, "done · Make the fox pack");
    }
    try run.settle(ui_dump.Run.settle_frames);
    var dump = try run.capture(allocator);
    defer dump.deinit();
    var seen: [chat_subagents.view_tags.len]usize = @splat(0);
    for (dump.frame.widgets) |widget| for (chat_subagents.view_tags, 0..) |tag, index| {
        if (std.mem.eql(u8, widget.tag, tag)) seen[index] += 1;
    };
    for (seen) |count| try expect(count <= 1);
}

test "a lane's group row (its colour, the card, View) passes the lint at 1.0 and 1.75, View on the card's header line and inside the column (pictures with ZIGAME_LANE_VIEWS_SHOTS=<folder>)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();

    const folder: ?[]const u8 = if (std.c.getenv("ZIGAME_LANE_VIEWS_SHOTS")) |value| std.mem.span(value) else null;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try ui_dump.Run.openWith(allocator, session, .chat, .{ .scale = scale });
        defer run.deinit();
        try run.settle(ui_dump.Run.settle_frames);
        const pane = &run.scene.chat;
        try seedGroup(pane, "toolu_fox", "make-the-fox-pack", "Make the fox pack", .working, "working · Make the fox pack · set_art_style");
        try seedGroup(pane, "toolu_sky", "paint-the-sky", "Paint the sky", .done, "done · Paint the sky");
        try run.settle(ui_dump.Run.settle_frames);

        var dump = try run.capture(allocator);
        defer dump.deinit();
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        if (findings.items.len > 0) {
            var report: std.Io.Writer.Allocating = .init(allocator);
            defer report.deinit();
            try ui_lint.writeReport(&findings, dump.frame, &report.writer);
            std.debug.print("chat with lane groups at {d}:\n{s}", .{ scale, report.written() });
        }
        try expectEqual(@as(usize, 0), findings.items.len);

        // View and the lane's dot: in the column, on the centre line of
        // their card's header (the row holds the collapsed card).
        const column = widgetBy(dump.frame, "", "chat_pane.zig") orelse return error.NoColumn;
        for (chat_subagents.view_tags[0..2]) |tag| {
            const view = widgetBy(dump.frame, tag, "") orelse return error.NoView;
            try expect(view.physical.x >= column.physical.x and view.physical.x + view.physical.w <= column.physical.x + column.physical.w + 0.5);
            const row_index = dump.frame.widgets[view.parent.?].parent.?;
            const row = dump.frame.widgets[row_index];
            const centre = row.physical.y + row.physical.h / 2;
            try expect(@abs(view.physical.y + view.physical.h / 2 - centre) <= 1);
            var dots: usize = 0;
            for (dump.frame.widgets) |widget| {
                if ((widget.parent orelse continue) != row_index or !widget.background or widget.physical.w > 16 * scale) continue;
                dots += 1;
                try expect(@abs(widget.physical.y + widget.physical.h / 2 - centre) <= 1);
            }
            try expectEqual(@as(usize, 1), dots);
        }

        if (folder) |dir| {
            var image = try run.shot(allocator);
            defer image.deinit(allocator);
            var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrint(&name_buffer, "{s}/chat-lane-groups@{d:.2}.png", .{ dir, scale });
            try ui_dump.writeShot(allocator, image, path);
            std.debug.print("wrote {s}\n", .{path});
        }
    }
}

/// The first widget with `tag`, or else the first made in `src_file`.
fn widgetBy(frame: ui_lint.Frame, tag: []const u8, src_file: []const u8) ?ui_lint.Widget {
    for (frame.widgets) |widget| {
        if (tag.len > 0 and std.mem.eql(u8, widget.tag, tag)) return widget;
        if (tag.len == 0 and std.mem.endsWith(u8, widget.src_file, src_file)) return widget;
    }
    return null;
}

/// The shell's frame with the chat and the views joined first, as
/// `shell.Shell.draw` joins them.
const Joined = struct {
    run: *ui_dump.Run,

    pub fn draw(self: Joined) void {
        self.run.scene.chat.joinLaneViews(self.run.scene.preview.lane_views.?);
        self.run.drawBody();
    }

    fn click(self: Joined, name: []const u8) !void {
        const tagged = self.run.harness.window().tags.get(name) orelse return error.TagNotFound;
        const middle = tagged.rect.center();
        try self.run.harness.clickAt(self, middle.x, middle.y);
        try self.run.harness.settle(self, 2);
    }

    /// As a hand clicks: frames pass between the press and the release.
    fn slowClick(self: Joined, name: []const u8) !void {
        const harness = &self.run.harness;
        for ([_]enum { move, press, release }{ .move, .press, .release }) |step| {
            try harness.open();
            errdefer if (harness.encoder != null) harness.close() catch {};
            switch (step) {
                .move => try harness.moveToTag(name),
                .press => try harness.press(),
                .release => try harness.release(),
            }
            self.draw();
            try harness.close();
            try harness.settle(self, 2);
        }
    }

    fn typed(self: Joined, text: []const u8) !void {
        try self.run.harness.open();
        errdefer if (self.run.harness.encoder != null) self.run.harness.close() catch {};
        try self.run.harness.typeText(text);
        self.draw();
        try self.run.harness.close();
    }

    fn composer(self: Joined) []const u8 {
        return std.mem.sliceTo(&self.run.scene.chat.composer_buffer, 0);
    }
};

test "Ask about this copy puts the keyboard in the composer: the words typed next follow the lane's name, after a half-written message too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();

    var run = try ui_dump.Run.openWith(allocator, session, .views, .{});
    defer run.deinit();
    const shell: Joined = .{ .run = &run };
    const lane = run.scene.preview.lane_views.?.rows.items[0].name.slice();

    // The person is in the lane's view, then asks from its menu and types.
    try shell.click(lane_views.cell_tags[1]);
    try shell.click(lane_views.menu_tags[1]);
    try shell.click(lane_views.menu_ask_tag);
    try shell.typed("make it jump");
    var wanted: [128]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&wanted, "@{s} make it jump", .{lane}), shell.composer());

    // Asked again with words already there: the name goes at their end, and
    // so does what is typed next.
    try shell.click(lane_views.cell_tags[1]);
    try shell.click(lane_views.menu_tags[1]);
    try shell.click(lane_views.menu_ask_tag);
    try shell.typed("higher");
    try expectEqualStrings(try std.fmt.bufPrint(&wanted, "@{s} make it jump @{s} higher", .{ lane, lane }), shell.composer());

    // And with a hand's clicks, a few frames long.
    try shell.slowClick(lane_views.cell_tags[1]);
    try shell.slowClick(lane_views.menu_tags[1]);
    try shell.slowClick(lane_views.menu_ask_tag);
    try shell.run.harness.settle(shell, 6);
    try shell.typed("now");
    try expectEqualStrings(try std.fmt.bufPrint(&wanted, "@{s} make it jump @{s} higher @{s} now", .{ lane, lane, lane }), shell.composer());
}

/// Codex 0.178 through `codex app-server`: two sub-agents at once, the first
/// with a call of its own; the main agent waits for both, sends the first a
/// follow-up and waits again (`src/agent/codex_tests.zig` has the capture's story).
const codex_app_collab = @embedFile("../agent/fixtures/codex_app_collab.jsonl");

test "Codex 0.178's sub-agents are cards as Claude Code's are: two at once, each its task, steps, words and end, and a follow-up works the card again" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const codex = agent_mod.codex;
    var progress: codex.TextProgress = .{};
    defer progress.deinit(allocator);
    var resumed: usize = 0;
    var lines = std.mem.splitScalar(u8, codex_app_collab, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
        var events: std.ArrayList(Event) = .empty;
        defer {
            for (events.items) |event| codex.freeEvent(allocator, event);
            events.deinit(allocator);
        }
        try codex.parseLine(allocator, line, &progress, allocator, 0, "", &events);
        for (events.items) |event| {
            try fixture.fold(event);
            if (event == .tool_use and std.mem.eql(u8, event.tool_use.parent_id, "call_spawn_a") and
                std.mem.endsWith(u8, event.tool_use.name, "list_entities"))
            {
                // While it works, its card says so with its last step; the
                // other is still working too.
                const working = try fixture.tool("call_spawn_a");
                try expectEqual(conversation.ToolStatus.running, working.status);
                try expect(std.mem.startsWith(u8, working.summary, "working · SUBAGENT-A: count the cubes in the scene."));
                try expect(std.mem.indexOf(u8, working.summary, "list_entities") != null);
                try expectEqual(@as(usize, 2), fixture.pane.subagents.working());
            }
            if (event == .subagent and event.subagent.what == .resumed) {
                // The follow-up: the first card works again, the second stays done.
                resumed += 1;
                try expectEqual(conversation.ToolStatus.running, (try fixture.tool("call_spawn_a")).status);
                try expectEqual(conversation.ToolStatus.ok, (try fixture.tool("call_spawn_b")).status);
                try expectEqual(@as(usize, 1), fixture.pane.subagents.working());
            }
        }
    }
    try expectEqual(@as(usize, 1), resumed);

    // Two cards in the main chat, the two `spawn_agent` calls: every other
    // step folds into one of them.
    try expectEqual(@as(usize, 2), fixture.cards());
    const first = try fixture.tool("call_spawn_a");
    const second = try fixture.tool("call_spawn_b");
    try expectEqual(conversation.ToolStatus.ok, first.status);
    try expectEqual(conversation.ToolStatus.ok, second.status);
    try expect(std.mem.startsWith(u8, first.summary, "done · SUBAGENT-A: count the cubes in the scene."));
    try expect(std.mem.startsWith(u8, second.summary, "done · SUBAGENT-B: count the lights in the scene."));
    // The first card's log, in order: its task, its own call, its words, the
    // main agent's wait and follow-up, the agent taking it up (its own turn
    // begins), its new words, its end.
    var at: usize = 0;
    for ([_][]const u8{ "SUBAGENT-A: count the cubes", "list_entities", "Two cubes.", "wait_agent", "send_input", "— follow-up —", "And one light.", "— done —" }) |part| {
        const found = std.mem.indexOfPos(u8, first.details, at, part) orelse {
            std.debug.print("not found after {d}: {s}\nlog:\n{s}\n", .{ at, part, first.details });
            return error.TestExpectedEqual;
        };
        at = found + part.len;
    }
    // The second's log has its own words and wait, and nothing of the first's.
    try expect(std.mem.indexOf(u8, second.details, "One light.") != null);
    try expect(std.mem.indexOf(u8, second.details, "wait_agent") != null);
    try expect(std.mem.indexOf(u8, second.details, "list_entities") == null);
    try expect(std.mem.indexOf(u8, second.details, "Two cubes.") == null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
}
