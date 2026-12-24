//! **Somebody who has no agent yet**, or has not said yet whether the folder is to
//! be trusted, in the real window over the real chat: the tour says what comes
//! first, its bubble keeps off the cards that wait for an answer, and a message
//! that nobody got is still in the chat box.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes what they see.
const std = @import("std");
const dvui = @import("dvui");
const agent_card = @import("agent_card.zig");
const agent_mod = @import("../agent/agent.zig");
const blocking_io = @import("../util/blocking_io.zig");
const agent_session = @import("agent_session.zig");
const chat_composer = @import("chat_composer.zig");
const chat_followups = @import("chat_followups.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const chat_pane = @import("chat_pane.zig");
const driver_chat = @import("driver_chat.zig");
const engine_release = @import("../package/engine_release.zig");
const help_menu = @import("help_menu.zig");
const tour = @import("tour.zig");
const trust_card = @import("trust_card.zig");
const ui_dump = @import("ui_dump.zig");
const update_notice = @import("update_notice.zig");
const tour_pane_tests = @import("tour_pane_tests.zig");
const AgentSession = agent_session.AgentSession;
const ChatPane = chat_pane.ChatPane;
const Editor = tour_pane_tests.Editor;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const claude_index = @backingInt(agent_mod.Provider.claude);
const settle_frames = ui_dump.Run.settle_frames;

/// What stands between this person and a talk with an agent.
const Lacks = enum {
    /// There is none on the computer.
    agent,
    /// There is one, and nobody signed in to it.
    sign_in,
    /// There is one, and it has stopped.
    restart,
    /// There is one, and the folder is not trusted yet.
    trust,
};

/// The window over the real chat, where no agent runs, and none can be started: it
/// has no address to talk to.
const Newcomer = struct {
    editor: *Editor,
    agent: *AgentSession,

    fn open(window: tour_pane_tests.Window, lacks: Lacks) !Newcomer {
        const editor = try Editor.create("sandbox3d", window.width, window.height, window.scale);
        errdefer editor.destroy();
        var found: [agent_session.provider_count]agent_mod.Discovery = undefined;
        for (std.enums.values(agent_mod.Provider), &found) |provider, *one| one.* = .{
            .provider = provider,
            .executable = null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        if (lacks != .agent) found[claude_index].executable = try allocator.dupe(u8, "C:/fake/zigame-tour.exe");
        const agent = try AgentSession.createWithAll(allocator, &editor.session.project, .{ .provider = .claude }, found);
        errdefer agent.destroy();
        const chat = &editor.scene.chat;
        chat.deinit();
        chat.* = ChatPane.initLive(allocator, editor.session, agent);
        switch (lacks) {
            .agent => {},
            .sign_in => chat.setup_open = true,
            .restart => agent.status = .exited,
            .trust => {
                agent.trust = .pending;
                chat.trust_prompt = (try trust_card.Prompt.forProject(allocator, blocking_io.io(), editor.session.project.root, null)) orelse return error.NoCard;
            },
        }
        // The card knows what is on this computer from the first frame.
        chat.pumpAgent();
        return .{ .editor = editor, .agent = agent };
    }

    fn close(self: Newcomer) void {
        const chat = &self.editor.scene.chat;
        chat.deinit();
        self.agent.destroy();
        chat.* = ChatPane.initDemo(allocator, self.editor.session) catch @panic("no chat to close the window with");
        self.editor.destroy();
    }

    /// How often the chat says `words` in a line of its own.
    fn told(self: Newcomer, words: []const u8) usize {
        var count: usize = 0;
        for (self.editor.scene.chat.convo.entries.items) |entry| switch (entry) {
            .system => |line| count += @intFromBool(std.mem.eql(u8, line.text, words)),
            else => {},
        };
        return count;
    }
};

// ─── No agent on the computer ───────────────────────────────────────────────

test "with no agent the first step says that one comes first, and what is typed there is not lost" {
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const newcomer = try Newcomer.open(window, .agent);
        defer newcomer.close();
        const editor = newcomer.editor;
        editor.walk().start();
        try editor.frames(settle_frames);
        try editor.settleStep();
        try expectEqualStrings("describe", editor.walk().step().?.feature);
        try expect(try editor.bubbleSays("First it needs an agent: the card in the chat gets you one"));
        try editor.typeText("make the ball bounce");
        try editor.key(.enter);
        try editor.frames(8);
        try editor.picture("no-agent-after-enter");
        // Nobody got it: it is still theirs, and the chat says why.
        try expectEqualStrings("make the ball bounce", editor.typedIn());
        try expectEqual(1, newcomer.told(chat_composer.no_agent_yet));
        // Pressed again it says nothing new.
        try editor.key(.enter);
        try expectEqualStrings("make the ball bounce", editor.typedIn());
        try expectEqual(1, newcomer.told(chat_composer.no_agent_yet));
        try expectEqual(1, editor.walk().position());
    }
}

test "the steps about the agent say what comes first: installing one, signing in to it, or starting it again" {
    const cases = [_]struct { lacks: Lacks, step: []const u8, says: []const u8 }{
        .{ .lacks = .agent, .step = "describe", .says = "the card in the chat gets you one" },
        .{ .lacks = .agent, .step = "agent", .says = "Install one on the card in the chat" },
        .{ .lacks = .sign_in, .step = "describe", .says = "First sign in to your agent" },
        .{ .lacks = .restart, .step = "describe", .says = "press Restart agent" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}, the step about \"{s}\"\n", .{ @tagName(case.lacks), case.step });
        const newcomer = try Newcomer.open(tour_pane_tests.windows[0], case.lacks);
        defer newcomer.close();
        const editor = newcomer.editor;
        try editor.frames(settle_frames);
        editor.walk().start();
        while (!std.mem.eql(u8, editor.walk().step().?.feature, case.step)) editor.walk().next();
        try editor.settleStep();
        try expect(try editor.bubbleSays(case.says));
        // Somebody who has one reads the usual words.
        try expect(!try editor.bubbleSays("press Enter"));
        // "Here" is somewhere, also while a row stands in the place of the chat box.
        try expect(editor.walk().last_target != null);
        const has_box = editor.physical(chat_pane.composer_tag) != null;
        try expectEqual(case.lacks != .restart, has_box);
        try expectEqual(!has_box, editor.physical(chat_pane.agent_row_tag) != null);
    }
}

test "editor_send says that nothing was sent when there is no agent, and leaves the person's draft" {
    const newcomer = try Newcomer.open(tour_pane_tests.windows[0], .agent);
    defer newcomer.close();
    const editor = newcomer.editor;
    try editor.frames(settle_frames);
    editor.scene.chat.fillComposer("half a sentence");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expectEqual(.refused, try driver_chat.send(&out.writer, &editor.scene.chat, "make a door"));
    try expect(std.mem.indexOf(u8, out.written(), "Not sent") != null);
    try expectEqualStrings("half a sentence", editor.typedIn());
    try expect(!editor.scene.chat.hasUserMessage());
}

// ─── When it comes ──────────────────────────────────────────────────────────

/// A turn of the agent's that ended, well or not.
fn turnEnded(ok: bool) agent_mod.Event {
    return .{ .result = .{ .ok = ok, .text = if (ok) "Done" else "The model is overloaded", .num_turns = 1, .cost_usd = 0, .duration_ms = 9_000, .session_id = "first-launch" } };
}

test "at a first launch the tour waits for the agent's first answer, and begins with the person's own scene" {
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const newcomer = try Newcomer.open(window, .sign_in);
        defer newcomer.close();
        const editor = newcomer.editor;
        const chat = &editor.scene.chat;
        const walk = editor.walk();
        chat.setup_open = false;
        newcomer.agent.status = .ready;
        walk.wait();
        try editor.frames(settle_frames);
        try expect(!walk.isOpen());
        // A turn that failed is no answer.
        try chat.foldEventForTest(turnEnded(false));
        try editor.frames(4);
        try expect(!walk.isOpen());
        // They are writing their next sentence already: it is not interrupted.
        try editor.click(chat_pane.composer_tag);
        try editor.typeText("and a blue one");
        try chat.foldEventForTest(turnEnded(true));
        try editor.frames(4);
        try expect(!walk.isOpen());
        @memset(&chat.composer_buffer, 0);
        try editor.settleStep();
        try expectEqualStrings("place", walk.step().?.feature);
        var buffer: [96]u8 = undefined;
        try expectEqualStrings("1 of 5 · Esc to close", walk.caption(&buffer));
        try editor.picture("after-the-first-answer");
        // What they say of the thing goes into the chat box, not into the bubble.
        try editor.typeText("make it bigger");
        try expectEqualStrings("make it bigger", editor.typedIn());
        walk.dismiss();
        try editor.frames(4);
        try expect(editor.scene.tour_done and !walk.isOpen() and !walk.due);
    }
}

test "somebody who says Later to the agent's card gets the tour then, and not before" {
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const newcomer = try Newcomer.open(window, .agent);
        defer newcomer.close();
        const editor = newcomer.editor;
        const walk = editor.walk();
        walk.wait();
        try editor.frames(settle_frames + 30);
        try expectEqual(.choose, editor.scene.chat.agent_card.stage(newcomer.agent));
        try expect(!walk.isOpen());
        try editor.scene.chat.agent_card.apply(&editor.scene.chat, newcomer.agent, .later);
        try editor.settleStep();
        try expectEqualStrings("place", walk.step().?.feature);
        try expect(try editor.bubbleSays("start zigame again and press Examples"));
        try editor.picture("after-later");
    }
}

test "asked for by hand, the whole tour comes at once, and the waiting one never after it" {
    const newcomer = try Newcomer.open(tour_pane_tests.windows[0], .agent);
    defer newcomer.close();
    const editor = newcomer.editor;
    const walk = editor.walk();
    walk.wait();
    try editor.frames(settle_frames);
    try editor.click(help_menu.button_tag);
    try editor.click(help_menu.Item.tour.tag());
    try editor.settleStep();
    try expectEqualStrings("describe", walk.step().?.feature);
    walk.dismiss();
    try editor.scene.chat.agent_card.apply(&editor.scene.chat, newcomer.agent, .later);
    try editor.frames(30);
    try expect(!walk.isOpen());
}

// ─── What waits for an answer ───────────────────────────────────────────────

test "at a first launch no step's bubble is over the cards that wait, in any window" {
    var wrong: usize = 0;
    var met: usize = 0;
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const newcomer = try Newcomer.open(window, .agent);
        defer newcomer.close();
        const editor = newcomer.editor;
        editor.one_pass = true;
        // Not asked about new versions either: one card at a time.
        var never_asked: engine_release.State = .{};
        editor.scene.chat.update_check = &never_asked;
        defer editor.scene.chat.update_check = null;
        try editor.frames(settle_frames);
        editor.walk().start();
        try editor.settleStep();
        try expect(!editor.scene.chat.update_question);
        try expect(editor.physical(update_notice.question_yes_tag) == null);
        const bubble = editor.walk().last_bubble.?;
        try expectEqual(.choose, editor.scene.chat.agent_card.stage(newcomer.agent));
        for (agent_card.account_tags ++ [_][]const u8{ agent_card.other_tag, agent_card.later_tag }) |name| {
            // Scrolled away in a small window.
            const button = editor.logical(editor.physical(name) orelse continue);
            met += 1;
            errdefer std.debug.print("{s} at {any} is under the bubble {any}\n", .{ name, button, bubble });
            try expect(!bubble.overlaps(button));
        }
        if (try tour_pane_tests.isWrong(editor, "first-launch-")) wrong += 1;
    }
    try expectEqual(0, wrong);
    try expect(met >= agent_card.account_tags.len);
}

test "while the card about trusting the folder waits the tour has no bubble and takes no key, and then it begins" {
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const newcomer = try Newcomer.open(window, .trust);
        defer newcomer.close();
        const editor = newcomer.editor;
        const chat = &editor.scene.chat;
        const walk = editor.walk();
        walk.start();
        try editor.frames(settle_frames + 30);
        try editor.picture("untrusted-first-step");
        for ([_]dvui.enums.Key{ .right, .enter, .escape }) |code| {
            try editor.key(code);
            try expect(walk.isOpen() and !walk.isShown());
            try expectEqual(1, walk.position());
            try expect(walk.last_bubble == null and editor.physical(tour.bubble_tag) == null);
        }
        // It was not asked for by hand, so nothing is said about it.
        try expectEqual(0, newcomer.told(tour.after_trust));

        newcomer.agent.status = .ready;
        try chat_followups.answerTrust(chat, .open_untrusted);
        try editor.settleStep();
        try expect(walk.isShown());
        try expectEqual(1, walk.position());
        try expect(walk.last_target != null);
        try editor.key(.right);
        try expectEqual(2, walk.position());
    }
}

test "asked for by hand before the folder is trusted, the tour says what comes first, once" {
    const newcomer = try Newcomer.open(tour_pane_tests.windows[0], .trust);
    defer newcomer.close();
    const editor = newcomer.editor;
    try editor.frames(settle_frames);
    for (0..2) |_| {
        try editor.click(help_menu.button_tag);
        try editor.click(help_menu.Item.tour.tag());
        try editor.frames(4);
        try expect(editor.walk().isOpen() and !editor.walk().isShown());
    }
    try expectEqual(1, newcomer.told(tour.after_trust));
}

test "the menu of agents opens from the step about it, with an agent and with none" {
    for ([_]Lacks{ .sign_in, .agent }) |lacks| {
        errdefer std.debug.print("{s}\n", .{@tagName(lacks)});
        const newcomer = try Newcomer.open(tour_pane_tests.windows[0], lacks);
        defer newcomer.close();
        const editor = newcomer.editor;
        if (lacks != .agent) newcomer.agent.status = .ready;
        try editor.frames(settle_frames);
        editor.walk().start();
        while (!std.mem.eql(u8, editor.walk().step().?.feature, "agent")) editor.walk().next();
        try editor.settleStep();
        try editor.click(chat_model_picker.caption_tag);
        try editor.frames(12);
        try editor.picture(if (lacks == .agent) "picker-with-no-agent" else "picker-over-its-step");
        try expect(editor.walk().isOpen());
        try expect(editor.physical(chat_model_picker.tag) != null);
    }
}
