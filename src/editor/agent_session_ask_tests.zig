//! **The person is asked, whatever the turn and whichever CLI**:
//! the approve bridge puts a question — Claude Code's
//! own `AskUserQuestion`, or the engine's `ask_person` that both CLIs ask
//! through — on the question card in a read-only turn and in a plan turn as
//! much as in any other (asking changes nothing; "Plan first" is exactly when
//! the agent should ask), a Codex session's question reaches the card and its
//! answer reaches the call, and no question is ever answered from the
//! "Always allow" store.
const std = @import("std");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const permissions = @import("../project/permissions.zig");
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const card_input =
    \\{"questions":[{"question":"How long should the game be?","header":"Scope","options":[{"label":"Three short levels (Recommended)","description":"About five minutes"},{"label":"One level","description":"Two minutes"}],"multiSelect":false}]}
;
const answers =
    \\{"questions":[],"answers":{"How long should the game be?":"One level"}}
;

/// The bridge's call on its own thread, the way the MCP server's connection
/// task makes it while the CLI waits.
const BridgeCall = struct {
    session: *AgentSession,
    reply: ?[]u8 = null,
    /// Set once `reply` is written (read on the test's thread).
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BridgeCall) void {
        const handler = self.session.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = ask_ops.card_tool_name, .input_json = card_input }) catch null;
        self.done.store(true, .release);
    }
};

fn sandboxProject(tmp: *std.testing.TmpDir, buffer: *[std.Io.Dir.max_path_bytes]u8, name: []const u8) !Project {
    const length = try tmp.dir.realPath(std.testing.io, buffer);
    return Project.createWithOptions(allocator, buffer[0..length], "empty", name, .{ .git = false });
}

fn discovery(provider: agent.Provider) agent.Discovery {
    return .{ .provider = provider, .executable = null, .version = null, .install_hint = agent.discover.installHint(provider) };
}

/// Ask on the session's bridge, wait for the question event, answer it as the
/// card's Submit does, and return what the call got back (the caller frees).
fn askAndAnswer(session: *AgentSession) ![]u8 {
    var call: BridgeCall = .{ .session = session };
    const thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&call});
    var joined = false;
    defer if (!joined) {
        // A failed test: end the wait the way a stopped session does.
        switch (session.host) {
            inline else => |host| host.pending.cancelAll(),
        }
        thread.join();
        if (call.reply) |reply| allocator.free(reply);
    };
    var question_id: ?[]u8 = null;
    defer if (question_id) |id| allocator.free(id);
    // No deadline: the card comes, or the call returns without one.
    var patience: Patience = .start(std.testing.io, "the bridge's question card");
    while (question_id == null) {
        const events = try session.poll(allocator);
        defer session.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .question => |question| {
                try expectEqualStrings(card_input[13 .. card_input.len - 1], question.questions_json);
                question_id = try allocator.dupe(u8, question.id);
            },
            .permission_request => return error.ApprovalCardInsteadOfQuestion,
            else => {},
        };
        if (call.done.load(.acquire)) break;
        if (question_id == null) {
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
        }
    }
    const id = question_id orelse {
        thread.join();
        joined = true;
        const said = call.reply orelse return error.NoQuestionCard;
        defer allocator.free(said);
        std.debug.print("the bridge answered without a card: {s}\n", .{said});
        return error.NoQuestionCard;
    };
    try session.answerQuestion(id, answers);
    thread.join();
    joined = true;
    return call.reply orelse error.NoReply;
}

test "a read-only turn and a plan turn may still ask: the question reaches the card and the answer reaches the call" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var project = try sandboxProject(&tmp, &buffer, "Asking");
    defer project.deinit();
    const session = try AgentSession.createWith(allocator, &project, .{}, discovery(.claude));
    defer session.destroy();

    // Explain: nothing may change, but a question changes nothing.
    session.read_only_turn.store(true, .release);
    const explained = try askAndAnswer(session);
    defer allocator.free(explained);
    try expect(std.mem.startsWith(u8, explained, "{\"behavior\":\"allow\""));
    try expect(std.mem.indexOf(u8, explained, "\"One level\"") != null);

    // "Plan first": the plan is not approved yet — and this is exactly when
    // the agent should ask what the person wants.
    session.plan_turn.store(true, .release);
    const planned = try askAndAnswer(session);
    defer allocator.free(planned);
    try expect(std.mem.indexOf(u8, planned, "\"One level\"") != null);
    // The gate is still shut for every write.
    const gate = session.toolGate();
    try expect(gate.refuses(gate.ctx, "spawn"));
    try expect(!gate.refuses(gate.ctx, ask_ops.tool_name));
}

test "a Codex session asks on the same card, and its answer reaches the call" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var project = try sandboxProject(&tmp, &buffer, "AskingCodex");
    defer project.deinit();
    const session = try AgentSession.createWith(allocator, &project, .{}, discovery(.codex));
    defer session.destroy();
    try expectEqual(agent.Provider.codex, session.provider);
    try expect(session.capabilities().supports_questions);
    const reply = try askAndAnswer(session);
    defer allocator.free(reply);
    const outcome = blk: {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var problem: []const u8 = "";
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, card_input, .{});
        const questions = try ask_ops.parse(arena, value.object.get("questions"), &problem);
        const read = try ask_ops.readReply(arena, questions, reply);
        break :blk try allocator.dupe(u8, read.answered[0].chosen[0]);
    };
    defer allocator.free(outcome);
    try expectEqualStrings("One level", outcome);
}

test "a question is never answered from the Always allow store, whatever the file says" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var project = try sandboxProject(&tmp, &buffer, "AskingStore");
    defer project.deinit();
    const session = try AgentSession.createWith(allocator, &project, .{}, discovery(.claude));
    defer session.destroy();
    // A store that claims both question tools are always allowed here (a
    // hand-edited or planted file): neither is honoured, and neither can be
    // written by a card.
    const store_path = try std.fs.path.join(allocator, &.{ project.root, ".zigame", "test-permissions.json" });
    defer allocator.free(store_path);
    var root_text: std.Io.Writer.Allocating = .init(allocator);
    defer root_text.deinit();
    try std.json.Stringify.value(.{ .version = permissions.format_version, .projects = .{.{ .path = project.root, .tools = .{ .{ .tool = "ask_person" }, .{ .tool = "AskUserQuestion" } } }} }, .{}, &root_text.writer);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = store_path, .data = root_text.written() });
    try session.setPermissionsFile(store_path);
    try expect(!session.alwaysAllows(permissions.Key.of("mcp__zigame__ask_person")));
    try expect(!session.alwaysAllows(permissions.Key.of("AskUserQuestion")));
    // The question still goes to the card and waits for the person.
    const reply = try askAndAnswer(session);
    defer allocator.free(reply);
    try expect(std.mem.indexOf(u8, reply, "\"One level\"") != null);
    var store = permissions.Store.init(allocator);
    defer store.deinit();
    try std.testing.expectError(error.NotRememberable, store.allow(project.root, permissions.Key.of("mcp__zigame__" ++ ask_ops.tool_name), 0));
}

test "a card the bridge stopped waiting on is never left silent: the agent reads that the answers come as the person's next message, and the chat learns which card it was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var project = try sandboxProject(&tmp, &buffer, "AskingLate");
    defer project.deinit();
    const session = try AgentSession.createWith(allocator, &project, .{}, discovery(.claude));
    defer session.destroy();
    // The test seam: ten minutes become a few milliseconds.
    session.answer_wait = .fromMilliseconds(20);

    var call: BridgeCall = .{ .session = session };
    const thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&call});
    thread.join();
    const reply = call.reply orelse return error.NoReply;
    defer allocator.free(reply);
    // The CLI is told the card stays open and to end its turn and wait.
    try expect(std.mem.indexOf(u8, reply, "\"behavior\":\"deny\"") != null);
    try expect(std.mem.indexOf(u8, reply, ask_ops.left_open_message) != null);

    // The card the wait was for is handed to the chat once, by its id.
    const events = try session.poll(allocator);
    defer session.freeEvents(allocator, events);
    try expectEqual(@as(usize, 1), events.len);
    const question_id = events[0].question.id;
    const expired = try session.takeExpired(allocator);
    defer agent_session.freeExpired(allocator, expired);
    try expectEqual(@as(usize, 1), expired.len);
    try expectEqualStrings(question_id, expired[0]);
    const again = try session.takeExpired(allocator);
    defer agent_session.freeExpired(allocator, again);
    try expectEqual(@as(usize, 0), again.len);
    // The request is gone: a Submit now cannot be swallowed by it.
    try std.testing.expectError(error.UnknownRequest, session.answerQuestion(question_id, answers));
}
