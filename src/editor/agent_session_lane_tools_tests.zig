//! **A lane subagent's own tools in an Explain or plan turn**.
//! Claude Code in plan
//! mode asks for every `Edit`, `Write` or `Bash`, before its allow list is read
//! (2.1.337: "Cannot write to … while in plan mode."). The lane hook marks a
//! lane subagent's call that stays inside its copy (`lanes/hooks.zig`), and the
//! approve bridge answers that one as any turn would: allowed at once when the
//! CLI's allow list has it, else the person's Always lists, Turbo mode's
//! policy or a card named with the lane. Everything else stays refused: the
//! main agent's writes, a lane subagent's call outside its copy, another kind
//! of subagent's.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const git_mod = @import("../history/git.zig");
const hooks_mod = @import("../lanes/hooks.zig");
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = session_mod.AgentSession;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_agent = "a9ecf2e505c9c3d77";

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

/// A git project with one lane made by `WorktreeCreate`, the hooks, and a
/// Claude Code session over them (never started: the bridge is called as the
/// CLI would). The person's stores are in the test's folder (rule 5).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    hooks: *hooks_mod.Hooks,
    workers: NoWorkers = .{},
    arena_state: std.heap.ArenaAllocator,
    lane: []const u8 = "",
    folder: []const u8 = "",

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, "fox" });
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
            .executable = if (provider == .claude) try allocator.dupe(u8, "C:/fake/zigame-lane-tools-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        self.agent = try AgentSession.createWithAll(allocator, &self.session.project, .{ .provider = .claude }, discoveries);
        errdefer self.agent.destroy();
        const store = try std.fs.path.join(allocator, &.{ self.base, "config", "permissions.json" });
        defer allocator.free(store);
        try self.agent.setPermissionsFile(store);
        self.agent.useLaneHooks(self.hooks);
        self.arena_state = .init(allocator);
        const arena = self.arena_state.allocator();
        const made = try self.hooks.answer(arena, "WorktreeCreate", try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":{f},\"hook_event_name\":\"WorktreeCreate\",\"name\":\"agent-{s}\"}}", .{ std.json.fmt(self.root, .{}), fox_agent }));
        try expectEqual(std.http.Status.ok, made.status);
        self.lane = (try self.hooks.laneOfAgent(arena, fox_agent)) orelse return error.NoLane;
        self.folder = try std.fs.path.join(arena, &.{ self.root, ".claude", "worktrees", self.lane });
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.arena_state.deinit();
        self.agent.destroy();
        self.hooks.destroy();
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// What a plan turn marks (`send(.{ .plan = true })`; the CLI is not
    /// running here). `plan` false: an Explain turn.
    fn readOnly(self: *Fixture, plan: bool) void {
        self.agent.read_only_turn.store(true, .release);
        self.agent.plan_turn.store(plan, .release);
    }

    /// Claude Code's `PreToolUse` for an own tool: `agent_id` empty is the
    /// main agent's; `cwd` the caller's folder.
    fn pre(self: *Fixture, agent_id: []const u8, kind: []const u8, cwd: []const u8, tool: []const u8, input: []const u8, id: []const u8) !void {
        const arena = self.arena_state.allocator();
        const who = if (agent_id.len > 0) try std.fmt.allocPrint(arena, "\"agent_id\":\"{s}\",\"agent_type\":\"{s}\",", .{ agent_id, kind }) else "";
        const reply = try self.hooks.answer(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":{f},{s}\"permission_mode\":\"plan\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"{s}\",\"tool_input\":{s},\"tool_use_id\":\"{s}\"}}", .{ std.json.fmt(cwd, .{}), who, tool, input, id }));
        try expectEqual(std.http.Status.ok, reply.status);
    }

    /// Whether the hook refuses the main agent's own tool, saying `words`.
    fn hookRefuses(self: *Fixture, tool: []const u8, input: []const u8, words: []const u8) !bool {
        const arena = self.arena_state.allocator();
        const reply = try self.hooks.answer(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"cwd\":{f},\"permission_mode\":\"plan\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"{s}\",\"tool_input\":{s},\"tool_use_id\":\"toolu_own\"}}", .{ std.json.fmt(self.root, .{}), tool, input }));
        if (std.mem.indexOf(u8, reply.body, "\"permissionDecision\":\"deny\"") == null) return false;
        try expect(std.mem.indexOf(u8, reply.body, words) != null);
        return true;
    }

    /// The bridge's answer for a prompt it must answer at once (a card here
    /// would block the test, so a watcher refuses any that comes up).
    fn atOnce(self: *Fixture, tool: []const u8, input: []const u8, id: []const u8) ![]u8 {
        var watch: Watch = .{ .live = self.agent };
        const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
        const handler = self.agent.approveHandler();
        const reply = handler.call(handler.ctx, allocator, .{ .tool_name = tool, .input_json = input, .tool_use_id = id });
        watch.done.store(true, .release);
        thread.join();
        const text = try reply;
        if (watch.carded) {
            std.debug.print("{s}: a card came up; the bridge answered {s}\n", .{ tool, text });
            allocator.free(text);
            return error.CardRaised;
        }
        return text;
    }

    fn path(self: *Fixture, base: []const u8, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena_state.allocator(), &.{ base, name });
    }

    fn fileInput(self: *Fixture, file: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena_state.allocator(), "{{\"file_path\":{f},\"content\":\"red\"}}", .{std.json.fmt(file, .{})});
    }
};

const Watch = struct {
    live: *AgentSession,
    done: std.atomic.Value(bool) = .init(false),
    carded: bool = false,

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            const events = self.live.poll(allocator) catch return;
            defer self.live.freeEvents(allocator, events);
            for (events) |event| switch (event) {
                .permission_request => |request| {
                    self.carded = true;
                    self.live.answerPermission(request.id, .{ .deny = .{ .message = "a card came up" } }) catch {};
                },
                else => {},
            };
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
    }
};

/// One prompt on the bridge from a thread: one that raises a card.
const Asked = struct {
    live: *AgentSession,
    tool: []const u8,
    input: []const u8,
    id: []const u8,
    reply: ?[]u8 = null,
    /// Set once the call returned (read on the test's thread).
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Asked) void {
        const handler = self.live.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool, .input_json = self.input, .tool_use_id = self.id }) catch null;
        self.done.store(true, .release);
    }
};

fn isAllow(reply: []const u8) bool {
    return std.mem.startsWith(u8, reply, "{\"behavior\":\"allow\"");
}

fn expectRefused(reply: []const u8, words: []const u8) !void {
    if (std.mem.startsWith(u8, reply, "{\"behavior\":\"deny\"") and std.mem.indexOf(u8, reply, words) != null) return;
    std.debug.print("expected a refusal saying \"{s}\"; the bridge answered {s}\n", .{ words, reply });
    return error.TestNotRefused;
}

test "in a plan turn a lane subagent's own tool inside its copy is answered as in any turn: on the allow list at once, else a card named with its lane" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    fixture.readOnly(true);
    const fox = try fixture.fileInput(try fixture.path(fixture.folder, "fox.lua"));

    // `Edit` and `Write` are on the CLI's allow list (`api.file_tool_names`):
    // allowed at once, no card, as Claude Code would in any other turn.
    for ([_][]const u8{ "Edit", "Write" }, 0..) |tool, index| {
        const id = try std.fmt.allocPrint(fixture.arena_state.allocator(), "toolu_listed_{d}", .{index});
        try fixture.pre(fox_agent, "lane", fixture.folder, tool, fox, id);
        const reply = try fixture.atOnce(tool, fox, id);
        defer allocator.free(reply);
        try expect(isAllow(reply));
    }

    // `Bash` is not: the person's card, named with the lane.
    const command = "{\"command\":\"zig build\"}";
    try fixture.pre(fox_agent, "lane", fixture.folder, "Bash", command, "toolu_bash");
    var asked: Asked = .{ .live = fixture.agent, .tool = "Bash", .input = command, .id = "toolu_bash" };
    const thread = try std.Thread.spawn(.{}, Asked.run, .{&asked});
    var card: ?[]u8 = null;
    defer if (card) |id| allocator.free(id);
    // No deadline: the card comes, or the call returns without one.
    var patience: Patience = .start(io, "the lane's Bash card");
    while (card == null) {
        const events = try fixture.agent.poll(allocator);
        defer fixture.agent.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| card = try allocator.dupe(u8, request.id),
            else => {},
        };
        if (card != null or asked.done.load(.acquire)) break;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const id = card orelse {
        fixture.agent.host.claude.pending.cancelAll();
        thread.join();
        if (asked.reply) |reply| {
            std.debug.print("Bash: no card; the bridge answered {s}\n", .{reply});
            allocator.free(reply);
        }
        return error.NoCard;
    };
    const behind = (try fixture.agent.approvalCall(fixture.arena_state.allocator(), id)).?;
    try expectEqualStrings(fixture.lane, behind.lane);
    try expectEqualStrings("toolu_bash", behind.tool_use_id);
    try fixture.agent.answerPermission(id, .{ .allow = .{} });
    thread.join();
    defer if (asked.reply) |reply| allocator.free(reply);
    try expect(isAllow(asked.reply.?));

    // An Explain turn (read-only, no plan) lets it through the same way.
    fixture.readOnly(false);
    try fixture.pre(fox_agent, "lane", fixture.folder, "Write", fox, "toolu_explain");
    const explain = try fixture.atOnce("Write", fox, "toolu_explain");
    defer allocator.free(explain);
    try expect(isAllow(explain));
}

test "in a plan turn the rest stays refused with no card: a lane subagent's call outside its copy, the main agent's, another subagent's, and a lane only the input names" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    fixture.readOnly(true);
    const in_lane = try fixture.fileInput(try fixture.path(fixture.folder, "fox.lua"));
    const on_main = try fixture.fileInput(try fixture.path(fixture.root, "fox.lua"));

    // The lane subagent writing the main copy, and its shell on the main copy.
    try fixture.pre(fox_agent, "lane", fixture.folder, "Edit", on_main, "toolu_out");
    const out = try fixture.atOnce("Edit", on_main, "toolu_out");
    defer allocator.free(out);
    try expectRefused(out, "this is a plan turn");
    try fixture.pre(fox_agent, "lane", fixture.root, "Bash", "{\"command\":\"zig build\"}", "toolu_out_bash");
    const out_bash = try fixture.atOnce("Bash", "{\"command\":\"zig build\"}", "toolu_out_bash");
    defer allocator.free(out_bash);
    try expectRefused(out_bash, "this is a plan turn");

    // The main agent's own write, even into the lane's folder.
    try fixture.pre("", "", fixture.root, "Write", in_lane, "toolu_main");
    const main = try fixture.atOnce("Write", in_lane, "toolu_main");
    defer allocator.free(main);
    try expectRefused(main, "this is a plan turn");

    // Another kind of subagent (Explore, the person's own) in the lane's folder.
    try fixture.pre("b00000000000000000", "Explore", fixture.folder, "Edit", in_lane, "toolu_explore");
    const explore = try fixture.atOnce("Edit", in_lane, "toolu_explore");
    defer allocator.free(explore);
    try expectRefused(explore, "this is a plan turn");

    // A `lane` the model wrote into an own tool's input names nothing: only
    // the hook's mark does.
    const named = try std.fmt.allocPrint(fixture.arena_state.allocator(), "{{\"command\":\"zig build\",\"lane\":\"{s}\"}}", .{fixture.lane});
    const by_word = try fixture.atOnce("Bash", named, "toolu_unmarked");
    defer allocator.free(by_word);
    try expectRefused(by_word, "this is a plan turn");

    // An Explain turn says it its own way.
    fixture.readOnly(false);
    const explain = try fixture.atOnce("Edit", on_main, "toolu_out");
    defer allocator.free(explain);
    try expectRefused(explain, "read-only turn");
    try expectEqual(@as(usize, 0), fixture.agent.host.claude.pending.count());
}

test "in a Turbo run's read-only turn a lane subagent's own tool inside its copy is the policy's to answer, with no card; outside it stays refused" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const logs = try std.fs.path.join(allocator, &.{ fixture.base, "state", "turbo" });
    var loaded = try agent_mod.turbo.parse(allocator, "lanes",
        \\{ "version": 1, "projects": ["*"], "allow": [], "code_as_you": ["Bash"],
        \\  "max_minutes": 30, "max_cost_usd": 5, "max_tokens": 100000, "max_turns": 4 }
    , false);
    switch (loaded) {
        .policy => |policy| try fixture.agent.startTurbo(policy, logs),
        .problem => |problem| {
            std.debug.print("policy did not load: {s}\n", .{problem});
            loaded.deinit(allocator);
            allocator.free(logs);
            return error.TestPolicy;
        },
    }
    try fixture.agent.beginTurboRun();
    fixture.readOnly(false);

    // The policy grants `Bash`: allowed, no card.
    const command = "{\"command\":\"zig build\"}";
    try fixture.pre(fox_agent, "lane", fixture.folder, "Bash", command, "toolu_turbo_bash");
    const bash = try fixture.atOnce("Bash", command, "toolu_turbo_bash");
    defer allocator.free(bash);
    try expect(isAllow(bash));
    // It does not grant `WebFetch`: the policy refuses it, not the turn.
    const fetch = "{\"url\":\"https://example.com/fox.png\",\"prompt\":\"what\"}";
    try fixture.pre(fox_agent, "lane", fixture.folder, "WebFetch", fetch, "toolu_turbo_fetch");
    const fetched = try fixture.atOnce("WebFetch", fetch, "toolu_turbo_fetch");
    defer allocator.free(fetched);
    try expectRefused(fetched, "the Turbo policy 'lanes' does not allow WebFetch");
    // Its shell on the main copy: the turn refuses it before the policy.
    try fixture.pre(fox_agent, "lane", fixture.root, "Bash", command, "toolu_turbo_out");
    const out = try fixture.atOnce("Bash", command, "toolu_turbo_out");
    defer allocator.free(out);
    try expectRefused(out, "read-only turn");
}

/// The `lane` an allow reply sends the call back with; "" for none.
fn laneSent(arena: std.mem.Allocator, reply: []const u8) ![]const u8 {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    const input = root.object.get("updatedInput") orelse return "";
    const lane = input.object.get("lane") orelse return "";
    return lane.string;
}

test "a lane subagent's engine call goes on in its lane when it is allowed, from the list or on a card; the main agent's has no lane" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const arena = fixture.arena_state.allocator();
    // What Claude Code asks with: the arguments as the model wrote them.
    const input = "{\"file\":\"art/fox.blend\",\"params\":{\"glow\":1.5}}";

    // Asked on a card, and allowed there.
    try fixture.pre(fox_agent, "lane", fixture.folder, "mcp__zigame__blender_run", input, "toolu_card");
    var asked: Asked = .{ .live = fixture.agent, .tool = "mcp__zigame__blender_run", .input = input, .id = "toolu_card" };
    const thread = try std.Thread.spawn(.{}, Asked.run, .{&asked});
    var answered = false;
    // No deadline: the card comes, or the call returns without one.
    var patience: Patience = .start(io, "the lane's engine call card");
    while (!answered) {
        const events = try fixture.agent.poll(allocator);
        defer fixture.agent.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| {
                try fixture.agent.answerPermission(request.id, .{ .allow = .{ .persist = true } });
                answered = true;
            },
            else => {},
        };
        if (answered or asked.done.load(.acquire)) break;
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    thread.join();
    const carded = asked.reply orelse return error.NoReply;
    defer allocator.free(carded);
    try expect(answered and isAllow(carded));
    try expectEqualStrings(fixture.lane, try laneSent(arena, carded));
    try expect(std.mem.indexOf(u8, carded, "\"glow\":1.5") != null);

    // Always allowed from here on: answered at once, in the lane too.
    try fixture.pre(fox_agent, "lane", fixture.folder, "mcp__zigame__blender_run", input, "toolu_listed");
    const listed = try fixture.atOnce("mcp__zigame__blender_run", input, "toolu_listed");
    defer allocator.free(listed);
    try expectEqualStrings(fixture.lane, try laneSent(arena, listed));

    // The main agent's own call is the main copy's.
    try fixture.pre("", "", fixture.root, "mcp__zigame__blender_run", input, "toolu_main");
    const main_call = try fixture.atOnce("mcp__zigame__blender_run", input, "toolu_main");
    defer allocator.free(main_call);
    try expect(isAllow(main_call));
    try expectEqualStrings("", try laneSent(arena, main_call));
}

test "with every prompt skipped a plan or Explain turn still changes nothing: the CLI asks the bridge nothing then, so the hook refuses its own file and shell tools" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const on_main = try fixture.fileInput(try fixture.path(fixture.root, "fox.lua"));
    const shell = "{\"command\":\"zig build\"}";

    // Prompts on: the CLI asks the bridge, which refuses; the hook says
    // nothing, so an allowed read-only command runs as ever.
    fixture.readOnly(true);
    try expect(!try fixture.hookRefuses("Write", on_main, ""));

    // The CLI started in its no-ask mode (what a spawn with every prompt
    // skipped sets).
    fixture.agent.cli_asks_nothing.store(true, .release);
    for ([_][]const u8{ "Write", "Edit" }) |tool| try expect(try fixture.hookRefuses(tool, on_main, "this is a plan turn"));
    try expect(try fixture.hookRefuses("Bash", shell, "this is a plan turn"));
    try expect(!try fixture.hookRefuses("Write", try fixture.fileInput("/home/someone/.claude/plans/fox.md"), ""));
    fixture.readOnly(false);
    try expect(try fixture.hookRefuses("Edit", on_main, "read-only turn"));

    // An ordinary turn, and a plan turn once its plan is approved: open.
    fixture.agent.read_only_turn.store(false, .release);
    fixture.agent.plan_turn.store(false, .release);
    try expect(!try fixture.hookRefuses("Write", on_main, ""));
    try expect(!try fixture.hookRefuses("Bash", shell, ""));
}
