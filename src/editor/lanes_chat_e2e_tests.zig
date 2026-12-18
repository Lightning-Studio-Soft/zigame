//! **Claude Code's subagents as lanes, end to end** (L1's
//! proof): the editor as `ProjectRuntime` wires it — a session, real `zigame
//! worker` processes, the lane hooks on the MCP server, the agent session
//! spawning a stand-in Claude Code with the lane type and the hooks, and the
//! live chat — and a scripted model that starts two background `lane`
//! subagents the way Claude Code does (`gate16/agent.zig` →
//! `playSubagents`). No paid turn.
//!
//! What it shows: both lanes appear (made by `WorktreeCreate`, named from
//! their tasks); each subagent's zigame call carries its own lane (stamped by
//! `PreToolUse`) and changes only its own copy; `SubagentStop` leaves a
//! checkpoint in each; the chat shows two groups and no spinner; every
//! turn's cost is counted; the main copy is untouched. With the lane views
//! (lanechat): a card open in one lane marks its view waiting for you, a
//! group's View focuses its view, and both end done. A copy zigame cannot
//! make fails its `Agent` call, runs nothing, leaves the main checkout as it
//! was and says why in the chat. Then a long call in one lane's worker while
//! the main copy and the other lane answer. In a plan turn, a lane subagent
//! the turn waits for writes in its copy, while its write outside the copy and
//! the main agent's are refused (`playLane`).
//!
//! Every worker's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const builtin = @import("builtin");
const lane_paths = @import("lane_paths");
/// The zigame this build made; a build without one skips these tests.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const agent_mod = @import("../agent/agent.zig");
const agent_session = @import("agent_session.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const mcp = @import("../mcp/server.zig");
const workers_mod = @import("../lanes/workers.zig");
const hooks_mod = @import("../lanes/hooks.zig");
const lane_mod = @import("../lanes/lane.zig");
const blocking_io = @import("../util/blocking_io.zig");
const stand_in = @import("gate16/agent.zig");
const Patience = @import("../harness/patience.zig").Patience;
const chat_pane = @import("chat_pane.zig");
const chat_composer = @import("chat_composer.zig");
const conversation = @import("conversation.zig");
const chat_followups = @import("chat_followups.zig");
const lane_views = @import("lane_views.zig");
const preview_scene = @import("preview_scene.zig");
const math = @import("../math/vec.zig");

const AgentSession = agent_session.AgentSession;
const ChatPane = chat_pane.ChatPane;
const LaneViews = lane_views.LaneViews;
const FlyCamera = preview_scene.FlyCamera;
const Dir = std.Io.Dir;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const fox_agent = "a9ecf2e505c9c3d01";
const sky_agent = "a9ecf2e505c9c3d02";

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    root: []u8,
    cli_dir: []u8,
    mcp_url: []u8,
    environ: std.process.Environ.Map,
    session: *ops_mod.Session,
    workers: *workers_mod.Workers,
    hooks: *hooks_mod.Hooks,
    agent: *AgentSession,
    server: *mcp.Server,
    pane: ChatPane,
    model: stand_in.Model,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null) return error.SkipZigTest;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, "game" });
        errdefer allocator.free(self.root);
        self.cli_dir = try std.fs.path.join(allocator, &.{ self.base, "cli" });
        errdefer allocator.free(self.cli_dir);
        try Dir.cwd().createDirPath(io, self.cli_dir);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "Lanes", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;

        // Nothing of the workers' reaches this machine's own files.
        self.environ = try testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        try self.tmp.dir.createDirPath(io, "home");
        const home = try std.fs.path.join(allocator, &.{ self.base, "home" });
        defer allocator.free(home);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| try self.environ.put(name, home);
        for ([_][2][]const u8{
            .{ "ZIGAME_TRUSTED_PROJECTS", "trusted.json" },
            .{ "ZIGAME_PERMISSIONS", "permissions.json" },
            .{ "ZIGAME_EDITOR_SETTINGS", "settings.json" },
            .{ "ZIGAME_RECENT_PROJECTS", "recent.json" },
        }) |pair| {
            const path = try std.fs.path.join(allocator, &.{ home, pair[1] });
            defer allocator.free(path);
            try self.environ.put(pair[0], path);
        }
        try self.environ.put("ZIGAME_AUDIO", "none");

        // As `ProjectRuntime.open` wires it.
        self.session = try ops_mod.Session.open(allocator, blocking_io.io(), self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        // A call waits for its lane's worker to start however long that takes
        // (the copy's load and the renderer's on a busy machine).
        self.workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = zigame_exe.?, .environ = &self.environ, .quiet = true, .start_timeout_ms = std.math.maxInt(u32) });
        errdefer self.workers.destroy();
        self.session.lanes.workers = self.workers.laneWorkers();
        self.hooks = try hooks_mod.Hooks.create(allocator, io, .{ .project_root = self.session.project.root, .ops = self.session.threadSafeOps(), .router = self.workers.router() });
        errdefer self.hooks.destroy();

        const cli = try stand_in.writeStandIn(allocator, io, self.cli_dir);
        var discoveries: [agent_session.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .claude) cli else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        self.agent = try AgentSession.createWithAll(allocator, &self.session.project, .{ .provider = .claude }, discoveries);
        errdefer self.agent.destroy();
        self.agent.useLaneHooks(self.hooks);

        self.server = try mcp.Server.start(allocator, .{
            .port = 0,
            .io = io,
            .project_dir = self.session.project.root,
            .approve = self.agent.approveHandler(),
            .gate = self.agent.toolGate(),
            .lanes = self.workers.router(),
            .hooks = self.hooks.handler(),
        }, self.session.threadSafeOps());
        errdefer {
            self.session.mailbox.close();
            self.server.stop();
        }
        self.mcp_url = try self.server.url(allocator);
        errdefer allocator.free(self.mcp_url);
        try self.agent.setMcpUrl(self.mcp_url);
        try self.agent.spawn();
        self.pane = ChatPane.initLive(allocator, self.session, self.agent);
        self.arena_state = .init(allocator);
        // The model is the CLI: it posts its hooks where the editor's
        // `--settings` said, with the token its environment carries.
        self.model = .{
            .allocator = allocator,
            .io = io,
            .dir_path = self.cli_dir,
            .project_root = self.root,
            .mcp_url = self.mcp_url,
            .hooks_url = self.agent.hooks_url orelse return error.NoHooksUrl,
            .hooks_token = self.hooks.token(),
        };
    }

    fn deinit(self: *Fixture) void {
        var stop_dir = Dir.cwd().openDir(io, self.cli_dir, .{}) catch null;
        if (stop_dir) |*dir| {
            dir.writeFile(io, .{ .sub_path = stand_in.stop_file, .data = "stop" }) catch {};
            dir.close(io);
        }
        self.agent.host.claude.pending.cancelAll();
        self.model.abandon();
        self.agent.stop();
        self.session.mailbox.close();
        self.server.stop();
        self.workers.destroy();
        self.pane.deinit();
        self.hooks.destroy();
        self.agent.destroy();
        self.arena_state.deinit();
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.mcp_url);
        allocator.free(self.cli_dir);
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// One frame: the mailbox (the hooks' and the calls' ops), then the
    /// agent's events into the chat.
    fn frame(self: *Fixture) !void {
        _ = self.session.pump();
        self.pane.pumpAgent();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }

    fn git(self: *Fixture, folder: []const u8, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = io, .root = folder };
        const out = try runner.output(allocator, args);
        defer allocator.free(out);
        return self.arena_state.allocator().dupe(u8, std.mem.trim(u8, out, " \t\r\n"));
    }

    fn laneFolder(self: *Fixture, lane: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena_state.allocator(), &.{ self.root, ".claude", "worktrees", lane });
    }

    /// Whether the model's turn is over and the chat has taken it in: `turns`
    /// turns counted and nothing busy, or the model failed (`join` says how).
    fn turnOver(self: *Fixture, turns: usize) bool {
        if (!self.model.finished()) return false;
        return self.model.failure != null or (self.pane.session_turns >= turns and !self.pane.busy);
    }

    /// Frames until `turnOver(turns)`, however long the stand-in, the hooks
    /// and the workers take.
    fn untilTurnOver(self: *Fixture, turns: usize) !void {
        var patience: Patience = .start(io, "the stand-in's turn to end");
        while (true) {
            try self.frame();
            if (self.turnOver(turns)) return;
            if (patience.due()) std.debug.print("  {d} turn(s) counted, busy {}\n", .{ self.pane.session_turns, self.pane.busy });
        }
    }

    /// One `tools/call` on the editor's MCP server, as the CLI makes it, the
    /// frames going on meanwhile (a main-copy call waits for the frame's
    /// mailbox); the text of its answer.
    fn call(self: *Fixture, arena: std.mem.Allocator, name: []const u8, arguments: []const u8) ![]const u8 {
        var pending: SlowCall = .{ .url = self.mcp_url, .name = name, .arguments = arguments, .arena = arena };
        const thread = try std.Thread.spawn(.{}, SlowCall.run, .{&pending});
        while (!pending.done.load(.acquire)) try self.frame();
        thread.join();
        if (pending.failed) return error.McpCallFailed;
        return pending.answer;
    }
};

fn callOn(arena: std.mem.Allocator, url: []const u8, name: []const u8, arguments: []const u8) ![]const u8 {
    const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, arguments });
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const fetched = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    });
    if (fetched.status != .ok) return error.McpHttpFailed;
    return response.written();
}

test "Claude Code's two background subagents are two lanes: each call reaches its own worker, each ends in a checkpoint, the chat shows two groups, and the main copy is untouched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the stand-in's shell: the Linux and macOS tiers
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const main_head = try fixture.git(fixture.root, &.{ "rev-parse", "HEAD" });
    // The main agent was told when to start lanes.
    const guide = try fixture.session.project.readFile(arena, agent_session.system_prompt_file, 1 << 20);
    try expect(std.mem.indexOf(u8, guide, agent_mod.claude.lane_guide) != null);

    // The CLI was started with the lane type, the hooks and the subagents' words.
    const subagents = [_]stand_in.Subagent{
        .{ .agent_id = fox_agent, .description = "Make the fox pack", .tools = &.{.{ .name = "spawn", .arguments = "{\"name\":\"Fox\",\"lane\":\"main\"}" }}, .words = "Three foxes in the den." },
        .{ .agent_id = sky_agent, .description = "Paint the sky", .tools = &.{.{ .name = "spawn", .arguments = "{\"name\":\"Cloud\"}" }}, .words = "The sky has a cloud." },
    };
    const actions = [_]stand_in.Action{.{ .subagents = &subagents }};
    const turn: stand_in.Turn = .{ .actions = &actions, .reply = "Two lanes are on it.", .total_cost_usd = 0.05, .duration_ms = 3000 };
    chat_composer.sendTurnAs(&fixture.pane, "Make the foxes and the sky, side by side", "Make the foxes and the sky, side by side", .normal);
    try fixture.model.start(&turn);

    try fixture.untilTurnOver(3);
    try fixture.model.join();
    try expectEqual(@as(@TypeOf(fixture.pane.session_turns), 3), fixture.pane.session_turns);
    try expectEqual(@as(usize, 0), fixture.model.tool_errors);

    // Both lanes appear, keyed by their subagents.
    const fox_lane = (try fixture.hooks.laneOfAgent(arena, fox_agent)) orelse return error.NoFoxLane;
    const sky_lane = (try fixture.hooks.laneOfAgent(arena, sky_agent)) orelse return error.NoSkyLane;
    const listed = try fixture.session.ops().laneLs(arena);
    try expectEqual(@as(usize, 2), listed.lanes.len);
    try expectEqualStrings(try fixture.laneFolder(fox_lane), fixture.model.worktreeOf(0));
    try expectEqualStrings(try fixture.laneFolder(sky_lane), fixture.model.worktreeOf(1));

    // Each call carried its own lane, whatever the model wrote.
    const stamped = fixture.model.stampedCalls();
    try expect(std.mem.indexOf(u8, stamped, try std.fmt.allocPrint(arena, "\"lane\":\"{s}\"", .{fox_lane})) != null);
    try expect(std.mem.indexOf(u8, stamped, try std.fmt.allocPrint(arena, "\"lane\":\"{s}\"", .{sky_lane})) != null);
    try expect(std.mem.indexOf(u8, stamped, "\"lane\":\"main\"") == null);
    // ...and reached its own worker: each copy has its own entity alone.
    const fox_entities = try fixture.call(arena, "list_entities", try std.fmt.allocPrint(arena, "{{\"lane\":\"{s}\"}}", .{fox_lane}));
    const sky_entities = try fixture.call(arena, "list_entities", try std.fmt.allocPrint(arena, "{{\"lane\":\"{s}\"}}", .{sky_lane}));
    const main_entities = try fixture.call(arena, "list_entities", "{}");
    try expect(std.mem.indexOf(u8, fox_entities, "Fox") != null and std.mem.indexOf(u8, fox_entities, "Cloud") == null);
    try expect(std.mem.indexOf(u8, sky_entities, "Cloud") != null and std.mem.indexOf(u8, sky_entities, "Fox") == null);
    try expect(std.mem.indexOf(u8, main_entities, "Fox") == null and std.mem.indexOf(u8, main_entities, "Cloud") == null);

    // SubagentStop left a checkpoint in each lane, under its task.
    try expectEqualStrings("agent: Make the fox pack", try fixture.git(try fixture.laneFolder(fox_lane), &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings("agent: Paint the sky", try fixture.git(try fixture.laneFolder(sky_lane), &.{ "log", "-1", "--format=%s" }));

    // The main copy: nothing of the lanes'. Its one new commit is the first
    // lane's `.gitignore` line, made once its copy existed (lanes/lane.zig,
    // `ignore_commit_subject`).
    const since = try std.fmt.allocPrint(arena, "{s}..HEAD", .{main_head});
    try expectEqualStrings(lane_mod.ignore_commit_subject, try fixture.git(fixture.root, &.{ "log", "--format=%s", since }));

    // The chat: one group per lane, done, collapsed; no call of theirs as a
    // card of its own; no spinner; every turn's cost counted.
    var groups: usize = 0;
    var cards: usize = 0;
    for (fixture.pane.convo.entries.items) |*entry| switch (entry.*) {
        .tool => |*tool| {
            cards += 1;
            if (!std.mem.startsWith(u8, tool.name, "lane ")) continue;
            groups += 1;
            try expectEqual(conversation.ToolStatus.ok, tool.status);
            try expect(!tool.expanded);
            try expect(std.mem.startsWith(u8, tool.summary, "done · "));
            try expect(std.mem.indexOf(u8, tool.details, "▶ spawn ") != null);
        },
        else => {},
    };
    try expectEqual(@as(usize, 2), groups);
    try expectEqual(@as(usize, 2), cards);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
    try expect(!fixture.pane.busy);
    try expect(@abs(fixture.pane.session_cost_usd - 0.07) < 1e-9);
}

/// A call on its own thread, with when it ended.
const SlowCall = struct {
    url: []const u8,
    name: []const u8 = "bench",
    arguments: []const u8,
    /// Where its answer is kept (the caller does not touch it meanwhile);
    /// null: the answer is dropped.
    arena: ?std.mem.Allocator = null,
    answer: []const u8 = "",
    done: std.atomic.Value(bool) = .init(false),
    failed: bool = false,

    fn run(self: *SlowCall) void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        if (callOn(self.arena orelse arena_state.allocator(), self.url, self.name, self.arguments)) |answer| {
            if (self.arena != null) self.answer = answer;
        } else |_| self.failed = true;
        self.done.store(true, .release);
    }
};

test "a long call in one lane's worker leaves the main copy and the other lane answering" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    for ([_][]const u8{ "slow", "quick" }) |name| {
        _ = try fixture.session.ops().laneNew(arena, .{ .name = name });
    }
    // Workers up: one call each first.
    _ = try fixture.call(arena, "list_entities", "{\"lane\":\"slow\"}");
    _ = try fixture.call(arena, "list_entities", "{\"lane\":\"quick\"}");

    // A call in `slow` that lasts as long as the test wants: its worker is
    // held (stopped) once the call is on its way, so the other two answer
    // while it is still running on any machine. It once raced a measurement
    // grown on each try, three tries in all (the fourth asked for more frames
    // than `bench` takes, and was refused at once).
    const slow_pid: std.posix.pid_t = @intCast((try fixture.workers.status(arena, "slow")).pid);
    const calls_before = (try fixture.workers.status(arena, "slow")).calls;
    try std.posix.kill(slow_pid, .STOP);
    var held = true;
    defer if (held) std.posix.kill(slow_pid, .CONT) catch {};
    var slow: SlowCall = .{ .url = fixture.mcp_url, .arguments = "{\"lane\":\"slow\",\"frames\":2000,\"runs\":1}" };
    const thread = try std.Thread.spawn(.{}, SlowCall.run, .{&slow});
    var patience: Patience = .start(io, "the slow lane's call to reach its worker");
    while ((try fixture.workers.status(arena, "slow")).calls == calls_before) {
        _ = patience.due();
        try fixture.frame();
    }
    // The main copy's calls run through the frame's mailbox: pumped here.
    var quick: SlowCall = .{ .url = fixture.mcp_url, .name = "list_entities", .arguments = "{\"lane\":\"quick\"}" };
    const quick_thread = try std.Thread.spawn(.{}, SlowCall.run, .{&quick});
    var main_call: SlowCall = .{ .url = fixture.mcp_url, .name = "list_entities", .arguments = "{}" };
    const main_thread = try std.Thread.spawn(.{}, SlowCall.run, .{&main_call});
    patience = .start(io, "the main copy and the quick lane to answer");
    while (!(quick.done.load(.acquire) and main_call.done.load(.acquire))) {
        _ = patience.due();
        try fixture.frame();
    }
    const answered_during = !slow.done.load(.acquire);
    try std.posix.kill(slow_pid, .CONT);
    held = false;
    patience = .start(io, "the slow lane's call to end");
    while (!slow.done.load(.acquire)) {
        _ = patience.due();
        try fixture.frame();
    }
    thread.join();
    quick_thread.join();
    main_thread.join();
    try expect(!slow.failed and !quick.failed and !main_call.failed);
    try expect(answered_during);
}

/// The preview's lane views over the session's own lanes (`LiveSource`, as
/// `ProjectRuntime` makes them), with their rings in the test's folder.
fn liveViews(fixture: *Fixture) !*LaneViews {
    const live = (try lane_views.source_mod.LiveSource.create(allocator, fixture.session)) orelse return error.NoWorkers;
    errdefer live.source().destroy();
    const rings = try std.fs.path.join(fixture.arena_state.allocator(), &.{ fixture.base, "rings" });
    try Dir.cwd().createDirPath(io, rings);
    return LaneViews.create(allocator, io, live.source(), .{ .ring_dir = rings, .rings_here = true, .pid = 7 });
}

/// One frame as the shell runs it with lanes: the chat's, then the views'
/// rows, then the two joined (`Shell.update`).
fn frameWithViews(fixture: *Fixture, views: *LaneViews, now: f64) !void {
    try fixture.frame();
    views.sync(null, now, FlyCamera.lookingAt(math.vec3(4, 3, 6), math.vec3(0, 0, 0)));
    fixture.pane.joinLaneViews(views);
}

/// The view lane `name` has (1…), or null.
fn viewOf(views: *const LaneViews, name: []const u8) ?usize {
    for (views.rows.items, 0..) |*row, index| if (row.name.eql(name)) return index + 1;
    return null;
}

/// The approval card still open in the chat, with its index.
fn openCard(fixture: *Fixture) ?struct { index: usize, approval: *conversation.Approval } {
    for (fixture.pane.convo.entries.items, 0..) |*entry, index| switch (entry.*) {
        .approval => |*approval| if (approval.choice == .none and approval.request_id.len > 0) return .{ .index = index, .approval = approval },
        else => {},
    };
    return null;
}

test "lanes are named from their tasks; a card open in one marks its view waiting for you; View focuses a lane's view; both end done" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const views = try liveViews(&fixture);
    defer views.destroy(null);

    // The fox lane's call is outside the allowlist: it asks on a card.
    const subagents = [_]stand_in.Subagent{
        .{ .agent_id = fox_agent, .description = "Make the fox pack", .tools = &.{.{ .name = "set_art_style", .arguments = "{\"style\":\"toon\"}", .ask = true }}, .words = "The foxes are toon now." },
        .{ .agent_id = sky_agent, .description = "Paint the sky", .tools = &.{.{ .name = "spawn", .arguments = "{\"name\":\"Cloud\"}" }}, .words = "The sky has a cloud." },
    };
    const actions = [_]stand_in.Action{.{ .subagents = &subagents }};
    const turn: stand_in.Turn = .{ .actions = &actions, .reply = "Two lanes are on it.", .total_cost_usd = 0.05, .duration_ms = 3000 };
    chat_composer.sendTurnAs(&fixture.pane, "Make the foxes and the sky", "Make the foxes and the sky", .normal);
    try fixture.model.start(&turn);

    // Until the fox lane's card is up and both lanes have views (or the
    // model ended without one: it waits on the card, so only a failure ends it).
    var now: f64 = 0;
    var card: ?usize = null;
    var patience: Patience = .start(io, "the fox lane's card and both lanes' views");
    while (!fixture.model.finished()) : (now += 0.002) {
        try frameWithViews(&fixture, views, now);
        if (openCard(&fixture)) |open| if (views.viewCount() == 3) {
            card = open.index;
            break;
        };
        _ = patience.due();
    }
    const card_index = card orelse return error.NoCard;

    // Named from their tasks, in the views, the chat and git alike.
    try expectEqualStrings("make-the-fox-pack", (try fixture.hooks.laneOfAgent(arena, fox_agent)).?);
    try expectEqualStrings("paint-the-sky", (try fixture.hooks.laneOfAgent(arena, sky_agent)).?);
    try expect(viewOf(views, "make-the-fox-pack") != null and viewOf(views, "paint-the-sky") != null);
    try expectEqualStrings("lane make-the-fox-pack", fixture.pane.convo.toolById("toolu_agent_" ++ fox_agent).?.name);
    try expectEqualStrings("lane/paint-the-sky", try fixture.git(fixture.root, &.{ "rev-parse", "--abbrev-ref", "lane/paint-the-sky" }));
    const approval = fixture.pane.convo.entries.items[card_index].approval;
    try expect(std.mem.indexOf(u8, approval.title, "(lane make-the-fox-pack)?") != null);

    // The card is open: its lane's view says so, the other's does not.
    const fox_view = viewOf(views, "make-the-fox-pack").?;
    const sky_view = viewOf(views, "paint-the-sky").?;
    try expectEqual(lane_views.grid.State.waiting, views.stateOf(views.rowOf(fox_view).?));
    try expect(views.stateOf(views.rowOf(sky_view).?) != .waiting);

    // Each its own colour, the first two in the order they were made (their
    // names alone once gave both the same), and each chat group wears its
    // view's.
    const fox_colour = views.rowOf(fox_view).?.colour;
    const sky_colour = views.rowOf(sky_view).?.colour;
    try expect(fox_colour != sky_colour and fox_colour < 2 and sky_colour < 2);
    try expectEqual(lane_views.lane_colour.at(fox_colour), fixture.pane.subagents.colours.of("make-the-fox-pack"));
    try expectEqual(lane_views.lane_colour.at(sky_colour), fixture.pane.subagents.colours.of("paint-the-sky"));

    // View on the sky's group focuses its view.
    fixture.pane.subagents.wantView(allocator, "paint-the-sky");
    try frameWithViews(&fixture, views, now);
    try expectEqual(sky_view, views.focus);

    // The person allows it, as a click does; the lanes go on to their ends.
    fixture.pane.convo.entries.items[card_index].approval.choice = .allow_once;
    fixture.pane.queue(.{ .approval = .{ .index = card_index, .choice = .allow_once } });
    chat_followups.applyFollowups(&fixture.pane);
    try frameWithViews(&fixture, views, now);
    try expect(views.stateOf(views.rowOf(fox_view).?) != .waiting);
    patience = .start(io, "the stand-in's turn to end");
    while (true) : (now += 0.002) {
        try frameWithViews(&fixture, views, now);
        if (fixture.turnOver(3)) break;
        _ = patience.due();
    }
    try fixture.model.join();
    try expectEqual(@as(usize, 0), fixture.model.tool_errors);
    try expectEqual(@as(usize, 1), fixture.model.approvals_allowed);
    try frameWithViews(&fixture, views, now);
    try expectEqual(lane_views.grid.State.done, views.stateOf(views.rowOf(fox_view).?));
    try expectEqual(lane_views.grid.State.done, views.stateOf(views.rowOf(sky_view).?));
}

test "a copy zigame cannot make: the Agent call fails, no subagent runs, the main checkout is untouched, and the chat's group says why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // Where the copies go is a file: git cannot make one there.
    const claude_dir = try std.fs.path.join(arena, &.{ fixture.root, ".claude" });
    try Dir.cwd().createDirPath(io, claude_dir);
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ claude_dir, "worktrees" }), .data = "not a folder" });
    // Kept out of git, as the folder is: the turn's own checkpoint would
    // otherwise commit the stray file and move HEAD for a reason of its own.
    try Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ fixture.root, ".git", "info" }));
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ fixture.root, ".git", "info", "exclude" }), .data = "/.claude/\n" });
    const head = try fixture.git(fixture.root, &.{ "rev-parse", "HEAD" });
    const status = try fixture.git(fixture.root, &.{ "status", "--porcelain" });

    const subagents = [_]stand_in.Subagent{
        .{ .agent_id = fox_agent, .description = "Make the fox pack", .tools = &.{.{ .name = "spawn", .arguments = "{\"name\":\"Fox\"}" }} },
    };
    const actions = [_]stand_in.Action{.{ .subagents = &subagents }};
    const turn: stand_in.Turn = .{ .actions = &actions, .reply = "No lane, then.", .total_cost_usd = 0.02, .duration_ms = 1000 };
    chat_composer.sendTurnAs(&fixture.pane, "Make the foxes in a lane", "Make the foxes in a lane", .normal);
    try fixture.model.start(&turn);
    try fixture.untilTurnOver(1);
    try fixture.model.join();
    try expectEqual(@as(?anyerror, null), fixture.model.failure);

    // Nothing ran and nothing was made: no lane, no worker, the main copy as
    // it was, with no new commit: the lanes' `.gitignore` line is committed
    // only once a copy exists (`lane_ops.finishNew`).
    try expectEqual(@as(usize, 0), (try fixture.session.ops().laneLs(arena)).lanes.len);
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.laneOfAgent(arena, fox_agent));
    try expectEqualStrings("", fixture.model.stampedCalls());
    try expectEqualStrings(head, try fixture.git(fixture.root, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings(status, try fixture.git(fixture.root, &.{ "status", "--porcelain" }));
    const main_entities = try fixture.call(arena, "list_entities", "{}");
    try expect(std.mem.indexOf(u8, main_entities, "Fox") == null);
    // The agent reads why on its next zigame answer, once.
    try expect(std.mem.indexOf(u8, main_entities, "the lane subagent \\\"Make the fox pack\\\" did not start: its copy of the project could not be made (") != null);
    try expect(std.mem.indexOf(u8, main_entities, "Nothing ran on the main copy.") != null);
    const again = try fixture.call(arena, "list_entities", "{}");
    try expect(std.mem.indexOf(u8, again, "did not start") == null);

    // The chat: the group failed, saying why.
    const group = fixture.pane.convo.toolById("toolu_agent_" ++ fox_agent).?;
    try expectEqualStrings("lane (no copy)", group.name);
    try expectEqual(conversation.ToolStatus.failed, group.status);
    try expect(std.mem.startsWith(u8, group.summary, "failed · Make the fox pack · no copy: "));
    try expect(std.mem.indexOf(u8, group.summary, "git could not do it") != null);
    try expect(std.mem.indexOf(u8, group.details, "Nothing ran on the main copy.") != null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
}

const den_agent = "a9ecf2e505c9c3d03";

test "in a plan turn a lane subagent's own Write in its copy is allowed there, while one outside its copy and the main agent's are refused, and the main copy keeps none of them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const main_head = try fixture.git(fixture.root, &.{ "rev-parse", "HEAD" });

    // Claude Code asks for every write in plan mode ("Cannot write to …
    // while in plan mode."), its allow list notwithstanding. The lane
    // subagent waits in the turn (`run_in_background` false), so the plan's
    // gate is still closed while it works; its second Write climbs out of
    // its copy to the main one.
    const writes = [_]stand_in.Write{
        .{ .path = "scripts/den.lua", .content = "-- the den\n", .ask = true },
        .{ .path = "../../../escape.txt", .content = "out", .ask = true },
    };
    const actions = [_]stand_in.Action{
        .{ .write = .{ .path = "plan.txt", .content = "main", .ask = true } },
        .{ .lane = .{ .agent_id = den_agent, .description = "Sketch the den", .writes = &writes, .words = "The den is sketched." } },
    };
    const turn: stand_in.Turn = .{ .actions = &actions, .reply = "The plan: a den. A lane sketched it.", .total_cost_usd = 0.05, .duration_ms = 3000 };
    chat_composer.sendTurnAs(&fixture.pane, "Plan the fox den", "Plan the fox den", .plan);
    try expect(fixture.agent.planPending());
    try fixture.model.start(&turn);

    // No card: a card would be a gap in the gate (denied, so the turn ends).
    var cards: usize = 0;
    var patience: Patience = .start(io, "the stand-in's turn to end");
    while (true) {
        try fixture.frame();
        if (openCard(&fixture)) |open| {
            cards += 1;
            open.approval.choice = .deny;
            fixture.pane.queue(.{ .approval = .{ .index = open.index, .choice = .deny } });
            chat_followups.applyFollowups(&fixture.pane);
        }
        if (fixture.turnOver(1)) break;
        _ = patience.due();
    }
    try fixture.model.join();
    try expectEqual(@as(?anyerror, null), fixture.model.failure);
    try expectEqual(@as(usize, 0), cards);
    try expectEqual(@as(usize, 3), fixture.model.approvals_asked);
    try expectEqual(@as(usize, 1), fixture.model.approvals_allowed);
    try expectEqual(@as(usize, 2), fixture.model.writes_refused);

    // The lane's file is in its copy, kept by its checkpoint.
    const den_lane = (try fixture.hooks.laneOfAgent(arena, den_agent)) orelse return error.NoDenLane;
    try expectEqualStrings("sketch-the-den", den_lane);
    const den_folder = try fixture.laneFolder(den_lane);
    const den = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ den_folder, "scripts", "den.lua" }), arena, .limited(1 << 10));
    try expectEqualStrings("-- the den\n", den);
    try expectEqualStrings("agent: Sketch the den", try fixture.git(den_folder, &.{ "log", "-1", "--format=%s" }));

    // The main copy: neither the main agent's file nor the escaped one, and
    // no commit but the lanes' `.gitignore` line.
    for ([_][]const u8{ "plan.txt", "escape.txt" }) |name| {
        try expectEqual(error.FileNotFound, Dir.cwd().access(io, try std.fs.path.join(arena, &.{ fixture.root, name }), .{}));
    }
    const since = try std.fmt.allocPrint(arena, "{s}..HEAD", .{main_head});
    try expectEqualStrings(lane_mod.ignore_commit_subject, try fixture.git(fixture.root, &.{ "log", "--format=%s", since }));

    // The chat: the lane's group is done, its Write in it.
    const group = fixture.pane.convo.toolById("toolu_agent_" ++ den_agent) orelse return error.NoGroup;
    try expectEqual(conversation.ToolStatus.ok, group.status);
    try expect(std.mem.indexOf(u8, group.details, "The den is sketched.") != null);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());
}
