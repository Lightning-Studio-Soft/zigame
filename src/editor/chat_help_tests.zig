//! **`/help <words>` in the chat** (`chat_commands.zig`): the answer is a note of
//! the pane's own, with no turn of the agent, and says of a command nobody knows
//! how to look it up.
const std = @import("std");
const ds = @import("dvui_ds");
const agent_mod = @import("../agent/agent.zig");
const chat_commands = @import("chat_commands.zig");
const chat_pane = @import("chat_pane.zig");
const chat_scroll_tests = @import("chat_scroll_tests.zig");
const conversation = @import("conversation.zig");
const features = @import("../project/features.zig");
const harness_mod = @import("pane_test_harness.zig");
const mentions = @import("mentions.zig");
const ops = @import("../ops/ops.zig");
const session_mod = @import("agent_session.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectStringStartsWith = std.testing.expectStringStartsWith;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: chat_pane.ChatPane,

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try self.tmp.dir.realPath(io, &buffer)], "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        project.deinit();
        self.session = try ops.Session.open(allocator, io, root);
        errdefer self.session.deinit();
        // No agent is installed, so nothing here could have asked one.
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        self.agent = try session_mod.AgentSession.createWithAll(allocator, &self.session.project, .{ .provider = .claude }, discoveries);
        self.pane = .initLive(allocator, self.session, self.agent);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// What `line`, typed in the chat, answers.
    fn note(self: *Fixture, line: []const u8) !conversation.System {
        self.pane.runLine(line);
        const entries = self.pane.convo.entries.items;
        if (entries.len == 0 or entries[entries.len - 1] != .system) return error.NoNote;
        return entries[entries.len - 1].system;
    }
};

test "/help and a few words say where a thing is and what it needs, without the agent; alone it lists the commands" {
    const fixture = try Fixture.create();
    defer fixture.destroy();

    const tripo = features.find("tripo").?;
    const looked_up = try fixture.note("/help photo to 3d");
    errdefer std.debug.print("{s}\n", .{looked_up.text});
    try expectStringStartsWith(looked_up.text, "### ");
    try expectStringStartsWith(looked_up.text[4..], tripo.name);
    try expect(std.mem.indexOf(u8, looked_up.text, tripo.how) != null);
    try expect(std.mem.indexOf(u8, looked_up.text, tripo.needs[0].says()) != null);
    // An answer reads like a reply; the list of commands is a note.
    try expectEqual(true, looked_up.answer);
    try std.testing.expectEqualStrings("/help photo to 3d", looked_up.question);

    const list = try fixture.note("/help");
    try expectEqual(false, list.answer);
    // The chat opens at the beginning of a list this long: how to go on is there,
    // over the chat's own commands, and the names of the tools are under them.
    try std.testing.expectStringEndsWith(list.text[0..std.mem.indexOfScalar(u8, list.text, '\n').?], "/help and a word: /help trailer.");
    const tools = std.mem.indexOf(u8, list.text, "/set_input_map") orelse return error.NoTools;
    for (mentions.commands) |command| try expect(std.mem.indexOf(u8, list.text[0..tools], command.usage) != null);

    // The console has no Markdown.
    try std.testing.expectEqualStrings("the answer is in the chat", chat_commands.runConsoleCommand(&fixture.pane, "/help photo to 3d"));
}

test "a / command nobody knows says how to look the word up" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const unknown = try fixture.note("/trailer");
    try std.testing.expectEqualStrings("Unknown command: /trailer. To look it up: /help trailer. All the commands: /help.", unknown.text);
    const looked_up = try fixture.note("/help trailer");
    try expectStringStartsWith(looked_up.text[4..], features.find("record").?.name);
}

/// The chat's box in a window of 1280x720, physical pixels, at each scale.
const boxes = [_]struct { scale: f32, width: u32, height: u32 }{
    .{ .scale = 1, .width = 384, .height = 720 },
    .{ .scale = 1.75, .width = 560, .height = 720 },
};

/// `line` typed in the chat and sent, then the chat drawn until it rests.
fn send(harness: *harness_mod.Harness, fixture: *chat_scroll_tests.Fixture, line: []const u8) !void {
    const pane = &fixture.pane;
    @memset(&pane.composer_buffer, 0);
    @memcpy(pane.composer_buffer[0..line.len], line);
    pane.submit();
    try chat_scroll_tests.frames(harness, fixture, 40);
}

/// How far from the end the chat rests, logical px.
fn fromEnd(pane: *const chat_pane.ChatPane) f32 {
    return pane.motion.scroll.max - pane.motion.scroll.offset;
}

/// Whether the newest entry, taller than the view, starts at the top of it.
fn readFromItsStart(pane: *const chat_pane.ChatPane, scale: f32) !bool {
    const view = pane.motion.scroll;
    const heights = pane.transcript_heights.slice();
    const tops = pane.transcript_heights.tops.items;
    try expect(heights[heights.len - 1] > view.viewport);
    const start = tops[tops.len - 1] - view.offset;
    if (start >= 0 and start <= ds.tokens.current.space_md) return true;
    std.debug.print("@{d}: the answer is {d:.0} px tall in a view of {d:.0} px, and starts at {d:.0}\n", .{ scale, heights[heights.len - 1], view.viewport, start });
    return false;
}

test "an answer longer than the view opens at its question and stays there; a shorter one, and what an agent writes, at its end" {
    var wrong: usize = 0;
    for (boxes) |box| for ([_]bool{ true, false }) |motion| {
        var harness = try harness_mod.openShared(allocator, box.width, box.height);
        defer harness.deinit();
        harness.scale = box.scale;
        harness.motion = motion;
        const fixture = try chat_scroll_tests.Fixture.init();
        defer fixture.deinit();
        const pane = &fixture.pane;
        try fixture.fillTurn(10);
        pane.busy = false;
        try chat_scroll_tests.frames(&harness, fixture, 10);

        const sent = fixture.passes;
        try send(&harness, fixture, "/help what can this do");
        if (!try readFromItsStart(pane, box.scale)) {
            wrong += 1;
            continue;
        }
        const long = pane.convo.entries.items[pane.convo.count() - 1].system.text;
        // It never went past its start on the way there.
        const rest = pane.motion.scroll.offset;
        for (fixture.since(sent)) |pass| try expect(pass.offset <= rest + 0.01);
        // What the person asked is the first thing in view.
        const asked = try chat_scroll_tests.rectOf(&harness, fixture, "/help what can this do");
        const area = (harness.window().tags.get(chat_pane.messages_tag) orelse return error.TagNotFound).rect;
        try expect(asked.y >= area.y and asked.y < area.y + 40 * box.scale);

        // What arrives while it is read moves nothing.
        try pane.foldEventForTest(.{ .assistant_text = "The gems are in place." });
        try chat_scroll_tests.frames(&harness, fixture, 30);
        try expectEqual(rest, pane.motion.scroll.offset);

        // A short answer is followed to its end, and so is what comes after it:
        // the same words from the agent are read from their end, as ever.
        try send(&harness, fixture, "/help xylophone");
        const heights = pane.transcript_heights.slice();
        try expect(heights[heights.len - 1] < pane.motion.scroll.viewport);
        try expect(fromEnd(pane) < 1);
        try pane.foldEventForTest(.{ .assistant_text = long });
        try chat_scroll_tests.frames(&harness, fixture, 200);
        try expect(fromEnd(pane) < 1);
        try expect(pane.stick_to_bottom);
    };
    try expectEqual(0, wrong);
}
