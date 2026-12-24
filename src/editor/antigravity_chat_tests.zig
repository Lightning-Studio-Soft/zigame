//! **Antigravity CLI in the chat a person sees**: what it asks on the approval
//! card, signing in, a used-up quota, what it does after its turn has ended,
//! and its models in the picker. The program is a recording of the published
//! one (`agent/antigravity_tests.zig`): no process, no network, no account.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const recorded = @import("../agent/antigravity_tests.zig");
const agent_session = @import("agent_session.zig");
const agent_card = @import("agent_card.zig");
const conversation = @import("conversation.zig");
const harness_mod = @import("pane_test_harness.zig");
const parity = @import("agent_parity_tests.zig");
const picker = @import("chat_model_picker.zig");
const secret_words = @import("../util/secret_words.zig");
const Patience = @import("../harness/patience.zig").Patience;
const mcp = struct {
    const Server = @import("../mcp/server.zig").Server;
    const StubOps = @import("../mcp/stub_ops.zig").StubOps;
};

const antigravity = agent_mod.antigravity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn has(text: []const u8, words: []const u8) bool {
    return std.mem.indexOf(u8, text, words) != null;
}

/// The chat over a recording, with the editor's own MCP server and its
/// `approve` door between them, as `game.runEditorWith` wires them.
const Chat = struct {
    fixture: parity.Fixture,
    /// What the host wrote to the program.
    wire: std.Io.Writer.Allocating,
    environ: std.process.Environ.Map,
    script: []u8,
    feed: std.mem.TokenIterator(u8, .scalar),
    /// How far the host's request numbers are ahead of the recording's: they
    /// go on when the program is started again (`again`).
    ahead: i64 = 0,
    stub: *mcp.StubOps,
    server: *mcp.Server,

    /// Fills `self` (the host keeps pointers into it) and starts the agent.
    fn start(self: *Chat, opening: []const u8, turns: []const u8) !void {
        self.ahead = 0;
        self.fixture = try parity.Fixture.init(&.{.antigravity}, .antigravity);
        errdefer self.fixture.deinit();
        self.wire = .init(allocator);
        errdefer self.wire.deinit();
        self.environ = .init(allocator);
        errdefer self.environ.deinit();
        self.script = try recorded.scriptFor(self.fixture.session.project.root, opening, turns);
        errdefer allocator.free(self.script);
        self.feed = std.mem.tokenizeScalar(u8, self.script, '\n');
        self.stub = try mcp.StubOps.create(allocator, std.testing.io);
        errdefer self.stub.destroy();
        const agent = self.fixture.agent;
        self.server = try mcp.Server.start(allocator, .{ .port = 0, .io = std.testing.io, .approve = agent.approveHandler() }, self.stub.ops());
        errdefer self.server.stop();
        var url: [64]u8 = undefined;
        try agent.setMcpUrl(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{self.server.port()}));
        const options = &agent.host.antigravity.options;
        options.wire = &self.wire;
        options.environ = &self.environ;
        options.open_timeout_ms = recorded.never_ms;
        // Silence ends what it does by itself; a test says when.
        options.quiet_after_words_ms = recorded.never_ms;
        options.quiet_after_work_ms = recorded.never_ms;
        try agent.spawn();
    }

    fn stop(self: *Chat) void {
        // The agent first: a question may still wait at the server's door.
        self.fixture.agent.stop();
        self.server.stop();
        self.stub.destroy();
        self.fixture.deinit();
        allocator.free(self.script);
        self.environ.deinit();
        self.wire.deinit();
    }

    /// The program was started again: the recording from its first line.
    fn again(self: *Chat) void {
        self.feed.reset();
        self.ahead = self.fixture.agent.host.antigravity.open_rpc_id - 1;
    }

    /// The program says the recording's next `lines`, a frame after each.
    fn say(self: *Chat, lines: usize) !void {
        for (0..lines) |_| {
            const line = try self.numbered(self.feed.next() orelse return error.RecordingEnded);
            defer allocator.free(line);
            try self.fixture.agent.host.antigravity.pushLine(line);
            self.fixture.pane.pumpAgent();
        }
    }

    /// `line` with the number of the request it answers as the host counts.
    fn numbered(self: *const Chat, line: []const u8) ![]u8 {
        const mark = ",\"id\":";
        const at = std.mem.lastIndexOf(u8, line, mark) orelse return allocator.dupe(u8, line);
        const number = std.fmt.parseInt(i64, line[at + mark.len .. line.len - 1], 10) catch return allocator.dupe(u8, line);
        return std.fmt.allocPrint(allocator, "{s}{s}{d}}}", .{ line[0..at], mark, number + self.ahead });
    }

    /// The same up to and with the next line that holds `words`.
    fn sayUntil(self: *Chat, words: []const u8) !void {
        while (self.feed.peek()) |line| {
            try self.say(1);
            if (has(line, words)) return;
        }
        return error.NotRecorded;
    }

    /// Frames until the host has written a line that holds `words`: the
    /// answer comes from the server's thread.
    fn waitUntilWritten(self: *Chat, words: []const u8) !void {
        var patience: Patience = .start(std.testing.io, "the answer to reach Antigravity CLI");
        while (true) {
            self.fixture.pane.pumpAgent();
            if (has(self.wire.written(), words)) return;
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
    }

    /// Sends `words` and goes on until the approval card is up.
    fn sendUntilAsked(self: *Chat, words: []const u8) !void {
        self.fixture.pane.sendTurn(words);
        try expect(self.fixture.pane.busy);
        try self.sayUntil(recorded.asking);
        var patience: Patience = .start(std.testing.io, "the approval card");
        while (true) {
            self.fixture.pane.pumpAgent();
            if (parity.approvalOpen(&self.fixture.pane)) return;
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
    }

    /// The open card's button, as the frame loop hands it on.
    fn answer(self: *Chat, choice: conversation.ApprovalChoice) !void {
        const index = self.fixture.pane.convo.entries.items.len - 1;
        try self.fixture.pane.applyLive(self.fixture.agent, .{ .approval = .{ .index = index, .choice = choice } });
    }

    /// A mouse click on the button that reads `text`.
    fn click(self: *Chat, harness: *harness_mod.Harness, text: []const u8) !void {
        const place = try parity.centreOfText(harness, &self.fixture, text);
        try harness.open();
        try harness.moveTo(place.x, place.y);
        try harness.press();
        try harness.release();
        self.fixture.draw();
        try harness.close();
    }

    /// The same on a tagged widget.
    fn clickTag(self: *Chat, harness: *harness_mod.Harness, tag: []const u8) !void {
        try harness.settle(&self.fixture, 5);
        try harness.open();
        errdefer harness.close() catch {};
        try harness.moveToTag(tag);
        try harness.press();
        try harness.release();
        self.fixture.draw();
        try harness.close();
    }

    /// The newest tool card.
    fn toolCard(self: *Chat) !conversation.Tool {
        const entries = self.fixture.pane.convo.entries.items;
        var index = entries.len;
        while (index > 0) {
            index -= 1;
            if (entries[index] == .tool) return entries[index].tool;
        }
        return error.NoToolCard;
    }
};

test "a command Antigravity asks about is the same approval card, and the click is its answer" {
    const Case = struct { turn: []const u8, button: []const u8, answer: []const u8, note: []const u8, status: conversation.ToolStatus, says: []const u8, sent_on: bool = false };
    const cases = [_]Case{
        .{ .turn = recorded.run_turn, .button = "Allow once", .answer = recorded.allowed_answer, .note = "Allowed once", .status = .ok, .says = "exited with code 0" },
        .{ .turn = recorded.refused_turn, .button = "Deny", .answer = recorded.refused_answer, .note = "Denied", .status = .failed, .says = "The user denied this action.", .sent_on = true },
    };
    for (cases) |case| {
        var harness = try harness_mod.openShared(allocator, 560, 900);
        defer harness.deinit();
        var chat: Chat = undefined;
        try chat.start(recorded.open_lines, case.turn);
        defer chat.stop();
        try chat.say(recorded.open_count);
        try expectEqual(@as(usize, 1), parity.notesSaying(&chat.fixture, "Antigravity CLI · MCP configured"));
        try chat.sendUntilAsked("Make a file");
        const tree = try parity.dumpText(&harness, &chat.fixture);
        defer allocator.free(tree);
        // The card a command of Claude Code's gets: the agent's words over it.
        try expect(has(tree, "Allow Bash: Making a file?"));
        try expect(has(tree, "echo hello > made-by-command.txt"));

        try expect(!has(chat.wire.written(), "optionId"));
        try chat.click(&harness, case.button);
        try chat.waitUntilWritten(case.answer);
        try chat.sayUntil("\"stopReason\"");
        try expectEqual(@as(usize, 1), parity.notesSaying(&chat.fixture, case.note));
        const card = try chat.toolCard();
        try expectEqualStrings("Bash", card.name);
        try expectEqual(case.status, card.status);
        try expect(has(card.details, case.says));
        if (case.sent_on) {
            // The program ended its turn at the no. The chat's goes on, and
            // the agent has the last word, as with any other.
            try expect(chat.fixture.pane.busy);
            try expect(has(chat.wire.written(), "): The user denied this action."));
            try chat.sayUntil("\"stopReason\"");
            var said: []const u8 = "";
            for (chat.fixture.pane.convo.entries.items) |entry| switch (entry) {
                .assistant => |message| said = message.text,
                // What goes to the program is no message of the person's.
                .user => |message| try expectEqualStrings("Make a file", message.text),
                else => {},
            };
            try expectEqualStrings("Hello from the stand-in after 1 answers.", said);
        }
        try expect(!chat.fixture.pane.busy);
        try expect(chat.fixture.agent.isRunning());
    }
}

test "a secret the program says in two pieces is hidden once it is there, while it is written and in the message that stays" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    var chat: Chat = undefined;
    try chat.start(recorded.open_lines, recorded.run_turn);
    defer chat.stop();
    try chat.say(recorded.open_count);
    const pane = &chat.fixture.pane;
    pane.sendTurn("What is my key?");
    // Each line is one the program says; the last begins another message, so the first is whole.
    const lines = [_]struct { step: []const u8, text: []const u8, shown: []const u8 }{
        .{ .step = "step-1", .text = "The key is made-up", .shown = "The key is made-up" },
        .{ .step = "step-1", .text = "-token, I think.", .shown = "The key is *************, I think." },
        .{ .step = "step-2", .text = "Next.", .shown = "The key is *************, I think." },
    };
    for (lines) |line| {
        const said = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"5e551011-0000-4000-8000-000000000001\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"{s}\"}},\"messageId\":\"{s}\"}}}}}}", .{ line.text, line.step });
        defer allocator.free(said);
        try chat.fixture.agent.host.antigravity.pushLine(said);
        pane.pumpAgent();
        const first = for (pane.convo.entries.items) |entry| {
            if (entry == .assistant) break entry.assistant.text;
        } else "";
        try expectEqualStrings(line.shown, first);
    }
}

test "nobody signed in to Antigravity brings the setup card up with its Sign in, and starts nothing again" {
    var harness = try harness_mod.openShared(allocator, 560, 1400);
    defer harness.deinit();
    var chat: Chat = undefined;
    try chat.start(recorded.signed_out_lines, "");
    defer chat.stop();
    try chat.sayUntil("Authentication required");
    chat.fixture.pane.pumpAgent();
    try expect(chat.fixture.pane.auth_error);
    try expectEqual(@as(usize, 1), parity.notesSaying(&chat.fixture, "Antigravity CLI is not signed in."));
    try expectEqual(@as(usize, 0), parity.notesSaying(&chat.fixture, "agent exited"));
    try expectEqual(@as(u32, 1), chat.fixture.agent.spawns);
    const tree = try parity.dumpText(&harness, &chat.fixture);
    defer allocator.free(tree);
    try expect(has(tree, "Sign in to Antigravity CLI"));
    try expect(harness.window().tags.get(agent_card.primary_tag) != null);
}

test "a used-up Antigravity quota is told in plain words, without the sign-in card, and the next message is sent" {
    var chat: Chat = undefined;
    try chat.start(recorded.open_lines, recorded.quota_turn);
    defer chat.stop();
    try chat.say(recorded.open_count);
    chat.fixture.pane.sendTurn("Go");
    try chat.sayUntil("\"stopReason\"");
    try expectEqual(@as(usize, 1), parity.notesSaying(&chat.fixture, "turn ended: This Google account's Antigravity quota is used up for now."));
    try expect(!chat.fixture.pane.auth_error);
    try expect(!chat.fixture.pane.busy);
    chat.fixture.pane.sendTurn("Go on");
    try expect(chat.fixture.pane.busy);
    try expectEqual(@as(usize, 2), parity.occurrences(chat.wire.written(), "\"session/prompt\""));
}

test "of everything the editor says for Antigravity, only that nobody is signed in brings the sign-in up" {
    var texts: usize = 0;
    inline for (comptime std.meta.declarations(antigravity)) |name| {
        if (comptime std.mem.endsWith(u8, name, "_text")) {
            errdefer std.debug.print("{s}\n", .{name});
            try expectEqual(std.mem.eql(u8, name, "sign_in_text"), agent_session.isAuthError(@field(antigravity, name)));
            texts += 1;
        }
    }
    try expect(texts >= 8);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (recorded.failed_turns) |failed| {
        const said = try antigravity.antigravity_cli.noticeText.?(arena_state.allocator(), failed.notice);
        errdefer std.debug.print("{s}\n", .{said});
        try expectEqual(std.mem.eql(u8, failed.words, antigravity.sign_in_text), agent_session.isAuthError(said));
    }
}

test "what Antigravity goes on with after its turn shows as work, and ends when it falls silent" {
    var chat: Chat = undefined;
    try chat.start(recorded.open_lines, recorded.later_turns);
    defer chat.stop();
    try chat.say(recorded.open_count);
    try chat.sendUntilAsked("Go");
    try chat.answer(.allow_once);
    try chat.waitUntilWritten(recorded.allowed_answer);
    try chat.sayUntil("\"stopReason\"");
    try expect(!chat.fixture.pane.busy);

    // The command it left running has ended: its card says so, and no more.
    const running = try chat.toolCard();
    try chat.say(1);
    const ended = try chat.toolCard();
    try expectEqualStrings(running.id, ended.id);
    try expectEqual(conversation.ToolStatus.ok, ended.status);
    try expect(!chat.fixture.pane.busy);

    // The agent has something to say about it: Stop is there again.
    try chat.say(1);
    try expect(chat.fixture.pane.busy);
    chat.fixture.agent.host.antigravity.options.quiet_after_words_ms = 0;
    chat.fixture.pane.pumpAgent();
    try expect(!chat.fixture.pane.busy);
}

test "the picker lists the models and the levels Antigravity's session names" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1140, 800);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var chat: Chat = undefined;
        try chat.start(recorded.open_lines, "");
        defer chat.stop();
        try chat.say(recorded.open_count);
        chat.fixture.pane.toggleAgentPicker(null);
        const tree = try parity.dumpText(&harness, &chat.fixture);
        defer allocator.free(tree);
        try expect(has(tree, picker.sourceLabel(.session)));
        // Its default says which model that is, and offers that one's levels.
        for ([_][]const u8{ "\"Gemini 4 Neon\"", "\"Gemini 3.1 Pro\"", "\"Low\"", "\"Medium\"", "\"High\"", "\"Extra high\"" }) |words| {
            errdefer std.debug.print("@{d}: not in the picker: {s}\n", .{ scale, words });
            try expect(has(tree, words));
        }
        try expect(parity.occurrences(tree, "\"Gemini 4 Neon\"") >= 2);
        var lint = try harness.lintUi(&chat.fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("antigravity picker @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
        try parity.writeReview(&harness, if (scale == 1) "antigravity-picker-100.png" else "antigravity-picker-175.png");
    }
}

test "a model and a level picked for Antigravity are set in its session before the next message, and Default takes them back" {
    var harness = try harness_mod.openShared(allocator, 1140, 800);
    defer harness.deinit();
    var chat: Chat = undefined;
    try chat.start(recorded.open_lines, recorded.quota_turn);
    defer chat.stop();
    try chat.say(recorded.open_count);
    // What this model may do is used up, so the person picks another.
    chat.fixture.pane.sendTurn("Go");
    try chat.sayUntil("\"stopReason\"");
    try expect(!chat.fixture.pane.busy);
    chat.fixture.pane.toggleAgentPicker(null);
    // The rows: Default, Gemini 4 Neon, Gemini 4 Carbon, Gemini 3.1 Pro.
    try chat.clickTag(&harness, picker.model_tags[3]);
    try expectEqualStrings("gemini-3.1-pro", chat.fixture.agent.model_choice orelse return error.NothingPicked);
    // Default, low, high.
    try chat.clickTag(&harness, picker.effort_tags[1]);
    try expectEqualStrings("low", chat.fixture.agent.effort_choice orelse return error.NoLevel);
    // The program was started again for each, and opens as it did.
    try expectEqual(@as(u32, 3), chat.fixture.agent.spawns);
    chat.again();
    const from = chat.wire.written().len;
    chat.fixture.pane.sendTurn("Go on");
    try chat.say(recorded.open_count);
    const written = chat.wire.written()[from..];
    errdefer std.debug.print("the program was told: {s}\n", .{written});
    // On the same conversation.
    try expect(has(written, "session/resume") and !has(written, "session/new"));
    try expect(has(written, "\"value\":\"gemini-3.1-pro\""));
    // One setting at a time, and no word of the message before the last.
    try expect(!has(written, "\"value\":\"low\""));
    try expect(!has(written, "session/prompt"));

    try chat.clickTag(&harness, picker.model_tags[0]);
    try expect(chat.fixture.agent.model_choice == null);
}

test "what Antigravity goes on with after an Explain turn is held by the engine's own door too" {
    var chat: Chat = undefined;
    try chat.start(recorded.open_lines, recorded.later_turns);
    defer chat.stop();
    try chat.say(recorded.open_count);
    try chat.sendUntilAsked("Go");
    try chat.answer(.allow_once);
    try chat.waitUntilWritten(recorded.allowed_answer);
    try chat.sayUntil("\"stopReason\"");

    // An Explain turn, from its first word to its last.
    const host = chat.fixture.agent.host.antigravity;
    const gate = chat.fixture.agent.toolGate();
    try chat.fixture.agent.send(.{ .text = "Explain", .read_only = true });
    try expect(gate.refuses(gate.ctx, "spawn"));
    // Nor does a message that the CLI cannot take now open it.
    try std.testing.expectError(error.WriteFailed, chat.fixture.agent.send(.{ .text = "Add a cube" }));
    try expect(gate.refuses(gate.ctx, "spawn"));
    var buffer: [256]u8 = undefined;
    try host.pushLine(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"result\":{{\"stopReason\":\"end_turn\"}},\"id\":{d}}}", .{host.turn.?.rpc_id}));
    chat.fixture.pane.pumpAgent();
    try expect(host.turn == null);

    // The command the first turn left running has ended, and wakes the agent.
    try chat.say(2);
    try expect(host.turn.?.own and host.turn.?.read_only);
    // The host lets an engine tool pass, because the engine's door holds it.
    const allowed = host.decide(.{ .id = "1", .name = "mcp__zigame__spawn", .input_json = "{}" });
    try expect(allowed == .refuse or gate.refuses(gate.ctx, "spawn"));

    // The next message opens it.
    try chat.fixture.agent.send(.{ .text = "Go on" });
    try expect(!gate.refuses(gate.ctx, "spawn"));
}
