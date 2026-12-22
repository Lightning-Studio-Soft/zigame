//! **A `/` command typed in the real chat pane runs the op and starts no
//! turn** — real keys, the real pane, a live agent session that is never sent
//! anything.
//!
//! The agent here is configured but has no child process: a message that
//! reached `sendTurn` would append a `user` entry (or "the agent is not
//! running"), so their absence is the proof that nothing was spent.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");

const ChatPane = chat_pane.ChatPane;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: context_mod.Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops_mod.Project.createWithOptions(allocator, path[0..length], "empty", "Slash", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-slash-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        agent.status = .ready;
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }

    fn entries(self: *Fixture) []const conversation.Entry {
        return self.pane.convo.entries.items;
    }

    /// How many entries of one kind the conversation holds.
    fn count(self: *Fixture, kind: std.meta.Tag(conversation.Entry)) usize {
        var total: usize = 0;
        for (self.entries()) |entry| {
            if (entry == kind) total += 1;
        }
        return total;
    }

    /// The newest system note that contains `needle`, or null.
    fn note(self: *Fixture, needle: []const u8) ?[]const u8 {
        var index = self.entries().len;
        while (index > 0) {
            index -= 1;
            switch (self.entries()[index]) {
                .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) return system.text,
                else => {},
            }
        }
        return null;
    }

    /// No turn was started: nothing the person typed reached the agent.
    fn expectNoTurn(self: *Fixture) !void {
        try expectEqual(@as(usize, 0), self.count(.user));
        try expect(!self.pane.busy);
        try expect(self.note("the agent is not running") == null);
        try expect(self.agent.host.claude.child == null);
    }
};

/// Settle the pane, then click the composer so it has the keyboard.
fn focusComposer(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    try harness.settle(fixture, 4);
    try harness.open();
    try harness.moveToTag(chat_pane.composer_tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

/// Type `text` a few letters a frame, then press Enter in a frame of its own.
fn typeAndEnter(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    var start: usize = 0;
    while (start < text.len) {
        const end = @min(start + 3, text.len);
        try harness.open();
        try harness.typeText(text[start..end]);
        fixture.draw();
        try harness.close();
        start = end;
    }
    try harness.settle(fixture, 1);
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

/// Click the button that shows `label`, found in a dump of this frame.
fn clickLabel(harness: *harness_mod.Harness, fixture: *Fixture, label: []const u8) !void {
    var dump = try ui_dump.captureUi(allocator, harness, fixture, .{ .pane = .shell, .scale = 1 });
    defer dump.deinit();
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, label)) continue;
        const middle_x = widget.border.x + widget.border.w / 2;
        const middle_y = widget.border.y + widget.border.h / 2;
        return harness.clickAt(fixture, middle_x, middle_y);
    }
    std.debug.print("no widget shows \"{s}\"\n", .{label});
    return error.LabelNotFound;
}

/// Save the scene and commit it, so a later edit has something to differ from.
fn commitScene(fixture: *Fixture, summary: []const u8) !void {
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = summary, .kind = .direct_edit });
    Session.freeCheckpointResult(allocator, made);
}

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "/spawn Cube then Enter: the entity exists, an edit: checkpoint row appears, no agent turn" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(fixture.session.findEntityByName("Cube") == null);

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/spawn Cube");

    try expect(fixture.session.findEntityByName("Cube") != null);
    try expectEqualStrings("", std.mem.sliceTo(&fixture.pane.composer_buffer, 0));
    try expect(fixture.note("/spawn Cube → ") != null);
    try expectEqual(@as(usize, 1), fixture.count(.checkpoint));
    const checkpoint = fixture.entries()[fixture.entries().len - 1].checkpoint;
    try expect(std.mem.indexOf(u8, checkpoint.label, "/spawn Cube") != null);
    try expect(checkpoint.files_changed > 0);
    try fixture.expectNoTurn();

    // The checkpoint is the person's (`edit:`), so Undo can take it back.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const log = try fixture.session.ops().history(arena_state.allocator(), .{ .limit = 1, .main_line = false });
    defer log.deinit();
    try expectEqualStrings("/spawn Cube", log.checkpoints[0].caption);
    try expect(log.checkpoints[0].kind == .direct_edit);
}

test "/destroy asks first on the approval card: nothing is gone until Allow" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const doomed = try fixture.session.ops().spawn(.{ .name = "Doomed" });
    try commitScene(&fixture, "add Doomed");

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/destroy Doomed");
    try expectEqual(@as(usize, 1), fixture.count(.approval));
    try expect(fixture.session.world.isAlive(doomed));

    try clickLabel(&harness, &fixture, "Allow once");
    try expect(!fixture.session.world.isAlive(doomed));
    try expectEqual(@as(usize, 0), fixture.count(.approval));
    try expectEqual(@as(usize, 1), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "/destroy denied on the card changes nothing and says so" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const kept = try fixture.session.ops().spawn(.{ .name = "Kept" });
    try commitScene(&fixture, "add Kept");

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/destroy Kept");
    try clickLabel(&harness, &fixture, "Deny");
    try expect(fixture.session.world.isAlive(kept));
    try expect(fixture.note("nothing was changed") != null);
    try expectEqual(@as(usize, 0), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "a wrong word answers with the reason and the usage, and changes nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/set_bus_volume music loud");
    try expect(fixture.note("<volume> wants a number, not \"loud\"") != null);
    try expect(fixture.note("usage: /set_bus_volume <bus> <volume>") != null);
    try expectEqual(@as(usize, 0), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "/theme alone is still the sheet; /theme pixel restyles the game and is one checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/theme");
    const request = fixture.pane.takeSheetRequest() orelse return error.TestExpectedEqual;
    try expect(request.which == .theme);

    try expect(fixture.session.theme.radius != 0);
    try typeAndEnter(&harness, &fixture, "/theme pixel");
    try expect(fixture.pane.takeSheetRequest() == null);
    // The pixel preset: square corners and the mono face.
    try expectEqualStrings("mono", fixture.session.theme.getFont());
    try expectEqual(@as(f32, 0), fixture.session.theme.radius);
    try expectEqual(@as(usize, 1), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "while the scene plays a command changes the world and makes no checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/spawn Visitor");
    try expect(fixture.session.findEntityByName("Visitor") != null);
    try expectEqual(@as(usize, 0), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "/rollback puts the history's confirmation card up and rolls nothing back" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const log = try fixture.session.ops().history(arena_state.allocator(), .{ .limit = 1, .main_line = false });
    defer log.deinit();
    const first = log.checkpoints[0].id;
    var buffer: [96]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "/rollback {s}", .{first[0..@min(first.len, 12)]});

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, line);
    try expectEqual(@as(usize, 1), fixture.count(.history_confirm));
    try fixture.expectNoTurn();
}

test "the log drawer's console runs a / command the same way" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try harness.settle(&fixture, 2);

    const runner = fixture.pane.consoleCommands();
    const answer = runner.run(runner.ctx, "/spawn Lamp");
    try expect(std.mem.startsWith(u8, answer, "/spawn Lamp → "));
    try expect(fixture.session.findEntityByName("Lamp") != null);
    // `/help` ends with every ops door by name.
    const help = runner.run(runner.ctx, "/help");
    try expect(std.mem.indexOf(u8, help, "/set_input_map") != null);
    // A name that is neither a built-in nor an ops door still lists them.
    try expect(std.mem.startsWith(u8, runner.run(runner.ctx, "/bogus"), "Unknown command: /bogus"));
    try fixture.expectNoTurn();
}

test "/agent_model answers with the model's name; the file it saves keeps the exact one" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/agent_model claude-opus-5-6 high");
    // The tool is never automatic: its card first, as the agent's call has.
    try clickLabel(&harness, &fixture, "Allow once");
    try expect(fixture.note("Claude Code starts with Opus 5.6, reasoning high.") != null);
    const saved = try fixture.session.project.readFile(allocator, ".zigame/agent-claude.json", 1 << 16);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "claude-opus-5-6") != null);

    // The click on the card took the keyboard from the composer.
    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/agent_model default default");
    try clickLabel(&harness, &fixture, "Allow once");
    try expect(fixture.note("Claude Code starts with its own default model, reasoning as the CLI sets it.") != null);
    try fixture.expectNoTurn();
}
