//! **A card never expires silently**:
//! when the approve bridge stops waiting, no card is left looking
//! answerable when it is not. A question card stays answerable and says so;
//! its Submit is the person's next message, in the words `ask_person` answers
//! with, waiting for the agent when it cannot go yet. An approval or a plan
//! card nobody answered becomes a line saying it was denied for want of an
//! answer. The gate's scenario (`gate16_tests.zig`, "a card never expires
//! silently") plays the late Submit through a stand-in CLI into a new turn.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const agent_api = @import("../agent/api.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A live chat pane over a Claude `AgentSession` whose CLI never started:
/// the bridge needs no process, and a turn cannot go.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "empty", "Expired", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |one, index| discoveries[index] = .{
            .provider = one,
            .executable = if (one == .claude) try allocator.dupe(u8, "C:/fake/zigame-expired-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(one),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        // The test seam: the bridge's ten minutes become a moment.
        agent.answer_wait = .fromMilliseconds(20);
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// One call on the approve bridge, made and ended unanswered (the wait
    /// is 20 ms), then one frame of the chat. Answers the bridge's reply.
    fn expire(self: *Fixture, tool_name: []const u8, input_json: []const u8) ![]u8 {
        const handler = self.agent.approveHandler();
        const reply = try handler.call(handler.ctx, allocator, .{ .tool_name = tool_name, .input_json = input_json });
        self.pane.pumpAgent();
        return reply;
    }

    fn count(self: *Fixture, comptime kind: std.meta.Tag(@import("conversation.zig").Entry)) usize {
        var found: usize = 0;
        for (self.pane.convo.entries.items) |item| {
            if (item == kind) found += 1;
        }
        return found;
    }

    fn systemLine(self: *Fixture, text: []const u8) ?[]const u8 {
        for (self.pane.convo.entries.items) |item| switch (item) {
            .system => |line| if (std.mem.indexOf(u8, line.text, text) != null) return line.text,
            else => {},
        };
        return null;
    }
};

const card_input =
    \\{"questions":[{"question":"How long should the game be?","header":"Scope","options":[{"label":"Three short levels (Recommended)","description":"About five minutes"},{"label":"One level","description":"Two minutes"}],"multiSelect":false},{"question":"Which look?","header":"Art style","options":[{"label":"Low-poly","description":"Flat colours"},{"label":"Toon","description":"Cel shading"}],"multiSelect":true}]}
;

test "an approval card and a plan card the bridge stopped waiting on become lines saying they were denied for want of an answer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const approval_reply = try fixture.expire("Bash", "{\"command\":\"echo hi\"}");
    defer allocator.free(approval_reply);
    try expect(std.mem.indexOf(u8, approval_reply, "\"behavior\":\"deny\"") != null);
    try expectEqual(@as(usize, 0), fixture.count(.approval));
    const said = fixture.systemLine("Not answered in time") orelse return error.NoLine;
    try expect(std.mem.indexOf(u8, said, "Bash") != null);
    try expect(std.mem.indexOf(u8, said, "denied") != null);

    const plan_reply = try fixture.expire(agent_api.plan_tool_name, "{\"plan\":\"# A plan\\n1. Build it\"}");
    defer allocator.free(plan_reply);
    try expectEqual(@as(usize, 0), fixture.count(.plan));
    try expect(fixture.systemLine("verdict on its plan") != null);
}

test "a question card the bridge stopped waiting on keeps what the person picks: its Submit waits as their next message, in ask_person's words" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const reply = try fixture.expire(ask_ops.card_tool_name, card_input);
    defer allocator.free(reply);
    try expect(std.mem.indexOf(u8, reply, ask_ops.left_open_message) != null);

    // The card is still there, answerable, and says so.
    var index: ?usize = null;
    for (fixture.pane.convo.entries.items, 0..) |item, at| {
        if (item == .question) index = at;
    }
    const at = index orelse return error.NoCard;
    const card = &fixture.pane.convo.entries.items[at].question;
    try expect(card.expired);
    try expect(!card.submitted);

    // The person answers: the recommended scope, and on the look Toon with
    // their own words under its Other.
    card.selections[0].chosen[0] = true;
    card.selections[1].chosen[1] = true;
    card.selections[1].other = true;
    const words = "warm, like a picture book";
    @memcpy(card.words[1][0..words.len], words);
    card.submitted = true;
    try fixture.pane.applyLive(fixture.agent, .{ .question = at });

    // No CLI runs, so the answers wait — and the card's line says so.
    try expectEqual(@as(usize, 0), fixture.count(.question));
    const line = fixture.systemLine(ChatPane.late_answers_queued) orelse return error.NoLine;
    try expect(std.mem.startsWith(u8, line, "Answered — Scope: Three short levels (Recommended) — Art style: Toon; \"warm, like a picture book\""));
    try expectEqual(@as(usize, 1), fixture.pane.late_answers.items.len);
    const late = fixture.pane.late_answers.items[0];
    try expectEqualStrings(ask_ops.answered_lead ++
        "\n1. [Scope] How long should the game be? -> Three short levels" ++
        "\n2. [Art style] Which look? -> Toon; in their own words: \"warm, like a picture book\"" ++
        "\n" ++ ask_ops.answered_rule, late.text);
    // The person's bubble: the answers in the first person, no rule line.
    try expectEqualStrings("My answers to your questions:" ++
        "\n1. [Scope] How long should the game be? -> Three short levels" ++
        "\n2. [Art style] Which look? -> Toon; in their own words: \"warm, like a picture book\"", late.shown);
    // A frame later it still waits: the agent is not running.
    fixture.pane.pumpAgent();
    try expectEqual(@as(usize, 1), fixture.pane.late_answers.items.len);
}
