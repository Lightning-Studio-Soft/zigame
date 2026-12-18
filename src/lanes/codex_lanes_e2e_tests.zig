//! **Under Codex, a session per lane, end to end** (the proof the brief asks for): the editor as
//! `ProjectRuntime` wires it — a session, real `zigame worker` processes, the
//! lanes' Codex sessions (`codex_lanes.zig`) on the MCP server, the agent
//! session hosting a stand-in Codex, and the live chat. The stand-in is a
//! shell script the real `CodexHost` runs, one `codex exec` process per turn as
//! Codex runs them; a thread plays the model behind each process, calling the editor's
//! MCP server as Codex would (a lane's session with the bearer token its
//! environment carries). No paid turn, no network beyond 127.0.0.1.
//!
//! What it shows: the main agent's two `lane_agent` calls start two Codex
//! processes, each in its own lane's folder with its own token in its
//! environment and never on its command line; each one's zigame calls reach
//! only its lane's worker, whatever `lane` it writes; each lane's changes are
//! its own and end in a checkpoint; the chat shows two groups; the token
//! limit stops one session and its group says why; the main copy is
//! untouched; and, Turbo mode off, the chat starts the main agent's next turn
//! itself once both ended: one turn naming how each ended,
//! and no note repeats it.
//!
//! Every worker's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const builtin = @import("builtin");
const lane_paths = @import("lane_paths");
/// The zigame this build made; a build without one skips these tests.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const agent_mod = @import("../agent/agent.zig");
const agent_session = @import("../editor/agent_session.zig");
const chat_pane = @import("../editor/chat_pane.zig");
const chat_composer = @import("../editor/chat_composer.zig");
const conversation = @import("../editor/conversation.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const mcp = @import("../mcp/server.zig");
const blocking_io = @import("../util/blocking_io.zig");
const workers_mod = @import("workers.zig");
const lane_mod = @import("lane.zig");
const codex_lanes = @import("codex_lanes.zig");

const AgentSession = agent_session.AgentSession;
const ChatPane = chat_pane.ChatPane;
const Dir = std.Io.Dir;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// The main copy's folder name: the stand-in names its files by folder.
const main_folder = "game";

/// A stand-in `codex`: each `exec` (one per turn, as Codex runs) records its
/// command line, folder, the lane token in its environment (as Codex reads it
/// to send it) and its prompt under `<dir>/<folder>.<turn>.*`, then prints
/// `<dir>/<folder>.<turn>.out.jsonl` once the model has written it.
fn writeStandIn(dir_path: []const u8) ![]u8 {
    var dir = try Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\dir='{s}'
        \\[ "$1" = "app-server" ] && exit 0
        \\at=$(basename "$PWD")
        \\n=0
        \\while [ -e "$dir/$at.$n.prompt" ]; do n=$((n + 1)); done
        \\printf '%s\n' "$@" > "$dir/$at.$n.argv"
        \\printf '%s' "$PWD" > "$dir/$at.$n.cwd"
        \\printf '%s' "$ZIGAME_LANE_TOKEN" > "$dir/$at.$n.token"
        \\cat > "$dir/$at.$n.part"
        \\mv "$dir/$at.$n.part" "$dir/$at.$n.prompt"
        \\out="$dir/$at.$n.out.jsonl"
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

/// One lane the main agent starts, and what its session does there.
const LaneTask = struct {
    name: []const u8,
    description: []const u8,
    /// The engine call its session makes (with a `lane` that is not its own:
    /// the token decides).
    spawn: []const u8,
    words: []const u8,
    max_tokens: ?u64 = null,
    output_tokens: u64 = 20,
};

const tasks = [_]LaneTask{
    .{ .name = "make-the-fox-pack", .description = "Make the fox pack", .spawn = "{\"name\":\"Fox\",\"lane\":\"main\"}", .words = "Three foxes in the den." },
    .{ .name = "paint-the-sky", .description = "Paint the sky", .spawn = "{\"name\":\"Cloud\",\"lane\":\"make-the-fox-pack\"}", .words = "The sky has a cloud.", .max_tokens = 100, .output_tokens = 500 },
};

/// **The model behind every Codex process**, on its own thread: the main
/// turn's two `lane_agent` calls, then each lane session's turn.
const Model = struct {
    dir_path: []const u8,
    mcp_url: []const u8,
    arena: std.mem.Allocator,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?[]const u8 = null,
    /// What each call answered: the main's `lane_agent`s, then each lane's
    /// `spawn` and its refused `lane_new`.
    started: [tasks.len][]const u8 = undefined,
    spawned: [tasks.len][]const u8 = undefined,
    refused: []const u8 = "",
    /// The main agent's zigame answer in the turn the chat started once both
    /// sessions ended.
    note: []const u8 = "",
    /// Both lane sessions' turns are written.
    lanes_written: std.atomic.Value(bool) = .init(false),
    /// Set by the test when it gives up: the model stops waiting.
    quit: std.atomic.Value(bool) = .init(false),
    /// The stand-in's file the model was waiting for when it stopped.
    waited_for: []const u8 = "",

    fn run(self: *Model) void {
        self.play() catch |err| {
            self.failure = @errorName(err);
        };
        self.done.store(true, .release);
    }

    fn play(self: *Model) !void {
        _ = try self.waitFor(main_folder, 0, "prompt");
        for (tasks, 0..) |task, index| {
            const arguments = try std.json.Stringify.valueAlloc(self.arena, .{
                .description = task.description,
                .prompt = try std.fmt.allocPrint(self.arena, "Spawn it: {s}", .{task.spawn}),
                .max_tokens = task.max_tokens,
            }, .{ .emit_null_optional_fields = false });
            self.started[index] = try callOn(self.arena, self.mcp_url, null, "lane_agent", arguments);
        }
        var main_out: std.Io.Writer.Allocating = .init(self.arena);
        try main_out.writer.writeAll("{\"type\":\"thread.started\",\"thread_id\":\"01a0dd9f-0c9e-7670-b18f-acf5e83f0e26\"}\n{\"type\":\"turn.started\"}\n");
        for (tasks, 0..) |task, index| {
            const arguments = try std.json.Stringify.valueAlloc(self.arena, .{ .description = task.description, .prompt = "…" }, .{});
            try main_out.writer.print("{{\"type\":\"item.started\",\"item\":{{\"id\":\"item_{d}\",\"type\":\"mcp_tool_call\",\"server\":\"zigame\",\"tool\":\"lane_agent\",\"arguments\":{s},\"result\":null,\"error\":null,\"status\":\"in_progress\"}}}}\n", .{ index + 1, arguments });
            try main_out.writer.print("{{\"type\":\"item.completed\",\"item\":{{\"id\":\"item_{d}\",\"type\":\"mcp_tool_call\",\"server\":\"zigame\",\"tool\":\"lane_agent\",\"arguments\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"Started\"}}],\"structured_content\":null}},\"error\":null,\"status\":\"completed\"}}}}\n", .{ index + 1, arguments });
        }
        try main_out.writer.writeAll("{\"type\":\"item.completed\",\"item\":{\"id\":\"item_9\",\"type\":\"agent_message\",\"text\":\"Two lanes are on it.\"}}\n{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":300,\"cached_input_tokens\":0,\"output_tokens\":30}}\n");
        try self.write(main_folder, 0, main_out.written());

        for (tasks, 0..) |task, index| {
            _ = try self.waitFor(task.name, 0, "prompt");
            const token = try self.waitFor(task.name, 0, "token");
            if (token.len == 0) return error.NoLaneToken;
            self.spawned[index] = try callOn(self.arena, self.mcp_url, token, "spawn", task.spawn);
            if (index == 0) self.refused = try callOn(self.arena, self.mcp_url, token, "lane_new", "{\"name\":\"escape\"}");
            const out = try std.fmt.allocPrint(self.arena,
                \\{{"type":"thread.started","thread_id":"01a0dd9f-0c9e-7670-b18f-acf5e83f0e2{d}"}}
                \\{{"type":"turn.started"}}
                \\{{"type":"item.started","item":{{"id":"item_1","type":"mcp_tool_call","server":"zigame","tool":"spawn","arguments":{s},"result":null,"error":null,"status":"in_progress"}}}}
                \\{{"type":"item.completed","item":{{"id":"item_1","type":"mcp_tool_call","server":"zigame","tool":"spawn","arguments":{s},"result":{{"content":[{{"type":"text","text":"spawned"}}],"structured_content":null}},"error":null,"status":"completed"}}}}
                \\{{"type":"item.completed","item":{{"id":"item_2","type":"agent_message","text":"{s}"}}}}
                \\{{"type":"turn.completed","usage":{{"input_tokens":200,"cached_input_tokens":0,"output_tokens":{d}}}}}
                \\
            , .{ index, task.spawn, task.spawn, task.words, task.output_tokens });
            try self.write(task.name, 0, out);
        }
        self.lanes_written.store(true, .release);

        // The main agent's next turn, which the chat starts by itself once
        // both sessions ended (no one types it): its prompt says how each did.
        _ = try self.waitFor(main_folder, 1, "prompt");
        self.note = try callOn(self.arena, self.mcp_url, null, "list_entities", "{}");
        try self.write(main_folder, 1,
            \\{"type":"thread.started","thread_id":"01a0dd9f-0c9e-7670-b18f-acf5e83f0e26"}
            \\{"type":"turn.started"}
            \\{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"Both lanes ended."}}
            \\{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10}}
            \\
        );
    }

    fn path(self: *Model, folder: []const u8, turn: u32, what: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}/{s}.{d}.{s}", .{ self.dir_path, folder, turn, what });
    }

    /// The stand-in's file, once it is there (60 s at most).
    fn waitFor(self: *Model, folder: []const u8, turn: u32, what: []const u8) ![]const u8 {
        const file = try self.path(folder, turn, what);
        var tries: u32 = 0;
        while (tries < 12_000 and !self.quit.load(.acquire)) : (tries += 1) {
            if (Dir.cwd().readFileAlloc(io, file, self.arena, .limited(64 * 1024))) |bytes| return bytes else |_| {}
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        self.waited_for = file;
        return error.StandInNeverStarted;
    }

    /// The turn's output, whole at once (written aside, then renamed).
    fn write(self: *Model, folder: []const u8, turn: u32, data: []const u8) !void {
        const part = try self.path(folder, turn, "out.part");
        try Dir.cwd().writeFile(io, .{ .sub_path = part, .data = data });
        try Dir.cwd().rename(part, Dir.cwd(), try self.path(folder, turn, "out.jsonl"), io);
    }
};

/// One `tools/call` on the editor's MCP server, as Codex makes it: with
/// `Authorization: Bearer <token>` when its session has one.
fn callOn(arena: std.mem.Allocator, url: []const u8, token: ?[]const u8, name: []const u8, arguments: []const u8) ![]const u8 {
    const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, arguments });
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const bearer = if (token) |value| try std.fmt.allocPrint(arena, "Bearer {s}", .{value}) else "";
    const with_token = [_]std.http.Header{ .{ .name = "accept", .value = "application/json, text/event-stream" }, .{ .name = "authorization", .value = bearer } };
    const fetched = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = if (token != null) &with_token else with_token[0..1],
        .response_writer = &response.writer,
    });
    if (fetched.status != .ok) return error.McpHttpFailed;
    return response.written();
}

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    root: []u8,
    cli_dir: []u8,
    mcp_url: []u8,
    environ: std.process.Environ.Map,
    session: *ops_mod.Session,
    workers: *workers_mod.Workers,
    lanes: *codex_lanes.CodexLanes,
    agent: *AgentSession,
    server: *mcp.Server,
    pane: ChatPane,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null) return error.SkipZigTest;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, main_folder });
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
        self.workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = zigame_exe.?, .environ = &self.environ, .quiet = true });
        errdefer self.workers.destroy();
        self.lanes = try codex_lanes.CodexLanes.create(allocator, io, .{
            .ops = self.session.threadSafeOps(),
            .router = self.workers.router(),
            .project_root = self.session.project.root,
            .workers = self.workers.laneWorkers(),
        });
        errdefer self.lanes.destroy();
        self.session.lanes.workers = self.lanes.laneWorkers();

        // The session owns its discoveries' strings.
        const cli = try writeStandIn(self.cli_dir);
        var discoveries: [agent_session.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .codex) cli else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        self.agent = try AgentSession.createWithAll(allocator, &self.session.project, .{ .provider = .codex }, discoveries);
        errdefer self.agent.destroy();
        // The stand-in plays `codex exec`: a process a turn, the prompt on its
        // stdin, JSON lines out. A lane's session runs it
        // (`CodexLanes.newSession`); the main agent's runs the app-server
        // unless told, and the stand-in answers that with nothing.
        self.agent.host.codex.options.transport = .exec;
        self.agent.useCodexLanes(self.lanes);

        self.server = try mcp.Server.start(allocator, .{
            .port = 0,
            .io = io,
            .project_dir = self.session.project.root,
            .approve = self.agent.approveHandler(),
            .gate = self.agent.toolGate(),
            .lanes = self.workers.router(),
            .lane_sessions = self.lanes.sessionsHandler(),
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
    }

    fn deinit(self: *Fixture) void {
        Dir.cwd().writeFile(io, .{ .sub_path = std.fs.path.join(self.arena_state.allocator(), &.{ self.cli_dir, "stop" }) catch "", .data = "stop" }) catch {};
        self.agent.stop();
        self.session.mailbox.close();
        self.server.stop();
        self.agent.useCodexLanes(null);
        self.session.lanes.workers = self.workers.laneWorkers();
        self.lanes.destroy();
        self.workers.destroy();
        self.pane.deinit();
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

    fn recorded(self: *Fixture, folder: []const u8, turn: u32, what: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const file = try std.fmt.allocPrint(arena, "{s}/{s}.{d}.{s}", .{ self.cli_dir, folder, turn, what });
        return Dir.cwd().readFileAlloc(io, file, arena, .limited(64 * 1024));
    }

    /// A main-copy call from this thread, the frames going on meanwhile.
    fn call(self: *Fixture, name: []const u8, arguments: []const u8) ![]const u8 {
        const Call = struct {
            fixture: *Fixture,
            name: []const u8,
            arguments: []const u8,
            answer: anyerror![]const u8 = error.NotAnswered,
            done: std.atomic.Value(bool) = .init(false),
            fn run(pending: *@This()) void {
                pending.answer = callOn(pending.fixture.arena_state.allocator(), pending.fixture.mcp_url, null, pending.name, pending.arguments);
                pending.done.store(true, .release);
            }
        };
        var pending: Call = .{ .fixture = self, .name = name, .arguments = arguments };
        const thread = try std.Thread.spawn(.{}, Call.run, .{&pending});
        while (!pending.done.load(.acquire)) try self.frame();
        thread.join();
        return pending.answer;
    }
};

test "under Codex, the main agent's two lane_agent calls are two Codex sessions, each in its own lane's folder with only its lane: each lane's changes its own, two groups in the chat, a token limit stops one, the main copy untouched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the stand-in's shell: the Linux and macOS tiers
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const main_head = try fixture.git(fixture.root, &.{ "rev-parse", "HEAD" });
    // The main agent was told how to use lanes under Codex.
    const guide = try fixture.session.project.readFile(arena, agent_session.system_prompt_file, 1 << 20);
    try expect(std.mem.indexOf(u8, guide, agent_mod.codex.lane_guide) != null);

    // The model's own arena: it allocates on its thread while this one does.
    var model_arena = std.heap.ArenaAllocator.init(allocator);
    defer model_arena.deinit();
    var model: Model = .{ .dir_path = fixture.cli_dir, .mcp_url = fixture.mcp_url, .arena = model_arena.allocator() };
    const thread = try std.Thread.spawn(.{}, Model.run, .{&model});
    var joined = false;
    defer if (!joined) {
        model.quit.store(true, .release);
        thread.join();
    };
    chat_composer.sendTurnAs(&fixture.pane, "Make the foxes and the sky, side by side", "Make the foxes and the sky, side by side", .normal);

    // The person's turn, both sessions, then the turn the chat starts itself.
    var frames: usize = 0;
    while (frames < 30_000) : (frames += 1) {
        try fixture.frame();
        if (model.done.load(.acquire) and fixture.pane.session_turns >= 2 and !fixture.pane.busy and fixture.lanes.working() == 0 and fixture.pane.subagents.working() == 0) break;
    }
    model.quit.store(true, .release);
    thread.join();
    joined = true;
    if (model.failure) |failure| {
        std.debug.print("the model stopped: {s}, after {d} frames, waiting for {s}\n", .{ failure, frames, std.fs.path.basename(model.waited_for) });
        return error.ModelStopped;
    }
    try expectEqual(@as(u32, 0), fixture.lanes.working());

    // Each lane_agent call made its lane and started its session.
    for (tasks, 0..) |task, index| {
        try expect(std.mem.indexOf(u8, model.started[index], try std.fmt.allocPrint(arena, "Started a Codex session in lane {s} (.claude/worktrees/{s})", .{ task.name, task.name })) != null);
    }
    const listed = try fixture.session.ops().laneLs(arena);
    try expectEqual(@as(usize, 2), listed.lanes.len);

    // Two Codex processes, each in its lane's folder, each with its own
    // token in its environment and never on its command line; the main
    // agent's own process has none.
    var tokens: [tasks.len][]const u8 = undefined;
    for (tasks, 0..) |task, index| {
        const folder = try fixture.laneFolder(task.name);
        try expectEqualStrings(folder, try fixture.recorded(task.name, 0, "cwd"));
        const argv = try fixture.recorded(task.name, 0, "argv");
        try expect(std.mem.indexOf(u8, argv, try std.fmt.allocPrint(arena, "-C\n{s}\n", .{folder})) != null);
        try expect(std.mem.indexOf(u8, argv, agent_mod.codex.lane_bearer_override) != null);
        tokens[index] = try fixture.recorded(task.name, 0, "token");
        try expectEqual(@as(usize, 64), tokens[index].len);
        try expect(std.mem.indexOf(u8, argv, tokens[index]) == null);
        try expect(std.mem.indexOf(u8, try fixture.recorded(task.name, 0, "prompt"), task.description) != null);
    }
    try expect(!std.mem.eql(u8, tokens[0], tokens[1]));
    try expectEqualStrings("", try fixture.recorded(main_folder, 0, "token"));
    try expect(std.mem.indexOf(u8, try fixture.recorded(main_folder, 0, "argv"), agent_mod.codex.lane_bearer_override) == null);
    // A session's calls are its lane's only: the lane tools are refused.
    try expect(std.mem.indexOf(u8, model.refused, "lane make-the-fox-pack's session works on its own copy only") != null);

    // Each lane's changes are its own, whatever `lane` its calls named; the
    // main copy's are looked at last.
    const fox_entities = try fixture.call("list_entities", "{\"lane\":\"make-the-fox-pack\"}");
    const sky_entities = try fixture.call("list_entities", "{\"lane\":\"paint-the-sky\"}");
    try expect(std.mem.indexOf(u8, fox_entities, "Fox") != null and std.mem.indexOf(u8, fox_entities, "Cloud") == null);
    try expect(std.mem.indexOf(u8, sky_entities, "Cloud") != null and std.mem.indexOf(u8, sky_entities, "Fox") == null);

    // Each ended in a checkpoint in its lane, under its task (the token
    // limit stops the session after its turn, keeping what it made).
    try expectEqualStrings("agent: Make the fox pack", try fixture.git(try fixture.laneFolder("make-the-fox-pack"), &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings("agent: Paint the sky", try fixture.git(try fixture.laneFolder("paint-the-sky"), &.{ "log", "-1", "--format=%s" }));
    // The main copy: its one new commit is the first lane's `.gitignore` line.
    const since = try std.fmt.allocPrint(arena, "{s}..HEAD", .{main_head});
    try expectEqualStrings(lane_mod.ignore_commit_subject, try fixture.git(fixture.root, &.{ "log", "--format=%s", since }));

    // The chat: one group per lane under the main agent's call, fox done,
    // sky stopped by its token limit and saying so; no other card.
    var groups: usize = 0;
    var cards: usize = 0;
    for (fixture.pane.convo.entries.items) |*entry| switch (entry.*) {
        .tool => |*tool| {
            cards += 1;
            if (std.mem.eql(u8, tool.name, "lane make-the-fox-pack")) {
                groups += 1;
                try expectEqual(conversation.ToolStatus.ok, tool.status);
                try expect(std.mem.startsWith(u8, tool.summary, "done · Make the fox pack"));
                try expect(std.mem.indexOf(u8, tool.details, "▶ spawn") != null);
                try expect(std.mem.indexOf(u8, tool.details, "Three foxes in the den.") != null);
            } else if (std.mem.eql(u8, tool.name, "lane paint-the-sky")) {
                groups += 1;
                try expectEqual(conversation.ToolStatus.failed, tool.status);
                try expect(std.mem.indexOf(u8, tool.details, "stopped: it went over its token limit (700 of 100 tokens)") != null);
            }
        },
        else => {},
    };
    try expectEqual(@as(usize, 2), groups);
    try expectEqual(@as(usize, 2), cards);
    try expectEqual(@as(usize, 0), fixture.pane.subagents.working());

    // Outside Turbo the chat started the main agent's next turn by itself
    // once both had ended: one turn
    // for the two, its prompt saying how each ended, the transcript why.
    const ended_prompt = try fixture.recorded(main_folder, 1, "prompt");
    try expect(std.mem.indexOf(u8, ended_prompt, "lane make-the-fox-pack: done") != null);
    try expect(std.mem.indexOf(u8, ended_prompt, "lane paint-the-sky: stopped: it went over its token limit") != null);
    var shown: usize = 0;
    for (fixture.pane.convo.entries.items) |*entry| switch (entry.*) {
        .user => |user| shown += @intFromBool(std.mem.startsWith(u8, user.text, "Go on (lane sessions ended: make-the-fox-pack done, paint-the-sky stopped at its token limit)")),
        else => {},
    };
    try expectEqual(@as(usize, 1), shown);
    // Told in that prompt, the news is in no zigame answer after it.
    try expect(std.mem.indexOf(u8, model.note, "a lane session ended") == null);
    try expect(try fixture.lanes.takeNote(arena) == null);
    // And no second turn.
    for (0..200) |_| try fixture.frame();
    if (fixture.recorded(main_folder, 2, "prompt")) |_| return error.TurnStartedTwice else |_| {}
    // The main copy has none of the lanes' changes (asked only now: a main
    // call's answer is where the news goes).
    const main_entities = try fixture.call("list_entities", "{}");
    try expect(std.mem.indexOf(u8, main_entities, "Fox") == null and std.mem.indexOf(u8, main_entities, "Cloud") == null);
}
