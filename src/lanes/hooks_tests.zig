//! Claude Code's lane hooks (`hooks.zig`): what each answers,
//! with the bodies L0 captured from Claude Code 2.1.337 on 2026-12-10
//! (trimmed of paths), on a real session
//! over a scratch repository. The router stands in for the lanes' workers;
//! `editor/lanes_chat_e2e_tests.zig` runs real ones behind a scripted CLI.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const hooks_mod = @import("hooks.zig");
const lane = @import("lane.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const lane_route = @import("../mcp/lane_route.zig");
const server_mod = @import("../mcp/server.zig");
const claude = @import("../agent/claude.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const agent_id = "a9ecf2e505c9c3dc9";
const lane_name = "agent-a9ecf2e505c9c3dc9";

/// Records what it was sent and answers a plain result.
const FakeRouter = struct {
    sent: u32 = 0,
    last_lane: [64]u8 = undefined,
    last_lane_len: usize = 0,
    last_tool: [64]u8 = undefined,
    last_tool_len: usize = 0,
    last_arguments: [512]u8 = undefined,
    last_arguments_len: usize = 0,

    const vtable: lane_route.Router.VTable = .{ .forward = forward };

    fn router(self: *FakeRouter) lane_route.Router {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn forward(ctx: *anyopaque, arena: std.mem.Allocator, lane_arg: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        const self: *FakeRouter = @ptrCast(@alignCast(ctx));
        self.sent += 1;
        self.last_lane_len = copy(&self.last_lane, lane_arg);
        self.last_tool_len = copy(&self.last_tool, tool);
        self.last_arguments_len = copy(&self.last_arguments, arguments_json);
        return .{ .result = try arena.dupe(u8, "{\"content\":[{\"type\":\"text\",\"text\":\"saved\"}]}") };
    }
    fn copy(buffer: []u8, words: []const u8) usize {
        const length = @min(buffer.len, words.len);
        @memcpy(buffer[0..length], words[0..length]);
        return length;
    }
};

/// A lane host that runs nothing.
const NoWorkers = struct {
    starts: u32 = 0,
    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };
    fn workers(self: *NoWorkers) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn start(ctx: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {
        const self: *NoWorkers = @ptrCast(@alignCast(ctx));
        self.starts += 1;
    }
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
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    router: FakeRouter = .{},
    workers: NoWorkers = .{},
    hooks: *hooks_mod.Hooks,

    fn init(self: *Fixture) !void {
        return self.initWith(true);
    }

    /// `checkpoint` false: a repository with no commit yet.
    fn initWith(self: *Fixture, checkpoint: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        if (checkpoint) {
            try test_project.createWithGit(self.root, "empty", "proj");
        } else {
            var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = false });
            project.deinit();
        }
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        const ready = if (checkpoint)
            runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false
        else
            runner.succeeds(allocator, &.{ "init", "-q" }) catch false;
        if (!ready) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try ops_mod.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        self.arena_state = .init(allocator);
        self.router = .{};
        self.workers = .{};
        self.session.lanes = .{ .workers = self.workers.workers() };
        self.hooks = try hooks_mod.Hooks.create(allocator, io, .{ .project_root = self.root, .ops = self.session.ops(), .router = self.router.router() });
    }

    fn deinit(self: *Fixture) void {
        self.hooks.destroy();
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn post(self: *Fixture, event: []const u8, body: []const u8) !server_mod.HookReply {
        return self.hooks.answer(self.arena_state.allocator(), event, body);
    }

    fn postJson(self: *Fixture, event: []const u8, body: []const u8) !std.json.ObjectMap {
        const reply = try self.post(event, body);
        try expectEqual(std.http.Status.ok, reply.status);
        const root = try std.json.parseFromSliceLeaky(std.json.Value, self.arena_state.allocator(), reply.body, .{});
        return root.object;
    }

    fn makeLane(self: *Fixture) !void {
        const body = try std.fmt.allocPrint(self.arena_state.allocator(),
            \\{{"session_id":"79e440ed","transcript_path":"/tmp/t.jsonl","cwd":{f},"prompt_id":"p1","hook_event_name":"WorktreeCreate","name":"agent-{s}"}}
        , .{ std.json.fmt(self.root, .{}), agent_id });
        _ = try self.postJson("WorktreeCreate", body);
    }

    /// The main agent's `Agent` call, as Claude Code 2.1.337 posts its
    /// `PreToolUse` (the 2026-12-10 probe's body, trimmed).
    fn agentCall(self: *Fixture, tool_use_id: []const u8, description: []const u8, kind: []const u8) !server_mod.HookReply {
        return self.post("PreToolUse", try std.fmt.allocPrint(self.arena_state.allocator(),
            \\{{"session_id":"357b89ee","cwd":{f},"prompt_id":"p2","permission_mode":"dontAsk","hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{{"description":{f},"prompt":"Do it.","subagent_type":{f},"run_in_background":true}},"tool_use_id":{f}}}
        , .{ std.json.fmt(self.root, .{}), std.json.fmt(description, .{}), std.json.fmt(kind, .{}), std.json.fmt(tool_use_id, .{}) }));
    }

    /// Claude Code asking for subagent `id`'s copy.
    fn worktree(self: *Fixture, id: []const u8) !server_mod.HookReply {
        return self.post("WorktreeCreate", try std.fmt.allocPrint(self.arena_state.allocator(),
            \\{{"session_id":"357b89ee","cwd":{f},"prompt_id":"p2","hook_event_name":"WorktreeCreate","name":"agent-{s}"}}
        , .{ std.json.fmt(self.root, .{}), id }));
    }

    /// The `Agent` call failed (the probe's `PostToolUseFailure`).
    fn agentFailed(self: *Fixture, tool_use_id: []const u8, why: []const u8) !server_mod.HookReply {
        return self.post("PostToolUseFailure", try std.fmt.allocPrint(self.arena_state.allocator(),
            \\{{"session_id":"357b89ee","cwd":{f},"prompt_id":"p2","hook_event_name":"PostToolUseFailure","tool_name":"Agent","tool_input":{{"description":"x","subagent_type":"lane"}},"tool_use_id":{f},"error":{f},"is_interrupt":false}}
        , .{ std.json.fmt(self.root, .{}), std.json.fmt(tool_use_id, .{}), std.json.fmt(why, .{}) }));
    }

    fn exists(self: *Fixture, relative: []const u8) bool {
        const path = std.fs.path.join(self.arena_state.allocator(), &.{ self.root, relative }) catch return false;
        std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }
};

/// The folder a `WorktreeCreate` answer names.
fn worktreePath(fixture: *Fixture, reply: server_mod.HookReply) ![]const u8 {
    try expectEqual(std.http.Status.ok, reply.status);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena_state.allocator(), reply.body, .{});
    return specific(root.object).?.get("worktreePath").?.string;
}

fn specific(reply: std.json.ObjectMap) ?std.json.ObjectMap {
    const value = reply.get("hookSpecificOutput") orelse return null;
    return if (value == .object) value.object else null;
}

test "WorktreeCreate makes the subagent's lane from its agent id, with its worker, and answers the folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const body = try std.fmt.allocPrint(fixture.arena_state.allocator(),
        \\{{"session_id":"79e440ed","transcript_path":"/tmp/t.jsonl","cwd":{f},"prompt_id":"p1","hook_event_name":"WorktreeCreate","name":"agent-{s}"}}
    , .{ std.json.fmt(fixture.root, .{}), agent_id });
    const reply = try fixture.postJson("WorktreeCreate", body);
    const output = specific(reply).?;
    try expectEqualStrings("WorktreeCreate", output.get("hookEventName").?.string);
    const folder = output.get("worktreePath").?.string;
    const expected = try std.fs.path.join(fixture.arena_state.allocator(), &.{ fixture.root, ".claude", "worktrees", lane_name });
    try expectEqualStrings(expected, folder);
    // A real checkout of the project, on its own branch, with its record.
    try std.Io.Dir.cwd().access(io, try std.fs.path.join(fixture.arena_state.allocator(), &.{ folder, "project.json" }), .{});
    const record = lane.readRecord(fixture.arena_state.allocator(), io, folder);
    try expectEqualStrings(agent_id, record.agent_id);
    try expectEqual(@as(u32, 1), fixture.workers.starts);
    try expectEqualStrings(lane_name, (try fixture.hooks.laneOfAgent(fixture.arena_state.allocator(), agent_id)).?);

    // The same subagent again (a CLI that retried): the same lane, kept.
    const again = specific(try fixture.postJson("WorktreeCreate", body)).?;
    try expectEqualStrings(folder, again.get("worktreePath").?.string);
}

test "PreToolUse stamps a lane subagent's zigame call with its own lane over the model's, and decides nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    const lane_folder = try std.fs.path.join(fixture.arena_state.allocator(), &.{ fixture.root, ".claude", "worktrees", lane_name });
    const body = try std.fmt.allocPrint(fixture.arena_state.allocator(),
        \\{{"session_id":"79e440ed","cwd":{f},"agent_id":"{s}","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__spawn","tool_input":{{"name":"Fox","lane":"model-wrote-this","components":{{"Transform":{{}}}}}},"tool_use_id":"toolu_01FLLJphZkp4zxnmkr5SeaqQ","mcp_server":{{"name":"zigame"}}}}
    , .{ std.json.fmt(lane_folder, .{}), agent_id });
    const output = specific(try fixture.postJson("PreToolUse", body)).?;
    try expectEqualStrings("PreToolUse", output.get("hookEventName").?.string);
    // No decision: the card, or Turbo mode, still decides.
    try expect(output.get("permissionDecision") == null);
    const input = output.get("updatedInput").?.object;
    try expectEqualStrings(lane_name, input.get("lane").?.string);
    try expectEqualStrings("Fox", input.get("name").?.string);
    try expect(input.get("components").? == .object);
    // The chat's approval card learns the lane from the call's id.
    try expectEqualStrings(lane_name, (try fixture.hooks.laneOfToolUse(fixture.arena_state.allocator(), "toolu_01FLLJphZkp4zxnmkr5SeaqQ")).?);
}

test "PreToolUse leaves the main agent, other tools and other subagents alone, and refuses a lane subagent with no copy" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    const unchanged = [_][]const u8{
        // The main agent's own call carries no agent id.
        \\{"session_id":"s","cwd":"/p","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__spawn","tool_input":{"name":"Fox"},"tool_use_id":"toolu_main"}
        ,
        // Not zigame's tool.
        \\{"session_id":"s","agent_id":"a9ecf2e505c9c3dc9","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"tool_use_id":"toolu_b"}
        ,
        // A tool that never goes to a lane: the person's card.
        \\{"session_id":"s","agent_id":"a9ecf2e505c9c3dc9","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__ask_person","tool_input":{"question":"which?"},"tool_use_id":"toolu_q"}
        ,
        // Another kind of subagent works on the main copy, as without lanes.
        \\{"session_id":"s","agent_id":"b00000000000000000","agent_type":"Explore","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__list_entities","tool_input":{},"tool_use_id":"toolu_e"}
    };
    for (unchanged) |body| {
        const reply = try fixture.post("PreToolUse", body);
        try expectEqual(std.http.Status.ok, reply.status);
        try expectEqualStrings("{}", reply.body);
    }
    const orphan = specific(try fixture.postJson("PreToolUse",
        \\{"session_id":"s","agent_id":"c11111111111111111","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__spawn","tool_input":{"name":"Fox"},"tool_use_id":"toolu_o"}
    )).?;
    try expectEqualStrings("deny", field(orphan, "permissionDecision"));
    try expect(std.mem.indexOf(u8, field(orphan, "permissionDecisionReason"), "never acts on the main copy") != null);
}

fn field(object: std.json.ObjectMap, key: []const u8) []const u8 {
    return object.get(key).?.string;
}

/// A subagent's own tool (`Edit`, `Bash`…) as Claude Code posts its
/// `PreToolUse`: `cwd` its folder (empty: none), `input` the tool's.
fn ownCall(fixture: *Fixture, id: []const u8, kind: []const u8, cwd: []const u8, tool: []const u8, input: []const u8, tool_use_id: []const u8) !server_mod.HookReply {
    const arena = fixture.arena_state.allocator();
    const where = if (cwd.len > 0) try std.fmt.allocPrint(arena, "\"cwd\":{f},", .{std.json.fmt(cwd, .{})}) else "";
    const who = if (id.len > 0) try std.fmt.allocPrint(arena, "\"agent_id\":\"{s}\",\"agent_type\":\"{s}\",", .{ id, kind }) else "";
    return fixture.post("PreToolUse", try std.fmt.allocPrint(arena,
        \\{{"session_id":"79e440ed",{s}{s}"permission_mode":"plan","hook_event_name":"PreToolUse","tool_name":"{s}","tool_input":{s},"tool_use_id":"{s}"}}
    , .{ where, who, tool, input, tool_use_id }));
}

fn pathInput(arena: std.mem.Allocator, key: []const u8, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"{s}\":{f},\"content\":\"x\"}}", .{ key, std.json.fmt(path, .{}) });
}

test "PreToolUse marks a lane subagent's own Edit, Write or Bash inside its copy as its lane's, and decides nothing; outside it, another subagent's and the main agent's are no lane's" {
    // The
    // approve bridge reads the mark (`laneOfToolUse`) in a plan turn.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    const arena = fixture.arena_state.allocator();
    const folder = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees", lane_name });
    const in = struct {
        fn path(a: std.mem.Allocator, base: []const u8, rest: []const []const u8) ![]const u8 {
            const parts = try std.mem.concat(a, []const u8, &.{ &.{base}, rest });
            return std.fs.path.join(a, parts);
        }
    };

    const Case = struct { tool: []const u8, cwd: []const u8, input: []const u8 };
    const inside = [_]Case{
        .{ .tool = "Edit", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, folder, &.{ "scripts", "fox.lua" })) },
        // A file not there yet, in a folder not there yet.
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, folder, &.{ "new", "den", "notes.md" })) },
        .{ .tool = "MultiEdit", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, folder, &.{"game.json"})) },
        .{ .tool = "NotebookEdit", .cwd = folder, .input = try pathInput(arena, "notebook_path", try in.path(arena, folder, &.{"tune.ipynb"})) },
        // A path relative to its folder, and a `..` that stays in it.
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", "scripts/../scripts/sky.lua") },
        // A shell whose working folder is its copy, or a folder in it.
        .{ .tool = "Bash", .cwd = folder, .input = "{\"command\":\"zig build\"}" },
        .{ .tool = "PowerShell", .cwd = try in.path(arena, folder, &.{"scripts"}), .input = "{\"command\":\"dir\"}" },
        // A tool that touches no file of the project.
        .{ .tool = "WebFetch", .cwd = folder, .input = "{\"url\":\"https://example.com/fox.png\",\"prompt\":\"what is it\"}" },
    };
    for (inside, 0..) |case, index| {
        const id = try std.fmt.allocPrint(arena, "toolu_in_{d}", .{index});
        const reply = try ownCall(&fixture, agent_id, "lane", case.cwd, case.tool, case.input, id);
        try expectEqual(std.http.Status.ok, reply.status);
        // No decision and no new input: the allow list, the card or Turbo
        // mode decides, as for any call.
        try expectEqualStrings("{}", reply.body);
        const marked = try fixture.hooks.laneOfToolUse(arena, id);
        if (marked == null) std.debug.print("{s} in {s} with {s}: not marked as its lane's\n", .{ case.tool, case.cwd, case.input });
        try expectEqualStrings(lane_name, marked orelse return error.TestNotMarked);
    }

    // Outside its copy: the main copy, a `..` out of it, another lane's copy,
    // a folder whose name only starts like its own, its git metadata, a shell
    // on the main copy or nowhere said, a path with no folder to read it from.
    const other = try in.path(arena, fixture.root, &.{ ".claude", "worktrees", "sky", "a.txt" });
    const outside = [_]Case{
        .{ .tool = "Edit", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, fixture.root, &.{ "scripts", "fox.lua" })) },
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, folder, &.{ "..", "..", "..", "escape.txt" })) },
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", "../../../escape.txt") },
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", other) },
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", try std.fmt.allocPrint(arena, "{s}-2{c}a.txt", .{ folder, std.fs.path.sep })) },
        .{ .tool = "Write", .cwd = folder, .input = try pathInput(arena, "file_path", try in.path(arena, folder, &.{".git"})) },
        .{ .tool = "Edit", .cwd = folder, .input = "{\"old_string\":\"a\",\"new_string\":\"b\"}" },
        .{ .tool = "Write", .cwd = "", .input = try pathInput(arena, "file_path", "scripts/fox.lua") },
        .{ .tool = "Bash", .cwd = fixture.root, .input = "{\"command\":\"zig build\"}" },
        .{ .tool = "Bash", .cwd = "", .input = "{\"command\":\"zig build\"}" },
    };
    for (outside, 0..) |case, index| {
        const id = try std.fmt.allocPrint(arena, "toolu_out_{d}", .{index});
        const reply = try ownCall(&fixture, agent_id, "lane", case.cwd, case.tool, case.input, id);
        try expectEqualStrings("{}", reply.body);
        const marked = try fixture.hooks.laneOfToolUse(arena, id);
        if (marked != null) std.debug.print("{s} in {s} with {s}: marked as its lane's\n", .{ case.tool, case.cwd, case.input });
        try expect(marked == null);
    }

    // A link inside its copy that leads out of it is not its copy.
    if (@import("builtin").os.tag != .windows) {
        const link = try in.path(arena, folder, &.{"out"});
        try std.Io.Dir.cwd().symLink(io, fixture.root, link, .{ .is_directory = true });
        _ = try ownCall(&fixture, agent_id, "lane", folder, "Write", try pathInput(arena, "file_path", try in.path(arena, link, &.{"a.txt"})), "toolu_link");
        try expect((try fixture.hooks.laneOfToolUse(arena, "toolu_link")) == null);
    }

    // Another kind of subagent, and the main agent, in the lane's folder: no
    // lane's (the gate of a plan turn refuses them).
    const fox = try pathInput(arena, "file_path", try in.path(arena, folder, &.{"fox.lua"}));
    try expectEqualStrings("{}", (try ownCall(&fixture, "b00000000000000000", "Explore", folder, "Edit", fox, "toolu_explore")).body);
    try expect((try fixture.hooks.laneOfToolUse(arena, "toolu_explore")) == null);
    try expectEqualStrings("{}", (try ownCall(&fixture, "", "", folder, "Write", fox, "toolu_main")).body);
    try expect((try fixture.hooks.laneOfToolUse(arena, "toolu_main")) == null);
    // A tool zigame does not judge: passes, no lane's.
    try expectEqualStrings("{}", (try ownCall(&fixture, agent_id, "lane", folder, "Read", fox, "toolu_read")).body);
    try expect((try fixture.hooks.laneOfToolUse(arena, "toolu_read")) == null);

    // A lane subagent whose copy is gone is refused, as for its zigame calls.
    const orphan = specific(try fixture.postJson("PreToolUse", try std.fmt.allocPrint(arena,
        \\{{"session_id":"s","cwd":{f},"agent_id":"c11111111111111111","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{s},"tool_use_id":"toolu_orphan"}}
    , .{ std.json.fmt(folder, .{}), fox }))).?;
    try expectEqualStrings("deny", field(orphan, "permissionDecision"));
    try expect(std.mem.indexOf(u8, field(orphan, "permissionDecisionReason"), "never acts on the main copy") != null);
}

test "Claude Code's PreToolUse matcher names every own tool zigame judges for a lane, beside zigame's and Agent" {
    var names = std.mem.splitScalar(u8, claude.pre_tool_use_matcher, '|');
    var seen: usize = 0;
    while (names.next()) |name| {
        if (hooks_mod.ownTool(name) != null) seen += 1;
    }
    try expectEqual(hooks_mod.own_tools.len, seen);
    try expect(std.mem.startsWith(u8, claude.pre_tool_use_matcher, hooks_mod.tool_prefix ++ ".*|Agent|"));
}

test "SubagentStop checkpoints the lane's copy under its task, and an unknown subagent's end does nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    // The stream's `task_started.description` names it; its record says so.
    fixture.hooks.label(agent_id, "Make the fox pack\nwith three foxes");
    const folder = try std.fs.path.join(fixture.arena_state.allocator(), &.{ fixture.root, ".claude", "worktrees", lane_name });
    try expectEqualStrings("Make the fox pack", lane.readRecord(fixture.arena_state.allocator(), io, folder).label);

    const body = try std.fmt.allocPrint(fixture.arena_state.allocator(),
        \\{{"session_id":"79e440ed","cwd":{f},"agent_id":"{s}","agent_type":"lane","hook_event_name":"SubagentStop","stop_hook_active":false,"last_assistant_message":"Done: three foxes.","agent_transcript_path":"/tmp/a.jsonl","background_tasks":[]}}
    , .{ std.json.fmt(folder, .{}), agent_id });
    const reply = try fixture.post("SubagentStop", body);
    try expectEqualStrings("{}", reply.body);
    try expectEqual(@as(u32, 1), fixture.router.sent);
    try expectEqualStrings(lane_name, fixture.router.last_lane[0..fixture.router.last_lane_len]);
    try expectEqualStrings("checkpoint", fixture.router.last_tool[0..fixture.router.last_tool_len]);
    try expectEqualStrings("{\"summary\":\"Make the fox pack\"}", fixture.router.last_arguments[0..fixture.router.last_arguments_len]);

    _ = try fixture.post("SubagentStop",
        \\{"session_id":"s","agent_id":"d22222222222222222","agent_type":"lane","hook_event_name":"SubagentStop","last_assistant_message":"x"}
    );
    try expectEqual(@as(u32, 1), fixture.router.sent);
}

test "a lane made before its label came keeps the subagent's last words as its checkpoint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    _ = try fixture.post("SubagentStop",
        \\{"session_id":"s","agent_id":"a9ecf2e505c9c3dc9","agent_type":"lane","hook_event_name":"SubagentStop","last_assistant_message":"\n  Built the level.\nMore words."}
    );
    try expectEqualStrings("{\"summary\":\"Built the level.\"}", fixture.router.last_arguments[0..fixture.router.last_arguments_len]);
}

test "a hostile hook body is refused: not JSON, not an object, a worktree name zigame cannot make" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expectEqual(std.http.Status.bad_request, (try fixture.post("PreToolUse", "not json")).status);
    try expectEqual(std.http.Status.bad_request, (try fixture.post("PreToolUse", "[1]")).status);
    try expectEqual(std.http.Status.internal_server_error, (try fixture.post("WorktreeCreate", "{\"name\":\"agent-../../etc\"}")).status);
    try expectEqual(std.http.Status.internal_server_error, (try fixture.post("WorktreeCreate", "{}")).status);
    try expectEqual(@as(u32, 0), fixture.workers.starts);
    // An event zigame has no hook for: nothing.
    try expectEqualStrings("{}", (try fixture.post("Notification", "{\"message\":\"hi\"}")).body);
}

test "the editor's server answers a hook only with its token, which the CLI sends in the header the server reads" {
    try std.testing.expect(std.ascii.eqlIgnoreCase(claude.hooks_token_header, server_mod.hook_token_header));
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const server = try server_mod.Server.start(allocator, .{ .port = 0, .io = io, .project_dir = fixture.root, .hooks = fixture.hooks.handler() }, fixture.session.ops());
    defer server.stop();
    const arena = fixture.arena_state.allocator();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.port()});
    const body = "{\"session_id\":\"s\",\"tool_name\":\"Bash\",\"tool_input\":{}}";

    try expectEqual(std.http.Status.unauthorized, (try fetch(arena, try std.fmt.allocPrint(arena, "{s}/hooks/PreToolUse", .{base}), .POST, null, body)).status);
    try expectEqual(std.http.Status.unauthorized, (try fetch(arena, try std.fmt.allocPrint(arena, "{s}/hooks/PreToolUse", .{base}), .POST, "0000", body)).status);
    const fine = try fetch(arena, try std.fmt.allocPrint(arena, "{s}/hooks/PreToolUse", .{base}), .POST, fixture.hooks.token(), body);
    try expectEqual(std.http.Status.ok, fine.status);
    try expectEqualStrings("{}", fine.body);
    try expectEqual(std.http.Status.method_not_allowed, (try fetch(arena, try std.fmt.allocPrint(arena, "{s}/hooks/PreToolUse", .{base}), .GET, fixture.hooks.token(), null)).status);
    try expectEqual(std.http.Status.not_found, (try fetch(arena, try std.fmt.allocPrint(arena, "{s}/hooks/..%2Fmcp", .{base}), .POST, fixture.hooks.token(), body)).status);
}

test "a lane subagent's copy is named from its task: its Agent call's description, seen before WorktreeCreate, in order; one task twice gets -2" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // The Agent calls pass with no decision: the person's card or Turbo's.
    for ([_][2][]const u8{ .{ "toolu_fox", "Make the fox pack" }, .{ "toolu_fox2", "Make the fox pack" }, .{ "toolu_sky", "Paint the sky" } }) |call| {
        const reply = try fixture.agentCall(call[0], call[1], "lane");
        try expectEqual(std.http.Status.ok, reply.status);
        try expectEqualStrings("{}", reply.body);
    }
    // Another kind of subagent's call is not a lane's.
    try expectEqualStrings("{}", (try fixture.agentCall("toolu_explore", "Look around", "Explore")).body);
    // In the order Claude Code asks for their copies.
    try expectEqualStrings("make-the-fox-pack", std.fs.path.basename(try worktreePath(&fixture, try fixture.worktree("a0000000000000001"))));
    try expectEqualStrings("make-the-fox-pack-2", std.fs.path.basename(try worktreePath(&fixture, try fixture.worktree("a0000000000000002"))));
    const sky = try worktreePath(&fixture, try fixture.worktree("a0000000000000003"));
    try expectEqualStrings("paint-the-sky", std.fs.path.basename(sky));
    // The agent id stays the key; the record keeps the task as its label.
    try expectEqualStrings("paint-the-sky", (try fixture.hooks.laneOfAgent(arena, "a0000000000000003")).?);
    try expectEqualStrings("Paint the sky", lane.readRecord(arena, io, sky).label);
    try expectEqualStrings("a0000000000000003", lane.readRecord(arena, io, sky).agent_id);
    // The chat finds a group's lane by its Agent call.
    try expectEqualStrings("make-the-fox-pack-2", (try fixture.hooks.laneOfAgentCall(arena, "toolu_fox2")).?);
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.laneOfAgentCall(arena, "toolu_explore"));
    // A subagent that asks again gets its own copy back, by its agent id.
    _ = try fixture.agentCall("toolu_next", "Next one", "lane");
    try expectEqualStrings(sky, try worktreePath(&fixture, try fixture.worktree("a0000000000000003")));
    try expectEqual(@as(usize, 3), (try fixture.session.ops().laneLs(arena)).lanes.len);
    // ...and the waiting call is still the next subagent's.
    try expectEqualStrings("next-one", std.fs.path.basename(try worktreePath(&fixture, try fixture.worktree("a0000000000000004"))));
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.takeNote(arena));
}

test "with no checkpoint yet, PreToolUse refuses a lane subagent's Agent call and says why; nothing is made" {
    var fixture: Fixture = undefined;
    try fixture.initWith(false);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const reply = try fixture.agentCall("toolu_early", "Make the fox pack", "lane");
    try expectEqual(std.http.Status.ok, reply.status);
    const output = specific((try std.json.parseFromSliceLeaky(std.json.Value, arena, reply.body, .{})).object).?;
    try expectEqualStrings("deny", field(output, "permissionDecision"));
    const reason = field(output, "permissionDecisionReason");
    try expect(std.mem.indexOf(u8, reason, lane.no_checkpoint_sentence) != null);
    try expect(std.mem.indexOf(u8, reason, "Make a checkpoint first") != null);
    // The chat's group says why.
    try expectEqualStrings(lane.no_checkpoint_sentence, (try fixture.hooks.failureOf(arena, "toolu_early")).?);
    // Other subagents are not zigame's to refuse.
    try expectEqualStrings("{}", (try fixture.agentCall("toolu_explore", "Look around", "Explore")).body);
    // The refusal told the agent already: nothing for its next answer.
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.takeNote(arena));
    try expect(!fixture.exists(".claude/worktrees"));
}

test "a copy zigame cannot make: WorktreeCreate answers 500 with why, never {} or a folder; the chat and the agent's next answer get the reason, once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // Where the copies go is a file: git cannot make one there.
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ fixture.root, ".claude" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees" }), .data = "not a folder" });
    try expectEqualStrings("{}", (try fixture.agentCall("toolu_fox", "Make the fox pack", "lane")).body);
    const reply = try fixture.worktree("a0000000000000001");
    try expectEqual(std.http.Status.internal_server_error, reply.status);
    try expect(std.mem.indexOf(u8, reply.body, "worktreePath") == null);
    try expect(std.mem.indexOf(u8, reply.body, "git could not do it") != null);
    try expectEqual(@as(u32, 0), fixture.workers.starts);
    const why = (try fixture.hooks.failureOf(arena, "toolu_fox")).?;
    try expect(std.mem.indexOf(u8, why, "git could not do it") != null);
    // Claude Code fails the call with only "HTTP 500"; zigame's next answer
    // to the main agent says why, once.
    try expectEqualStrings("{}", (try fixture.agentFailed("toolu_fox", "WorktreeCreate hook failed: http://127.0.0.1:1/hooks/WorktreeCreate: HTTP 500")).body);
    const note = (try fixture.hooks.takeNote(arena)).?;
    try expect(std.mem.indexOf(u8, note, "\"Make the fox pack\" did not start") != null);
    try expect(std.mem.indexOf(u8, note, "git could not do it") != null);
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.takeNote(arena));
    try expectEqual(@as(usize, 0), (try fixture.session.ops().laneLs(arena)).lanes.len);
}

test "a copy Claude Code failed the call for is taken away on PostToolUseFailure; one its subagent worked in stays; a failed waiting call is skipped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    _ = try fixture.agentCall("toolu_r", "Rejected copy", "lane");
    try expectEqualStrings("rejected-copy", std.fs.path.basename(try worktreePath(&fixture, try fixture.worktree("a0000000000000001"))));
    // Its answer reached Claude Code too late, say.
    try expectEqualStrings("{}", (try fixture.agentFailed("toolu_r", "WorktreeCreate hook failed: timed out")).body);
    try expect(!fixture.exists(".claude/worktrees/rejected-copy"));
    try expectEqual(@as(usize, 0), (try fixture.session.ops().laneLs(arena)).lanes.len);
    try expectEqual(@as(?[]const u8, null), try fixture.hooks.laneOfAgent(arena, "a0000000000000001"));
    // Nothing of it is kept: nobody worked in it.
    var runner: git_mod.Runner = .{ .io = io, .root = fixture.root };
    try expectEqualStrings("", std.mem.trim(u8, try runner.output(arena, &.{ "branch", "--list", "*rejected-copy*" }), " \r\n"));

    // A subagent that worked in its copy, then failed: the copy stays.
    _ = try fixture.agentCall("toolu_w", "Worked copy", "lane");
    const worked = try worktreePath(&fixture, try fixture.worktree("a0000000000000002"));
    _ = try fixture.postJson("PreToolUse", try std.fmt.allocPrint(arena,
        \\{{"session_id":"s","cwd":{f},"agent_id":"a0000000000000002","agent_type":"lane","hook_event_name":"PreToolUse","tool_name":"mcp__zigame__spawn","tool_input":{{"name":"Fox"}},"tool_use_id":"toolu_w1"}}
    , .{std.json.fmt(worked, .{})}));
    _ = try fixture.agentFailed("toolu_w", "WorktreeCreate hook failed: timed out");
    try expect(fixture.exists(".claude/worktrees/worked-copy"));

    // A call Claude Code failed before asking for its copy is no one's next.
    _ = try fixture.agentCall("toolu_denied", "Denied one", "lane");
    _ = try fixture.agentFailed("toolu_denied", "The user denied this tool.");
    _ = try fixture.agentCall("toolu_after", "After it", "lane");
    try expectEqualStrings("after-it", std.fs.path.basename(try worktreePath(&fixture, try fixture.worktree("a0000000000000003"))));
}

const Fetched = struct { status: std.http.Status, body: []const u8 };

fn fetch(arena: std.mem.Allocator, url: []const u8, method: std.http.Method, token: ?[]const u8, body: ?[]const u8) !Fetched {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const headers: []const std.http.Header = if (token) |value| &.{.{ .name = claude.hooks_token_header, .value = value }} else &.{};
    const fetched = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = headers,
        .response_writer = &response.writer,
    });
    return .{ .status = fetched.status, .body = response.written() };
}

/// A turn that refuses the CLI's own tools, or does not.
const FakeTurn = struct {
    reason: ?[]const u8 = null,

    fn gate(self: *FakeTurn) hooks_mod.TurnGate {
        return .{ .ctx = self, .refuses = refuses };
    }
    fn refuses(ctx: *anyopaque) ?[]const u8 {
        const self: *FakeTurn = @ptrCast(@alignCast(ctx));
        return self.reason;
    }
};

test "a turn that refuses changes is refused at the hook for the CLI's own files and shells on the main copy; its plan file, the web and reading go on" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane();
    const arena = fixture.arena_state.allocator();
    const folder = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees", lane_name });
    const on_main = try pathInput(arena, "file_path", try std.fs.path.join(arena, &.{ fixture.root, "scripts", "fox.lua" }));
    const in_lane = try pathInput(arena, "file_path", try std.fs.path.join(arena, &.{ folder, "fox.lua" }));
    const plan_file = try pathInput(arena, "file_path", "/home/someone/.claude/plans/quiet-fox.md");
    const shell = "{\"command\":\"zig build\"}";

    var turn: FakeTurn = .{ .reason = "this is a plan turn" };
    fixture.hooks.turn_gate = turn.gate();
    const Call = struct { id: []const u8, kind: []const u8, cwd: []const u8, tool: []const u8, input: []const u8, refused: bool };
    const calls = [_]Call{
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "Write", .input = on_main, .refused = true },
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "Edit", .input = on_main, .refused = true },
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "Bash", .input = shell, .refused = true },
        // Another subagent, and a lane's reaching out of its copy.
        .{ .id = "b00000000000000000", .kind = "Explore", .cwd = fixture.root, .tool = "Edit", .input = on_main, .refused = true },
        .{ .id = agent_id, .kind = "lane", .cwd = folder, .tool = "Edit", .input = on_main, .refused = true },
        // A lane works in its own copy; the plan file is planning; the web and
        // reading change nothing.
        .{ .id = agent_id, .kind = "lane", .cwd = folder, .tool = "Edit", .input = in_lane, .refused = false },
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "Write", .input = plan_file, .refused = false },
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "WebFetch", .input = "{\"url\":\"https://example.com\"}", .refused = false },
        .{ .id = "", .kind = "", .cwd = fixture.root, .tool = "Read", .input = on_main, .refused = false },
    };
    for (calls, 0..) |call, index| {
        const reply = try ownCall(&fixture, call.id, call.kind, call.cwd, call.tool, call.input, try std.fmt.allocPrint(arena, "toolu_gate_{d}", .{index}));
        const refused = std.mem.indexOf(u8, reply.body, "\"permissionDecision\":\"deny\"") != null;
        if (refused != call.refused) std.debug.print("{s} by \"{s}\": {s}\n", .{ call.tool, call.kind, reply.body });
        try expectEqual(call.refused, refused);
        if (refused) try expect(std.mem.indexOf(u8, reply.body, "this is a plan turn") != null) else try expectEqualStrings("{}", reply.body);
    }

    // Approved, or any other turn: no decision, as with no gate at all.
    turn.reason = null;
    try expectEqualStrings("{}", (try ownCall(&fixture, "", "", fixture.root, "Write", on_main, "toolu_after")).body);
    fixture.hooks.turn_gate = null;
    try expectEqualStrings("{}", (try ownCall(&fixture, "", "", fixture.root, "Write", on_main, "toolu_none")).body);
}

test "the plan file is a .md straight in a folder named plans, nothing else" {
    for ([_][]const u8{ "/home/someone/.claude/plans/quiet-fox.md", "C:\\Users\\someone\\.claude\\plans\\quiet-fox.md" }) |path| try expect(hooks_mod.isPlanFile(path));
    for ([_][]const u8{ "", "quiet-fox.md", "/game/plans/run.lua", "/game/plans/deep/a.md", "/game/myplans/a.md", "/game/scripts/fox.lua" }) |path| try expect(!hooks_mod.isPlanFile(path));
}
