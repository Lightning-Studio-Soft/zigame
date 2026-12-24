//! `antigravity`: Antigravity CLI in the host it shares with Gemini CLI,
//! against what the published program (1.6.3) really prints.
//!
//! Nearly every test puts a recording through the host with no process at all
//! (`gemini.Options.wire`): the fixture is the program's side, and what the
//! host wrote is read line by line. A few start a child: a script that replays
//! a recording, or one that will not leave. No real program, no network, no
//! account.
const std = @import("std");
const builtin = @import("builtin");
const antigravity = @import("antigravity.zig");
const secret_words = @import("../util/secret_words.zig");
const api = @import("api.zig");
const gemini = @import("gemini.zig");
const process_tree = @import("process_tree.zig");
const program_path = @import("../util/program_path.zig");
const stream = @import("stream.zig");
const Door = @import("gemini_bridge_tests.zig").Door;
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const GeminiHost = gemini.GeminiHost;
const is_windows = builtin.os.tag == .windows;

/// Longer than any test runs (`gemini_tests.never_ms` has the why).
pub const never_ms: i64 = 24 * 60 * 60 * 1000;

/// How a session opens: the answers to `initialize`, `session/new` and
/// `session/set_mode`, then two updates nobody asked for.
pub const open_lines = @embedFile("fixtures/antigravity_open.jsonl");
pub const open_count = 5;
/// The turns: the first of each is the host's fourth request.
const files_turns = @embedFile("fixtures/antigravity_files.jsonl");
pub const run_turn = @embedFile("fixtures/antigravity_run.jsonl");
pub const refused_turn = @embedFile("fixtures/antigravity_refused.jsonl");
const engine_turns = @embedFile("fixtures/antigravity_engine.jsonl");
const impostor_turn = @embedFile("fixtures/antigravity_impostor.jsonl");
const steps_turn = @embedFile("fixtures/antigravity_steps.jsonl");
const ask_turn = @embedFile("fixtures/antigravity_ask.jsonl");
const web_turn = @embedFile("fixtures/antigravity_web.jsonl");
const subagent_turns = @embedFile("fixtures/antigravity_subagent.jsonl");
const held_turns = @embedFile("fixtures/antigravity_held.jsonl");
const stopped_turns = @embedFile("fixtures/antigravity_stopped.jsonl");
const typed_turn = @embedFile("fixtures/antigravity_typed.jsonl");
const note_turn = @embedFile("fixtures/antigravity_note.jsonl");
/// A Python program of the agent's, run without a question: a rule in the
/// person's own settings lets it.
const workflow_turn = @embedFile("fixtures/antigravity_workflow.jsonl");
pub const later_turns = @embedFile("fixtures/antigravity_later.jsonl");
const picture_turns = @embedFile("fixtures/antigravity_picture.jsonl");
const offloaded_turn = @embedFile("fixtures/antigravity_offloaded.jsonl");
pub const quota_turn = @embedFile("fixtures/antigravity_quota.jsonl");
/// Two answers to settings, then a turn.
const model_lines = @embedFile("fixtures/antigravity_model.jsonl");
/// The news of a changed mode, told twice.
const mode_lines = @embedFile("fixtures/antigravity_mode.jsonl");
/// Whole sessions of their own.
const resumed_lines = @embedFile("fixtures/antigravity_resumed.jsonl");
pub const signed_out_lines = @embedFile("fixtures/antigravity_signedout.jsonl");

/// The conversation of every recording.
const recorded_session = "5e551011-0000-4000-8000-000000000001";

pub const allowed_answer = "\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}";
pub const refused_answer = "\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"deny\"}";
const stopped_answer = "\"outcome\":{\"outcome\":\"cancelled\"}";
pub const asking = "session/request_permission";

fn has(text: []const u8, words: []const u8) bool {
    return std.mem.indexOf(u8, text, words) != null;
}

/// `opening` and `turns` as a session on `project` hears them: with its folder
/// and the name of its engine server in them.
pub fn scriptFor(project: []const u8, opening: []const u8, turns: []const u8) ![]u8 {
    const allocator = testing.allocator;
    const quoted = try std.json.Stringify.valueAlloc(allocator, project, .{});
    defer allocator.free(quoted);
    const whole = try std.mem.concat(allocator, u8, &.{ opening, turns });
    defer allocator.free(whole);
    const placed = try std.mem.replaceOwned(u8, allocator, whole, "/work/project", quoted[1 .. quoted.len - 1]);
    defer allocator.free(placed);
    var name_buffer: [antigravity.server_name_bytes]u8 = undefined;
    return std.mem.replaceOwned(u8, allocator, placed, "zigame_00000000", antigravity.serverName(&name_buffer, project));
}

/// A project folder, a host with no process, and the recording it is fed.
const Session = struct {
    tmp: testing.TmpDir,
    folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    folder_len: usize = 0,
    wire: std.Io.Writer.Allocating,
    read_to: usize = 0,
    host: *GeminiHost,
    environ: std.process.Environ.Map,
    events: std.ArrayList(api.Event) = .empty,
    script: []u8 = &.{},
    feed: std.mem.TokenIterator(u8, .scalar) = undefined,

    const Setup = struct {
        /// What the program says when the session opens; the turns follow.
        opening: []const u8 = open_lines,
        mcp_url: []const u8 = "http://127.0.0.1:1/mcp",
        allowed: []const []const u8 = &.{},
        denied: []const []const u8 = &.{},
        resume_id: ?[]const u8 = null,
        model: ?[]const u8 = null,
        effort: ?[]const u8 = null,
        trusted: bool = true,
        approvals: bool = true,
        permission_mode: api.PermissionMode = .default,
        system_prompt: ?[]const u8 = null,
        open_timeout_ms: i64 = never_ms,
    };

    /// Fills `self` (its address is kept) and starts the session.
    fn start(self: *Session, turns: []const u8, setup: Setup) !void {
        self.* = .{
            .tmp = testing.tmpDir(.{}),
            .wire = .init(testing.allocator),
            .host = undefined,
            .environ = .init(testing.allocator),
        };
        errdefer self.tmp.cleanup();
        self.folder_len = try self.tmp.dir.realPath(testing.io, &self.folder_buffer);
        self.script = try scriptFor(self.folder(), setup.opening, turns);
        errdefer testing.allocator.free(self.script);
        self.feed = std.mem.tokenizeScalar(u8, self.script, '\n');
        self.host = try GeminiHost.create(testing.allocator, .{
            .cli = &antigravity.antigravity_cli,
            .wire = &self.wire,
            .environ = &self.environ,
            .open_timeout_ms = setup.open_timeout_ms,
            .question_grace_ms = never_ms,
            // Silence ends work the program began by itself; a test says when.
            .quiet_after_words_ms = never_ms,
            .quiet_after_work_ms = never_ms,
        });
        errdefer self.host.destroy();
        return self.spawn(setup);
    }

    fn spawn(self: *Session, setup: Setup) !void {
        var prompt_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const prompt_file: ?[]const u8 = if (setup.system_prompt) |text| blk: {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "guide.md", .data = text });
            break :blk prompt_buffer[0..try self.tmp.dir.realPathFile(testing.io, "guide.md", &prompt_buffer)];
        } else null;
        return self.host.host().spawn(.{
            .provider = .antigravity,
            .executable = "agy",
            .cwd = self.folder(),
            .mcp_url = setup.mcp_url,
            .resume_session_id = setup.resume_id,
            .model = setup.model,
            .effort = setup.effort,
            .allowed_tools = setup.allowed,
            .disallowed_tools = setup.denied,
            .system_prompt_file = prompt_file,
            .permission_mode = setup.permission_mode,
            .approvals_via_mcp = setup.approvals,
            .project_settings = setup.trusted,
        });
    }

    fn stop(self: *Session) void {
        for (self.events.items) |event| stream.freeEvent(testing.allocator, event);
        self.events.deinit(testing.allocator);
        self.host.destroy();
        testing.allocator.free(self.script);
        self.wire.deinit();
        self.environ.deinit();
        self.tmp.cleanup();
    }

    fn folder(self: *const Session) []const u8 {
        return self.folder_buffer[0..self.folder_len];
    }

    fn poll(self: *Session) !void {
        const events = try self.host.host().poll(testing.allocator);
        defer testing.allocator.free(events);
        try self.events.appendSlice(testing.allocator, events);
    }

    fn sayLine(self: *Session, line: []const u8) !void {
        try self.host.pushLine(line);
        try self.poll();
    }

    /// Feeds the next `lines` of the recording, a poll after each.
    fn say(self: *Session, lines: usize) !void {
        for (0..lines) |_| try self.sayLine(self.feed.next() orelse return error.RecordingEnded);
    }

    fn sayRest(self: *Session) !void {
        while (self.feed.next()) |line| try self.sayLine(line);
    }

    /// Feeds the recording up to and with the next line that holds `words`.
    /// What the host wrote before that line is not looked at again.
    fn sayUntil(self: *Session, words: []const u8) !void {
        while (self.feed.next()) |line| {
            const found = has(line, words);
            if (found) _ = self.wrote();
            try self.sayLine(line);
            if (found) return;
        }
        return error.NotRecorded;
    }

    /// Feeds the recording to the end of the turn.
    fn sayTurn(self: *Session) !void {
        return self.sayUntil("\"stopReason\"");
    }

    /// The session opens and is set up for a turn.
    fn open(self: *Session) !void {
        try self.say(open_count);
        _ = self.wrote();
    }

    fn send(self: *Session, words: []const u8) !void {
        return self.host.host().send(.{ .text = words });
    }

    /// Sends `words` and feeds the turn up to its question, and that too.
    fn sendUntilAsked(self: *Session, words: []const u8) !void {
        try self.send(words);
        return self.sayUntil(asking);
    }

    /// The lines the host wrote since the last look, joined.
    fn wrote(self: *Session) []const u8 {
        defer self.read_to = self.wire.written().len;
        return self.wire.written()[self.read_to..];
    }

    /// Polls until the host wrote a line holding `words` (the door's answer
    /// comes from another thread), with no deadline.
    fn waitFor(self: *Session, words: []const u8) ![]const u8 {
        var patience: Patience = .start(testing.io, "the host to pass the door's answer on");
        while (true) {
            try self.poll();
            const text = self.wire.written()[self.read_to..];
            if (has(text, words)) return self.wrote();
            if (patience.due()) std.debug.print("  waiting for {s}; wrote: {s}\n", .{ words, text });
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    /// The last event of a kind.
    fn find(self: *const Session, comptime tag: std.meta.Tag(api.Event)) error{NoSuchEvent}!@FieldType(api.Event, @tagName(tag)) {
        var index = self.events.items.len;
        while (index > 0) {
            index -= 1;
            if (self.events.items[index] == tag) return @field(self.events.items[index], @tagName(tag));
        }
        return error.NoSuchEvent;
    }

    fn count(self: *const Session, tag: std.meta.Tag(api.Event)) usize {
        var seen: usize = 0;
        for (self.events.items) |event| {
            if (event == tag) seen += 1;
        }
        return seen;
    }
};

/// One piece of a message or a thought, as the program sends it.
fn chunkLine(buffer: []u8, kind: []const u8, message_id: []const u8, text_json: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"" ++ recorded_session ++ "\",\"update\":{{\"sessionUpdate\":\"{s}\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}},\"messageId\":\"{s}\"}}}}}}", .{ kind, text_json, message_id });
}

fn endLine(buffer: []u8, reason: []const u8, id: i64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"jsonrpc\":\"2.0\",\"result\":{{\"stopReason\":\"{s}\"}},\"id\":{d}}}", .{ reason, id });
}

/// The answer to a setting that was taken.
fn takenLine(buffer: []u8, id: i64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"jsonrpc\":\"2.0\",\"result\":{{}},\"id\":{d}}}", .{id});
}

/// The program asks about running `command`, a call of the same name as the
/// request.
fn askLine(buffer: []u8, session_id: []const u8, request_id: []const u8, command: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"{s}\",\"toolCall\":{{\"toolCallId\":\"{s}\",\"name\":\"run_command\",\"args\":{{\"CommandLine\":\"{s}\"}},\"title\":\"{s}\"}},\"options\":[{{\"optionId\":\"allow\",\"kind\":\"allow_once\"}},{{\"optionId\":\"deny\",\"kind\":\"reject_once\"}}]}},\"id\":\"{s}\"}}", .{ session_id, request_id, command, command, request_id });
}

/// The news that the program went into the mode that asks nobody.
const left_line = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"" ++ recorded_session ++ "\",\"update\":{\"sessionUpdate\":\"current_mode_update\",\"currentModeId\":\"auto\"}}}";

// ─── A session ──────────────────────────────────────────────────────────────

test "captured: the program is in the mode that asks before the first word reaches it, and a turn is a thought, a read, text and tokens" {
    var session: Session = undefined;
    try session.start(files_turns, .{});
    defer session.stop();
    try session.send("Go");
    const greeting = session.wrote();
    try expect(has(greeting, "\"initialize\""));
    try expect(!has(greeting, "session/prompt"));

    try session.say(1);
    const opening = session.wrote();
    try expect(has(opening, "session/new"));
    try expect(has(opening, "http://127.0.0.1:1/mcp"));

    try session.say(1);
    const mode = session.wrote();
    try expect(has(mode, "session/set_mode") and has(mode, "\"modeId\":\"default\""));
    try expect(!has(mode, "session/prompt"));
    const init = try session.find(.init);
    try expectEqualStrings(recorded_session, init.session_id);
    try expectEqualStrings("gemini-4-neon", init.model);
    var offered = session.host.takeReportedModels() orelse return error.NoModels;
    defer offered.deinit();
    try expectEqual(@as(usize, 3), offered.models.len);

    try session.say(1);
    const prompt = session.wrote();
    try expect(has(prompt, "session/prompt") and has(prompt, "\"text\":\"Go\""));

    try session.sayTurn();
    try expect(has((try session.find(.thinking)).text, "I use a tool."));
    // Reading in the project is not asked about, and has its card.
    const card = try session.find(.tool_use);
    try expectEqualStrings("Read", card.name);
    const read = try session.find(.tool_result);
    try expectEqualStrings(card.id, read.tool_use_id);
    try expect(!read.is_error and has(read.content, "local speed = 1"));
    try expectEqualStrings("Hello from the stand-in after 1 answers.", try session.find(.assistant_text));
    const result = try session.find(.result);
    try expect(result.ok and !result.background);
    try expectEqualStrings("Hello from the stand-in after 1 answers.", result.text);
    try expectEqual(@as(u64, 2400), result.usage.?.input_tokens);
    try expectEqual(@as(u64, 70), result.usage.?.output_tokens);
    try expectEqual(@as(usize, 1), session.count(.result));
}

test "the editor's instructions go with the session, which names the engine's server, and never into a message" {
    var session: Session = undefined;
    try session.start(files_turns, .{ .system_prompt = "EDITOR RULES", .denied = &.{"WebSearch"} });
    defer session.stop();
    // The program reads this one by itself.
    try session.tmp.dir.writeFile(testing.io, .{ .sub_path = "AGENTS.md", .data = "PROJECT RULES" });
    try session.send("Go");
    _ = session.wrote();
    try session.say(1);
    const opening = session.wrote();
    try expect(has(opening, "\"append\":\"EDITOR RULES"));
    var name_buffer: [antigravity.server_name_bytes]u8 = undefined;
    const name = antigravity.serverName(&name_buffer, session.folder());
    // As the server's name, and in the words that say which one the engine is.
    try expectEqual(@as(usize, 2), std.mem.count(u8, opening, name));
    // It asks nobody about a web search, so it is told.
    try expect(has(opening, "never call `search_web`"));
    // Its own instructions send a long answer into a file nobody can open here.
    try expect(has(opening, "write no artifact"));
    try session.say(2);
    const prompt = session.wrote();
    try expect(has(prompt, "\"text\":\"Go\""));
    try expect(!has(session.wire.written(), "PROJECT RULES"));
    try expectEqual(@as(usize, 1), std.mem.count(u8, session.wire.written(), "EDITOR RULES"));
}

test "words that look like one of the program's own commands are sent as words" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.open();
    try session.send("/plan a castle");
    try expect(has(session.wrote(), "\"text\":\"Message: /plan a castle\""));
}

test "captured: a chosen model and its level are set in the open session, one after the other, before the first word" {
    var session: Session = undefined;
    try session.start(model_lines, .{ .model = "gemini-3.1-pro", .effort = "high" });
    defer session.stop();
    try session.send("Go");
    try session.say(2);
    try expectEqualStrings("gemini-3.1-pro", (try session.find(.init)).model);
    _ = session.wrote();
    try session.say(1);
    const model = session.wrote();
    try expect(has(model, "session/set_config_option"));
    try expect(has(model, "\"configId\":\"model\",\"value\":\"gemini-3.1-pro\""));
    try session.say(2);
    try expectEqualStrings("", session.wrote());
    try session.say(1);
    try expect(has(session.wrote(), "\"configId\":\"thought_level\",\"value\":\"high\""));
    try session.say(1);
    const prompt = session.wrote();
    try expect(has(prompt, "session/prompt") and has(prompt, "\"id\":6"));
    try session.sayRest();
    try expect((try session.find(.result)).ok);
}

test "captured: a model or a level this account does not have holds the message back and says so, and the next one asks again" {
    const Case = struct { setup: Session.Setup, said: []const u8, words: []const u8 };
    const cases = [_]Case{
        .{ .setup = .{ .model = "no-such-model" }, .said = "Unknown model ID: no-such-model", .words = "does not offer the model no-such-model" },
        .{ .setup = .{ .effort = "medium" }, .said = "Thinking level \\\"medium\\\" is not offered for model \\\"Gemini 3.1 Pro\\\"", .words = "does not think at the level \"medium\"" },
    };
    for (cases) |case| {
        var session: Session = undefined;
        try session.start("", case.setup);
        defer session.stop();
        try session.send("Go");
        try session.say(open_count);
        var buffer: [256]u8 = undefined;
        try session.sayLine(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":-32602,\"message\":\"{s}\"}},\"id\":4}}", .{case.said}));
        const result = try session.find(.result);
        try expect(!result.ok);
        try expect(has(result.text, case.words));
        try expect(!has(session.wire.written(), "session/prompt"));
        try expectEqual(@as(usize, 0), session.count(.exited));
        _ = session.wrote();
        // Nothing is asked again until the person says something.
        try session.poll();
        try expectEqualStrings("", session.wrote());
        try session.send("Again");
        try expect(has(session.wrote(), "session/set_config_option"));
    }
}

test "nothing is asked of a program that will not go into the mode that asks" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.send("Go");
    try session.say(2);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32602,\"message\":\"Unknown mode\"},\"id\":3}");
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(antigravity.mode_refused_text, result.text);
    try expect(!has(session.wire.written(), "session/prompt"));
}

test "captured: a program that leaves the mode that asks is put back, and stopped when it will not stay" {
    var session: Session = undefined;
    try session.start(mode_lines, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    _ = session.wrote();
    // One change, told twice: it is put back once.
    try session.sayRest();
    const back = session.wrote();
    try expectEqual(@as(usize, 1), std.mem.count(u8, back, "session/set_mode"));
    try expect(has(back, "\"modeId\":\"default\"") and !has(back, "session/cancel"));
    var buffer: [128]u8 = undefined;
    try session.sayLine(try takenLine(&buffer, 5));
    for (6..8) |id| {
        _ = session.wrote();
        try session.sayLine(left_line);
        try expect(has(session.wrote(), "session/set_mode"));
        try session.sayLine(try takenLine(&buffer, @intCast(id)));
    }
    _ = session.wrote();
    try session.sayLine(left_line);
    const last = session.wrote();
    try expect(has(last, "session/cancel") and !has(last, "session/set_mode"));
    try session.sayLine(try endLine(&buffer, "cancelled", 4));
    try expectEqualStrings(antigravity.mode_refused_text, (try session.find(.result)).text);
}

// ─── Resuming ───────────────────────────────────────────────────────────────

test "captured: a resumed conversation goes on without being told again, in the mode that asks" {
    var session: Session = undefined;
    try session.start(resumed_lines, .{ .opening = "", .resume_id = recorded_session, .system_prompt = "EDITOR RULES" });
    defer session.stop();
    _ = session.wrote();
    try session.say(1);
    const opening = session.wrote();
    try expect(has(opening, "session/resume") and has(opening, recorded_session));
    try expect(!has(opening, "session/load") and !has(opening, "session/new"));
    try expect(has(opening, "EDITOR RULES"));
    try session.say(2);
    try expectEqual(@as(usize, 1), session.events.items.len);
    const init = try session.find(.init);
    try expectEqualStrings(recorded_session, init.session_id);
    try expect(!init.started_over);
    // It keeps the mode it had, so it is set here too.
    try expect(has(session.wrote(), "\"modeId\":\"default\""));
    try session.say(1);
    try session.send("Go");
    try expect(has(session.wrote(), "session/prompt"));
    try session.sayRest();
    try expect((try session.find(.result)).ok);
}

test "captured: a conversation the program lost starts fresh, with the turn that waited" {
    var session: Session = undefined;
    try session.start("", .{ .resume_id = "00000000-0000-4000-8000-000000000000", .system_prompt = "EDITOR RULES" });
    defer session.stop();
    try session.send("Go");
    _ = session.wrote();
    try session.say(1);
    try expect(has(session.wrote(), "session/resume"));
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Failed to read session 00000000-0000-4000-8000-000000000000; retry, or load it with session/load\"},\"id\":2}");
    const opening = session.wrote();
    try expect(has(opening, "session/new") and has(opening, "EDITOR RULES"));
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"result\":{\"sessionId\":\"fresh\"},\"id\":3}");
    const init = try session.find(.init);
    try expectEqualStrings("fresh", init.session_id);
    try expect(init.started_over);
    _ = session.wrote();
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":4}");
    const prompt = session.wrote();
    try expect(has(prompt, "session/prompt") and has(prompt, "\"text\":\"Go\""));
    try expectEqual(@as(usize, 0), session.count(.exited));
}

// ─── Permissions ────────────────────────────────────────────────────────────

test "captured: a command waits for the person, who sees it whole, and runs on their yes" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.gate = &gate;
    var session: Session = undefined;
    try session.start(run_turn, .{ .mcp_url = door.url() });
    defer session.stop();
    // A test that failed first opens the gate before the stop waits for the
    // question it holds.
    defer gate.set(testing.io);
    try session.open();
    try session.sendUntilAsked("Go");
    const card = try session.find(.tool_use);
    try expectEqualStrings("Bash", card.name);
    try expectEqualStrings("", session.wrote());
    gate.set(testing.io);
    const answer = try session.waitFor("\"result\"");
    // The request's id is a string, and goes back as one.
    try expect(has(answer, "\"id\":\"7\"") and has(answer, allowed_answer));
    try expect(has(door.last().body, "echo hello > made-by-command.txt"));
    try session.sayTurn();
    const result = try session.find(.tool_result);
    try expectEqualStrings(card.id, result.tool_use_id);
    try expect(!result.is_error and has(result.content, "exited with code 0"));
    // One card, though five lines named the call.
    try expectEqual(@as(usize, 1), session.count(.tool_use));
    try expectEqual(@as(usize, 1), session.count(.tool_result));
    try expect((try session.find(.result)).ok);
}

test "captured: a no ends the program's turn, so the host sends it on with what the person said, and it stays one turn" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"deny\",\"message\":\"leave that folder alone\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(refused_turn, .{ .mcp_url = door.url() });
    defer session.stop();
    try session.open();
    try session.sendUntilAsked("Go");
    try expect(has(try session.waitFor("\"result\""), refused_answer));
    // `cancelled` is the word for a stop.
    try expect(!has(session.wire.written(), stopped_answer));
    try session.sayTurn();
    const card = try session.find(.tool_result);
    try expect(card.is_error);
    try expectEqualStrings("leave that folder alone", card.content);

    // It ended there and told its model none of this, so the host does.
    const onward = session.wrote();
    try expect(has(onward, "\"id\":5,\"method\":\"session/prompt\""));
    try expect(has(onward, "(From the editor, not typed by the person.)"));
    try expect(has(onward, "- run_command (echo hello > made-by-command.txt): leave that folder alone"));
    try expectEqual(@as(usize, 0), session.count(.result));
    try testing.expectError(error.WriteFailed, session.send("Something else"));

    try session.sayTurn();
    try expectEqualStrings("", session.wrote());
    try expectEqual(@as(usize, 1), session.count(.result));
    const result = try session.find(.result);
    try expect(result.ok);
    try expectEqualStrings("Hello from the stand-in after 1 answers.", result.text);
    // The tokens are those of both prompts.
    const used = result.usage orelse return error.NoUsage;
    try expectEqual(@as(u64, 2 * 1200), used.input_tokens);
    try expectEqual(@as(u64, 2 * 35), used.output_tokens);
}

/// The program asks about a command nobody may allow and ends its turn at the
/// no, the turn's prompt being `prompt_id`. What the host wrote then.
fn refusedAtOnce(session: *Session, prompt_id: i64) ![]const u8 {
    var name_buffer: [32]u8 = undefined;
    const command = try std.fmt.bufPrint(&name_buffer, "echo {d}", .{prompt_id});
    var buffer: [1024]u8 = undefined;
    try session.sayLine(try askLine(&buffer, recorded_session, command, command));
    try expect(has(session.wrote(), refused_answer));
    try session.sayLine(try endLine(&buffer, "end_turn", prompt_id));
    return session.wrote();
}

test "an agent that asks only for what is refused is sent on a few times, then the turn ends and says why" {
    var session: Session = undefined;
    try session.start("", .{ .approvals = false });
    defer session.stop();
    try session.open();
    try session.send("Go");
    _ = session.wrote();
    var prompt_id: i64 = 4;
    for (0..2) |round| {
        // A call that ran in between starts the count again.
        if (round == 1) try session.sayLine("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"" ++ recorded_session ++ "\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"a-read\",\"name\":\"read_file\",\"args\":{\"Path\":\"/work/project/a.lua\"},\"status\":\"completed\"}}}");
        for (0..GeminiHost.max_sent_on) |_| {
            try expect(has(try refusedAtOnce(&session, prompt_id), "): nobody is here to ask"));
            prompt_id += 1;
        }
    }
    try expectEqual(@as(usize, 0), session.count(.result));
    try expectEqualStrings("", try refusedAtOnce(&session, prompt_id));
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(antigravity.refused_often_text, result.text);
    try session.send("Something else");
    try expect(has(session.wrote(), "\"text\":\"Something else\""));
}

test "what was refused is told at the end of the turn, though the agent has said something since" {
    var session: Session = undefined;
    try session.start("", .{ .approvals = false });
    defer session.stop();
    try session.open();
    try session.send("Go");
    var buffer: [1024]u8 = undefined;
    // A subagent's call: the program tells the main agent only that it stopped.
    try session.sayLine(try askLine(&buffer, recorded_session, "a-subagent:its-call", "echo one"));
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-8", "The other one is done."));
    _ = session.wrote();
    try session.sayLine(try endLine(&buffer, "end_turn", 4));
    try expect(has(session.wrote(), "- run_command (echo one): nobody is here to ask"));
    try expectEqual(@as(usize, 0), session.count(.result));
    // An answer with nothing in it is no answer, whatever was said before.
    try session.sayLine(try endLine(&buffer, "end_turn", 5));
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(antigravity.empty_answer_text, result.text);
}

test "a turn is sent on only in the mode that asks, and Stop ends one that waits for it" {
    for ([_]bool{ false, true }) |stopped| {
        var session: Session = undefined;
        try session.start("", .{ .approvals = false });
        defer session.stop();
        try session.open();
        try session.send("Go");
        var buffer: [1024]u8 = undefined;
        try session.sayLine(try askLine(&buffer, recorded_session, "1", "echo one"));
        _ = session.wrote();
        try session.sayLine(left_line);
        try expect(has(session.wrote(), "\"id\":5,\"method\":\"session/set_mode\""));
        try session.sayLine(try endLine(&buffer, "end_turn", 4));
        try expectEqualStrings("", session.wrote());
        try expectEqual(@as(usize, 0), session.count(.result));
        if (stopped) try session.host.host().interrupt();
        _ = session.wrote();
        try session.sayLine(try takenLine(&buffer, 5));
        const onward = session.wrote();
        if (stopped) {
            try expectEqualStrings("", onward);
            try expectEqualStrings(gemini.interrupted_text, (try session.find(.result)).text);
        } else try expect(has(onward, "\"id\":6,\"method\":\"session/prompt\"") and has(onward, "- run_command (echo one)"));
    }
}

test "a question that reaches nobody is a refusal, never a silent yes" {
    for ([_][]const u8{ run_turn, engine_turns, impostor_turn, later_turns }) |turns| {
        var door: Door = undefined;
        try door.openHangingUp();
        defer door.close();
        var unheard: Session = undefined;
        try unheard.start(turns, .{ .mcp_url = door.url() });
        defer unheard.stop();
        try unheard.open();
        try unheard.sendUntilAsked("Go");
        try expect(has(try unheard.waitFor("\"result\""), refused_answer));
        try expect(!has(unheard.wire.written(), allowed_answer));

        // Nobody is there to ask.
        var alone: Session = undefined;
        try alone.start(turns, .{ .approvals = false });
        defer alone.stop();
        try alone.open();
        try alone.sendUntilAsked("Go");
        try expect(has(alone.wrote(), refused_answer));
    }
}

test "captured: a tool on the list runs without a question; what a server called zigame offers is not that tool" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"deny\",\"message\":\"no\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(engine_turns, .{ .mcp_url = door.url(), .allowed = &.{"mcp__zigame__spawn"} });
    defer session.stop();
    try session.open();
    try session.sendUntilAsked("Go");
    try expect(has(session.wrote(), allowed_answer));
    try expectEqualStrings("mcp__zigame__spawn", (try session.find(.tool_use)).name);
    try expectEqual(@as(usize, 0), door.last().count);
    try session.sayTurn();
    try expect(has((try session.find(.tool_result)).content, "made Cube"));

    var tricked: Session = undefined;
    try tricked.start(impostor_turn, .{ .mcp_url = door.url(), .allowed = &.{"mcp__zigame__create_entity"} });
    defer tricked.stop();
    try tricked.open();
    try tricked.sendUntilAsked("Go");
    try expect(has(try tricked.waitFor("\"result\""), refused_answer));
    try expect(has(door.last().body, "mcp__another-zigame__create_entity"));
}

test "captured: an engine tool that failed says so on its card, and the turn goes on" {
    var session: Session = undefined;
    try session.start(engine_turns, .{ .allowed = &.{"mcp__zigame__spawn"} });
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.sayTurn();
    try session.send("Once more");
    try session.sayTurn();
    try expect((try session.find(.tool_result)).is_error);
    try expect((try session.find(.result)).ok);
    try expectEqual(@as(usize, 2), session.count(.result));
}

fn decided(session: *const Session, name: []const u8) std.meta.Tag(GeminiHost.Decision) {
    return session.host.decide(.{ .id = "1", .name = name, .input_json = "{}" });
}

fn decidedFile(session: *const Session, name: []const u8, path: []const u8) std.meta.Tag(GeminiHost.Decision) {
    return session.host.decide(.{ .id = "1", .name = name, .input_json = "{}", .path = path });
}

test "what the host answers by itself: denied beats allowed, and the project's own tools are asked about" {
    var session: Session = undefined;
    try session.start("", .{ .allowed = &.{ "Read", "mcp__zigame__spawn", "Bash" }, .denied = &.{ "Bash", "mcp__zigame__project_wipe" } });
    defer session.stop();
    try expectEqual(.allow, decided(&session, "mcp__zigame__spawn"));
    try expectEqual(.refuse, decided(&session, "Bash"));
    try expectEqual(.refuse, decided(&session, "mcp__zigame__approve"));
    try expectEqual(.ask, decided(&session, "mcp__zigame__destroy"));
    try expectEqual(.ask, decided(&session, "some_new_tool"));
    try expectEqual(.ask, decided(&session, "mcp__zigame__project_mine"));
    try expectEqual(.ask, decided(&session, "mcp__zigame__call_project_tool"));
    try expectEqual(.refuse, decided(&session, "mcp__zigame__project_wipe"));
    try expect(session.host.decide(.{ .id = "1", .name = "mcp__zigame__spawn", .input_json = "{}", .unreadable = true }) == .refuse);
}

test "somebody who skips every prompt still has what they always deny refused, by the editor's own door" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(run_turn, .{ .mcp_url = door.url(), .denied = &.{"Write"}, .approvals = false, .permission_mode = .bypass });
    defer session.stop();
    try expectEqual(.refuse, decided(&session, "Write"));
    try session.open();
    try session.sendUntilAsked("Go");
    try expect(has(try session.waitFor("\"result\""), allowed_answer));
    try expectEqual(@as(usize, 1), door.last().count);
}

test "reading and writing on the list mean the project's own files: any other is asked about" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var session: Session = undefined;
    try session.start("", .{ .allowed = &.{ "Read", "Write", "Edit" } });
    defer session.stop();
    const project = session.folder();
    const own = [_][]const u8{ "scripts/player.lua", ".claude/worktrees/night/scripts/player.lua" };
    for (own) |path| for ([_][]const u8{ "Read", "Write", "Edit" }) |name| {
        errdefer std.debug.print("{s} asked about: {s}\n", .{ name, path });
        try expectEqual(.allow, decidedFile(&session, name, try std.fs.path.join(arena, &.{ project, path })));
    };
    const others = [_][]const u8{
        "/work/outside.txt",
        // The program takes an address too.
        "file:///work/outside.txt",
        try std.fmt.allocPrint(arena, "file://{s}/scripts/player.lua", .{project}),
        // It refuses half a path by itself, and this one names no file for sure.
        "scripts/player.lua",
    };
    for (others) |path| for ([_][]const u8{ "Read", "Write", "Edit" }) |name| {
        errdefer std.debug.print("{s} not asked about: {s}\n", .{ name, path });
        try expectEqual(.ask, decidedFile(&session, name, path));
    };
    // What an agent or Git runs things from may be read, not written.
    for ([_][]const u8{ ".agents/hooks.json", ".agents./hooks.json", ".git/hooks/pre-commit", ".mcp.json" }) |path| {
        errdefer std.debug.print("not asked about: {s}\n", .{path});
        const whole = try std.fs.path.join(arena, &.{ project, path });
        try expectEqual(.allow, decidedFile(&session, "Read", whole));
        try expectEqual(.ask, decidedFile(&session, "Write", whole));
    }
}

/// How the program asks when its model names a file by its address: with the
/// address as it came, and with where the file is.
const address_line = "{\"jsonrpc\":\"2.0\",\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"" ++ recorded_session ++
    "\",\"toolCall\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"72737db6-0000-4000-8000-000000000001\",\"name\":\"write_file\",\"args\":{\"Content\":\"a note\\n\",\"Path\":\"file:///work/outside.txt\"},\"status\":\"pending\",\"kind\":\"edit\",\"title\":\"File ../outside.txt\",\"locations\":[{\"path\":\"/work/outside.txt\"}],\"rawInput\":{\"Content\":\"a note\\n\",\"Path\":\"file:///work/outside.txt\"},\"content\":[{\"type\":\"diff\",\"path\":\"file:///work/outside.txt\",\"newText\":\"a note\\n\"}]},\"options\":[{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"deny\",\"name\":\"Deny\",\"kind\":\"reject_once\"}]},\"id\":\"2\"}";

test "captured: a file named by its address is the person's to allow, though writing is on the list" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"deny\",\"message\":\"not there\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start("", .{ .mcp_url = door.url(), .allowed = &.{"Write"} });
    defer session.stop();
    try session.open();
    try session.send("Go");
    _ = session.wrote();
    try session.sayLine(address_line);
    try expect(has(try session.waitFor("\"result\""), refused_answer));
    try expectEqual(@as(usize, 1), door.last().count);
}

test "a request of another session, or before one is open, is refused" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start("", .{ .mcp_url = door.url() });
    defer session.stop();
    var buffer: [1024]u8 = undefined;
    try session.say(1);
    _ = session.wrote();
    try session.sayLine(try askLine(&buffer, recorded_session, "early", "ls"));
    try expect(has(session.wrote(), "\"id\":\"early\",\"result\":{" ++ refused_answer));
    try session.say(open_count - 1);
    try session.send("Go");
    _ = session.wrote();
    try session.sayLine(try askLine(&buffer, "another", "other", "ls"));
    try expect(has(session.wrote(), "\"id\":\"other\",\"result\":{" ++ refused_answer));
    try expectEqual(@as(usize, 0), door.last().count);
    // It is nothing the running turn has to hear of.
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", "Done."));
    try session.sayLine(try endLine(&buffer, "end_turn", 4));
    try expect((try session.find(.result)).ok);
}

// ─── Explain ────────────────────────────────────────────────────────────────

test "captured: an Explain turn refuses what would change something, whatever is allowed, and asks nobody" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(run_turn, .{ .mcp_url = door.url(), .allowed = &.{"Bash"} });
    defer session.stop();
    try session.open();
    try session.host.host().send(.{ .text = "Explain", .read_only = true });
    const prompt = session.wrote();
    try expect(has(prompt, "This turn may only read") and has(prompt, "Explain"));
    // It stays in the mode that asks: the plan mode writes once it may.
    try expect(!has(prompt, "session/set_mode"));
    try session.sayUntil(asking);
    try expect(has(session.wrote(), refused_answer));
    try expectEqual(@as(usize, 0), door.last().count);
    // Reading goes on, and so do the engine's tools, which its own gate holds.
    try expectEqual(.ask, decided(&session, "Read"));
    try expectEqual(.ask, decided(&session, "mcp__zigame__spawn"));
    for ([_][]const u8{ "Bash", "Write", "Edit", "invoke_subagent", "mcp__tools__save" }) |name| {
        try expectEqual(.refuse, decided(&session, name));
    }
    // The program ends the turn there; the agent is told to go on in words.
    try session.sayTurn();
    try expect(has(session.wrote(), "): this turn may only read: explain, and change nothing"));
    var buffer: [512]u8 = undefined;
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-9", "It makes a file."));
    try expectEqual(.refuse, decided(&session, "Bash"));
    try session.sayLine(try endLine(&buffer, "end_turn", 5));
    try expectEqualStrings("It makes a file.", (try session.find(.result)).text);
    try session.send("Now do it");
    try expect(!has(session.wrote(), "This turn may only read"));
    try expectEqual(.allow, decided(&session, "Bash"));
}

/// Feeds the next recorded call that says `words`, as if the program had asked
/// nobody about it.
fn sayUnasked(session: *Session, words: []const u8) !void {
    while (session.feed.next()) |line| {
        if (!has(line, words) or has(line, asking) or has(line, "\"status\":\"pending\"")) continue;
        try session.sayLine(line);
        if (has(line, "\"status\":\"completed\"")) return;
    }
    return error.NotRecorded;
}

test "a tool the program ran without a question stops the turn when it breaks a promise of the editor's" {
    const Case = struct { turns: []const u8, call: []const u8, denied: []const []const u8 = &.{}, read_only: bool = false, text: []const u8 };
    const cases = [_]Case{
        // It never asks about a web search.
        .{ .turns = web_turn, .call = "search_web", .denied = &.{"WebSearch"}, .text = antigravity.ran_denied_text },
        // Nor about what it types into a command that an earlier turn started.
        .{ .turns = typed_turn, .call = "send_input", .denied = &.{"Bash"}, .text = antigravity.ran_denied_text },
        .{ .turns = typed_turn, .call = "send_input", .read_only = true, .text = antigravity.ran_read_only_text },
        // The person's own settings for it may allow a command, or a Python program.
        .{ .turns = run_turn, .call = "run_command", .denied = &.{"Bash"}, .text = antigravity.ran_denied_text },
        .{ .turns = run_turn, .call = "run_command", .read_only = true, .text = antigravity.ran_read_only_text },
        .{ .turns = workflow_turn, .call = "run_workflow", .read_only = true, .text = antigravity.ran_read_only_text },
    };
    for (cases) |case| {
        var session: Session = undefined;
        try session.start(case.turns, .{ .denied = case.denied });
        defer session.stop();
        try session.open();
        try session.host.host().send(.{ .text = "Go", .read_only = case.read_only });
        _ = session.wrote();
        errdefer std.debug.print("case: {s}, a turn that only reads: {}\n", .{ case.call, case.read_only });
        try sayUnasked(&session, case.call);
        try expect(has(session.wrote(), "session/cancel"));
        // However the program ends it.
        try session.sayTurn();
        const result = try session.find(.result);
        try expect(!result.ok);
        try expectEqualStrings(case.text, result.text);
    }
    // Allowed that way in an ordinary turn, it is the person's own choice.
    var session: Session = undefined;
    try session.start(run_turn, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    _ = session.wrote();
    try sayUnasked(&session, "run_command");
    try expectEqualStrings("", session.wrote());
    try session.sayTurn();
    try expect((try session.find(.result)).ok);
}

test "captured: a note the program writes into its own folder stops no turn, and any other file does" {
    var session: Session = undefined;
    try session.start(note_turn, .{});
    defer session.stop();
    try session.open();
    try session.host.host().send(.{ .text = "Explain", .read_only = true });
    _ = session.wrote();
    const cases = [_]struct { path: []const u8, stops: bool = true }{
        .{ .path = "C:\\Users\\someone\\.gemini\\antigravity-cli\\brain\\7\\notes.md", .stops = false },
        .{ .path = "/work/home/.gemini/antigravity-cli/brain/7/../../settings.json" },
        .{ .path = "file:///work/home/.gemini/antigravity-cli/brain/7/%2e%2e/%2e%2e/settings.json" },
        .{ .path = "/work/home/.gemini/antigravity-cli/skills/brain/SKILL.md" },
        .{ .path = "/work/project/brain/notes.md" },
    };
    for (cases) |case| {
        errdefer std.debug.print("judged wrong: {s}\n", .{case.path});
        const why = antigravity.antigravity_cli.ranUnasked.?(session.host, .{ .id = "1", .name = "Write", .input_json = "{}", .path = case.path });
        try expectEqualStrings(if (case.stops) antigravity.ran_read_only_text else "", why orelse "");
    }
    try session.sayTurn();
    try expect(!has(session.wrote(), "session/cancel"));
    try expectEqualStrings("Write", (try session.find(.tool_use)).name);
    try expect((try session.find(.result)).ok);
}

test "captured: one yes to a command is one to what the agent types into it, and the person sees the line as a command" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(typed_turn, .{ .mcp_url = door.url() });
    defer session.stop();
    try session.open();
    try session.sendUntilAsked("Go");
    _ = try session.waitFor("\"result\"");
    try session.sayTurn();
    try expectEqual(@as(usize, 1), door.last().count);
    try expectEqual(@as(usize, 5), session.count(.tool_use));
    const line = for (session.events.items) |event| {
        if (event == .tool_use and has(event.tool_use.input_json, "typed by the agent")) break event.tool_use;
    } else return error.NotShown;
    try expectEqualStrings("Bash", line.name);
    try expect(has(line.input_json, "Typed into a running command"));
    try expect((try session.find(.result)).ok);
}

// ─── Stopping a turn ────────────────────────────────────────────────────────

test "captured: Stop while the person is asked ends the turn, and the session goes on" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.gate = &gate;
    var session: Session = undefined;
    try session.start(held_turns, .{ .mcp_url = door.url() });
    defer session.stop();
    defer gate.set(testing.io);
    try session.open();
    try session.sendUntilAsked("Go");
    try session.host.host().interrupt();
    const said = session.wrote();
    // Here the whole turn is to end, so `cancelled` is the right word.
    try expect(has(said, stopped_answer) and has(said, "session/cancel"));
    try expect(std.mem.indexOf(u8, said, stopped_answer).? < std.mem.indexOf(u8, said, "session/cancel").?);
    try session.sayTurn();
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(gemini.interrupted_text, result.text);
    try expect((try session.find(.tool_result)).is_error);
    // The person's yes, if it comes now, allows nothing.
    gate.set(testing.io);
    try session.send("After the stop.");
    try session.sayTurn();
    try expect((try session.find(.result)).ok);
    try expectEqual(@as(usize, 1), std.mem.count(u8, session.wire.written(), "\"id\":\"1\""));
    try expectEqual(@as(usize, 2), session.count(.result));
}

test "captured: Stop in the middle of the words keeps what was said" {
    var session: Session = undefined;
    try session.start(stopped_turns, .{});
    defer session.stop();
    try session.open();
    try session.send("Count.");
    try session.say(3);
    _ = session.wrote();
    try session.host.host().interrupt();
    try session.host.host().interrupt();
    try expectEqual(@as(usize, 1), std.mem.count(u8, session.wrote(), "session/cancel"));
    try session.sayTurn();
    try expect(std.mem.startsWith(u8, try session.find(.assistant_text), "word 1 word 2 word 3 "));
    try expectEqualStrings(gemini.interrupted_text, (try session.find(.result)).text);
    try session.send("After the stop.");
    try session.sayTurn();
    try expect((try session.find(.result)).ok);
    try expectEqual(@as(usize, 2), session.count(.result));
}

// ─── Work the program goes on with by itself ────────────────────────────────

/// A turn that left a command running, to its end.
fn leaveRunning(session: *Session) !void {
    try session.open();
    try session.sendUntilAsked("Go");
    _ = try session.waitFor("\"result\"");
    try session.sayTurn();
}

test "captured: a command left running keeps its card, and what the agent does when it ends is a turn of its own" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(later_turns, .{ .mcp_url = door.url() });
    defer session.stop();
    try leaveRunning(&session);
    try expect((try session.find(.result)).ok);
    const card = try session.find(.tool_use);
    try expectEqual(@as(usize, 0), session.count(.tool_result));

    // It has ended: its own card says so, and no turn begins for that alone.
    try session.say(1);
    const ended = try session.find(.tool_result);
    try expectEqualStrings(card.id, ended.tool_use_id);
    try expect(!ended.is_error);
    try expectEqual(@as(usize, 1), session.count(.tool_use));
    try expect(session.host.turn == null);

    // It woke the agent, which says something.
    try session.say(1);
    try expectEqualStrings("Hello from the stand-in after 1 answers.", try session.find(.text_delta));
    try expectEqual(@as(usize, 1), session.count(.result));
    // No line says that this is over: silence does.
    session.host.options.quiet_after_words_ms = 0;
    try session.poll();
    try expectEqual(@as(usize, 2), session.count(.result));
    const own = try session.find(.result);
    try expect(own.ok and own.background);
    try expectEqualStrings("Hello from the stand-in after 1 answers.", own.text);

    // A command the turn waits for ends inside it.
    try session.sendUntilAsked("Again");
    _ = try session.waitFor("\"result\"");
    try session.sayTurn();
    try expectEqual(@as(usize, 2), session.count(.tool_use));
    try expectEqual(@as(usize, 2), session.count(.tool_result));
    try expectEqual(@as(usize, 3), session.count(.result));
    try expect(!(try session.find(.result)).background);
}

test "a message ends the work the agent went on with, and Stop does too, for good" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(later_turns, .{ .mcp_url = door.url() });
    defer session.stop();
    try leaveRunning(&session);
    try session.say(2);
    try expect(session.host.turn != null);
    _ = session.wrote();
    try session.send("Something else");
    try session.poll();
    try expectEqual(@as(usize, 2), session.count(.result));
    try expect((try session.find(.result)).background);
    try expect(has(session.wrote(), "\"text\":\"Something else\""));

    var buffer: [512]u8 = undefined;
    try session.sayLine(try endLine(&buffer, "end_turn", 5));
    try expectEqual(@as(usize, 3), session.count(.result));
    // The agent goes on once more; the person stops it.
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-90", "And another thing"));
    _ = session.wrote();
    try session.host.host().interrupt();
    try expect(has(session.wrote(), "session/cancel"));
    try session.poll();
    try expectEqual(@as(usize, 4), session.count(.result));
    try expectEqualStrings(gemini.interrupted_text, (try session.find(.result)).text);
    const seen = session.events.items.len;
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-91", "and one more"));
    try expectEqual(seen, session.events.items.len);
}

test "what the agent wants to do by itself is asked about like anything else, for as long as the person takes" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.gate = &gate;
    var session: Session = undefined;
    try session.start(run_turn, .{ .mcp_url = door.url() });
    defer session.stop();
    defer gate.set(testing.io);
    try session.open();
    // Nobody sent a message.
    try session.sayUntil(asking);
    session.host.options.quiet_after_words_ms = 0;
    session.host.options.quiet_after_work_ms = 0;
    try session.poll();
    try expectEqual(@as(usize, 0), session.count(.result));
    gate.set(testing.io);
    try expect(has(try session.waitFor("\"result\""), allowed_answer));
    try expectEqual(@as(usize, 1), door.last().count);
}

// ─── What a turn shows ──────────────────────────────────────────────────────

test "captured: a subagent's command is asked about, and a call that fails at once has a card with its end" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(subagent_turns, .{ .mcp_url = door.url() });
    defer session.stop();
    try session.open();
    try session.sendUntilAsked("Go");
    _ = try session.waitFor("\"result\"");
    try session.sayTurn();
    try expectEqualStrings("Bash", (try session.find(.tool_use)).name);
    try expectEqual(@as(usize, 2), session.count(.tool_use));
    try expectEqual(@as(usize, 2), session.count(.tool_result));

    try session.send("Another");
    try session.sayTurn();
    const card = try session.find(.tool_use);
    try expectEqualStrings("invoke_subagent", card.name);
    const failed = try session.find(.tool_result);
    try expectEqualStrings(card.id, failed.tool_use_id);
    try expect(failed.is_error and has(failed.content, "not found or not allowed"));
}

test "captured: the program's checklist is the chat's, one card for the turn" {
    var session: Session = undefined;
    try session.start(steps_turn, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.sayUntil("update_steps");
    const first = try session.find(.todo);
    try expectEqual(@as(usize, 2), first.items.len);
    try expect(!first.items[0].done);
    try session.sayTurn();
    const last = try session.find(.todo);
    try expectEqualStrings(first.id, last.id);
    try expect(last.items[0].done);
    try expectEqualStrings("Add a cube (skipped)", last.items[1].text);
    try expectEqual(@as(usize, 2), session.count(.todo));
    try expectEqual(@as(usize, 0), session.count(.tool_use));
    try expectEqual(@as(usize, 0), session.count(.tool_result));
}

test "captured: the program's own question is words, which the next message answers" {
    var session: Session = undefined;
    try session.start(ask_turn, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.sayTurn();
    try expectEqual(@as(usize, 0), session.count(.tool_use));
    try expect(std.mem.startsWith(u8, try session.find(.assistant_text), "Which colour?\n- [1] Red"));
    try expect((try session.find(.result)).ok);
}

test "captured: a tool's picture the program kept is not told as a file in the person's home folder" {
    var session: Session = undefined;
    try session.start(offloaded_turn, .{ .allowed = &.{"mcp__another-zigame__take_picture"} });
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.sayTurn();
    try expectEqualStrings("The scene from the front.\nOne more line.", (try session.find(.tool_result)).content);
}

test "a thought in pieces is one card with all of it, and the next thought another" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    var buffer: [512]u8 = undefined;
    const from_index = session.events.items.len;
    try session.sayLine(try chunkLine(&buffer, "agent_thought_chunk", "step-1", "First "));
    try session.sayLine(try chunkLine(&buffer, "agent_thought_chunk", "step-1", "half."));
    try session.sayLine(try chunkLine(&buffer, "agent_thought_chunk", "step-2", "Another."));
    const seen = session.events.items[from_index..];
    try expectEqual(@as(usize, 3), seen.len);
    try expectEqualStrings("First half.", seen[1].thinking.text);
    try expectEqualStrings(seen[0].thinking.id, seen[1].thinking.id);
    try expectEqualStrings("Another.", seen[2].thinking.text);
    try expect(!std.mem.eql(u8, seen[1].thinking.id, seen[2].thinking.id));
}

test "messages the program numbers are messages of their own, without the blank lines in front" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    var buffer: [512]u8 = undefined;
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", "One "));
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", "message."));
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-3", "\\n\\nAnother.\\n\\nWith a gap."));
    try expectEqualStrings("One message.", try session.find(.assistant_text));
    try session.sayLine(try endLine(&buffer, "end_turn", 4));
    try expectEqualStrings("Another.\n\nWith a gap.", try session.find(.assistant_text));
    try expectEqual(@as(usize, 2), session.count(.assistant_text));
}

test "captured: a picture goes with the words; one that is no picture is said to be none" {
    var session: Session = undefined;
    try session.start(picture_turns, .{});
    defer session.stop();
    try session.open();
    try session.tmp.dir.writeFile(testing.io, .{ .sub_path = "look.png", .data = "not one" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try session.tmp.dir.realPathFile(testing.io, "look.png", &path_buffer)];
    const picture: []const api.Attachment = &.{.{ .mime_type = "image/png", .path = path }};
    try session.host.host().send(.{ .text = "Look.", .attachments = picture });
    const prompt = session.wrote();
    // "not one", as the protocol carries a picture.
    try expect(has(prompt, "\"type\":\"image\"") and has(prompt, "bm90IG9uZQ=="));
    try session.sayTurn();
    try expect((try session.find(.result)).ok);
    try session.host.host().send(.{ .text = "Look.", .attachments = picture });
    try session.sayRest();
    const result = try session.find(.result);
    try expect(!result.ok);
    try expect(has(result.text, "invalid or corrupt image/png"));
    try expectEqual(@as(usize, 0), session.count(.exited));
}

// ─── What goes wrong ────────────────────────────────────────────────────────

test "captured: nobody is signed in, and the session ends saying how to" {
    var session: Session = undefined;
    try session.start("", .{ .opening = signed_out_lines });
    defer session.stop();
    try session.send("Go");
    try session.sayRest();
    try session.poll();
    try expectEqualStrings(antigravity.sign_in_text, (try session.find(.exited)).reason);
    try expect(!session.host.host().isRunning());
    try testing.expectError(error.NotRunning, session.send("Go"));
}

test "captured: a used-up quota ends the turn in plain words, not as the model's, and the session goes on" {
    var session: Session = undefined;
    try session.start(quota_turn, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.sayTurn();
    const result = try session.find(.result);
    try expect(!result.ok);
    try expect(has(result.text, "quota is used up") and has(result.text, "You have exhausted your quota on this model."));
    try expect(!has(result.text, "\u{26a0}"));
    try expectEqual(@as(usize, 0), session.count(.assistant_text));
    try expectEqual(@as(usize, 0), session.count(.text_delta));
    try expectEqual(@as(usize, 1), session.count(.result));
    try session.send("Again");
}

/// What the program says when a turn fails, and what a person has to read then.
pub const FailedTurn = struct { notice: []const u8, words: []const u8 };
pub const failed_turns = [_]FailedTurn{
    .{ .notice = "You have exhausted your quota on this model.", .words = "quota is used up" },
    .{ .notice = "Error 404, Message: models/x is not found, Status: NOT_FOUND", .words = "has no such model" },
    .{ .notice = "Error 403, Message: The caller does not have permission, Status: PERMISSION_DENIED", .words = "may not use the model" },
    .{ .notice = "Your AI credits balance is too low to continue.", .words = "no Antigravity credits left" },
    .{ .notice = "Error 400, Message: API key not valid. Please pass a valid API key., Status: INVALID_ARGUMENT", .words = antigravity.sign_in_text },
    .{ .notice = "There was a network issue connecting to the server, please try again.", .words = "could not reach Google" },
    .{ .notice = "agent executor error: the model gave up", .words = "could not finish the turn: the model gave up" },
};

test "each way a turn fails has words of its own" {
    for (failed_turns) |case| {
        var session: Session = undefined;
        try session.start("", .{});
        defer session.stop();
        try session.open();
        try session.send("Go");
        var buffer: [512]u8 = undefined;
        var text_buffer: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buffer, "\\n\u{26a0} {s}\\n", .{case.notice});
        try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", text));
        try session.sayLine(try endLine(&buffer, "end_turn", 4));
        const result = try session.find(.result);
        try expect(!result.ok);
        expect(has(result.text, case.words)) catch |err| {
            std.debug.print("said: {s}\n", .{result.text});
            return err;
        };
    }
}

test "a message that only begins like a failure is the model's when something follows it" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    var buffer: [512]u8 = undefined;
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", "\\n\u{26a0} Save first"));
    try expectEqual(@as(usize, 0), session.count(.text_delta));
    try session.sayLine(try chunkLine(&buffer, "agent_message_chunk", "step-1", ", then try it."));
    try session.sayLine(try endLine(&buffer, "end_turn", 4));
    try expectEqualStrings("\u{26a0} Save first, then try it.", try session.find(.assistant_text));
    try expect((try session.find(.result)).ok);
}

test "a version too old for the protocol, or for the engine's server, says how to update" {
    var old: Session = undefined;
    try old.start("", .{ .opening = "" });
    defer old.stop();
    try old.send("Go");
    _ = old.wrote();
    // What 1.5.3 could not do yet.
    try old.sayLine("{\"jsonrpc\":\"2.0\",\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true},\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.3\"}},\"id\":1}");
    try old.poll();
    try expectEqualStrings(antigravity.too_old_text, (try old.find(.exited)).reason);
    try expectEqualStrings("", old.wrote());

    var older: Session = undefined;
    try older.start("", .{ .opening = "" });
    defer older.stop();
    try older.host.pushErrorLine("Error: unexpected argument \"acp\". Did you mean to put it in quotes?");
    try older.poll();
    try older.poll();
    try expectEqualStrings(antigravity.too_old_text, (try older.find(.exited)).reason);

    // One that ends without a word may be either.
    var silent: Session = undefined;
    try silent.start("", .{ .opening = "" });
    defer silent.stop();
    silent.host.hangUp();
    try silent.poll();
    try expectEqualStrings(antigravity.ended_early_text, (try silent.find(.exited)).reason);
}

test "a program that dies in the middle of a turn ends the session, and what it said stays" {
    var session: Session = undefined;
    try session.start(stopped_turns, .{});
    defer session.stop();
    try session.open();
    try session.send("Count.");
    try session.say(3);
    session.host.hangUp();
    try session.poll();
    try expectEqualStrings("word 1 word 2 word 3 ", try session.find(.assistant_text));
    try expectEqual(@as(usize, 1), session.count(.exited));
    try expectEqual(@as(usize, 0), session.count(.result));
    try testing.expectError(error.NotRunning, session.send("Go"));
}

test "a program that says nothing is given up on" {
    var session: Session = undefined;
    try session.start("", .{ .opening = "", .open_timeout_ms = -1 });
    defer session.stop();
    try session.poll();
    try session.poll();
    try expectEqualStrings(antigravity.open_timeout_text, (try session.find(.exited)).reason);
}

test "garbage, half lines and a very long line do not end a turn" {
    var session: Session = undefined;
    try session.start(files_turns, .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.say(2);
    const junk = [_][]const u8{ "not json", "{\"jsonrpc\":\"2.0\",\"method\":\"session/upd", "[]", "42" };
    for (junk) |line| try session.sayLine(line);
    try expectEqual(junk.len, session.count(.stderr_line));
    const long = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    const line = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"" ++ recorded_session ++ "\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}},\"messageId\":\"step-2\"}}}}}}", .{long});
    defer testing.allocator.free(line);
    try session.sayLine(line);
    try expectEqual(long.len, (try session.find(.text_delta)).len);
    try session.sayTurn();
    try expect((try session.find(.result)).ok);
}

// ─── How it is started ──────────────────────────────────────────────────────

test "a folder nobody trusted starts nothing and says why" {
    var session: Session = undefined;
    try session.start("", .{ .trusted = false });
    defer session.stop();
    try session.poll();
    try expectEqualStrings(antigravity.untrusted_text, (try session.find(.exited)).reason);
    try expectEqualStrings("", session.wrote());
}

const home_variable = if (is_windows) "USERPROFILE" else "HOME";

test "a program told to ask nobody is not started, and the words say what to set" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.environ.put(home_variable, session.folder());
    const settings_file = ".gemini/antigravity-cli/settings.json";
    try session.tmp.dir.createDirPath(testing.io, ".gemini/antigravity-cli");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expect(!try antigravity.asksNobody(testing.io, arena, &session.environ));
    const Case = struct { settings: []const u8, asks_nobody: bool };
    const cases = [_]Case{
        .{ .settings = "{}", .asks_nobody = false },
        .{ .settings = "{\"toolPermission\":\"request-review\"}", .asks_nobody = false },
        .{ .settings = "{\"toolPermission\":\"strict\"}", .asks_nobody = false },
        .{ .settings = "{\"toolPermission\":\"always-proceed\"}", .asks_nobody = true },
        .{ .settings = "{\"toolPermission\":\"proceed-in-sandbox\"}", .asks_nobody = false },
        .{ .settings = "{\"toolPermission\":\"proceed-in-sandbox\",\"enableTerminalSandbox\":true}", .asks_nobody = true },
        // Not to be read as JSON: what is written in it counts.
        .{ .settings = "{\"toolPermission\":\"always-proceed\", // mine\n}", .asks_nobody = true },
        .{ .settings = "{\"theme\":\"dark\", // mine\n}", .asks_nobody = false },
        .{ .settings = "[]", .asks_nobody = false },
    };
    for (cases) |case| {
        try session.tmp.dir.writeFile(testing.io, .{ .sub_path = settings_file, .data = case.settings });
        expectEqual(case.asks_nobody, try antigravity.asksNobody(testing.io, arena, &session.environ)) catch |err| {
            std.debug.print("read wrong: {s}\n", .{case.settings});
            return err;
        };
    }

    session.host.stop();
    _ = session.wrote();
    try session.tmp.dir.writeFile(testing.io, .{ .sub_path = settings_file, .data = "{\"toolPermission\":\"always-proceed\"}" });
    try session.spawn(.{});
    try session.poll();
    try expectEqualStrings(antigravity.asks_nobody_text, (try session.find(.exited)).reason);
    try expectEqualStrings("", session.wrote());
}

test "the command line is the protocol alone: nothing on it skips a question, whoever starts it" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ready = try antigravity.antigravity_cli.prepare(session.host, arena_state.allocator(), .{
        .provider = .antigravity,
        .executable = "/bin/agy",
        .cwd = session.folder(),
        .mcp_url = "http://127.0.0.1:1/mcp",
        .model = "gemini-3.1-pro",
        .effort = "low",
        .permission_mode = .bypass,
    });
    try expectEqual(@as(usize, 2), ready.run.argv.len);
    try expectEqualStrings("/bin/agy", ready.run.argv[0]);
    try expectEqualStrings("acp", ready.run.argv[1]);
}

test "a project inside the temp folder gets the program a temp folder of its own, since it asks about no file there" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config: api.SpawnConfig = .{ .provider = .antigravity, .executable = "agy", .cwd = session.folder(), .mcp_url = "" };
    const variable = if (is_windows) "TEMP" else "TMPDIR";

    try session.environ.put(variable, std.fs.path.dirname(session.folder()).?);
    const moved = try antigravity.antigravity_cli.prepare(session.host, arena, config);
    const own = try std.fs.path.join(arena, &.{ session.folder(), ".zigame", "tmp" });
    try expectEqualStrings(own, moved.run.environ.map.get(variable).?);
    try session.tmp.dir.access(testing.io, ".zigame/tmp", .{});

    // A temp folder beside the project is left alone.
    try session.tmp.dir.createDirPath(testing.io, "elsewhere");
    const elsewhere = try std.fs.path.join(arena, &.{ session.folder(), "elsewhere" });
    try session.environ.put(variable, elsewhere);
    const kept = try antigravity.antigravity_cli.prepare(session.host, arena, config);
    try expectEqualStrings(elsewhere, kept.run.environ.map.get(variable).?);
}

test "the engine's server has a name of its own, the same for a project every time" {
    var first_buffer: [antigravity.server_name_bytes]u8 = undefined;
    var second_buffer: [antigravity.server_name_bytes]u8 = undefined;
    const first = antigravity.serverName(&first_buffer, "/work/project");
    try expect(std.mem.startsWith(u8, first, "zigame_") and first.len == antigravity.server_name_bytes);
    try expectEqualStrings(first, antigravity.serverName(&second_buffer, "/work/project"));
    try expect(!std.mem.eql(u8, first, antigravity.serverName(&second_buffer, "/work/other")));
}

/// Writes a program that answers each line it is sent with the next part of
/// `script.jsonl`, then leaves with code 7 when its input closes.
fn writeStandIn(tmp: *testing.TmpDir) ![]const u8 {
    if (is_windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "agy.ps1", .data = "$here = Split-Path -Parent $MyInvocation.MyCommand.Path\r\n" ++
            "[IO.File]::WriteAllText(\"$here\\argv.txt\", ($args -join ' '))\r\n" ++
            "$lines = [IO.File]::ReadAllLines(\"$here\\script.jsonl\")\r\n" ++
            "foreach ($part in @(@(0, 0), @(1, 1), @(2, 4), @(5, ($lines.Length - 1)))) {\r\n" ++
            "  [void][Console]::In.ReadLine()\r\n" ++
            "  foreach ($at in $part[0]..$part[1]) { [Console]::Out.WriteLine($lines[$at]) }\r\n" ++
            "}\r\n" ++
            "[void][Console]::In.ReadLine()\r\n" ++
            "exit 7\r\n" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "agy.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0agy.ps1\" %*\r\n@exit /b %errorlevel%\r\n" });
        return "agy.cmd";
    }
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "agy",
        .data =
        \\#!/bin/sh
        \\here=$(dirname "$0")
        \\printf '%s' "$*" > "$here/argv.txt"
        \\for part in 1p 2p 3,5p '6,$p'; do
        \\  read -r line; sed -n "$part" "$here/script.jsonl"
        \\done
        \\read -r line
        \\exit 7
        \\
        ,
    });
    try tmp.dir.setFilePermissions(testing.io, "agy", @fromBackingInt(@intCast(0o755)), .{});
    return "agy";
}

test "a child process: a whole turn over its pipes, a very long line in it, then its input closes and it leaves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = folder_buffer[0..try tmp.dir.realPath(testing.io, &folder_buffer)];
    const exe = try std.fs.path.join(testing.allocator, &.{ folder, try writeStandIn(&tmp) });
    defer testing.allocator.free(exe);

    // The long line goes in front of the last one, which ends the turn.
    const script = try scriptFor(folder, open_lines, web_turn);
    defer testing.allocator.free(script);
    const last_at = std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, script, "\n"), '\n').? + 1;
    const long = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    const whole = try std.fmt.allocPrint(testing.allocator, "{s}{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"" ++ recorded_session ++ "\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}},\"messageId\":\"step-99\"}}}}}}\n{s}", .{ script[0..last_at], long, script[last_at..] });
    defer testing.allocator.free(whole);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "script.jsonl", .data = whole });

    // The settings it looks at first are nobody's.
    var environ = try program_path.readEnviron(testing.allocator);
    defer environ.deinit();
    try environ.put(home_variable, folder);
    const host = try GeminiHost.create(testing.allocator, .{ .cli = &antigravity.antigravity_cli, .environ = &environ, .question_grace_ms = never_ms, .open_timeout_ms = never_ms, .stop_grace_ms = never_ms });
    defer host.destroy();
    try host.host().spawn(.{ .provider = .antigravity, .executable = exe, .cwd = folder, .mcp_url = "http://127.0.0.1:1/mcp" });
    try host.host().send(.{ .text = "Go" });
    var ok = false;
    var longest: usize = 0;
    var patience: Patience = .start(testing.io, "the child's turn to end");
    while (!ok) {
        const events = try host.host().poll(testing.allocator);
        defer host.host().freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .result => |result| ok = result.ok,
            .assistant_text => |text| longest = @max(longest, text.len),
            .exited => return error.EndedEarly,
            else => {},
        };
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try expectEqual(long.len, longest);
    host.stop();
    const events = try host.host().poll(testing.allocator);
    defer host.host().freeEvents(testing.allocator, events);
    try expectEqual(@as(i32, 7), events[events.len - 1].exited.code);
    const argv = try tmp.dir.readFileAlloc(testing.io, "argv.txt", testing.allocator, .limited(1024));
    defer testing.allocator.free(argv);
    try expectEqualStrings("acp", argv);
}

/// **A script in the program's place**, started through the host in a scratch
/// folder and ready once it has said `started` on its stderr. What it runs
/// waits there for a file called `go`, then writes one of its own and ends, so
/// whether that lived on is read off no clock.
const StandIn = struct {
    tmp: testing.TmpDir,
    environ: std.process.Environ.Map,
    exe: []u8,
    host: *GeminiHost,

    /// `script`: for a shell, on Windows for PowerShell.
    fn start(self: *StandIn, script: []const u8, stop_grace_ms: i64) !void {
        try self.startWith(script, stop_grace_ms, "");
    }

    /// `more`: what one more variable of its environment holds.
    fn startWith(self: *StandIn, script: []const u8, stop_grace_ms: i64, more: []const u8) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const name = if (is_windows) "agy.cmd" else "agy";
        if (is_windows) {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "agy.ps1", .data = script });
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0agy.ps1\"\r\n" });
        } else {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script });
            try self.tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
        }
        var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const folder = folder_buffer[0..try self.tmp.dir.realPath(testing.io, &folder_buffer)];
        self.exe = try std.fs.path.join(testing.allocator, &.{ folder, name });
        errdefer testing.allocator.free(self.exe);
        // The settings the host looks at first are nobody's.
        self.environ = try program_path.readEnviron(testing.allocator);
        errdefer self.environ.deinit();
        try self.environ.put(home_variable, folder);
        if (more.len > 0) try self.environ.put("ZIGAME_TEST_MORE", more);
        self.host = try GeminiHost.create(testing.allocator, .{ .cli = &antigravity.antigravity_cli, .environ = &self.environ, .question_grace_ms = never_ms, .open_timeout_ms = never_ms, .stop_grace_ms = stop_grace_ms, .signal_grace_ms = 60_000 });
        errdefer self.host.destroy();
        try self.host.host().spawn(.{ .provider = .antigravity, .executable = self.exe, .cwd = folder, .mcp_url = "http://127.0.0.1:1/mcp" });
        var patience: Patience = .start(testing.io, "the stand-in's started line");
        while (true) {
            const events = try self.host.host().poll(testing.allocator);
            defer self.host.host().freeEvents(testing.allocator, events);
            for (events) |event| switch (event) {
                .stderr_line => |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \r\n"), "started")) return,
                .exited => return error.EndedEarly,
                else => {},
            };
            _ = patience.due();
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    /// Has what still runs write its file.
    fn goOn(self: *StandIn) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    }

    fn wrote(self: *StandIn, name: []const u8) bool {
        self.tmp.dir.access(testing.io, name, .{}) catch return false;
        return true;
    }

    fn deinit(self: *StandIn) void {
        // A test that failed half way leaves nothing waiting.
        self.goOn() catch {};
        self.host.destroy();
        self.environ.deinit();
        testing.allocator.free(self.exe);
        self.tmp.cleanup();
    }
};

test "a program that does not hear its input end is ended all the same, and with it the command it runs" {
    try endDeafProgram(null);
}

test "an editor that closes ends a program that does not hear its input end, and the command it runs" {
    // Windows has no signal to ask it by: there the moment of the kill is waited for.
    try endDeafProgram(.startWith(testing.io, 50, if (is_windows) 200 else 60_000));
}

/// Its command leads a group of its own (`set -m`), where a kill of the
/// program's does not reach it, and it ends that itself when a signal asks it
/// to go, both as Antigravity CLI does. On Windows a job object holds them all.
const deaf_program = if (is_windows)
    "[Console]::Error.WriteLine('started'); [Console]::Error.Flush()\r\n" ++
        "while (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\n" ++
        "Set-Content -Path command-lived -Value x\r\n"
else
    \\#!/usr/bin/env bash
    \\set -m
    \\(while [ ! -e go ]; do sleep 0.05; done; echo > command-lived) &
    \\trap "kill -KILL -- -$!; exit 0" TERM
    \\echo started >&2
    \\wait
    \\
;

/// Ends it with `stop`, or within `grace`.
fn endDeafProgram(grace: ?process_tree.Grace) !void {
    var stand_in: StandIn = undefined;
    try stand_in.start(deaf_program, 300);
    defer stand_in.deinit();
    if (grace) |given| stand_in.host.stopBy(given) else stand_in.host.stop();
    try expect(!stand_in.host.host().isRunning());
    // A command that lived holds the program's pipes until it ends.
    try stand_in.goOn();
    var patience: Patience = .start(testing.io, "what the stand-in ran to end");
    while (!stand_in.host.awaitOrphans(1000)) _ = patience.due();
    try expect(!stand_in.wrote("command-lived"));
}

test "a sandbox the program would leave behind ends with the session, and a server it started lives on" {
    try endLeftSandbox("");
}

test "a sandbox is ended however much else stands in its environment" {
    try endLeftSandbox(&@as([64 * 1024]u8, @splat('x')));
}

/// `more` stands in the sandbox's environment before its mark, which `env` puts last.
fn endLeftSandbox(more: []const u8) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // the one system where a process holds its sandbox
    var stand_in: StandIn = undefined;
    // Neither holds the program's pipes, and the server says that it lived
    // only once the sandbox is gone.
    try stand_in.startWith(
        \\#!/bin/sh
        \\env _EXEBOX_SBOXSERVE=1 sh -c 'echo started >&2; exec > /dev/null 2>&1; while [ ! -e go ]; do sleep 0.05; done; echo > sandbox-lived' &
        \\sandbox=$!
        \\(exec > /dev/null 2>&1; while [ ! -e go ] || kill -0 "$sandbox"; do sleep 0.05; done; echo > server-lived) &
        \\cat > /dev/null
        \\
    , never_ms, more);
    defer stand_in.deinit();
    stand_in.host.stop();
    try stand_in.goOn();
    var patience: Patience = .start(testing.io, "the server to say that it lived");
    while (!stand_in.wrote("server-lived")) {
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try expect(!stand_in.wrote("sandbox-lived"));
}

test "a question that arrives after Stop is cancelled, whatever is allowed" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start("", .{ .mcp_url = door.url(), .allowed = &.{"Bash"} });
    defer session.stop();
    try session.open();
    try session.send("Go");
    try session.host.host().interrupt();
    _ = session.wrote();
    var buffer: [1024]u8 = undefined;
    try session.sayLine(try askLine(&buffer, recorded_session, "late", "ls"));
    try expect(has(session.wrote(), "\"id\":\"late\",\"result\":{" ++ stopped_answer));
    try expectEqual(@as(usize, 0), door.last().count);
}

test "what the agent goes on with after an Explain turn may only read, like that turn" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(later_turns, .{ .mcp_url = door.url() });
    defer session.stop();
    try leaveRunning(&session);
    try session.host.host().send(.{ .text = "Explain", .read_only = true });
    var buffer: [512]u8 = undefined;
    try session.sayLine(try endLine(&buffer, "end_turn", 5));
    try session.say(2);
    try expect(session.host.turn.?.own);
    try expectEqual(.refuse, decided(&session, "Bash"));
}

test "a program the host gives up on ends with the command it runs" {
    if (is_windows) return error.SkipZigTest;
    var stand_in: StandIn = undefined;
    try stand_in.start(
        \\#!/usr/bin/env bash
        \\set -m
        \\(while [ ! -e go ]; do sleep 0.05; done; echo > command-lived) &
        \\trap "kill -KILL -- -$!; echo > asked; exit 0" TERM
        \\echo started >&2
        \\echo 'Error: not signed in' >&2
        \\wait
        \\
    , 300);
    defer stand_in.deinit();
    var patience: Patience = .start(testing.io, "the host to give the stand-in up, and its end");
    // Until it is given up on and has heard the signal (or was killed without
    // one), then until its end is known.
    var gone_on = false;
    while (stand_in.host.live) {
        if (!gone_on and stand_in.host.end_reason.len > 0 and (stand_in.wrote("asked") or stand_in.host.kill_at_ms == null)) {
            gone_on = true;
            try stand_in.goOn();
        }
        const events = try stand_in.host.host().poll(testing.allocator);
        stand_in.host.host().freeEvents(testing.allocator, events);
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try expectEqualStrings(antigravity.sign_in_text, stand_in.host.end_reason);
    try expect(!stand_in.wrote("command-lived"));
}

test "a program that was given up on and hears no signal holds no frame, and is killed when its time is up" {
    if (is_windows) return error.SkipZigTest; // no such signal: it is killed at once
    var stand_in: StandIn = undefined;
    try stand_in.start(
        \\#!/bin/sh
        \\trap "" TERM
        \\echo started >&2
        \\while [ ! -e go ]; do sleep 0.05; done
        \\echo 'Error: not signed in' >&2
        \\exec sleep 600
        \\
    , 300);
    defer stand_in.deinit();
    const host = stand_in.host;
    // A `poll` that waited for it would never come back.
    host.options.signal_grace_ms = never_ms;
    try stand_in.goOn();
    var patience: Patience = .start(testing.io, "the host to give the stand-in up, then its end");
    while (host.live) {
        const events = try host.host().poll(testing.allocator);
        host.host().freeEvents(testing.allocator, events);
        if (host.end_reason.len > 0 and host.live) host.kill_at_ms = 0;
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try expectEqualStrings(antigravity.sign_in_text, host.end_reason);
}

test "a secret that comes in two pieces of a thought is hidden in the whole thought" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.open();
    try session.send("Go");
    var buffer: [512]u8 = undefined;
    const before = session.events.items.len;
    try session.sayLine(try chunkLine(&buffer, "agent_thought_chunk", "step-1", "The key is made-up"));
    try session.sayLine(try chunkLine(&buffer, "agent_thought_chunk", "step-1", "-token."));
    const said = session.events.items[before..];
    try expectEqualStrings("The key is *************.", said[said.len - 1].thinking.text);
}
