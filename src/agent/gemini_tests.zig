//! `gemini.GeminiHost`: the Gemini adapter against what the published CLI
//! (0.73.0) really prints.
//!
//! Most tests put a capture through the host with no process at all
//! (`Options.wire`): the fixture is the CLI's side, and what the host wrote is
//! checked line by line. Two start a child: a script that replays a capture.
//! The real package was driven through the same host with no network and no
//! account; no turn has run on an account.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const acp = @import("gemini_acp.zig");
const gemini = @import("gemini.zig");
const policy = @import("gemini_policy.zig");
const Door = @import("gemini_bridge_tests.zig").Door;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

/// A wait for another thread or a child waits for its event, with no deadline
/// (docs/TESTING.md): a busy runner may take seconds where an idle one takes
/// milliseconds (Windows alone takes about two to refuse a connection to a
/// port nobody listens on), and CI's hang stop ends a wait that never does.
const Patience = @import("../harness/patience.zig").Patience;

/// Longer than any test runs: a clock of the host's own (the open timeout,
/// the grace for a question still out at stop, the grace for a child to
/// leave) that a passing test needs not to fire is given this, so a slow
/// machine never trips it.
const never_ms: i64 = 24 * 60 * 60 * 1000;

const plain = @embedFile("fixtures/gemini_plain.jsonl");
const shell = @embedFile("fixtures/gemini_shell.jsonl");
const spawn_call = @embedFile("fixtures/gemini_spawn.jsonl");
const refused = @embedFile("fixtures/gemini_refused.jsonl");
const write_call = @embedFile("fixtures/gemini_write.jsonl");
const replace_call = @embedFile("fixtures/gemini_replace.jsonl");
const read_call = @embedFile("fixtures/gemini_read.jsonl");
const cancelled = @embedFile("fixtures/gemini_cancelled.jsonl");
const loaded = @embedFile("fixtures/gemini_loaded.jsonl");
const no_auth = @embedFile("fixtures/gemini_noauth.jsonl");
const read_only = @embedFile("fixtures/gemini_readonly.jsonl");
const rate_limit = @embedFile("fixtures/gemini_ratelimit.jsonl");

/// A project folder, a host with no process, and the capture it is fed.
const Session = struct {
    tmp: testing.TmpDir,
    folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    folder_len: usize = 0,
    wire: std.Io.Writer.Allocating,
    read_to: usize = 0,
    host: *gemini.GeminiHost,
    environ: std.process.Environ.Map,
    events: std.ArrayList(api.Event) = .empty,
    feed: std.mem.TokenIterator(u8, .scalar),

    const Setup = struct {
        mcp_url: []const u8 = "http://127.0.0.1:1/mcp",
        allowed: []const []const u8 = &.{},
        denied: []const []const u8 = &.{},
        resume_id: ?[]const u8 = null,
        trusted: bool = true,
        approvals: bool = true,
        system_prompt: ?[]const u8 = null,
        open_timeout_ms: i64 = gemini.open_timeout_ms,
    };

    /// Fills `self` (its address is kept) and starts the session.
    fn start(self: *Session, capture: []const u8, setup: Setup) !void {
        self.* = .{
            .tmp = testing.tmpDir(.{}),
            .wire = .init(testing.allocator),
            .host = undefined,
            .environ = .init(testing.allocator),
            .feed = std.mem.tokenizeScalar(u8, capture, '\n'),
        };
        errdefer self.tmp.cleanup();
        self.folder_len = try self.tmp.dir.realPath(testing.io, &self.folder_buffer);
        self.host = try gemini.GeminiHost.create(testing.allocator, .{
            .wire = &self.wire,
            .environ = &self.environ,
            .system_policies = "no-such-folder",
            .open_timeout_ms = setup.open_timeout_ms,
            // Windows takes two seconds to refuse a port nobody listens on, and
            // a question still out would free into the next test's allocator.
            .question_grace_ms = never_ms,
        });
        errdefer self.host.destroy();
        var prompt_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const prompt_file: ?[]const u8 = if (setup.system_prompt) |text| blk: {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "guide.md", .data = text });
            break :blk prompt_buffer[0..try self.tmp.dir.realPathFile(testing.io, "guide.md", &prompt_buffer)];
        } else null;
        try self.host.host().spawn(.{
            .provider = .gemini,
            .executable = "gemini",
            .cwd = self.folder(),
            .mcp_url = setup.mcp_url,
            .resume_session_id = setup.resume_id,
            .allowed_tools = setup.allowed,
            .disallowed_tools = setup.denied,
            .system_prompt_file = prompt_file,
            .approvals_via_mcp = setup.approvals,
            .project_settings = setup.trusted,
        });
    }

    fn stop(self: *Session) void {
        for (self.events.items) |event| @import("stream.zig").freeEvent(testing.allocator, event);
        self.events.deinit(testing.allocator);
        self.host.destroy();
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

    /// Feeds the next `count` lines of the capture, a poll after each.
    fn say(self: *Session, lines: usize) !void {
        for (0..lines) |_| {
            try self.host.pushLine(self.feed.next() orelse return error.CaptureEnded);
            try self.poll();
        }
    }

    fn sayRest(self: *Session) !void {
        while (self.feed.next()) |line| {
            try self.host.pushLine(line);
            try self.poll();
        }
    }

    fn sayLine(self: *Session, line: []const u8) !void {
        try self.host.pushLine(line);
        try self.poll();
    }

    /// The lines the host wrote since the last look, joined.
    fn wrote(self: *Session) []const u8 {
        defer self.read_to = self.wire.written().len;
        return self.wire.written()[self.read_to..];
    }

    /// Polls until the host wrote a line holding `words` (a bridge answer
    /// comes from another thread), with no deadline.
    fn waitFor(self: *Session, words: []const u8) ![]const u8 {
        var patience: Patience = .start(testing.io, "the host to write a bridge answer");
        while (true) {
            try self.poll();
            const text = self.wire.written()[self.read_to..];
            if (std.mem.indexOf(u8, text, words) != null) return self.wrote();
            if (patience.due()) std.debug.print("  waiting for {s}; wrote: {s}\n", .{ words, text });
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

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

const allowed_answer = "\"optionId\":\"proceed_once\"";
const refused_answer = "\"outcome\":\"cancelled\"";

// ─── A session ──────────────────────────────────────────────────────────────

test "captured: a session opens with the engine, and its turn is text, a thought and the tokens it took" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    // The turn waits until the session is open.
    const greeting = session.wrote();
    try expect(std.mem.indexOf(u8, greeting, "\"initialize\"") != null);
    try expect(std.mem.indexOf(u8, greeting, "session/prompt") == null);
    try session.say(1);
    const opening = session.wrote();
    try expect(std.mem.indexOf(u8, opening, "session/new") != null);
    try expect(std.mem.indexOf(u8, opening, "http://127.0.0.1:1/mcp") != null);
    try session.say(1);
    const prompt = session.wrote();
    try expect(std.mem.indexOf(u8, prompt, "session/prompt") != null);
    try expect(std.mem.indexOf(u8, prompt, "\"text\":\"Go\"") != null);
    const init = try session.find(.init);
    try expectEqualStrings(session.host.sessionId().?, init.session_id);
    try expect(init.model.len > 0);

    try session.sayRest();
    try expectEqualStrings("Hello, world.", (try session.find(.assistant_text)));
    try expect(session.count(.text_delta) >= 2);
    try expect(std.mem.indexOf(u8, (try session.find(.thinking)).text, "camera") != null);
    const result = try session.find(.result);
    try expect(result.ok);
    try expectEqualStrings("Hello, world.", result.text);
    try expectEqual(@as(u64, 120), result.usage.?.input_tokens);
    try expectEqual(@as(u64, 11), result.usage.?.output_tokens);
    try expectEqual(@as(usize, 1), session.count(.result));
}

test "the first turn of a conversation brings the editor's instructions and the project's AGENTS.md, once" {
    var session: Session = undefined;
    try session.start(plain, .{ .system_prompt = "EDITOR RULES" });
    defer session.stop();
    try session.tmp.dir.writeFile(testing.io, .{ .sub_path = "AGENTS.md", .data = "PROJECT RULES" });
    try session.host.host().send(.{ .text = "Go" });
    try session.say(2);
    const first = session.wrote();
    try expect(std.mem.indexOf(u8, first, "EDITOR RULES") != null);
    try expect(std.mem.indexOf(u8, first, "PROJECT RULES") != null);
    try session.sayRest();
    try session.host.host().send(.{ .text = "Again" });
    const second = session.wrote();
    try expect(std.mem.indexOf(u8, second, "\"text\":\"Again\"") != null);
}

test "words that look like one of the CLI's own commands are sent as words" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.say(2);
    _ = session.wrote();
    // The first prompt of a conversation may start with instructions; there
    // are none here.
    try session.host.host().send(.{ .text = " /memory add x" });
    try expect(std.mem.indexOf(u8, session.wrote(), "\"text\":\"Message:  /memory add x\"") != null);
}

test "a second turn is refused while one runs" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "one" });
    try testing.expectError(error.WriteFailed, session.host.host().send(.{ .text = "two" }));
    try session.say(3);
    try testing.expectError(error.WriteFailed, session.host.host().send(.{ .text = "two" }));
    try session.sayRest();
    try session.host.host().send(.{ .text = "two" });
}

// ─── Resuming ───────────────────────────────────────────────────────────────

test "captured: a resumed conversation is not told again in the chat" {
    var session: Session = undefined;
    const id = "4dcaf0f5-7220-41ce-bf91-9e3fade78c5b";
    try session.start(loaded, .{ .resume_id = id, .system_prompt = "EDITOR RULES" });
    defer session.stop();
    try session.say(1);
    const opening = session.wrote();
    try expect(std.mem.indexOf(u8, opening, "session/load") != null);
    try expect(std.mem.indexOf(u8, opening, id) != null);
    // The old conversation, then the answer that the session is open.
    try session.say(5);
    try expectEqual(@as(usize, 1), session.events.items.len);
    const init = try session.find(.init);
    try expectEqualStrings(id, init.session_id);
    try expect(!init.started_over);
    try session.host.host().send(.{ .text = "Go" });
    const prompt = session.wrote();
    // It already has the instructions.
    try expect(std.mem.indexOf(u8, prompt, "EDITOR RULES") == null);
    try session.sayRest();
    try expect((try session.find(.result)).ok);
}

test "a conversation the CLI cannot load starts fresh, with the turn that waited" {
    var session: Session = undefined;
    try session.start(plain, .{ .resume_id = "gone", .system_prompt = "EDITOR RULES" });
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.say(1);
    try expect(std.mem.indexOf(u8, session.wrote(), "session/load") != null);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603,\"message\":\"Session not found\"}}");
    try expect(std.mem.indexOf(u8, session.wrote(), "session/new") != null);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"sessionId\":\"fresh\"}}");
    const init = try session.find(.init);
    try expectEqualStrings("fresh", init.session_id);
    try expect(init.started_over);
    try expectEqualStrings("fresh", session.host.sessionId().?);
    const prompt = session.wrote();
    try expect(std.mem.indexOf(u8, prompt, "EDITOR RULES") != null and std.mem.indexOf(u8, prompt, "Go") != null);
    try expectEqual(@as(usize, 0), session.count(.exited));
}

// ─── Permissions ────────────────────────────────────────────────────────────

/// Feeds a capture up to its permission request, and that too.
fn sayUntilAsked(session: *Session) !void {
    try session.host.host().send(.{ .text = "Go" });
    while (session.feed.peek()) |line| {
        const asks = std.mem.indexOf(u8, line, "session/request_permission") != null;
        if (asks) _ = session.wrote();
        try session.say(1);
        if (asks) return;
    }
    return error.NothingAsked;
}

test "captured: a shell command waits for the person, and runs on their yes" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.gate = &gate;
    var session: Session = undefined;
    try session.start(shell, .{ .mcp_url = door.url() });
    defer session.stop();
    // A test that failed first opens the gate before the stop waits for the
    // question it holds.
    defer gate.set(testing.io);
    try sayUntilAsked(&session);
    // Its card is up, and the CLI has no answer yet.
    const card = try session.find(.tool_use);
    try expectEqualStrings("Bash", card.name);
    try expectEqualStrings("", session.wrote());
    gate.set(testing.io);
    try expect(std.mem.indexOf(u8, try session.waitFor("\"result\""), allowed_answer) != null);
    try expect(std.mem.indexOf(u8, door.last().body, "mkdir made-by-gemini") != null);
    try session.sayRest();
    const result = try session.find(.tool_result);
    try expectEqualStrings(card.id, result.tool_use_id);
    try expect(!result.is_error);
    // One card for the call, though three lines named it.
    try expectEqual(@as(usize, 1), session.count(.tool_use));
    try expect((try session.find(.result)).ok);
}

test "captured: a no reaches the CLI, and the call's card says what the person said" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"deny\",\"message\":\"leave that folder alone\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(refused, .{ .mcp_url = door.url() });
    defer session.stop();
    try sayUntilAsked(&session);
    try expect(std.mem.indexOf(u8, try session.waitFor("\"result\""), refused_answer) != null);
    try session.sayRest();
    const result = try session.find(.tool_result);
    try expect(result.is_error);
    try expectEqualStrings("leave that folder alone", result.content);
}

test "a question that reaches nobody is a refusal, never a silent yes" {
    const captures = [_][]const u8{ shell, spawn_call, write_call, replace_call };
    for (captures) |capture| {
        // Nobody listens on port 1.
        var unreachable_door: Session = undefined;
        try unreachable_door.start(capture, .{});
        defer unreachable_door.stop();
        try sayUntilAsked(&unreachable_door);
        try expect(std.mem.indexOf(u8, try unreachable_door.waitFor("\"result\""), refused_answer) != null);
        try expect(std.mem.indexOf(u8, unreachable_door.wire.written(), allowed_answer) == null);

        // No bridge at all.
        var no_bridge: Session = undefined;
        try no_bridge.start(capture, .{ .approvals = false });
        defer no_bridge.stop();
        try sayUntilAsked(&no_bridge);
        try expect(std.mem.indexOf(u8, no_bridge.wrote(), refused_answer) != null);
    }
}

test "a request of another session, or with no turn running, is refused" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    var session: Session = undefined;
    try session.start(shell, .{ .mcp_url = door.url() });
    defer session.stop();
    try session.say(2);
    const asked = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"{s}\",\"options\":[],\"toolCall\":{{\"toolCallId\":\"run_shell_command__1\",\"title\":\"ls\",\"content\":[]}}}}}}";
    var buffer: [512]u8 = undefined;
    _ = session.wrote();
    try session.sayLine(try std.fmt.bufPrint(&buffer, asked, .{ 40, session.host.sessionId().? }));
    try expect(std.mem.indexOf(u8, session.wrote(), "\"id\":40,\"result\":{\"outcome\":{" ++ refused_answer) != null);
    try session.host.host().send(.{ .text = "Go" });
    _ = session.wrote();
    try session.sayLine(try std.fmt.bufPrint(&buffer, asked, .{ 41, "another" }));
    try expect(std.mem.indexOf(u8, session.wrote(), "\"id\":41,\"result\":{\"outcome\":{" ++ refused_answer) != null);
    try expectEqual(@as(usize, 0), door.last().count);
}

test "any other request of the CLI's is answered as not supported, so it never waits" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.say(2);
    _ = session.wrote();
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"fs/read_text_file\",\"params\":{\"path\":\"/etc/passwd\"}}");
    const answer = session.wrote();
    try expect(std.mem.indexOf(u8, answer, "\"id\":9") != null and std.mem.indexOf(u8, answer, "-32601") != null);
}

fn decisionFor(session: *const Session, name: []const u8, input_json: []const u8) gemini.GeminiHost.Decision {
    return session.host.decide(.{ .id = "x__1", .name = name, .input_json = input_json });
}

test "what the host answers by itself: denied beats allowed, the project's tools are asked about at the engine" {
    var session: Session = undefined;
    try session.start(plain, .{ .allowed = &.{ "Read", "Write", "zigame__spawn", "Bash" }, .denied = &.{ "Bash", "zigame__project_wipe" } });
    defer session.stop();
    try expect(decisionFor(&session, "Read", "{}") == .allow);
    try expect(decisionFor(&session, "zigame__spawn", "{}") == .allow);
    try expect(decisionFor(&session, "Bash", "{}") == .refuse);
    try expect(decisionFor(&session, "zigame__approve", "{}") == .refuse);
    try expect(decisionFor(&session, "zigame__destroy", "{}") == .ask);
    try expect(decisionFor(&session, "some_new_tool", "{}") == .ask);
    // The engine asks about these itself, with their arguments.
    try expect(decisionFor(&session, "zigame__project_mine", "{}") == .allow);
    try expect(decisionFor(&session, "zigame__call_project_tool", "{}") == .allow);
    try expect(decisionFor(&session, "zigame__project_wipe", "{}") == .refuse);
    // Only the engine's, not a tool with the same words.
    try expect(decisionFor(&session, "project_mine", "{}") == .ask);
    try expect(session.host.decide(.{ .id = "x__1", .name = "zigame__destroy", .input_json = "{}", .unreadable = true }) == .refuse);
}

test "a file an agent or Git runs things from is asked about although writing is allowed" {
    var session: Session = undefined;
    try session.start(plain, .{ .allowed = &.{ "Write", "Edit" } });
    defer session.stop();
    try expect(decisionFor(&session, "Write", "{\"file_path\":\"/p/scripts/player.lua\"}") == .allow);
    try expect(decisionFor(&session, "Write", "{\"file_path\":\"/p/docs/about.gemini.md\"}") == .allow);
    for ([_][]const u8{ "/p/.gemini/settings.json", "/p/.git/hooks/pre-commit", "/p/.claude/settings.json", "/p/.mcp.json", "C:\\\\p\\\\.GEMINI\\\\policies\\\\a.toml" }) |path| {
        var buffer: [128]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "{{\"file_path\":\"{s}\"}}", .{path});
        expect(decisionFor(&session, "Write", input) == .ask) catch |err| {
            std.debug.print("not asked about: {s}\n", .{path});
            return err;
        };
    }
}

test "the card's answer goes back through the engine; an edited call is a refusal" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    const host = session.host;
    const Case = struct { decision: api.PermissionDecision, words: []const u8 };
    const cases = [_]Case{
        .{ .decision = .{ .allow = .{} }, .words = "{\"behavior\":\"allow\"}" },
        .{ .decision = .{ .allow = .{ .updated_input_json = "{\"command\":\"ls\"}" } }, .words = "{\"behavior\":\"allow\"}" },
        .{ .decision = .{ .allow = .{ .updated_input_json = "{\"command\":\"rm\"}" } }, .words = "\"behavior\":\"deny\"" },
        .{ .decision = .{ .deny = .{ .message = "no \"thanks\"" } }, .words = "no \\\"thanks\\\"" },
    };
    for (cases) |case| {
        const id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"ls\"}", "[]");
        defer testing.allocator.free(id);
        try session.poll();
        try expectEqualStrings(id, (try session.find(.permission_request)).id);
        try host.host().answerPermission(id, case.decision);
        const answer = try host.takeAnswer(testing.allocator, id, .none);
        defer testing.allocator.free(answer);
        try expect(std.mem.indexOf(u8, answer, case.words) != null);
    }
    // The model calling the bridge by name approves nothing.
    const own = try host.requestPermission(testing.allocator, "zigame__approve", "{}", "[]");
    defer testing.allocator.free(own);
    const answer = try host.takeAnswer(testing.allocator, own, .none);
    defer testing.allocator.free(answer);
    try expect(std.mem.indexOf(u8, answer, "deny") != null);
}

test "a question card's answers come back in the shape ask_person reads" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    const id = try session.host.requestQuestion(testing.allocator, "[{\"question\":\"Which?\"}]");
    defer testing.allocator.free(id);
    try session.poll();
    try expectEqualStrings("[{\"question\":\"Which?\"}]", (try session.find(.question)).questions_json);
    try session.host.host().answerQuestion(id, "{\"answers\":{\"Which?\":\"A\"}}");
    const answer = try session.host.takeAnswer(testing.allocator, id, .none);
    defer testing.allocator.free(answer);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"answers\":{\"Which?\":\"A\"}}}", answer);
}

test "after the session ends a late question is refused at once, not shown to nobody" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    session.host.stop();
    const id = try session.host.requestPermission(testing.allocator, "Bash", "{}", "[]");
    defer testing.allocator.free(id);
    // "At once": the refusal is there before it is taken, so it is taken
    // with no wait at all.
    const answer = try session.host.takeAnswer(testing.allocator, id, .{ .duration = .{ .raw = .zero, .clock = .awake } });
    defer testing.allocator.free(answer);
    try expect(std.mem.indexOf(u8, answer, "deny") != null);
    try session.poll();
    try expectEqual(@as(usize, 0), session.count(.permission_request));
}

// ─── Stopping a turn ────────────────────────────────────────────────────────

test "captured: Stop answers what waits with no, cancels the turn and keeps the session" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.gate = &gate;
    var session: Session = undefined;
    try session.start(shell, .{ .mcp_url = door.url() });
    defer session.stop();
    // A test that failed first opens the gate before the stop waits for the
    // question it holds.
    defer gate.set(testing.io);
    try sayUntilAsked(&session);
    try session.host.host().interrupt();
    const said = session.wrote();
    try expect(std.mem.indexOf(u8, said, refused_answer) != null);
    try expect(std.mem.indexOf(u8, said, "session/cancel") != null);
    try expect(std.mem.indexOf(u8, said, refused_answer).? < std.mem.indexOf(u8, said, "session/cancel").?);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"cancelled\"}}");
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(gemini.interrupted_text, result.text);
    // The person's yes, if it comes now, allows nothing.
    gate.set(testing.io);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try session.poll();
    try expectEqualStrings("", session.wrote());
    try session.host.host().send(.{ .text = "next" });
    try expect(std.mem.indexOf(u8, session.wrote(), "session/prompt") != null);
}

test "captured: the CLI's own cancelled answer ends the turn once" {
    var session: Session = undefined;
    try session.start(cancelled, .{ .allowed = &.{"zigame__spawn"} });
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.say(2);
    try session.host.host().interrupt();
    try session.host.host().interrupt();
    try expectEqual(@as(usize, 1), std.mem.count(u8, session.wire.written(), "session/cancel"));
    try session.sayRest();
    try expectEqual(@as(usize, 1), session.count(.result));
    try expect(!(try session.find(.result)).ok);
}

test "a turn stopped before the session opened never reaches the CLI" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.host.host().interrupt();
    try session.poll();
    try expectEqualStrings(gemini.interrupted_text, (try session.find(.result)).text);
    try session.say(2);
    try expect(std.mem.indexOf(u8, session.wire.written(), "session/prompt") == null);
}

// ─── Explain ────────────────────────────────────────────────────────────────

test "captured: an Explain turn waits until the CLI is in its read-only mode" {
    var session: Session = undefined;
    try session.start(read_only, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Explain", .read_only = true });
    try session.say(2);
    const asked = session.wrote();
    try expect(std.mem.indexOf(u8, asked, "session/set_mode") != null);
    try expect(std.mem.indexOf(u8, asked, "\"modeId\":\"plan\"") != null);
    try expect(std.mem.indexOf(u8, asked, "session/prompt") == null);
    while (session.feed.next()) |line| {
        try session.sayLine(line);
        if (std.mem.indexOf(u8, line, "\"id\":3") != null) break;
    }
    try expect(std.mem.indexOf(u8, session.wrote(), "session/prompt") != null);
    try session.sayRest();
    try expectEqual(@as(usize, 1), session.count(.result));
    // The CLI's note about the mode is not the model's words.
    for (session.events.items) |event| if (event == .text_delta) try expect(std.mem.indexOf(u8, event.text_delta, "MODE_UPDATE") == null);
    // The next turn may write again, so the mode goes back first.
    _ = session.wrote();
    try session.host.host().send(.{ .text = "Now do it" });
    const back = session.wrote();
    try expect(std.mem.indexOf(u8, back, "\"modeId\":\"default\"") != null);
    try expect(std.mem.indexOf(u8, back, "session/prompt") == null);
}

test "an Explain turn does not run when the CLI will not go read-only" {
    var session: Session = undefined;
    try session.start(read_only, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Explain", .read_only = true });
    try session.say(2);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32603,\"message\":\"Invalid or unavailable mode: plan\"}}");
    try expect(!(try session.find(.result)).ok);
    try expect(std.mem.indexOf(u8, session.wire.written(), "session/prompt") == null);
}

test "signed out, the words say what Google still takes and where the key goes" {
    // Since June 2026 a personal Google account signs nobody in: to be told to
    // "choose how to sign in" sent people into a wall.
    for ([_][]const u8{ "paid Gemini API key", "Gemini Code Assist licence", "closed it to personal accounts", "GEMINI_API_KEY=", ".gemini/.env", "Check again" }) |words| {
        if (std.mem.indexOf(u8, gemini.sign_in_text, words) == null) {
            std.debug.print("\nsigned out, Gemini CLI does not say \"{s}\"\n", .{words});
            return error.SignInNotSaid;
        }
    }
}

test "a plan turn is refused: the CLI's plan step has no card" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try testing.expectError(error.PlanUnsupported, session.host.host().send(.{ .text = "Go", .plan = true }));
}

// ─── What goes wrong ────────────────────────────────────────────────────────

test "captured: a CLI with no account ends the session saying how to sign in" {
    var session: Session = undefined;
    try session.start(no_auth, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.sayRest();
    try session.poll();
    const exit = try session.find(.exited);
    try expectEqualStrings(gemini.sign_in_text, exit.reason);
    try expect(!session.host.host().isRunning());
    try testing.expectError(error.NotRunning, session.host.host().send(.{ .text = "Go" }));
}

test "a CLI that asks for a code in a terminal is not waited for" {
    var session: Session = undefined;
    try session.start("", .{});
    defer session.stop();
    try session.sayLine("Please visit the following URL to authorize the application:");
    try session.poll();
    try expectEqualStrings(gemini.sign_in_text, (try session.find(.exited)).reason);
}

test "a CLI that says nothing is given up on" {
    var session: Session = undefined;
    try session.start("", .{ .open_timeout_ms = -1 });
    defer session.stop();
    try session.poll();
    try session.poll();
    try expectEqualStrings(gemini.open_timeout_text, (try session.find(.exited)).reason);
}

test "a CLI that dropped the permission rules is stopped before it can act" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.host.pushErrorLine("[ADMIN] Policy file error in gemini-policy.toml:");
    try session.poll();
    try session.sayRest();
    try expectEqualStrings(gemini.policy_rejected_text, (try session.find(.exited)).reason);
    try expect(std.mem.indexOf(u8, session.wire.written(), "session/prompt") == null);
}

test "a folder nobody trusted, and a machine with its own policies, start nothing and say why" {
    var untrusted: Session = undefined;
    try untrusted.start(plain, .{ .trusted = false });
    defer untrusted.stop();
    try untrusted.poll();
    try expectEqualStrings(gemini.untrusted_text, (try untrusted.find(.exited)).reason);
    try expectEqualStrings("", untrusted.wrote());

    var managed: Session = undefined;
    try managed.start(plain, .{});
    defer managed.stop();
    managed.host.stop();
    _ = managed.wrote();
    try managed.tmp.dir.writeFile(testing.io, .{ .sub_path = "company.toml", .data = "" });
    managed.host.options.system_policies = managed.folder();
    try managed.host.host().spawn(.{ .provider = .gemini, .executable = "gemini", .cwd = managed.folder(), .mcp_url = "" });
    try managed.poll();
    try expectEqualStrings(gemini.system_policy_text, (try managed.find(.exited)).reason);
    try expectEqualStrings("", managed.wrote());
}

test "captured: a reached limit is told as retries, then as a plain sentence" {
    var session: Session = undefined;
    try session.start(rate_limit, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.sayRest();
    try expectEqual(@as(usize, 2), session.count(.retry));
    try expectEqual(@as(usize, 0), session.count(.thinking));
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings("Google refused the request, its limit is reached: You exceeded your current quota.", result.text);
    // The session goes on.
    try session.host.host().send(.{ .text = "Again" });
}

test "an answer with nothing in it is not a success" {
    var session: Session = undefined;
    try session.start(plain, .{});
    defer session.stop();
    try session.host.host().send(.{ .text = "Go" });
    try session.say(2);
    try session.sayLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}");
    const result = try session.find(.result);
    try expect(!result.ok);
    try expectEqualStrings(gemini.empty_answer_text, result.text);
}

// ─── How it is started ──────────────────────────────────────────────────────

test "the argv: the protocol, the asking mode, our rules and our server, never a mode that skips asking" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try gemini.GeminiHost.buildArgv(arena_state.allocator(), .{
        .provider = .gemini,
        .executable = "/bin/gemini",
        .cwd = "/p",
        .mcp_url = "http://127.0.0.1:1/mcp",
        .model = "gemini-2.5-pro",
        .permission_mode = .bypass,
    }, "/p/.zigame/gemini-policy.toml", &.{"--debug"});
    const wanted = [_][]const u8{
        "/bin/gemini",  "--acp",          "--approval-mode",               "default",
        "--skip-trust", "--admin-policy", "/p/.zigame/gemini-policy.toml", "--allowed-mcp-server-names",
        "zigame",       "-m",             "gemini-2.5-pro",                "--debug",
    };
    try expectEqual(wanted.len, argv.len);
    for (wanted, argv) |one, other| try expectEqualStrings(one, other);
}

test "the rules file is written before the CLI starts, with what the person always denies" {
    var session: Session = undefined;
    try session.start(plain, .{ .denied = &.{"zigame__run_lua"} });
    defer session.stop();
    const text = try session.tmp.dir.readFileAlloc(testing.io, policy.file, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "mcp_zigame_run_lua") != null);
}

/// Writes a script that replays `capture`: a line of input is answered by
/// every line of the capture up to the next answer. Returns its path.
fn writeFakeCli(tmp: *testing.TmpDir) ![]u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "capture.jsonl", .data = plain });
    const name = "fake-gemini";
    // Line 1 answers initialize, line 2 session/new, the rest the prompt.
    const script =
        \\#!/bin/sh
        \\here=$(dirname "$0")
        \\echo "$@" > "$here/argv.txt"
        \\echo "$GEMINI_CLI_NO_RELAUNCH $NO_BROWSER" > "$here/environ.txt"
        \\read -r line; sed -n 1p "$here/capture.jsonl"
        \\read -r line; sed -n 2p "$here/capture.jsonl"
        \\read -r line; sed -n '3,$p' "$here/capture.jsonl"
        \\echo "a line on stderr" >&2
        \\read -r line
        \\exit 7
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script });
    try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, name, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

test "a child process: a whole turn over its pipes, then stdin closes and it exits" {
    if (is_windows) return error.SkipZigTest; // the script is sh; the protocol above is the same
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try writeFakeCli(&tmp);
    defer testing.allocator.free(exe);
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = folder_buffer[0..try tmp.dir.realPath(testing.io, &folder_buffer)];
    // It opens, and leaves once its stdin closes (exit 7), however long that
    // takes: never cut short by the open timeout or killed at the grace.
    const host = try gemini.GeminiHost.create(testing.allocator, .{ .system_policies = "no-such-folder", .question_grace_ms = never_ms, .open_timeout_ms = never_ms, .stop_grace_ms = never_ms });
    defer host.destroy();
    try host.host().spawn(.{ .provider = .gemini, .executable = exe, .cwd = folder, .mcp_url = "http://127.0.0.1:1/mcp" });
    try host.host().send(.{ .text = "Go" });
    var ok = false;
    var stderr_seen = false;
    var patience: Patience = .start(testing.io, "the child's result and its stderr line");
    while (true) {
        const events = try host.host().poll(testing.allocator);
        defer host.host().freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .result => |result| ok = result.ok,
            .stderr_line => |line| stderr_seen = stderr_seen or std.mem.eql(u8, line, "a line on stderr"),
            else => {},
        };
        if (ok and stderr_seen) break;
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    host.stop();
    const events = try host.host().poll(testing.allocator);
    defer host.host().freeEvents(testing.allocator, events);
    try expectEqual(@as(i32, 7), events[events.len - 1].exited.code);
    const environ = try tmp.dir.readFileAlloc(testing.io, "environ.txt", testing.allocator, .limited(1024));
    defer testing.allocator.free(environ);
    try expectEqualStrings("true true\n", environ);
}

test "a child that will not leave is ended, and one that is not there is an error" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stuck", .data = "#!/bin/sh\necho 'Enter the authorization code: '\nexec tail -f /dev/null\n" });
    try tmp.dir.setFilePermissions(testing.io, "stuck", @fromBackingInt(@intCast(0o755)), .{});
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = folder_buffer[0..try tmp.dir.realPath(testing.io, &folder_buffer)];
    const exe = try std.fs.path.join(testing.allocator, &.{ folder, "stuck" });
    defer testing.allocator.free(exe);
    // What ends it is its sign-in prompt, however late that comes: never the
    // open timeout first.
    const host = try gemini.GeminiHost.create(testing.allocator, .{ .system_policies = "no-such-folder", .question_grace_ms = never_ms, .open_timeout_ms = never_ms });
    defer host.destroy();
    try testing.expectError(error.NotInstalled, host.host().spawn(.{ .provider = .gemini, .executable = "/no/such/gemini", .cwd = folder, .mcp_url = "" }));
    try host.host().spawn(.{ .provider = .gemini, .executable = exe, .cwd = folder, .mcp_url = "" });
    var patience: Patience = .start(testing.io, "the child that will not leave to be ended");
    while (true) {
        const events = try host.host().poll(testing.allocator);
        defer host.host().freeEvents(testing.allocator, events);
        for (events) |event| if (event == .exited) return expectEqualStrings(gemini.sign_in_text, event.exited.reason);
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "Stop ends a Gemini CLI that keeps running with everything it started, and never waits for what held its pipes" {
    try endDeafGemini(300, null);
}

test "an editor that closes ends a Gemini CLI that keeps running in the grace it is given" {
    try endDeafGemini(never_ms, .startWith(testing.io, 50, 200));
}

/// End a CLI that never ends by itself: with `stop`, or within `grace`.
fn endDeafGemini(stop_grace_ms: i64, grace: ?@import("process_tree.zig").Grace) !void {
    // Its stdin closed, the CLI stays, and a process it started holds its
    // output (npm's `gemini.cmd` is cmd.exe running node). The kill ended
    // only the process the host started, and the frame then waited in
    // `joinReaders` until the rest ended by itself. What it starts says
    // `started`, then never ends by itself before the test writes `go`: a
    // stop that waited for it would never return.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = if (is_windows) "deaf-gemini.cmd" else "deaf-gemini";
    if (is_windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "deaf-gemini.ps1", .data = "[Console]::Error.WriteLine('started'); [Console]::Error.Flush()\r\n" ++
            "while (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path survived -Value x\r\n" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0deaf-gemini.ps1\"\r\n" });
    } else {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "#!/bin/sh\n(echo started >&2; while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\nwait\n" });
        try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    }
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = folder_buffer[0..try tmp.dir.realPath(testing.io, &folder_buffer)];
    const exe = try std.fs.path.join(testing.allocator, &.{ folder, name });
    defer testing.allocator.free(exe);
    const host = try gemini.GeminiHost.create(testing.allocator, .{ .system_policies = "no-such-folder", .question_grace_ms = never_ms, .open_timeout_ms = never_ms, .stop_grace_ms = stop_grace_ms });
    defer host.destroy();
    // A test that failed before the release must not leave it waiting.
    defer tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" }) catch {};
    try host.host().spawn(.{ .provider = .gemini, .executable = exe, .cwd = folder, .mcp_url = "http://127.0.0.1:1/mcp" });
    var started = false;
    var patience: Patience = .start(testing.io, "the stand-in's started line");
    while (true) {
        const events = try host.host().poll(testing.allocator);
        defer host.host().freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| started = started or std.mem.eql(u8, std.mem.trim(u8, line, " \r\n"), "started"),
            else => {},
        };
        if (started) break;
        _ = patience.due();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }

    if (grace) |given| host.stopBy(given) else host.stop();
    // Nothing it started lives on: told to go on, a survivor writes
    // `survived` before it ends and lets go of the pipes.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    var orphans: Patience = .start(testing.io, "what the stand-in started to end");
    while (!host.awaitOrphans(1000)) _ = orphans.due();
    try expect(blk: {
        tmp.dir.access(testing.io, "survived", .{}) catch break :blk true;
        break :blk false;
    });
}
