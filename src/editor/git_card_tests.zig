//! **The card about Git, on a computer without it**, through the real chat pane: it comes
//! once, when an agent works, says what is lost and brings Git with one button, by each
//! system's way; the game's history begins at once; and it never comes back by itself.
//!
//! The computer is a scratch home with a stand-in agent and a stand-in loader
//! (`agent/setup_stand_ins.zig`): no network, and nothing of this machine but its own
//! git, which begins the history of a scratch project.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_card = @import("agent_card.zig");
const agent_mod = @import("../agent/agent.zig");
const chat_commands = @import("chat_commands.zig");
const chat_history_actions = @import("chat_history_actions.zig");
const chat_history_sheet = @import("chat_history_sheet.zig");
const chat_pane = @import("chat_pane.zig");
const child_run = @import("../util/child_run.zig");
const git_card = @import("git_card.zig");
const git_process = @import("../util/git_process.zig");
const history_background = @import("../ops/history_background.zig");
const mentions = @import("mentions.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops = @import("../ops/ops.zig");
const session_mod = @import("agent_session.zig");
const settings = @import("settings.zig");
const setup_git = @import("../agent/setup_git.zig");
const stand_ins = @import("../agent/setup_stand_ins.zig");
const ui_lint = @import("ui_lint.zig");
const Context = @import("context.zig").Context;
const Patience = @import("../harness/patience.zig").Patience;
const Shell = @import("shell.zig").Shell;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ChatPane = chat_pane.ChatPane;
const Harness = harness_mod.Harness;
const StandIn = stand_ins.StandIn;
const is_windows = builtin.os.tag == .windows;

/// The file that is Git to `git_process.locate` on the scratch computer's `PATH`.
const git_file = "git-here/" ++ stand_ins.git_name;

const Fixture = struct {
    computer: StandIn,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    store: settings.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
    recorder: chat_pane.LinkRecorder = .{},
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// A chat over a project without a history, on a computer without Git; with Claude
    /// Code on it, or with no agent at all.
    fn create(with_agent: bool) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .computer = try .init(), .session = undefined, .agent = undefined, .pane = undefined };
        errdefer self.computer.deinit();
        if (with_agent) try self.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        const root = try self.computer.join("game");
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Without Git", .{ .git = false });
        project.deinit();
        self.session = try ops.Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.agent = try session_mod.AgentSession.create(allocator, &self.session.project, .{});
        errdefer self.agent.destroy();
        try self.agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.pane = ChatPane.initLive(allocator, self.session, self.agent);
        self.pane.link_recorder = &self.recorder;
        self.pane.settings_store = &self.store;
        self.pane.agent_card.look_options = try self.computer.options();
        try self.computer.tmp.dir.createDirPath(io, "temp");
        try self.computer.tmp.dir.createDirPath(io, "git-here");
        const card = &self.pane.git_card;
        card.way = .install;
        card.where = .{ .path = try self.computer.join("git-here"), .program_files = try self.computer.join("none"), .local_app_data = try self.computer.join("local") };
        card.install_options = .{
            .homes = .{ .home = self.computer.path, .local_app_data = try self.computer.join("local") },
            .argv = try self.computer.installer("exit 1", "exit 1"),
            .needs_free_mb = 1,
            .free_bytes = 1 << 40,
            .temp_dir = try self.computer.join("temp"),
        };
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.computer.deinit();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    /// The loader brings it.
    fn loaderBrings(self: *Fixture) !void {
        self.pane.git_card.install_options.argv = try self.computer.installer("printf '#!/bin/sh\necho git version 2.50.1\n' > \"$home_folder/git-here/git\"; chmod +x \"$home_folder/git-here/git\"", "Set-Content \"$home_folder\\git-here\\git.cmd\" '@echo git version 2.50.1'");
    }

    /// Frames until the agent has been looked at and works, or is known to be missing.
    fn settled(self: *Fixture, harness: *Harness) !void {
        var patience: Patience = .start(io, "the look at the computer");
        while (self.agent.looking or (self.pane.agent_card.computer == null)) {
            try harness.settle(self, 1);
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try harness.settle(self, 6);
    }

    /// Whether another thread or program is at work that the card waits for.
    fn isUnderWay(self: *Fixture) bool {
        const card = &self.pane.git_card;
        const installs = if (card.install) |one| one.ended == null else false;
        return installs or card.apple or card.begins or self.agent.looking or self.pane.agent_card.looker != null;
    }

    fn waitFor(self: *Fixture, harness: *Harness, stage: git_card.Stage, open: bool) !void {
        var patience: Patience = .start(io, "the card about Git");
        var still: usize = 0;
        while (self.pane.git_card.open != open or (open and self.pane.git_card.stage() != stage)) {
            try harness.settle(self, 1);
            still = if (self.isUnderWay()) 0 else still + 1;
            if (still > 200) {
                std.debug.print("the card stands at {s}, open {}, and nothing is under way\n", .{ @tagName(self.pane.git_card.stage()), self.pane.git_card.open });
                return error.NeverThere;
            }
            if (patience.due()) std.debug.print("  still at {s}\n", .{@tagName(self.pane.git_card.stage())});
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try harness.settle(self, 6);
    }

    fn drawn(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const found = dvui.tagGet(tag) orelse return false;
        return found.visible;
    }

    /// Whether the card's top edge is in the visible part of the chat.
    fn readFromItsTitle(self: *Fixture, harness: *Harness) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const card = dvui.tagGet(git_card.card_tag) orelse return false;
        const list = dvui.tagGet(chat_pane.messages_tag) orelse return false;
        return card.visible and card.rect.y >= list.rect.y - 1;
    }

    fn press(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try harness.open();
        errdefer harness.close() catch {};
        try harness.moveToTag(tag);
        try harness.press();
        try harness.release();
        self.draw();
        try harness.close();
        try harness.settle(self, 4);
    }

    fn says(self: *Fixture, harness: *Harness, needle: []const u8) !bool {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.dump.frame.widgets) |widget| if (std.mem.find(u8, widget.text, needle) != null) return true;
        return false;
    }

    fn expectClean(self: *Fixture, harness: *Harness) !void {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var wrong = lint.findings.items.len;
        const at = @tagName(self.pane.git_card.stage());
        for (lint.findings.items) |finding| std.debug.print("git card at {s} @{d}: {s}:{d} {s}: {s}\n", .{ at, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        for (lint.dump.frame.widgets) |*widget| {
            if (!widget.visible) continue;
            const cut = ui_lint.wordsCut(lint.dump.frame.widgets, widget);
            if (cut == 0) continue;
            std.debug.print("git card at {s} @{d}: \"{s}\" is cut by {d:.2} px\n", .{ at, harness.scale, widget.text[0..@min(widget.text.len, 60)], cut });
            wrong += 1;
        }
        try expectEqual(0, wrong);
    }

    fn told(self: *Fixture, words: []const u8) usize {
        var count: usize = 0;
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |line| count += @intFromBool(std.mem.eql(u8, line.text, words)),
            else => {},
        };
        return count;
    }

    /// What the chat says to a command.
    fn answerTo(self: *Fixture, command: mentions.ParsedCommand) ![]const u8 {
        chat_commands.runCommand(&self.pane, command);
        const entries = self.pane.convo.entries.items;
        return if (entries.len > 0 and entries[entries.len - 1] == .system) entries[entries.len - 1].system.text else error.NoAnswer;
    }

    /// The person's own git, in the game's folder. The caller frees what it said.
    fn git(self: *Fixture, argv: []const []const u8) ![]const u8 {
        const ran = try git_process.run(allocator, io, self.session.project.root, argv);
        defer allocator.free(ran.stderr);
        errdefer allocator.free(ran.stdout);
        if (ran.term != .exited or ran.term.exited != 0) {
            std.debug.print("{s} {s}: {s}\n", .{ argv[0], argv[1], ran.stderr });
            return error.GitFailed;
        }
        return ran.stdout;
    }
};

fn openHarness(width: f32, scale: f32) !Harness {
    return openSized(width, 720, scale);
}

fn openSized(width: f32, height: f32, scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    harness.scale = scale;
    return harness;
}

test "git card: it comes once an agent works, says what is lost, and one button brings Git and begins the history" {
    for ([_]f32{ 1, 1.75 }, [_]f32{ 560, Shell.chat_min_width }) |scale, width| {
        var harness = try openHarness(width, scale);
        defer harness.deinit();
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        try fixture.settled(&harness);
        try fixture.waitFor(&harness, .offer, true);
        for ([_][]const u8{ setup_git.lost, "MB from github.com", git_card.then_words }) |words| try expect(try fixture.says(&harness, words));
        try fixture.expectClean(&harness);
        // Nothing has run before the click, and the agent answers meanwhile.
        try expect(fixture.pane.git_card.install == null and !fixture.pane.setupNeeded());
        try expect(!fixture.computer.exists("game/.git"));

        try fixture.loaderBrings();
        try fixture.press(&harness, git_card.primary_tag);
        try fixture.waitFor(&harness, .offer, false);
        try expect(fixture.computer.exists("game/.git"));
        try expectEqual(1, fixture.told(git_card.here_now));
        try expectEqual(0, fixture.pane.history_problem.len);
        try expectEqual(1, fixture.pane.history.rows.len);
        try expect(!try fixture.drawn(&harness, git_card.card_tag));
    }
}

test "git card: Later puts it away for good, and the strip over the chat brings it back" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try expect(fixture.store.current.git_offered);
    try fixture.press(&harness, git_card.later_tag);
    try harness.settle(fixture, 30);
    try expect(!try fixture.drawn(&harness, git_card.card_tag));
    try expectEqualStrings(chat_history_actions.no_git, fixture.pane.history_problem);
    try fixture.press(&harness, chat_pane.history_button_tag);
    try expect(try fixture.drawn(&harness, git_card.strip_tag));
    try fixture.press(&harness, git_card.strip_tag);
    try expect(try fixture.drawn(&harness, git_card.card_tag));
    // `/history` leads there too, not to an empty list.
    try fixture.press(&harness, git_card.later_tag);
    try harness.settle(fixture, 30);
    try expect(!try fixture.drawn(&harness, git_card.card_tag));
    chat_commands.runCommand(&fixture.pane, .{ .history = "" });
    try harness.settle(fixture, 6);
    try expect(try fixture.drawn(&harness, git_card.card_tag));
    try expect(fixture.pane.sheet == null);
}

test "git card: in a low window each step of it is in view, and so is who is ready once it is gone" {
    for ([_]bool{ false, true }) |after_a_talk| {
        errdefer std.debug.print("after a talk: {}\n", .{after_a_talk});
        var harness = try openSized(Shell.chat_min_width, 300, 1);
        defer harness.deinit();
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        if (after_a_talk) for (0..12) |_| {
            try fixture.pane.convo.appendUser("Make a red ball bounce on the ground");
            try fixture.pane.convo.appendAssistant("It bounces.");
        };
        try fixture.settled(&harness);
        try fixture.waitFor(&harness, .offer, true);
        try harness.settle(fixture, 60);
        try expect(try fixture.readFromItsTitle(&harness));

        fixture.pane.git_card.install_options.argv = try fixture.computer.installer("exit 1", "exit 1");
        try fixture.pane.git_card.apply(&fixture.pane, .install);
        try fixture.waitFor(&harness, .trouble, true);
        try harness.settle(fixture, 60);
        try expect(try fixture.readFromItsTitle(&harness));
        if (after_a_talk) {
            // Who reads on while it loads is left where they are.
            fixture.pane.stick_to_bottom = true;
            try harness.settle(fixture, 60);
            try fixture.pane.git_card.apply(&fixture.pane, .install);
            try fixture.waitFor(&harness, .trouble, true);
            try harness.settle(fixture, 60);
            try expect(!try fixture.readFromItsTitle(&harness));
            try fixture.pane.git_card.apply(&fixture.pane, .show);
            try harness.settle(fixture, 60);
            try expect(try fixture.readFromItsTitle(&harness));
        }

        // Put away, a talk is at its end again, and an empty chat at its beginning.
        try fixture.press(&harness, git_card.later_tag);
        try harness.settle(fixture, 60);
        try expect(!fixture.pane.git_card.open);
        if (after_a_talk) {
            const scroll = fixture.pane.motion.scroll;
            try expect(scroll.max > 0);
            try std.testing.expectApproxEqAbs(scroll.max, scroll.offset, 1);
        } else {
            try expect(try fixture.drawn(&harness, agent_card.ready_tag));
            try expectEqual(0, fixture.pane.motion.scroll.offset);
        }
    }
}

test "git card: where none is needed an empty chat in a low window begins with who is ready, and what is said is followed" {
    var harness = try openSized(Shell.chat_min_width, 300, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.store.current.git_offered = true;
    try fixture.settled(&harness);
    try harness.settle(fixture, 60);
    const scroll = &fixture.pane.motion.scroll;
    try expect(scroll.max > 0);
    try expectEqual(0, scroll.offset);
    try expect(try fixture.drawn(&harness, agent_card.ready_tag));
    for (0..12) |_| {
        try fixture.pane.convo.appendUser("Make a red ball bounce on the ground");
        try fixture.pane.convo.appendAssistant("It bounces.");
    }
    try harness.settle(fixture, 60);
    try expect(scroll.max > 0);
    try std.testing.expectApproxEqAbs(scroll.max, scroll.offset, 1);
}

test "git card: beside it a newcomer reads what a request uses, and nobody else does" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openHarness(Shell.chat_min_width, scale);
        defer harness.deinit();
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        fixture.store.current.git_offered = true;
        try fixture.settled(&harness);
        try expect(try fixture.says(&harness, "Claude Code is ready. Each request uses the account you have for it: a part of its plan, or money if you pay by use."));
        try fixture.expectClean(&harness);
        fixture.store.current.tour_done = true;
        try harness.settle(fixture, 4);
        try expect(!try fixture.says(&harness, "Each request uses"));
        try expect(try fixture.says(&harness, "Claude Code is ready."));
    }
}

test "git card: it does not come where it came before, nor while there is no agent to take a step back from" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    for ([_]bool{ true, false }) |with_agent| {
        errdefer std.debug.print("with an agent: {}\n", .{with_agent});
        const fixture = try Fixture.create(with_agent);
        defer fixture.destroy();
        fixture.store.current.git_offered = with_agent;
        try fixture.settled(&harness);
        try harness.settle(fixture, 20);
        try expect(!fixture.pane.git_card.open);
        try expectEqual(with_agent, fixture.store.current.git_offered);
        if (with_agent) continue;
        // Nor in the place of the agent's card, once that is put aside.
        try fixture.press(&harness, agent_card.later_tag);
        try harness.settle(fixture, 20);
        try expect(!try fixture.drawn(&harness, agent_card.later_tag));
        try expect(!fixture.pane.git_card.open and !fixture.store.current.git_offered);
    }
}

test "git card: once it came, the next start knows, and so does every other window" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const allocated = try allocator.create(StandIn);
    defer allocator.destroy(allocated);
    allocated.* = try .init();
    defer allocated.deinit();
    const file = try allocated.join("editor.json");
    for ([_]bool{ true, false }) |is_first| {
        errdefer std.debug.print("the first start: {}\n", .{is_first});
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        fixture.store = .loadPath(allocator, file);
        defer fixture.store.deinit();
        try fixture.settled(&harness);
        if (is_first) try fixture.waitFor(&harness, .offer, true) else try harness.settle(fixture, 30);
        try expectEqual(is_first, fixture.pane.git_card.open);
        // Written the moment it came: this start may not end well.
        var written: settings.Store = .loadPath(allocator, file);
        defer written.deinit();
        try expect(written.current.git_offered);
    }
}

test "git card: a Git that does not start is named with what helps, and Look again finds a new one" {
    for ([_]f32{ 1, 1.75 }) |scale| for ([_]setup_git.Way{ .command, .apple, .install }) |way| {
        errdefer std.debug.print("{s} @{d}\n", .{ @tagName(way), scale });
        var harness = try openHarness(Shell.chat_min_width, scale);
        defer harness.deinit();
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        fixture.pane.git_card.way = way;
        fixture.pane.git_card.command = "sudo apt-get install git";
        try fixture.computer.write(git_file, stand_ins.git_broken);
        try fixture.settled(&harness);
        try fixture.waitFor(&harness, .offer, true);
        try expectEqualStrings("the Git on this computer does not start", fixture.pane.history_problem);
        try expect(try fixture.says(&harness, "does not start"));
        try expect(!try fixture.says(&harness, "MB from github.com") and !try fixture.says(&harness, setup_git.lost));
        try fixture.expectClean(&harness);
        // Nothing has changed: it says so, and has loaded nothing.
        try fixture.press(&harness, git_card.primary_tag);
        try expect(try fixture.says(&harness, git_card.same_one_words));
        try expect(fixture.pane.git_card.install == null);
        try fixture.expectClean(&harness);
        // Put away, the list over the chat has the way back.
        try fixture.press(&harness, git_card.later_tag);
        try fixture.press(&harness, chat_pane.history_button_tag);
        try expect(try fixture.drawn(&harness, git_card.strip_tag));
        try fixture.press(&harness, git_card.strip_tag);
        try fixture.computer.write(git_file, stand_ins.git_text);
        try fixture.press(&harness, git_card.primary_tag);
        try fixture.waitFor(&harness, .offer, false);
        try expect(fixture.computer.exists("game/.git"));
    };
}

test "git card: a Git that is too old is blamed for what it refused, and for nothing else" {
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    try fixture.computer.write(git_file, stand_ins.gitOf("2.17.1"));
    const card = &fixture.pane.git_card;
    // It can tell that there is no history, and that somebody is in the middle of a merge.
    try expect(card.whatIsWrong(&fixture.pane, error.NotARepository) == null and card.fault == null);
    try expect(card.whatIsWrong(&fixture.pane, error.OperationInProgress) == null and card.fault == null);
    try expectEqualStrings("the Git on this computer is version 2.17, too old for zigame", card.whatIsWrong(&fixture.pane, error.GitFailed).?);
    try expect(card.fault != null);
    // Look again asks it once more, and the same one is still too old.
    try card.apply(&fixture.pane, .show);
    try card.apply(&fixture.pane, .look_again);
    try expect(card.open and card.not_yet and card.fault != null);
    // Asked once, however often it refuses.
    try fixture.computer.write(git_file, stand_ins.git_text);
    try expect(card.whatIsWrong(&fixture.pane, error.GitFailed) != null);
    try card.apply(&fixture.pane, .look_again);
    try expect(!card.open and card.fault == null);
}

test "git card: where Apple's window does not open, it says what macOS said, and never that it is open" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.pane.git_card.way = .apple;
    const said = "Command line tools are already installed. Use Software Update to install updates";
    fixture.pane.git_card.install_options.argv = try fixture.computer.installer("echo 'xcode-select: note: " ++ said ++ "' >&2; exit 1", "[Console]::Error.WriteLine('xcode-select: note: " ++ said ++ "'); exit 1");
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try fixture.press(&harness, git_card.primary_tag);
    try expectEqual(.trouble, fixture.pane.git_card.stage());
    try expect(try fixture.says(&harness, setup_git.apple_refused) and try fixture.says(&harness, said));
    try expect(!try fixture.says(&harness, "Apple's window is open"));
    try fixture.expectClean(&harness);
    // Asked again it is the same; a Git that is there by then is taken.
    try fixture.press(&harness, git_card.window_tag);
    try expectEqual(.trouble, fixture.pane.git_card.stage());
    try fixture.computer.write(git_file, stand_ins.git_text);
    try fixture.press(&harness, git_card.window_tag);
    try expect(!fixture.pane.git_card.open);
    try expect(fixture.computer.exists("game/.git"));
}

test "git card: a loader that fails says why, and Try again goes on" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    fixture.pane.git_card.install_options.argv = try fixture.computer.installer("echo 'Checksum verification failed'; exit 1", "Write-Output 'Checksum verification failed'; exit 1");
    try fixture.press(&harness, git_card.primary_tag);
    try fixture.waitFor(&harness, .trouble, true);
    try expect(try fixture.says(&harness, "is not what Git for Windows published"));
    try fixture.expectClean(&harness);
    try fixture.press(&harness, git_card.details_tag);
    try expect(try fixture.says(&harness, "Checksum verification failed"));
    try fixture.loaderBrings();
    try fixture.press(&harness, git_card.primary_tag);
    try fixture.waitFor(&harness, .offer, false);
    try expect(fixture.computer.exists("game/.git"));
}

test "git card: on a Linux it has the command to copy, and finds what the person installed" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.pane.git_card.way = .command;
    fixture.pane.git_card.command = "sudo apt-get install git";
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try expect(try fixture.says(&harness, "sudo apt-get install git"));
    try fixture.expectClean(&harness);
    try fixture.press(&harness, git_card.copy_tag);
    try expectEqualStrings("sudo apt-get install git", fixture.recorder.copied());
    // Too early: it says so, with the same way on.
    try fixture.press(&harness, git_card.primary_tag);
    try expect(try fixture.says(&harness, git_card.not_yet_words));
    try fixture.expectClean(&harness);
    try fixture.computer.write(git_file, stand_ins.git_text);
    try fixture.press(&harness, git_card.primary_tag);
    try expect(!fixture.pane.git_card.open);
    try expect(fixture.computer.exists("game/.git"));
}

test "git card: on a Mac Apple's window brings it, and the card notices by itself" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.pane.git_card.way = .apple;
    fixture.pane.git_card.install_options.argv = try fixture.computer.installer("exit 0", "exit 0");
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try expect(try fixture.says(&harness, "Apple's own window"));
    try fixture.press(&harness, git_card.primary_tag);
    try expectEqual(.apple, fixture.pane.git_card.stage());
    try fixture.expectClean(&harness);
    try fixture.computer.write(git_file, stand_ins.git_text);
    try fixture.waitFor(&harness, .offer, false);
    try expect(fixture.computer.exists("game/.git"));
}

/// Whether git can take the game in: a file that nobody may read, and on Windows, where git
/// reads one whatever its mode says, nothing that is left to take in.
fn canBegin(fixture: *Fixture, can: bool) !void {
    if (is_windows) return fixture.computer.write("game/.gitignore", if (can) ".zigame/\n" else "*\n");
    const locked = try fixture.computer.join("game/locked.txt");
    if (!can) try fixture.computer.write("game/locked.txt", "in use by another program");
    const ran = try child_run.run(allocator, io, .{ .argv = &.{ "/bin/chmod", if (can) "644" else "000", locked } });
    allocator.free(ran.stdout);
    allocator.free(ran.stderr);
}

/// What the agent changed is kept, where there is something to keep it in.
fn agentsCheckpoint(fixture: *Fixture) !void {
    try fixture.computer.write("game/scripts/ball.lua", "-- the agent's file\n");
    const kept = fixture.session.ops().checkpoint(allocator, .{ .summary = "Added a ball", .kind = .agent_turn }) catch return;
    ops.Session.freeCheckpointResult(allocator, kept);
}

test "git card: a first checkpoint that fails is no history, and Undo never takes the game away" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try canBegin(fixture, false);
    // A test that stops here leaves a folder that can be deleted.
    defer canBegin(fixture, true) catch {};
    try fixture.loaderBrings();
    // Install, and Try again while nothing has changed.
    for (0..2) |_| {
        try fixture.press(&harness, git_card.primary_tag);
        try fixture.waitFor(&harness, .no_history, true);
        // It stays so, and begins nothing by itself.
        try harness.settle(fixture, 30);
        try expect(fixture.pane.git_card.open and fixture.pane.history_missing);
        try expectEqual(0, fixture.pane.history.rows.len);
        try expectEqual(1, fixture.told(git_card.here_now));
        try expect(try fixture.says(&harness, git_card.not_begun_words));
        try expect(try fixture.says(&harness, fixture.pane.history_start_problem));
        try expect(!try fixture.says(&harness, "does not start"));
        try fixture.expectClean(&harness);
        // The agent goes on meanwhile: what it keeps is no first checkpoint either.
        try agentsCheckpoint(fixture);
        chat_commands.runCommand(&fixture.pane, .undo);
        try harness.settle(fixture, 6);
        for ([_][]const u8{ "game/project.json", "game/scripts/ball.lua" }) |file| try expect(fixture.computer.exists(file));
        try expect(!fixture.computer.exists("game/.git"));
        try fixture.computer.tmp.dir.deleteFile(io, "game/scripts/ball.lua");
    }
    try canBegin(fixture, true);
    try fixture.press(&harness, git_card.primary_tag);
    try fixture.waitFor(&harness, .offer, false);
    try expect(!fixture.pane.history_missing);
    try expectEqual(0, fixture.pane.history_problem.len);
    try expectEqual(1, fixture.pane.history.rows.len);
    try expectEqual(1, fixture.told(git_card.here_now));

    // The agent's work, the checkpoint that keeps it, and Undo until there is nothing more.
    try agentsCheckpoint(fixture);
    for (0..3) |_| {
        chat_commands.runCommand(&fixture.pane, .undo);
        try harness.settle(fixture, 6);
        try expect(fixture.computer.exists("game/project.json"));
        try expect(!fixture.computer.exists("game/scripts/ball.lua"));
    }
}

test "git card: a history that begins somewhere else takes the card away that could not begin it" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try canBegin(fixture, false);
    defer canBegin(fixture, true) catch {};
    try fixture.loaderBrings();
    try fixture.press(&harness, git_card.primary_tag);
    try fixture.waitFor(&harness, .no_history, true);
    try canBegin(fixture, true);
    // As the agent does it.
    ops.Session.freeCheckpointResult(allocator, try fixture.session.ops().startHistory(allocator));
    try fixture.waitFor(&harness, .offer, false);
    try expectEqual(1, fixture.pane.history.rows.len);
}

test "git card: an old Git that cannot begin a history is what the card is about" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.pane.git_card.way = .command;
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try canBegin(fixture, false);
    defer canBegin(fixture, true) catch {};
    try fixture.computer.write(git_file, stand_ins.gitOf("2.17.1"));
    try fixture.press(&harness, git_card.primary_tag);
    try harness.settle(fixture, 30);
    try expectEqual(git_card.Stage.offer, fixture.pane.git_card.stage());
    try expect(fixture.pane.git_card.open);
    try expect(try fixture.says(&harness, "is version 2.17. "));
    try expect(!try fixture.says(&harness, git_card.not_begun_words) and !try fixture.says(&harness, git_card.same_one_words));
    // With a newer one it goes on where it stopped.
    try canBegin(fixture, true);
    try fixture.computer.write(git_file, stand_ins.git_text);
    try fixture.press(&harness, git_card.primary_tag);
    try fixture.waitFor(&harness, .offer, false);
    try expectEqual(1, fixture.pane.history.rows.len);
}

test "git card: with Git here, a game made before it came has the button that begins its history" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    // The same game at the next start, or a second one: the card came in another run or in
    // another game, or Git came by the person's own hand.
    for ([_]bool{ true, false }) |was_offered| {
        errdefer std.debug.print("offered before: {}\n", .{was_offered});
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        fixture.store.current.git_offered = was_offered;
        try fixture.computer.write(git_file, stand_ins.git_text);
        try fixture.settled(&harness);
        try harness.settle(fixture, 30);
        // Git is here, so its card has nothing to bring, and nothing begins by itself.
        try expect(!fixture.pane.git_card.open and fixture.pane.history_missing);
        try expect(!fixture.computer.exists("game/.git"));
        try fixture.press(&harness, chat_pane.history_button_tag);
        try expect(!try fixture.drawn(&harness, git_card.strip_tag));
        try expect(try fixture.drawn(&harness, chat_pane.history_popover_start_tag));
        try fixture.press(&harness, chat_pane.history_popover_start_tag);
        try harness.settle(fixture, 6);
        try expect(!fixture.pane.history_missing);
        try expectEqual(1, fixture.pane.history.rows.len);
    }
}

test "git card: a repository without a commit has no history yet, and what was done in it by hand stays" {
    const Way = enum { card, list, sheet, agent };
    for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("begun by the {s}\n", .{@tagName(way)});
        var harness = try openHarness(560, 1);
        defer harness.deinit();
        const fixture = try Fixture.create(true);
        defer fixture.destroy();
        try fixture.computer.write("game/hand.txt", "staged by hand\n");
        for ([_][]const []const u8{
            &.{ "git", "init", "-q" },
            &.{ "git", "config", "zigame.byhand", "stays" },
            &.{ "git", "add", "hand.txt" },
        }) |argv| allocator.free(try fixture.git(argv));
        // The card is for a computer whose Git zigame does not find.
        if (way != .card) try fixture.computer.write(git_file, stand_ins.git_text);
        try fixture.settled(&harness);
        try harness.settle(fixture, 30);
        try expect(fixture.pane.history_missing);
        switch (way) {
            .card => {
                try fixture.waitFor(&harness, .offer, true);
                try fixture.loaderBrings();
                try fixture.press(&harness, git_card.primary_tag);
                try fixture.waitFor(&harness, .offer, false);
            },
            .list => {
                try fixture.press(&harness, chat_pane.history_button_tag);
                try fixture.press(&harness, chat_pane.history_popover_start_tag);
            },
            .sheet => {
                chat_commands.runCommand(&fixture.pane, .{ .history = "" });
                try harness.settle(fixture, 30);
                try fixture.press(&harness, chat_pane.history_start_tag);
            },
            // Its first turn is kept before anybody begins one.
            .agent => {},
        }
        try agentsCheckpoint(fixture);
        try harness.settle(fixture, 6);
        try expect(!fixture.pane.history_missing);
        try expectEqual(0, fixture.pane.history_problem.len);

        // Undo takes the agent's work back, and never the commit the history begins with.
        const is_first = way == .agent;
        for (0..3) |_| {
            chat_commands.runCommand(&fixture.pane, .undo);
            try harness.settle(fixture, 6);
            try expectEqual(is_first, fixture.computer.exists("game/scripts/ball.lua"));
        }
        try chat_history_actions.applyRedo(&fixture.pane);
        try harness.settle(fixture, 6);
        try expect(fixture.computer.exists("game/scripts/ball.lua"));
        chat_commands.runCommand(&fixture.pane, .undo);
        try harness.settle(fixture, 6);
        try expectEqual(is_first, fixture.computer.exists("game/scripts/ball.lua"));
        for ([_][]const u8{ "game/project.json", "game/hand.txt" }) |file| try expect(fixture.computer.exists(file));
        const setting = try fixture.git(&.{ "git", "config", "--get", "zigame.byhand" });
        defer allocator.free(setting);
        try expectEqualStrings("stays", std.mem.trim(u8, setting, " \r\n"));
    }
}

test "git card: /undo in a game without a history says what /history says, and the way to one" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.store.current.git_offered = true;
    try fixture.settled(&harness);
    try harness.settle(fixture, 20);
    // No Git: its card.
    try expect(!fixture.pane.git_card.open);
    const answer = try fixture.answerTo(.undo);
    try harness.settle(fixture, 6);
    try expect(try fixture.drawn(&harness, git_card.card_tag));
    try expectEqualStrings(try fixture.answerTo(.{ .history = "" }), answer);
    try expect(std.mem.find(u8, answer, "needs Git") != null);
    try harness.settle(fixture, 6);
    try fixture.press(&harness, git_card.later_tag);

    // Git, and nothing that it has kept: the button.
    try fixture.computer.write(git_file, stand_ins.git_text);
    fixture.pane.history_revision = null;
    try harness.settle(fixture, 6);
    try expectEqualStrings("Nothing to undo: this project has no history yet. /history has the button that starts one.", try fixture.answerTo(.undo));
    try harness.settle(fixture, 6);
    try expect(!fixture.pane.git_card.open);
    chat_commands.runCommand(&fixture.pane, .{ .history = "" });
    try harness.settle(fixture, 30);
    try fixture.press(&harness, chat_pane.history_start_tag);
    try harness.settle(fixture, 6);
    try expect(!fixture.pane.history_missing);

    // With one, what stands in the way is Undo's own to say.
    try expectEqualStrings("/undo failed: the last commit is not an agent checkpoint", try fixture.answerTo(.undo));
}

test "git card: two games on one computer: the second has the button once the first one's card brought Git" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const first = try Fixture.create(true);
    defer first.destroy();
    try first.settled(&harness);
    try first.waitFor(&harness, .offer, true);
    // Made while there was no Git either.
    const root = try first.computer.join("second");
    {
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Second", .{ .git = false });
        project.deinit();
    }
    try first.loaderBrings();
    try first.press(&harness, git_card.primary_tag);
    try first.waitFor(&harness, .offer, false);
    try expect(first.computer.exists("game/.git"));

    // The second game's window, over the same settings and the same computer.
    const session = try ops.Session.open(allocator, io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var pane = try ChatPane.initDemo(allocator, session);
    defer pane.deinit();
    pane.settings_store = &first.store;
    pane.git_card.where = first.pane.git_card.where;
    chat_history_actions.refreshHistory(&pane);
    try expect(pane.history_missing and !git_card.GitCard.isNeeded(&pane));
    try expectEqualStrings(chat_history_actions.historyProblemText(error.NotARepository), pane.history_problem);
    try chat_history_actions.applyStartHistory(&pane);
    chat_history_actions.refreshHistory(&pane);
    try expect(!pane.history_missing and first.computer.exists("second/.git"));
}

test "git card: a computer without Git has no button that Git would have to answer" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.store.current.git_offered = true;
    try fixture.settled(&harness);
    try harness.settle(fixture, 20);
    try fixture.press(&harness, chat_pane.history_button_tag);
    try expect(try fixture.drawn(&harness, git_card.strip_tag));
    try expect(!try fixture.drawn(&harness, chat_pane.history_popover_start_tag));
    try expect(try fixture.says(&harness, "Undo and the history need Git"));
    try fixture.expectClean(&harness);
    fixture.pane.history_popover_open = false;
    // Nor has the sheet, whose way leads to the card.
    fixture.pane.queue(.{ .history_open = .checkpoints });
    try harness.settle(fixture, 30);
    try expect(fixture.pane.sheet != null);
    try expect(try fixture.drawn(&harness, git_card.sheet_tag));
    try expect(!try fixture.drawn(&harness, chat_pane.history_start_tag));
    try expect(try fixture.says(&harness, "Undo and the history need Git"));
    try fixture.expectClean(&harness);
    try fixture.press(&harness, git_card.sheet_tag);
    try harness.settle(fixture, 30);
    try expect(fixture.pane.sheet == null and try fixture.drawn(&harness, git_card.card_tag));
}

test "git card: while git takes the game in off the frame the card says so, and then goes by itself" {
    var harness = try openHarness(Shell.chat_min_width, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    // As in the editor, whose Session is pumped once a frame.
    history_background.step(fixture.session, true);
    try fixture.settled(&harness);
    try fixture.waitFor(&harness, .offer, true);
    try fixture.loaderBrings();
    try fixture.press(&harness, git_card.primary_tag);
    // Nobody steps the Session here, so it stays where it is.
    try fixture.waitFor(&harness, .beginning, true);
    try expect(try fixture.says(&harness, chat_history_sheet.beginning_words));
    try fixture.expectClean(&harness);
    try expectEqualStrings("Nothing to undo yet: this project's history is beginning.", try fixture.answerTo(.undo));
    try expectEqual(1, fixture.told(git_card.here_now));
    var patience: Patience = .start(io, "the first checkpoint");
    while (fixture.pane.git_card.open) {
        history_background.step(fixture.session, true);
        try harness.settle(fixture, 1);
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(fixture.computer.exists("game/.git") and !fixture.pane.history_missing);
    try expectEqual(1, fixture.told(git_card.here_now));
}

test "git card: a history that a broken Git cannot read leads to the card from the sheet, not to an empty list" {
    var harness = try openHarness(560, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(true);
    defer fixture.destroy();
    fixture.store.current.git_offered = true;
    try fixture.computer.write("game/.git", "gitdir: ../nowhere\n");
    try fixture.computer.write(git_file, stand_ins.git_broken);
    try fixture.settled(&harness);
    fixture.pane.queue(.{ .history_open = .checkpoints });
    try harness.settle(fixture, 30);
    try expect(fixture.pane.sheet != null and git_card.GitCard.isNeeded(&fixture.pane));
    try expect(try fixture.drawn(&harness, git_card.sheet_tag));
}
