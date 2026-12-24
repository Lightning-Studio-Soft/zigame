//! A Codex session per lane (`codex_lanes.zig`): a stand-in Codex (a shell
//! script that records how it was started and prints Codex's own JSON lines)
//! run by the real `CodexHost` in each lane's folder; a real project and
//! lanes; a router standing in for the lanes' workers. No paid turn, no
//! network. `codex_lanes_e2e_tests.zig` runs the whole editor's side.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const builtin = @import("builtin");
const codex_lanes = @import("codex_lanes.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const lane_route = @import("../mcp/lane_route.zig");
const agent_api = @import("../agent/api.zig");
const codex = @import("../agent/codex.zig");
const launch = @import("../agent/launch.zig");
const stream = @import("../agent/stream.zig");
const Patience = @import("../harness/patience.zig").Patience;

const CodexLanes = codex_lanes.CodexLanes;
const Event = agent_api.Event;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a lane session's limits are the person's or less, and its group's lane is its agent id's" {
    const policy: codex_lanes.Limits = .{ .max_minutes = 20, .max_tokens = 1000 };
    try expectEqual(codex_lanes.Limits{ .max_minutes = 20, .max_tokens = 1000 }, policy.capped(null, null));
    try expectEqual(codex_lanes.Limits{ .max_minutes = 5, .max_tokens = 1000 }, policy.capped(5, 90_000));
    try expectEqual(codex_lanes.Limits{ .max_minutes = 1, .max_tokens = 1 }, policy.capped(0, 0));
    // No run: no limit but what lane_agent asks.
    const none: codex_lanes.Limits = .{};
    try expectEqual(codex_lanes.Limits{}, none.capped(null, null));
    try expectEqual(codex_lanes.Limits{ .max_minutes = 7 }, none.capped(7, null));
    try expectEqual(codex_lanes.Limits{ .max_minutes = 1, .max_tokens = 1 }, none.capped(0, 0));

    try expectEqualStrings("red", codex_lanes.laneOfAgentId("codex:red").?);
    try expect(codex_lanes.laneOfAgentId("codex:") == null);
    try expect(codex_lanes.laneOfAgentId("a9ecf2e505c9c3dc9") == null);
    try expectEqualStrings("zigame__lane_agent", codex_lanes.call_name);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const first = try codex_lanes.firstMessage(arena_state.allocator(), "red", "Red level", "Make the level red.");
    try expect(std.mem.indexOf(u8, first, "lane red") != null);
    try expect(std.mem.indexOf(u8, first, "lane_agent, lane_wait and the other lane tools are the main agent's") != null);
    try expect(std.mem.endsWith(u8, first, "Task: Red level\n\nMake the level red."));
}

/// Records each checkpoint it is sent and answers that it was saved.
const FakeRouter = struct {
    mutex: std.Io.Mutex = .init,
    checkpoints: u32 = 0,
    last: [256]u8 = undefined,
    last_len: usize = 0,

    const vtable: lane_route.Router.VTable = .{ .forward = forward };

    fn router(self: *FakeRouter) lane_route.Router {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn forward(ctx: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        const self: *FakeRouter = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.eql(u8, tool, "checkpoint")) self.checkpoints += 1;
        const line = std.fmt.bufPrint(&self.last, "{s} {s} {s}", .{ lane, tool, arguments_json }) catch &self.last;
        self.last_len = line.len;
        return .{ .result = try arena.dupe(u8, "{\"content\":[{\"type\":\"text\",\"text\":\"checkpoint 4 saved\"}]}") };
    }
    fn lastCall(self: *FakeRouter) []const u8 {
        return self.last[0..self.last_len];
    }
};

/// The lanes' workers: none run; Stop is counted.
const NoWorkers = struct {
    stops: u32 = 0,
    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };
    fn workers(self: *NoWorkers) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {}
    fn stop(ctx: *anyopaque, _: []const u8) bool {
        const self: *NoWorkers = @ptrCast(@alignCast(ctx));
        self.stops += 1;
        return true;
    }
    fn status(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return .{};
    }
};

/// A stand-in `codex`: each `exec` records its command line, folder, prompt,
/// the account and the lane token in its environment (as Codex reads it to send
/// it) under `<dir>/<folder name>.*`, then prints `<dir>/<folder name>.out.jsonl` once
/// the test writes it (or sleeps until `<dir>/stop`, killed before then).
fn writeStandIn(dir_path: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\dir='{s}'
        \\[ "$1" = "app-server" ] && exit 0
        \\lane=$(basename "$PWD")
        \\printf '%s\n' "$@" > "$dir/$lane.argv"
        \\printf '%s' "$PWD" > "$dir/$lane.cwd"
        \\printf '%s' "$ZIGAME_LANE_TOKEN" > "$dir/$lane.token"
        \\printf '%s %s' "$CODEX_HOME" "$STAND_IN_ACCOUNT" > "$dir/$lane.account"
        \\cat > "$dir/$lane.part"
        \\mv "$dir/$lane.part" "$dir/$lane.prompt"
        \\out="$dir/$lane.out.jsonl"
        \\while [ ! -f "$out" ]; do
        \\  [ -f "$dir/stop" ] && exit 0
        \\  sleep 0.01
        \\done
        \\cat "$out"
        \\
    , .{dir_path});
    defer allocator.free(script);
    try dir.writeFile(io, .{ .sub_path = "codex-stand-in", .data = script });
    try dir.setFilePermissions(io, "codex-stand-in", @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir_path, "codex-stand-in" });
}

/// What Codex 0.155 prints for a turn that called one zigame tool and said
/// `words` (the shape of `agent/fixtures/codex_mcp_result_turn.jsonl`).
fn turnLines(arena: std.mem.Allocator, words: []const u8, output_tokens: u64) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\{{"type":"thread.started","thread_id":"01a0dd9f-0c9e-7670-b18f-acf5e83f0e26"}}
        \\{{"type":"turn.started"}}
        \\{{"type":"item.started","item":{{"id":"item_1","type":"mcp_tool_call","server":"zigame","tool":"spawn","arguments":{{}},"result":null,"error":null,"status":"in_progress"}}}}
        \\{{"type":"item.completed","item":{{"id":"item_1","type":"mcp_tool_call","server":"zigame","tool":"spawn","arguments":{{}},"result":{{"content":[{{"type":"text","text":"spawned 7"}}],"structured_content":null}},"error":null,"status":"completed"}}}}
        \\{{"type":"item.completed","item":{{"id":"item_2","type":"agent_message","text":"{s}"}}}}
        \\{{"type":"turn.completed","usage":{{"input_tokens":200,"cached_input_tokens":0,"output_tokens":{d}}}}}
        \\
    , .{ words, output_tokens });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    cli_dir: []u8,
    executable: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    router: FakeRouter = .{},
    workers: NoWorkers = .{},
    lanes: *CodexLanes,
    /// Every event the frame's polls gave, in order.
    seen: std.ArrayList(Event) = .empty,

    fn init(self: *Fixture, options: struct { minute_ms: i64 = 60_000, parent_wait_ms: i64 = 0, end_settle_ms: i64 = 3000 }) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest; // the stand-in's shell: the Linux and macOS tiers
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        self.cli_dir = try std.fs.path.join(allocator, &.{ buffer[0..length], "cli" });
        errdefer allocator.free(self.cli_dir);
        try std.Io.Dir.cwd().createDirPath(io, self.cli_dir);
        self.executable = try writeStandIn(self.cli_dir);
        errdefer allocator.free(self.executable);
        try test_project.createWithGit(self.root, "empty", "proj");
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try ops_mod.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        self.arena_state = .init(allocator);
        self.router = .{};
        self.workers = .{};
        self.seen = .empty;
        self.lanes = try CodexLanes.create(allocator, io, .{
            .ops = self.session.ops(),
            .router = self.router.router(),
            .project_root = self.root,
            .workers = self.workers.workers(),
            .minute_ms = options.minute_ms,
            .parent_wait_ms = options.parent_wait_ms,
            .end_settle_ms = options.end_settle_ms,
        });
        self.session.lanes = .{ .workers = self.lanes.laneWorkers() };
        try self.lanes.setBase(.{
            .executable = self.executable,
            .mcp_url = "http://127.0.0.1:9/mcp",
            .model = "gpt-test",
            .approvals_via_mcp = false,
        });
    }

    fn deinit(self: *Fixture) void {
        self.cliFile("stop", "") catch {};
        self.lanes.destroy();
        stream.freeEvents(allocator, self.seen.toOwnedSlice(allocator) catch &.{});
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.executable);
        allocator.free(self.cli_dir);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn cliFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        var dir = try std.Io.Dir.cwd().openDir(io, self.cli_dir, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    /// What the stand-in wrote for lane `lane` (null: not yet).
    fn recorded(self: *Fixture, lane: []const u8, what: []const u8) ?[]const u8 {
        const name = std.fmt.allocPrint(self.arena(), "{s}.{s}", .{ lane, what }) catch return null;
        var dir = std.Io.Dir.cwd().openDir(io, self.cli_dir, .{}) catch return null;
        defer dir.close(io);
        return dir.readFileAlloc(io, name, self.arena(), .limited(64 * 1024)) catch null;
    }

    /// One frame: `main` (the main session's events, owned) then the sessions'.
    fn frameWith(self: *Fixture, main: []Event) !void {
        const events = self.lanes.poll(allocator, main);
        defer allocator.free(events);
        try self.seen.appendSlice(allocator, events);
    }

    fn frame(self: *Fixture) !void {
        try self.frameWith(try allocator.alloc(Event, 0));
    }

    /// The main agent's `lane_agent` call `id` for `description`, and its answer.
    fn mainCall(id: []const u8, description: []const u8) ![]Event {
        const events = try allocator.alloc(Event, 2);
        const input = try std.json.Stringify.valueAlloc(allocator, .{ .description = description, .prompt = "x" }, .{});
        events[0] = .{ .tool_use = .{ .id = try allocator.dupe(u8, id), .name = try allocator.dupe(u8, codex_lanes.call_name), .input_json = input } };
        events[1] = .{ .tool_result = .{ .tool_use_id = try allocator.dupe(u8, id), .content = try allocator.dupe(u8, "Started"), .is_error = false } };
        return events;
    }

    /// Frames until no more than `working` sessions work, however long the
    /// stand-ins take to end.
    fn untilWorking(self: *Fixture, working: u32) !void {
        var patience: Patience = .start(io, "the lane sessions to end");
        while (self.lanes.working() > working) {
            if (patience.due()) std.debug.print("  {d} still working\n", .{self.lanes.working()});
            try self.frame();
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Frames until no session works.
    fn untilEnded(self: *Fixture) !void {
        try self.untilWorking(0);
        try self.frame();
    }

    /// Frames until the stand-in for `lane` has started, however late.
    fn untilStarted(self: *Fixture, lane: []const u8) !void {
        var patience: Patience = .start(io, "the lane's stand-in to start");
        while (self.recorded(lane, "prompt") == null) {
            _ = patience.due();
            try self.frame();
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn group(self: *Fixture, what: agent_api.SubagentWhat) ?agent_api.Subagent {
        for (self.seen.items) |event| switch (event) {
            .subagent => |news| if (news.what == what) return news,
            else => {},
        };
        return null;
    }
};

test "a lane session runs Codex in its lane's folder with the lane's token in its environment only, its events are that lane's group, and its end is checkpointed and told once" {
    var f: Fixture = undefined;
    try f.init(.{ .parent_wait_ms = 60_000 });
    defer f.deinit();

    const reply = try f.lanes.start(f.arena(), .{ .description = "Red level", .prompt = "Make the level red.", .max_minutes = 9 });
    try expect(!reply.is_error);
    try expect(std.mem.startsWith(u8, reply.text, "Started a Codex session in lane red-level (.claude/worktrees/red-level)"));
    try expect(std.mem.indexOf(u8, reply.text, "Limits: 9 min, no token limit.") != null);
    // The main agent's call, as its stream shows it: the group goes under it.
    try f.frameWith(try Fixture.mainCall("call_1", "Red level"));
    try f.untilStarted("red-level");

    // Started as the main session is, in the lane's folder.
    const folder = try std.fs.path.join(f.arena(), &.{ f.root, ".claude", "worktrees", "red-level" });
    try expectEqualStrings(folder, f.recorded("red-level", "cwd").?);
    const argv = f.recorded("red-level", "argv").?;
    try expect(std.mem.indexOf(u8, argv, folder) != null);
    try expect(std.mem.indexOf(u8, argv, "gpt-test") != null);
    try expect(std.mem.indexOf(u8, argv, codex.lane_bearer_override) != null);
    try expect(std.mem.indexOf(u8, f.recorded("red-level", "prompt").?, "Task: Red level\n\nMake the level red.") != null);
    // The token: in its environment, never on its command line; it names this lane only.
    const token = f.recorded("red-level", "token").?;
    try expectEqual(@as(usize, 64), token.len);
    try expect(std.mem.indexOf(u8, argv, token) == null);
    try expectEqualStrings("red-level", (try f.lanes.sessionsHandler().laneOfToken(f.arena(), token)).?);
    try expect(try f.lanes.sessionsHandler().laneOfToken(f.arena(), "not-a-token") == null);
    // Its group started under the main agent's call, before its turn ended.
    const started = f.group(.started).?;
    try expectEqualStrings("call_1", started.parent_id);
    try expectEqualStrings("codex:red-level", started.agent_id);
    try expectEqualStrings("lane", started.kind);
    try expectEqualStrings("Red level", started.text);
    try expect(f.seen.items[1].tool_result.async_launched);
    try expectEqual(@as(u32, 1), f.lanes.working());
    try expect(try f.lanes.takeNote(f.arena()) == null);

    try f.cliFile("red-level.out.jsonl", try turnLines(f.arena(), "The level is red.", 20));
    try f.untilEnded();

    // Its tool and words, in its group; its end, with the checkpoint.
    var tool_seen = false;
    for (f.seen.items) |event| switch (event) {
        .tool_use => |use| if (std.mem.eql(u8, use.id, "red-level:item_1")) {
            try expectEqualStrings("call_1", use.parent_id);
            try expectEqualStrings("zigame__spawn", use.name);
            tool_seen = true;
        },
        else => {},
    };
    try expect(tool_seen);
    try expectEqualStrings("The level is red.", f.group(.said).?.text);
    const done = f.group(.done).?;
    try expectEqualStrings("call_1", done.parent_id);
    try expect(std.mem.startsWith(u8, done.text, "done\nThe level is red.\nits checkpoint: checkpoint 4 saved"));
    try expectEqual(@as(u32, 1), f.router.checkpoints);
    try expectEqualStrings("red-level checkpoint {\"summary\":\"Red level\"}", f.router.lastCall());
    // The token answers nothing once it ended.
    try expect(try f.lanes.sessionsHandler().laneOfToken(f.arena(), token) == null);

    // The main agent hears it once.
    const note = (try f.lanes.takeNote(f.arena())).?;
    try expect(std.mem.indexOf(u8, note, "lane red-level: done (\"Red level\", 220 tokens); its checkpoint: checkpoint 4 saved; its last words: \"The level is red.\". merge_lane name=red-level") != null);
    try expect(try f.lanes.takeNote(f.arena()) == null);
    const waited = try f.lanes.wait(f.arena(), "red-level", 0);
    try expect(std.mem.startsWith(u8, waited.text, "lane red-level: done"));
    try expectEqualStrings("No lane sessions are working or waiting to be read (lane_agent starts one).", (try f.lanes.wait(f.arena(), null, 0)).text);
}

test "a lane session runs with the account the main agent has" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const folder = try std.fs.path.join(f.arena(), &.{ f.cli_dir, "codex-work" });
    {
        const work = try launch.SetUp.make(allocator, .{ .id = "codex-2", .agent = .codex, .name = "Work", .folder = folder, .variables = &.{.{ .name = "STAND_IN_ACCOUNT", .value = "work" }} }, null);
        // The lanes hold it themselves: the chat may let go of it first.
        defer work.release();
        try f.lanes.setBase(.{ .executable = f.executable, .mcp_url = "http://127.0.0.1:9/mcp", .approvals_via_mcp = false, .set_up = work });
    }
    const reply = try f.lanes.start(f.arena(), .{ .description = "Red level", .prompt = "Make the level red." });
    try expect(!reply.is_error);
    try f.untilStarted("red-level");
    try expectEqualStrings(try std.fmt.allocPrint(f.arena(), "{s} work", .{folder}), f.recorded("red-level", "account").?);
    try f.cliFile("red-level.out.jsonl", try turnLines(f.arena(), "The level is red.", 20));
    try f.untilEnded();
}

test "lane_agent says what to use when the main agent is not Codex, a session already working in a lane is not started twice, and a nameless one gets a lane of its own named from its task" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();

    try f.lanes.setBase(null);
    const refused = try f.lanes.start(f.arena(), .{ .description = "Red level", .prompt = "Make the level red." });
    try expect(refused.is_error);
    try expectEqualStrings(CodexLanes.not_codex_sentence, refused.text);
    try f.lanes.setBase(.{ .executable = f.executable, .mcp_url = "http://127.0.0.1:9/mcp", .approvals_via_mcp = false });
    try expect((try f.lanes.start(f.arena(), .{ .description = "  ", .prompt = "x" })).is_error);

    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Sky", .prompt = "Make the sky blue.", .name = "sky" })).is_error);
    const twice = try f.lanes.start(f.arena(), .{ .description = "Sky again", .prompt = "Again.", .name = "sky" });
    try expect(twice.is_error);
    try expect(std.mem.startsWith(u8, twice.text, "lane sky already has a Codex session working"));
    // Waiting for it says it still works.
    const waited = try f.lanes.wait(f.arena(), "sky", 0);
    try expect(std.mem.startsWith(u8, waited.text, "lane sky: still working"));

    // No name: a lane of its own, named from the task (`-2`: `sky` is taken).
    const other = try f.lanes.start(f.arena(), .{ .description = "Sky", .prompt = "Another sky." });
    try expect(!other.is_error);
    try expect(std.mem.startsWith(u8, other.text, "Started a Codex session in lane sky-2 (.claude/worktrees/sky-2)"));

    // A copy not made: the answer says why, and the chat reads it from there.
    try expectEqualStrings("the project has no checkpoint yet", CodexLanes.whyNoLane("No lane: the project has no checkpoint yet.").?);
    try expect(CodexLanes.whyNoLane(other.text) == null);
}

test "a session started outside a Turbo run has no time or token limit" {
    var f: Fixture = undefined;
    try f.init(.{ .minute_ms = 10 });
    defer f.deinit();

    const reply = try f.lanes.start(f.arena(), .{ .description = "Long", .prompt = "Take your time.", .name = "long" });
    try expect(!reply.is_error);
    try expect(std.mem.indexOf(u8, reply.text, "No time or token limit: it runs until it ends or the person stops it.") != null);
    try f.untilStarted("long");
    // Forty "minutes" (10 ms each here) go by, and it still works.
    const until = std.Io.Timestamp.now(io, .awake).toMilliseconds() + 400;
    while (std.Io.Timestamp.now(io, .awake).toMilliseconds() < until) {
        try f.frame();
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try expectEqual(@as(u32, 1), f.lanes.working());
    try expect(std.mem.indexOf(u8, (try f.lanes.wait(f.arena(), "long", 0)).text, "no time limit") != null);
    // Six million tokens in one turn: it ends done, not stopped.
    try f.cliFile("long.out.jsonl", try turnLines(f.arena(), "Done at last.", 6_000_000));
    try f.untilEnded();
    try expect(std.mem.startsWith(u8, f.group(.done).?.text, "done\nDone at last."));
}

test "a Turbo run holds the sessions started in it to what it has left, and its end stops only those" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();

    f.lanes.setRun(.{ .max_minutes = 30, .max_tokens = 1000 });
    const in_run = try f.lanes.start(f.arena(), .{ .description = "In the run", .prompt = "Wait.", .name = "inrun", .max_tokens = 90_000 });
    try expect(std.mem.indexOf(u8, in_run.text, "Limits: 30 min, 1000 tokens.") != null);
    f.lanes.setRun(null);
    const outside = try f.lanes.start(f.arena(), .{ .description = "Outside", .prompt = "Wait.", .name = "outside" });
    try expect(std.mem.indexOf(u8, outside.text, "No time or token limit") != null);
    try f.untilStarted("inrun");
    try f.untilStarted("outside");

    f.lanes.stopRun();
    try f.untilWorking(1);
    try expect(std.mem.startsWith(u8, f.group(.failed).?.text, "stopped: the Turbo run it was part of ended"));
    try expect(std.mem.indexOf(u8, (try f.lanes.wait(f.arena(), "outside", 0)).text, "still working") != null);
    try f.cliFile("outside.out.jsonl", try turnLines(f.arena(), "Done.", 10));
    try f.untilEnded();
}

/// How long the ended sessions' turn waits for others ending close by, in
/// the test below: an hour, which the test's clock moves past.
const settle_ms = 60 * 60 * 1000;

test "sessions that ended make one turn of the main agent's: not while a turn runs, not for the person's own Stop, not for news already told" {
    var f: Fixture = undefined;
    // An hour to settle, and the test's clock moved past it: a busy machine
    // between a session's end and the next look never reaches it (twenty
    // seconds could be).
    try f.init(.{ .end_settle_ms = settle_ms });
    defer f.deinit();

    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Fox", .prompt = "Fox.", .name = "fox" })).is_error);
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Sky", .prompt = "Sky.", .name = "sky", .max_tokens = 100 })).is_error);
    try f.untilStarted("fox");
    try f.untilStarted("sky");
    try expect(try f.lanes.takeEndedTurn(f.arena(), false) == null);

    // Both end close together: no turn until the last ended a while ago.
    try f.cliFile("fox.out.jsonl", try turnLines(f.arena(), "The fox is made.", 10));
    try f.cliFile("sky.out.jsonl", try turnLines(f.arena(), "The sky is painted.", 500));
    try f.untilEnded();
    try expect(try f.lanes.takeEndedTurn(f.arena(), false) == null);
    _ = f.lanes.clock_offset_ms.fetchAdd(settle_ms + 1000, .monotonic);
    // A turn is running: it waits for that turn's end.
    try expect(try f.lanes.takeEndedTurn(f.arena(), true) == null);
    const turn = (try f.lanes.takeEndedTurn(f.arena(), false)).?;
    try expectEqualStrings("Go on (lane sessions ended: fox done, sky stopped at its token limit)", turn.shown);
    try expect(std.mem.startsWith(u8, turn.text, "zigame started this turn"));
    try expect(std.mem.indexOf(u8, turn.text, "lane fox: done (\"Fox\"") != null);
    try expect(std.mem.indexOf(u8, turn.text, "lane sky: stopped: it went over its token limit") != null);
    try expect(std.mem.endsWith(u8, turn.text, codex_lanes.ended_turn_ask));
    // Once: no second turn, and no note repeats it.
    try expect(try f.lanes.takeEndedTurn(f.arena(), false) == null);
    try expect(try f.lanes.takeNote(f.arena()) == null);

    // The person's own Stop starts none; the note still tells it.
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Kept", .prompt = "Wait.", .name = "kept" })).is_error);
    try f.untilStarted("kept");
    try expect(f.session.lanes.workers.?.stop("kept"));
    try f.untilEnded();
    _ = f.lanes.clock_offset_ms.fetchAdd(settle_ms + 1000, .monotonic);
    try expect(try f.lanes.takeEndedTurn(f.arena(), false) == null);
    try expect(std.mem.indexOf(u8, (try f.lanes.takeNote(f.arena())).?, "lane kept: stopped by the person") != null);

    // A session the main agent already heard of (its answer's note, or
    // lane_wait) starts none.
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Heard", .prompt = "Heard.", .name = "heard" })).is_error);
    try f.untilStarted("heard");
    try f.cliFile("heard.out.jsonl", try turnLines(f.arena(), "Heard.", 10));
    try f.untilEnded();
    try expect(std.mem.indexOf(u8, (try f.lanes.wait(f.arena(), "heard", 0)).text, "lane heard: done") != null);
    _ = f.lanes.clock_offset_ms.fetchAdd(settle_ms + 1000, .monotonic);
    try expect(try f.lanes.takeEndedTurn(f.arena(), false) == null);
}

test "lane_agent raises no card: Claude Code's allowlist and Codex's per-tool overrides approve it" {
    var listed = false;
    for (agent_api.engine_tool_names) |name| listed = listed or std.mem.eql(u8, name, "lane_agent");
    try expect(listed);
    var claude_listed = false;
    for (agent_api.default_allowed_tools) |name| claude_listed = claude_listed or std.mem.eql(u8, name, "mcp__zigame__lane_agent");
    try expect(claude_listed);
    // Codex asks before a tool not annotated read-only unless it is approved
    // here, in every permission mode; a Turbo run is never asked either.
    try expect(codex.toolsOverrideApproves(codex.mcp_tools_override, "lane_agent"));
    try expect(codex.toolsOverrideApproves(codex.mcp_tools_override_all, "lane_agent"));
}

test "a lane session over its token limit or its time is stopped and its group says why; Stop in its lane's view stops it" {
    var f: Fixture = undefined;
    try f.init(.{ .minute_ms = 200 });
    defer f.deinit();

    // Tokens: Codex counts them at the turn's end, and this one went over.
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Big", .prompt = "Spend.", .name = "big", .max_tokens = 100 })).is_error);
    try f.untilStarted("big");
    try f.cliFile("big.out.jsonl", try turnLines(f.arena(), "Spent.", 500));
    try f.untilEnded();
    const over = f.group(.failed).?;
    try expectEqualStrings("codex:big", over.agent_id);
    try expect(std.mem.startsWith(u8, over.text, "stopped: it went over its token limit (700 of 100 tokens)"));
    // Its own card: the main agent's call was not seen.
    try expectEqualStrings("lane-session:big", over.parent_id);
    try expect(std.mem.indexOf(u8, (try f.lanes.takeNote(f.arena())).?, "lane big: stopped: it went over its token limit") != null);
    stream.freeEvents(allocator, try f.seen.toOwnedSlice(allocator));

    // Time: one "minute" here is 200 ms; the stand-in never answers.
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Slow", .prompt = "Wait.", .name = "slow", .max_minutes = 1 })).is_error);
    try f.untilEnded();
    try expect(std.mem.startsWith(u8, f.group(.failed).?.text, "stopped: its time limit (1 min) was reached"));
    stream.freeEvents(allocator, try f.seen.toOwnedSlice(allocator));

    // The person: Stop in the lane's view (`lane_stop` reaches the workers).
    try expect(!(try f.lanes.start(f.arena(), .{ .description = "Kept", .prompt = "Wait.", .name = "kept" })).is_error);
    try f.untilStarted("kept");
    try expect(f.session.lanes.workers.?.stop("kept"));
    try expectEqual(@as(u32, 1), f.workers.stops);
    try f.untilEnded();
    const stopped = f.group(.failed).?;
    try expect(std.mem.startsWith(u8, stopped.text, "stopped by the person\nno checkpoint: it was stopped"));
    try expectEqual(@as(u32, 2), f.router.checkpoints); // the token one and the time one; a stop takes none
}
