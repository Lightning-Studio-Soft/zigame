//! **Cheaper, faster turns** at the session:
//! the model the person picks
//! is saved per provider and reaches the CLI at the next spawn; what each turn
//! cost is measured from the running total the CLI reports, across a reopen;
//! and a plan turn's plan is the ONE prompt the approve bridge lets through to
//! a card while the turn cannot write. Every CLI here is a stand-in script —
//! no paid turn is ever spent.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const stream = agent.stream;
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

/// A project in a temp directory, plus a place for stand-in CLIs beside it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const project = try Project.createWithOptions(allocator, root, "empty", "Turns", .{ .git = false });
        return .{ .tmp = tmp, .root = root, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Write a stand-in CLI that prints `stdout_lines` and exits; returns its
    /// absolute path (the caller frees it). Written again under the same name,
    /// the next spawn runs the new text.
    fn writeCli(self: *Fixture, name: []const u8, stdout_lines: []const []const u8, echo_args: bool) ![]u8 {
        return self.writeCliEx(name, stdout_lines, echo_args, false);
    }

    /// `writeCli`, and with `wait_stdin` the stand-in then waits for its stdin
    /// to close — the way a live session sits between turns.
    fn writeCliEx(self: *Fixture, name: []const u8, stdout_lines: []const []const u8, echo_args: bool, wait_stdin: bool) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, if (is_windows) ".cmd" else "" });
        defer allocator.free(file_name);
        if (is_windows) {
            try text.writer.writeAll("@echo off\r\n");
            if (echo_args) try text.writer.writeAll("echo ARGS %* 1>&2\r\n");
            for (stdout_lines) |line| try text.writer.print("echo {s}\r\n", .{line});
            if (wait_stdin) try text.writer.writeAll(stream.fake_cli_wait_cmd);
        } else {
            try text.writer.writeAll("#!/bin/sh\n");
            if (echo_args) try text.writer.writeAll("echo ARGS \"$@\" >&2\n");
            for (stdout_lines) |line| try text.writer.print("echo '{s}'\n", .{line});
            if (wait_stdin) try text.writer.writeAll(stream.fake_cli_wait_sh);
        }
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = text.written() });
        if (!is_windows) try self.tmp.dir.setFilePermissions(std.testing.io, file_name, @fromBackingInt(@intCast(0o755)), .{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPathFile(std.testing.io, file_name, &buffer);
        return allocator.dupe(u8, buffer[0..length]);
    }

    /// A session over this project whose only installed CLI is `provider` at
    /// `executable` (a copy is handed over: the session frees it).
    fn session(self: *Fixture, provider: api.Provider, executable: ?[]const u8) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.project, .{}, .{
            .provider = provider,
            .executable = if (executable) |path| try allocator.dupe(u8, path) else null,
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        });
        errdefer live.destroy();
        try live.setMcpUrl("http://127.0.0.1:1/mcp");
        return live;
    }
};

/// What a drained run of a stand-in CLI said.
const Drained = struct {
    costs: [8]?f64 = @splat(null),
    cost_count: usize = 0,
    args: ?[]u8 = null,
    init_model: ?[]u8 = null,
    exited: bool = false,

    fn deinit(self: *Drained) void {
        if (self.args) |text| allocator.free(text);
        if (self.init_model) |text| allocator.free(text);
    }
};

/// What `drain` waits for, besides the stand-in's exit.
const Until = enum {
    /// The exit alone.
    exit,
    /// An `init`.
    init,
    /// An `init` and the `ARGS` line. The stand-in prints the line on
    /// stderr before its init on stdout, but each pipe has its own reader,
    /// so on a busy machine the init can come first.
    init_and_args,
};

/// Poll until the stand-in has exited, or saw what `until` names, with no
/// deadline.
fn drain(live: *AgentSession, until: Until) !Drained {
    var seen: Drained = .{};
    errdefer seen.deinit();
    var patience: Patience = .start(std.testing.io, switch (until) {
        .exit => "the stand-in to end",
        .init => "the stand-in's init",
        .init_and_args => "the stand-in's init and argv",
    });
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .init => |info| if (seen.init_model == null) {
                seen.init_model = try allocator.dupe(u8, info.model);
            },
            .result => |result| if (seen.cost_count < seen.costs.len) {
                seen.costs[seen.cost_count] = result.turn_cost_usd;
                seen.cost_count += 1;
            },
            .stderr_line => |line| if (std.mem.startsWith(u8, std.mem.trim(u8, line, " "), "ARGS")) {
                if (seen.args == null) seen.args = try allocator.dupe(u8, line);
            },
            .exited => seen.exited = true,
            else => {},
        };
        if (seen.exited) return seen;
        switch (until) {
            .exit => {},
            .init => if (seen.init_model != null) return seen,
            .init_and_args => if (seen.init_model != null and seen.args != null) return seen,
        }
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
}

const init_line =
    \\{"type":"system","subtype":"init","session_id":"fake-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read"]}
;

fn resultLine(buffer: []u8, total: f64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"ok\",\"num_turns\":1,\"total_cost_usd\":{d},\"duration_ms\":5,\"session_id\":\"fake-session-1\"}}", .{total});
}

test "agent.json keeps the picked model and the conversation's cost total beside what the CLI reported" {
    const json = try agent_session.encodeState(allocator, .{ .session_id = "s1", .model = "claude-opus-5", .model_choice = "opus", .cost_usd = 0.42 });
    defer allocator.free(json);
    var parsed = try agent_session.parseState(allocator, json);
    defer parsed.deinit();
    try expectEqualStrings("opus", parsed.value.model_choice.?);
    try expectEqualStrings("claude-opus-5", parsed.value.model.?);
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), parsed.value.cost_usd.?, 1e-12);
    // A file from before either existed reads as "no choice, total unknown".
    var old = try agent_session.parseState(allocator, "{\"provider\":\"claude\",\"session_id\":\"s1\"}");
    defer old.deinit();
    try expect(old.value.model_choice == null);
    try expect(old.value.cost_usd == null);
}

test "a picked model is saved per provider, survives a reopen and names itself in the title until the CLI confirms one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        const live = try fixture.session(.claude, null);
        defer live.destroy();
        // Claude Code's picker: the CLI's own family aliases.
        try expectEqual(@as(usize, 4), live.modelList().models.len);
        try expect(live.titleModel() == null);
        try expect(try live.setModelChoice("opus"));
        // The same pick twice changes nothing; a name that is really a flag
        // never gets in.
        try expect(!try live.setModelChoice("opus"));
        try expect(!try live.setModelChoice("--dangerously-skip-permissions"));
        try expectEqualStrings("opus", live.model_choice.?);
        // Until an `init` says what "opus" resolved to, the title says "opus".
        try expectEqualStrings("opus", live.titleModel().?);
    }
    // Written to the provider's own file, not only the active one.
    const bytes = try fixture.project.readFile(allocator, ".zigame/agent-claude.json", 4096);
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "\"model_choice\": \"opus\"") != null);
    {
        const reopened = try fixture.session(.claude, null);
        defer reopened.destroy();
        try expectEqualStrings("opus", reopened.model_choice.?);
        // Back to the CLI's default: null, and saved as such.
        try expect(try reopened.setModelChoice(null));
        try expect(reopened.titleModel() == null);
    }
    const reopened_again = try fixture.session(.claude, null);
    defer reopened_again.destroy();
    try expect(reopened_again.model_choice == null);
}

test "each provider keeps its own pick across a switch" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var discoveries: [agent_session.provider_count]agent.Discovery = undefined;
    inline for (comptime std.enums.values(api.Provider), 0..) |provider, index| discoveries[index] = .{
        .provider = provider,
        .executable = null,
        .version = null,
        .install_hint = agent.discover.installHint(provider),
    };
    const live = try AgentSession.createWithAll(allocator, &fixture.project, .{ .provider = .claude }, discoveries);
    defer live.destroy();
    _ = try live.setModelChoice("haiku");
    try live.switchProvider(.codex);
    try expect(live.model_choice == null);
    _ = try live.setModelChoice("gpt-5.5");
    try live.switchProvider(.claude);
    try expectEqualStrings("haiku", live.model_choice.?);
    try live.switchProvider(.codex);
    try expectEqualStrings("gpt-5.5", live.model_choice.?);
}

test "the picked model reaches the CLI at the next spawn: Claude's --model, Codex's -m" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Claude: the stand-in prints the argv it was started with.
    const claude_cli = try fixture.writeCli("args-claude", &.{init_line}, true);
    defer allocator.free(claude_cli);
    const claude = try fixture.session(.claude, claude_cli);
    defer claude.destroy();
    _ = try claude.setModelChoice("sonnet");
    try claude.spawn();
    var seen = try drain(claude, .exit);
    defer seen.deinit();
    const args = seen.args orelse return error.NoArgv;
    try expect(std.mem.indexOf(u8, args, "--model sonnet") != null);

    // With the CLI's default, no flag at all.
    _ = try claude.setModelChoice(null);
    try claude.spawn();
    var bare = try drain(claude, .exit);
    defer bare.deinit();
    try expect(std.mem.indexOf(u8, bare.args orelse return error.NoArgv, "--model") == null);

    // Codex opens a session without a process; its init names the model its
    // turns will be run with (`-m`).
    const codex = try fixture.session(.codex, "C:/fake/codex-never-run.exe");
    defer codex.destroy();
    _ = try codex.setModelChoice("gpt-5.5");
    try codex.spawn();
    var opened = try drain(codex, .init);
    defer opened.deinit();
    try expectEqualStrings("gpt-5.5", opened.init_model.?);
}

test "a conversation nobody wrote in is never resumed, by a restart or a reopened project; its first message saves it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCliEx("silent-claude", &.{init_line}, true, true);
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    try live.spawn();
    var first = try drain(live, .init);
    first.deinit();
    {
        var saved = live.loadState();
        defer saved.deinit();
        try expectEqual(@as(?[]u8, null), saved.session_id);
    }

    // A model picked before the first message: the CLI has no conversation to
    // resume, so it starts a new one, and nothing is said about a lost one.
    _ = try live.setModelChoice("opus");
    try live.restart();
    var second = try drain(live, .init_and_args);
    defer second.deinit();
    try expect(std.mem.indexOf(u8, second.args orelse return error.NoArgs, "--resume") == null);
    try expect(std.mem.indexOf(u8, second.args.?, "--model opus") != null);
    try expect(!live.takeResumeFallback());

    try live.send(.{ .text = "hello" });
    var saved = live.loadState();
    defer saved.deinit();
    try expectEqualStrings("fake-session-1", saved.session_id orelse return error.NotSaved);
}

test "restarting a RUNNING session for a new model resumes the same conversation, once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A stand-in that stays up between turns, like the real CLI.
    const cli = try fixture.writeCliEx("live-claude", &.{init_line}, true, true);
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    // A conversation something was said in (saved, so resumed).
    try live.rememberSessionId("fake-session-1");
    try live.saveState();
    try live.spawn();
    var first = try drain(live, .init);
    first.deinit();
    try expectEqualStrings("fake-session-1", live.session_id.?);

    // The picker's path: save the pick, restart the running CLI with it.
    _ = try live.setModelChoice("opus");
    try live.restart();

    // The restarted CLI's argv and init, however long they take, and at
    // least a second and a half of watching for what must NOT come: the
    // stopped process's exit read as the new one failing its resume, which
    // would start a third, fresh conversation.
    var spawns: usize = 0;
    var resumed_with_model = false;
    var exited = false;
    var saw_init = false;
    var waited: usize = 0;
    var patience: Patience = .start(std.testing.io, "the restarted CLI's argv and init");
    while (waited < 150 or spawns == 0 or !saw_init) : (waited += 1) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| if (std.mem.startsWith(u8, std.mem.trim(u8, line, " "), "ARGS")) {
                spawns += 1;
                if (std.mem.indexOf(u8, line, "--resume fake-session-1") != null and std.mem.indexOf(u8, line, "--model opus") != null) resumed_with_model = true;
            },
            .init => saw_init = true,
            .exited => exited = true,
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    const fallback = live.takeResumeFallback();
    if (fallback or exited or spawns != 1) {
        std.debug.print("after the restart: {d} spawn(s), an exit seen: {}, the resume fallback taken: {}\n", .{ spawns, exited, fallback });
        return error.ConversationReplaced;
    }
    try expect(resumed_with_model);
    try expect(saw_init);
    try expectEqual(agent_session.Status.ready, live.status);
    try expectEqualStrings("fake-session-1", live.session_id.?);
}

test "a conversation the CLI no longer has starts over without a failed turn, and the fresh one is sent what the person wrote" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // What Claude Code 2.1.346 does: with `--resume` a failed result and an
    // exit; without it a session that answers the first turn it is sent.
    const gone = "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"num_turns\":0,\"session_id\":\"gone\",\"total_cost_usd\":0,\"errors\":[\"No conversation found with session ID: gone\"],\"startup_failure_reason\":\"resume_target_not_found\"}";
    const answer = "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"hello back\",\"num_turns\":1,\"total_cost_usd\":0.01,\"duration_ms\":1,\"session_id\":\"fake-session-1\"}";
    const name = if (is_windows) "forgetful.cmd" else "forgetful";
    const script = if (is_windows)
        "@echo off\r\necho %* | findstr /C:\"--resume\" >nul\r\nif not errorlevel 1 (\r\n  ping -n 2 127.0.0.1 >nul\r\n  echo " ++ gone ++ "\r\n  exit /b 1\r\n)\r\necho " ++ init_line ++ "\r\n" ++ stream.fake_cli_wait_cmd ++ "echo " ++ answer ++ "\r\n" ++ stream.fake_cli_wait_cmd
    else
        "#!/bin/sh\ncase \"$*\" in *--resume*) sleep 0.5; echo '" ++ gone ++ "'; exit 1;; esac\necho '" ++ init_line ++ "'\n" ++ stream.fake_cli_wait_sh ++ "echo '" ++ answer ++ "'\n" ++ stream.fake_cli_wait_sh;
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = script });
    if (!is_windows) try fixture.tmp.dir.setFilePermissions(std.testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cli = buffer[0..try fixture.tmp.dir.realPathFile(std.testing.io, name, &buffer)];

    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    try live.rememberSessionId("gone");
    try live.saveState();
    try live.spawn();
    // Sent while the CLI is still finding out that it has no such conversation.
    try live.send(.{ .text = "hello" });

    var results: usize = 0;
    var fallback = false;
    var patience: Patience = .start(std.testing.io, "the fresh conversation's answer");
    while (results == 0) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .exited => {
                fallback = live.takeResumeFallback();
                try expect(live.resent_turns);
            },
            .result => |result| {
                results += 1;
                try expectEqualStrings("hello back", result.text);
            },
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    try expectEqual(@as(usize, 1), results);
    try expect(fallback);
    try expectEqual(@as(u32, 2), live.spawns);
    try expectEqualStrings("fake-session-1", live.session_id.?);
}

test "each turn's cost is the step in the running total, and a reopened conversation measures from the saved one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var first: [160]u8 = undefined;
    var second: [160]u8 = undefined;
    const cli = try fixture.writeCli("cost-claude", &.{ init_line, try resultLine(&first, 0.30), try resultLine(&second, 0.45) }, false);
    defer allocator.free(cli);
    {
        const live = try fixture.session(.claude, cli);
        defer live.destroy();
        try live.spawn();
        var seen = try drain(live, .exit);
        defer seen.deinit();
        try expectEqual(@as(usize, 2), seen.cost_count);
        try std.testing.expectApproxEqAbs(@as(f64, 0.30), seen.costs[0].?, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.15), seen.costs[1].?, 1e-9);
    }
    // The total and the session it belongs to are on disk.
    const bytes = try fixture.project.readFile(allocator, agent_session.state_file, 4096);
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "\"cost_usd\": 0.45") != null);

    // Reopen: the CLI resumes fake-session-1 and its first result carries the
    // conversation's whole total, 0.50 — so this turn cost 0.05, not 0.50.
    var third: [160]u8 = undefined;
    const resumed_cli = try fixture.writeCli("cost-claude", &.{ init_line, try resultLine(&third, 0.50) }, false);
    defer allocator.free(resumed_cli);
    const reopened = try fixture.session(.claude, resumed_cli);
    defer reopened.destroy();
    try reopened.spawn();
    try expect(reopened.resumed);
    var seen = try drain(reopened, .exit);
    defer seen.deinit();
    try expectEqual(@as(usize, 1), seen.cost_count);
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), seen.costs[0].?, 1e-9);
}

// ─── Plan first: the plan is the one prompt that reaches a card ─────────────

/// The approve bridge's call, on its own thread as the MCP listener makes it.
const BridgeCall = struct {
    live: *AgentSession,
    tool_name: []const u8,
    input_json: []const u8,
    reply: ?[]u8 = null,
    /// Set once the call returned (read on the test's thread).
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BridgeCall) void {
        const handler = self.live.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool_name, .input_json = self.input_json, .tool_use_id = "toolu_plan" }) catch null;
        self.done.store(true, .release);
    }
};

/// Poll until the bridge's request is a `permission_request` event; its id.
/// No deadline: the card comes, or the call returns without one.
fn awaitRequest(live: *AgentSession, buffer: []u8, call: *const BridgeCall) ![]const u8 {
    var patience: Patience = .start(std.testing.io, "the plan card");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| {
                try expectEqualStrings(api.plan_tool_name, request.tool_name);
                @memcpy(buffer[0..request.id.len], request.id);
                return buffer[0..request.id.len];
            },
            else => {},
        };
        if (call.done.load(.acquire)) return error.NoPlanCard;
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
}

test "a new turn starts the checkpoint reminder's count again" {
    // The turn before ended in the chat pane's own checkpoint, so the MCP
    // server's count of edits since the last one starts from zero.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Codex is started for each turn and handed the prompt on stdin, so the
    // stand-in reads it as the real one does; one that exits first turns that
    // write into a broken pipe on a busy machine.
    const cli = try fixture.writeCliEx("reminder-codex", &.{"{\"type\":\"turn.completed\"}"}, false, true);
    defer allocator.free(cli);
    const live = try fixture.session(.codex, cli);
    defer live.destroy();
    live.checkpoint_reminder.since.store(17, .monotonic);
    try live.spawn();
    try live.send(.{ .text = "carry on" });
    try expectEqual(@as(u32, 0), live.checkpoint_reminder.since.load(.monotonic));
}

test "during a plan turn the plan reaches a card, every other prompt is denied, and only Approve opens the gate" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude, null);
    defer live.destroy();
    const gate = live.toolGate();
    // What `send(.{ .plan = true })` marks (the CLI is not running here).
    live.read_only_turn.store(true, .release);
    live.plan_turn.store(true, .release);
    try expect(gate.refuses(gate.ctx, "spawn"));

    // An Edit before the plan is approved: denied at once, no card.
    const handler = live.approveHandler();
    const early = try handler.call(handler.ctx, allocator, .{ .tool_name = "Edit", .input_json = "{\"file_path\":\"scripts/ball.lua\"}", .tool_use_id = "toolu_1" });
    defer allocator.free(early);
    try expect(std.mem.startsWith(u8, early, "{\"behavior\":\"deny\""));
    try expect(std.mem.indexOf(u8, early, "plan") != null);
    try expectEqual(@as(usize, 0), live.host.claude.pending.count());

    // The plan: a card, and the listener waits for the person.
    const plan_input = "{\"plan\":\"1. Spawn a red ball\\n2. Give it a RigidBody\"}";
    var rejected: BridgeCall = .{ .live = live, .tool_name = api.plan_tool_name, .input_json = plan_input };
    const reject_thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&rejected});
    var id_buffer: [32]u8 = undefined;
    const reject_id = try awaitRequest(live, &id_buffer, &rejected);
    try live.rejectPlan(reject_id, "Keep planning: make it bounce twice.");
    reject_thread.join();
    defer if (rejected.reply) |reply| allocator.free(reply);
    try expect(std.mem.indexOf(u8, rejected.reply.?, "\"deny\"") != null);
    try expect(std.mem.indexOf(u8, rejected.reply.?, "bounce twice") != null);
    // Rejected: still nothing may change.
    try expect(live.planPending());
    try expect(gate.refuses(gate.ctx, "spawn"));

    // The revised plan, approved: the CLI hears "allow, and leave plan mode",
    // and the engine's gate is open for the rest of the turn.
    var approved: BridgeCall = .{ .live = live, .tool_name = api.plan_tool_name, .input_json = plan_input };
    const approve_thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&approved});
    const approve_id = try awaitRequest(live, &id_buffer, &approved);
    try live.approvePlan(approve_id);
    approve_thread.join();
    defer if (approved.reply) |reply| allocator.free(reply);
    try expect(std.mem.indexOf(u8, approved.reply.?, "\"behavior\":\"allow\"") != null);
    try expect(std.mem.indexOf(u8, approved.reply.?, "\"setMode\"") != null);
    try expect(!live.planPending());
    try expect(!gate.refuses(gate.ctx, "spawn"));
}

test "an approval nobody can deliver closes the gate again, and a CLI without a plan step refuses a plan turn" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude, null);
    defer live.destroy();
    live.read_only_turn.store(true, .release);
    live.plan_turn.store(true, .release);
    // A request id the host never issued (it timed out, the session ended).
    try testing.expectError(error.UnknownRequest, live.approvePlan("req-404"));
    try expect(live.planPending());
    try expect(live.read_only_turn.load(.acquire));

    const codex = try fixture.session(.codex, null);
    defer codex.destroy();
    try testing.expectError(error.PlanUnsupported, codex.send(.{ .text = "plan it", .plan = true }));
    try expect(!codex.read_only_turn.load(.acquire));
    try expect(!codex.planPending());
}

/// One approval prompt on the bridge, from a thread: what a lane asks.
const LaneCall = struct {
    live: *AgentSession,
    tool_name: []const u8,
    input_json: []const u8,
    lane: []const u8 = "",
    reply: ?[]u8 = null,
    /// Set once the call returned (read on the test's thread).
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *LaneCall) void {
        const handler = self.live.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool_name, .input_json = self.input_json, .tool_use_id = "toolu_lane", .lane = self.lane }) catch null;
        self.done.store(true, .release);
    }
};

/// Poll until the bridge's request for `call` is a card; its id. No
/// deadline: the card comes, or the call returns without one.
fn awaitCard(live: *AgentSession, buffer: []u8, call: *const LaneCall) ![]const u8 {
    var patience: Patience = .start(std.testing.io, "the lane call's card");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .permission_request => |request| {
                try expectEqualStrings(call.tool_name, request.tool_name);
                @memcpy(buffer[0..request.id.len], request.id);
                return buffer[0..request.id.len];
            },
            else => {},
        };
        if (call.done.load(.acquire)) return error.NoCard;
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
}

test "in a read-only or plan turn a lane may still be made and changed: lane_new and lane_agent pass the gate, a lane's call is answered as in any turn, the main copy's writes stay refused" {
    // : the agent may try things in copies
    // while it plans, without touching the main project.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude, null);
    defer live.destroy();
    const gate = live.toolGate();
    // What `send(.{ .plan = true })` marks (the CLI is not running here).
    live.read_only_turn.store(true, .release);
    live.plan_turn.store(true, .release);
    // The engine's door: making a lane, and a session in one, pass...
    try expect(!gate.refuses(gate.ctx, "lane_new"));
    try expect(!gate.refuses(gate.ctx, "lane_agent"));
    // ...and every other write to the main copy does not.
    try expect(gate.refuses(gate.ctx, "spawn"));
    try expect(gate.refuses(gate.ctx, "merge_lane"));
    try expect(gate.refuses(gate.ctx, "lane_stop"));

    // Claude Code in plan mode asks even for what its allow list lets
    // through (the ask comes before the list): a call going to a lane is
    // allowed at once, with no card, as in any other turn.
    const handler = live.approveHandler();
    const in_lane = try handler.call(handler.ctx, allocator, .{ .tool_name = "mcp__zigame__spawn", .input_json = "{\"name\":\"Fox\",\"lane\":\"sky\"}", .tool_use_id = "toolu_l1" });
    defer allocator.free(in_lane);
    try expect(std.mem.startsWith(u8, in_lane, "{\"behavior\":\"allow\""));
    // The same call on the main copy, and a tool that ignores `lane`: denied
    // at once, no card, saying a lane may still be used.
    const on_main = try handler.call(handler.ctx, allocator, .{ .tool_name = "mcp__zigame__spawn", .input_json = "{\"name\":\"Fox\"}", .tool_use_id = "toolu_l2" });
    defer allocator.free(on_main);
    try expect(std.mem.startsWith(u8, on_main, "{\"behavior\":\"deny\""));
    try expect(std.mem.indexOf(u8, on_main, "a lane, a copy, may still be made") != null);
    const merge = try handler.call(handler.ctx, allocator, .{ .tool_name = "mcp__zigame__merge_lane", .input_json = "{\"name\":\"sky\",\"lane\":\"sky\"}", .tool_use_id = "toolu_l3" });
    defer allocator.free(merge);
    try expect(std.mem.startsWith(u8, merge, "{\"behavior\":\"deny\""));
    try expectEqual(@as(usize, 0), live.host.claude.pending.count());

    // What asks in any turn asks here too, on a card: making a lane, a
    // lane's download, and a lane's own Codex session's ask.
    const asks = [_]LaneCall{
        .{ .live = live, .tool_name = "mcp__zigame__lane_new", .input_json = "{\"name\":\"sky\"}" },
        .{ .live = live, .tool_name = "mcp__zigame__fetch_asset", .input_json = "{\"url\":\"https://example.com/a.glb\",\"lane\":\"sky\"}" },
        .{ .live = live, .tool_name = "Bash", .input_json = "{\"command\":\"ls\"}", .lane = "sky" },
    };
    for (asks) |template| {
        var call = template;
        const thread = try std.Thread.spawn(.{}, LaneCall.run, .{&call});
        var id_buffer: [32]u8 = undefined;
        const id = awaitCard(live, &id_buffer, &call) catch |err| {
            thread.join();
            if (call.reply) |reply| {
                std.debug.print("{s}: no card; the bridge answered {s}\n", .{ call.tool_name, reply });
                allocator.free(reply);
            }
            return err;
        };
        try live.answerPermission(id, .{ .deny = .{ .message = "not now" } });
        thread.join();
        defer if (call.reply) |reply| allocator.free(reply);
        try expect(std.mem.indexOf(u8, call.reply.?, "not now") != null);
    }
}
