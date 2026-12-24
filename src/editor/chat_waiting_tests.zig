//! The one place that knows whether the chat waits for the person: each card over
//! the conversation, each line above it, and each kind of message in it.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const engine_release = @import("../package/engine_release.zig");
const ops = @import("../ops/ops.zig");
const agent_session = @import("agent_session.zig");
const chat_pane = @import("chat_pane.zig");
const chat_waiting = @import("chat_waiting.zig");
const conversation = @import("conversation.zig");
const trust_card = @import("trust_card.zig");

const Standing = chat_waiting.Standing;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A chat whose agent is there and never started: nothing waits.
const Chat = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *agent_session.AgentSession,
    pane: chat_pane.ChatPane,
    prompt: trust_card.Prompt = undefined,

    fn open() !Chat {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Waiting", .{ .git = false });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        var found: [agent_session.provider_count]agent_mod.Discovery = undefined;
        for (std.enums.values(agent_mod.Provider), &found) |provider, *one| one.* = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, "C:/fake/agent.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try agent_session.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, found);
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = .initLive(allocator, session, agent) };
    }

    fn close(self: *Chat) void {
        self.pane.trust_prompt = null;
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Put `card` up, or take it away.
    fn put(self: *Chat, card: Standing, up: bool) void {
        const pane = &self.pane;
        switch (card) {
            .trust => pane.trust_prompt = if (up) &self.prompt else null,
            .versions => pane.update_question = up,
            .news => pane.news_card = if (up) .up else .none,
            .setup => pane.setup_open = up,
            .git => pane.git_card.open = up,
            .blender => pane.blender_card.open = up,
            // It is there while a job of Tripo's runs, and asks nothing.
            .tripo => {},
        }
    }
};

test "chat_waiting: each card over the conversation, and none of them for itself" {
    var chat = try Chat.open();
    defer chat.close();
    try expect(!chat_waiting.waits(&chat.pane));
    for (std.enums.values(Standing)) |card| {
        errdefer std.debug.print("the card \"{s}\"\n", .{@tagName(card)});
        chat.put(card, true);
        try expectEqual(card != .tripo, chat_waiting.standing(&chat.pane));
        try expectEqual(card != .tripo, chat_waiting.waits(&chat.pane));
        // A card asks whether another is up before it comes.
        try expect(!chat_waiting.standingBesides(&chat.pane, card));
        chat.put(card, false);
        try expect(!chat_waiting.standing(&chat.pane));
    }
}

test "chat_waiting: a newer zigame, whose line stands over the conversation" {
    var chat = try Chat.open();
    defer chat.close();
    var known: engine_release.State = .{ .choice = .on, .newest = .of("99.0.0") };
    chat.pane.update_check = &known;
    try expect(chat_waiting.standing(&chat.pane));
    known.dismissed = known.newest;
    try expect(!chat_waiting.standing(&chat.pane));
}

test "chat_waiting: a message that asks, until it is answered" {
    var program: conversation.ConsoleProcess = undefined;
    const cases = [_]struct { conversation.Entry, conversation.Entry }{
        .{ .{ .approval = .{ .title = "Allow Bash?" } }, .{ .approval = .{ .title = "Allow Bash?", .choice = .allow_once } } },
        .{ .{ .question = .{ .questions = &.{} } }, .{ .question = .{ .questions = &.{}, .submitted = true } } },
        .{ .{ .plan = .{ .title = "A plan", .body = "" } }, .{ .plan = .{ .title = "A plan", .body = "", .choice = .approve } } },
        .{ .{ .play_changes = .{ .count = 1 } }, .{ .play_changes = .{ .count = 1, .answered = true } } },
        .{ .{ .console = .{ .process = &program } }, .{ .console = .{ .process = &program, .handled_exit = true } } },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("the message \"{s}\"\n", .{@tagName(case[0])});
        try expect(case[0].waits());
        try expect(!case[1].waits());
    }
    try expect(!(conversation.Entry{ .user = .{ .text = "make a door" } }).waits());
}

test "chat_waiting: what the person wrote past was left behind" {
    var chat = try Chat.open();
    defer chat.close();
    const convo = &chat.pane.convo;
    try convo.appendUser("make a door");
    try convo.append(.{ .question = .{ .questions = &.{} } });
    try convo.appendAssistant("Which colour?");
    try expect(chat_waiting.unanswered(&chat.pane));
    try expect(chat_waiting.waits(&chat.pane));
    // No card stands over the conversation.
    try expect(!chat_waiting.standing(&chat.pane));
    try convo.appendUser("never mind");
    try expect(!chat_waiting.waits(&chat.pane));
}
