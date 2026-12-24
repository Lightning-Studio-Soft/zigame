//! **The setup card, as somebody without a working agent meets it**: every state a
//! computer can be in, through the real chat pane, with the mouse and with the keyboard
//! alone, at 1.0 and 1.75. Each ends at an agent that answers, or at a card with a next
//! step.
//!
//! The computer is a scratch home with stand-ins for the agents and for their makers'
//! installers (`agent/setup_stand_ins.zig`): no network, no browser, no account.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_card = @import("agent_card.zig");
const agent_card_more = @import("agent_card_more.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const agent_mod = @import("../agent/agent.zig");
const chat_composer = @import("chat_composer.zig");
const chat_pane = @import("chat_pane.zig");
const chat_setup = @import("chat_setup.zig");
const harness_mod = @import("pane_test_harness.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const ops = @import("../ops/ops.zig");
const program_path = @import("../util/program_path.zig");
const prompt_chips = @import("prompt_chips.zig");
const session_mod = @import("agent_session.zig");
const settings_mod = @import("settings.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const stand_ins = @import("../agent/setup_stand_ins.zig");
const trust_card = @import("trust_card.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const Context = @import("context.zig").Context;
const Patience = @import("../harness/patience.zig").Patience;
const Shell = @import("shell.zig").Shell;

const AgentSession = session_mod.AgentSession;
const ChatPane = chat_pane.ChatPane;
const Harness = harness_mod.Harness;
const Provider = agent_mod.Provider;
const Stage = agent_card.Stage;
const StageName = std.meta.Tag(Stage);
const StandIn = stand_ins.StandIn;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const scales = [_]f32{ 1, 1.75 };
/// Short enough that the card and the chat's own rows do not fit at once.
const column_width: f32 = 560;
const column_height: f32 = 640;

/// The three a person can get from the card, with a version that is new enough.
const offered = [_]struct { provider: Provider, account: setup_offers.Account, version: []const u8 }{
    .{ .provider = .claude, .account = .claude, .version = "2.1.357 (Claude Code)" },
    .{ .provider = .codex, .account = .chatgpt, .version = "codex-cli 0.180.0" },
    .{ .provider = .antigravity, .account = .google, .version = "1.6.3" },
};

/// A chat on a computer of stand-ins, begun the way the editor begins one: nobody has
/// looked yet.
pub const Fixture = struct {
    computer: StandIn,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    recorder: chat_pane.LinkRecorder = .{},
    settings: settings_mod.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
    /// Draw the editor's keyboard focus ring after the pane, as the shell does.
    ring: bool = false,
    /// Where this person's accounts are kept.
    place: ?agent_mod.accounts.Place = null,
    /// Off, the chat stands as it does while the first look at the computer is under way.
    looks: bool = true,

    /// Takes `computer`. Heap-allocated: the pane keeps pointers into it.
    fn create(computer: StandIn, chosen: ?Provider) !*Fixture {
        return createIn(computer, chosen, null);
    }

    /// The same, of a person whose accounts are kept in `place`.
    pub fn createIn(computer: StandIn, chosen: ?Provider, place: ?agent_mod.accounts.Place) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .computer = computer, .session = undefined, .agent = undefined, .pane = undefined };
        const root = try self.computer.join("game");
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Setup", .{ .git = true });
        project.deinit();
        self.session = try ops.Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.place = place;
        try self.begin(chosen);
        return self;
    }

    /// The project opens: its agent and its chat, before anybody has looked.
    fn begin(self: *Fixture, chosen: ?Provider) !void {
        self.agent = try AgentSession.create(allocator, &self.session.project, .{ .provider = chosen, .accounts_place = self.place });
        errdefer self.agent.destroy();
        try self.agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.pane = ChatPane.initLive(allocator, self.session, self.agent);
        self.pane.link_recorder = &self.recorder;
        try self.computer.tmp.dir.createDirPath(io, "temp");
        self.pane.agent_card.look_options = try self.computer.options();
        self.pane.agent_card.install_options = .{
            .homes = self.computer.homes(),
            // Nothing a test does by mistake reaches a maker's address.
            .argv = try self.computer.installer("exit 1", "exit 1"),
            .needs_free_mb = 1,
            .free_bytes = 1 << 40,
            .temp_dir = try self.computer.join("temp"),
        };
    }

    /// The person closed zigame and opens the project another day.
    fn reopen(self: *Fixture, chosen: ?Provider) !void {
        self.pane.deinit();
        self.agent.destroy();
        try self.begin(chosen);
        self.pane.settings_store = &self.settings;
        self.pane.check_sign_in_at_start = true;
    }

    pub fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.computer.deinit();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        if (self.looks) self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
        if (self.ring) keyboard_focus.drawRing();
    }

    /// What Install runs: it brings the program that waits in `shelf`.
    fn installerBrings(self: *Fixture, provider: Provider) !void {
        const arena = self.computer.arena.allocator();
        const name = stand_ins.nameOf(provider);
        self.pane.agent_card.install_options.argv = try self.computer.installer(
            try std.fmt.allocPrint(arena, "echo 'Setting it up...'\ncp \"$home_folder/shelf/{s}\" \"$home_folder/bin/{s}\"", .{ name, name }),
            try std.fmt.allocPrint(arena, "Write-Output 'Setting it up...'; Copy-Item \"$home_folder\\shelf\\{s}\" \"$home_folder\\bin\\{s}\"", .{ name, name }),
        );
    }

    pub fn stage(self: *Fixture) StageName {
        return self.pane.agent_card.stage(self.agent);
    }

    /// Whether the pane shows no card, and the agent runs.
    fn answers(self: *Fixture) bool {
        return !self.agent.looking and !self.pane.setupNeeded() and self.agent.isRunning();
    }

    const Wanted = union(enum) { stage: StageName, answers, link };

    fn has(self: *Fixture, wanted: Wanted) bool {
        return switch (wanted) {
            .stage => |name| self.pane.setupCardShown() and self.stage() == name,
            .answers => self.answers(),
            .link => blk: {
                const process = self.pane.agent_card.sign_in orelse break :blk false;
                var buffer: [2048]u8 = undefined;
                break :blk process.linkText(&buffer).len > 0;
            },
        };
    }

    /// Draw frames until `wanted` is there, however long a program takes (it answers on
    /// its own clock).
    pub fn waitFor(self: *Fixture, harness: *Harness, wanted: Wanted) !void {
        var patience: Patience = .start(io, "the setup card's next step");
        while (true) {
            try harness.settle(self, 1);
            if (self.has(wanted)) break;
            if (self.pane.agent_card.trouble) |now| if (wanted != .stage or wanted.stage != .trouble) if (!self.pane.agent_card.works() and self.pane.agent_card.looker == null) {
                std.debug.print("waiting for {any}, and the card says {s}\n", .{ wanted, @tagName(now.trouble) });
                return error.InTrouble;
            };
            if (patience.due()) std.debug.print("  still at {s}, waiting for {any}\n", .{ @tagName(self.stage()), wanted });
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try harness.settle(self, 4);
    }

    /// Draw frames until the tagged widget is there: a program was asked what it takes.
    pub fn waitForTag(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        var patience: Patience = .start(io, "a widget of the setup card");
        while (!try self.drawn(harness, tag)) {
            if (patience.due()) std.debug.print("  still no \"{s}\"\n", .{tag});
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try harness.settle(self, 2);
    }

    /// Bring a tagged widget into the list's visible part with the wheel, then press it.
    pub fn press(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try self.scrollTo(harness, tag);
        try harness.open();
        errdefer harness.close() catch {};
        try harness.moveToTag(tag);
        try harness.press();
        try harness.release();
        self.draw();
        try harness.close();
        try harness.settle(self, 3);
    }

    fn onScreen(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const found = dvui.tagGet(tag) orelse return false;
        if (!found.visible) return false;
        const list = dvui.tagGet(chat_pane.messages_tag) orelse return false;
        // The chat box's own buttons are under the list.
        if (found.rect.y >= list.rect.y + list.rect.h - 0.5) return true;
        return found.rect.y >= list.rect.y - 0.5 and found.rect.y + found.rect.h <= list.rect.y + list.rect.h + 0.5;
    }

    fn scrollTo(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        for (0..60) |_| {
            if (try self.onScreen(harness, tag)) return;
            try harness.open();
            var ticks: f32 = 30;
            if (dvui.tagGet(chat_pane.messages_tag)) |list| {
                try harness.moveTo(list.rect.x + 3, list.rect.center().y);
                if (dvui.tagGet(tag)) |found| if (found.rect.y > list.rect.y) {
                    ticks = -30;
                };
            }
            try harness.wheel(ticks);
            self.draw();
            try harness.close();
            try harness.settle(self, 2);
        }
        std.debug.print("@{d}: \"{s}\" never came on screen\n", .{ harness.scale, tag });
        return error.NotOnScreen;
    }

    /// Whether the last frame has the tagged widget, on screen or scrolled away.
    pub fn drawn(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        return dvui.tagGet(tag) != null;
    }

    /// Where the tagged widget stood on the last frame, in physical pixels; null where there
    /// is none.
    fn placeOf(self: *Fixture, harness: *Harness, tag: []const u8) !?Place {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const found = dvui.tagGet(tag) orelse return null;
        return .{ .top = found.rect.y, .height = found.rect.h };
    }

    const Place = struct { top: f32, height: f32 };

    /// Let the look at the computer run until its answer is on screen. The prompts stand
    /// where they stood before, if they did, on every frame that has them.
    fn answered(self: *Fixture, harness: *Harness, over: Wanted) !void {
        const before = try self.placeOf(harness, prompt_chips.group_tag);
        self.looks = true;
        var patience: Patience = .start(io, "the first look at the computer");
        while (!self.has(over)) {
            if (before) |place| if (try self.placeOf(harness, prompt_chips.group_tag)) |now| try expectEqual(place, now);
            // They come with the answer, and with a setup card not for one frame.
            if (before == null) try expect(!try self.drawn(harness, prompt_chips.group_tag) or (over == .answers and !self.agent.looking));
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(2), .awake);
        }
        try harness.settle(self, 4);
    }

    /// Type into the tagged field, then Enter.
    pub fn typeInto(self: *Fixture, harness: *Harness, tag: []const u8, text: []const u8) !void {
        try self.press(harness, tag);
        try harness.open();
        try harness.typeText(text);
        self.draw();
        try harness.close();
        try harness.settle(self, 1);
        try self.key(harness, .enter);
    }

    pub fn key(self: *Fixture, harness: *Harness, code: dvui.enums.Key) !void {
        try harness.open();
        try harness.pressKey(code);
        self.draw();
        try harness.close();
        try harness.settle(self, 2);
    }

    /// Tab until the keyboard is on the tagged button, then Enter: no mouse.
    fn pressByKeyboard(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        for (0..60) |_| {
            try harness.open();
            const there = if (dvui.tagGet(tag)) |found| dvui.focusedWidgetId() == found.id else false;
            if (!there) try harness.pressKey(.tab);
            self.draw();
            try harness.close();
            try harness.settle(self, 1);
            if (there) return self.key(harness, .enter);
        }
        std.debug.print("Tab never reaches \"{s}\"\n", .{tag});
        return error.NotReachable;
    }

    /// How often `needle` stands in one frame's widgets, scrolled away or not.
    fn says(self: *Fixture, harness: *Harness, needle: []const u8) !bool {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.dump.frame.widgets) |widget| if (std.mem.find(u8, widget.text, needle) != null) return true;
        return false;
    }

    /// Where the text with `needle` in it begins, in physical pixels.
    fn topOfWords(self: *Fixture, harness: *Harness, needle: []const u8) !f32 {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.dump.frame.widgets) |widget| if (std.mem.find(u8, widget.text, needle) != null) return widget.physical.y;
        return error.NotSaid;
    }

    /// How many texts of the pane have `needle` in them.
    fn timesSaid(self: *Fixture, harness: *Harness, needle: []const u8) !usize {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var count: usize = 0;
        for (lint.dump.frame.widgets) |widget| count += @intFromBool(std.mem.find(u8, widget.text, needle) != null);
        return count;
    }

    pub fn expectSays(self: *Fixture, harness: *Harness, needles: []const []const u8) !void {
        for (needles) |needle| if (!try self.says(harness, needle)) {
            std.debug.print("@{d}: at {s} the chat does not say \"{s}\"\n", .{ harness.scale, @tagName(self.stage()), needle });
            return error.NotSaid;
        };
    }

    /// No lint finding, and every sentence whole.
    pub fn expectClean(self: *Fixture, harness: *Harness) !void {
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        const at = @tagName(self.stage());
        for (lint.findings.items) |finding| std.debug.print("setup card at {s} @{d}: {s}:{d} {s}: {s}\n", .{ at, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        var cut_words: usize = 0;
        for (lint.dump.frame.widgets) |*widget| {
            if (!widget.visible) continue;
            const cut = ui_lint.wordsCut(lint.dump.frame.widgets, widget);
            if (cut == 0) continue;
            std.debug.print("setup card at {s} @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ at, harness.scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
            cut_words += 1;
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len + cut_words);
    }

    /// The pane as a PNG in `.zig-cache/ui-review/`, for a person to look at.
    pub fn picture(self: *Fixture, harness: *Harness, name: []const u8) !void {
        _ = self;
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        var path: [128]u8 = undefined;
        try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/agent-card-{s}-{d}.png", .{ name, harness.width }));
    }
};

pub fn openHarness(scale: f32) !Harness {
    return openWide(column_width, column_height, scale);
}

pub fn openWide(width: f32, height: f32, scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    harness.scale = scale;
    harness.drawn = true;
    return harness;
}

// ─── From nothing to an agent that answers ───────────────────────────────────

test "agent card: a computer with nothing on it, from one question to an agent that answers, for each of the three" {
    for (offered, 0..) |one, index| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var harness = try openHarness(scales[index % scales.len]);
        defer harness.deinit();
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        try fixture.computer.put(one.provider, .{ .version = one.version, .signed_in = false, .folder = "shelf" });
        try fixture.installerBrings(one.provider);

        try fixture.waitFor(&harness, .{ .stage = .choose });
        try fixture.expectSays(&harness, &.{ "A coding agent is the AI", setup_offers.question, "ChatGPT", "None of these" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "choose");

        // One recommendation: its reason, its price with the day, and what is run.
        try fixture.press(&harness, agent_card.account_tags[@backingInt(one.account)]);
        try expectEqual(.offer, fixture.stage());
        const offer = setup_offers.of(one.provider);
        try fixture.expectSays(&harness, &.{ offer.why(one.account), offer.price, "Looked up on 23 December 2026", "MB from", "No administrator is needed" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "offer");
        // Nothing has run, or been asked for, before the click.
        try expect(fixture.pane.agent_card.install == null);
        try expectEqual(@as(usize, 0), fixture.recorder.opened_len);

        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        // Nobody has set up anything for one that was just brought: it can't answer yet.
        try fixture.expectSays(&harness, &.{ "in your browser", offer.account, "First sign in to your agent" });
        try expect(!try fixture.says(&harness, "just write"));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "sign-in");

        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        try expectEqual(.signing_in, fixture.stage());
        try fixture.expectSays(&harness, &.{"This card notices when you are done"});
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "signing-in");

        // The person says yes in the browser, and touches nothing here.
        try fixture.computer.browserAnswers();
        try fixture.waitFor(&harness, .answers);
        try expectEqual(one.provider, fixture.agent.provider);
        try expect(!try fixture.drawn(&harness, agent_card.card_tag));
        // Once, over the suggestions.
        try expectEqual(@as(usize, 1), try fixture.timesSaid(&harness, " is ready."));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "ready");
    }
}

test "agent card: by the keyboard alone, from the question to the browser" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    try fixture.computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false, .folder = "shelf" });
    try fixture.installerBrings(.codex);
    try fixture.waitFor(&harness, .{ .stage = .choose });
    // "None of these": the one a free account can do.
    try fixture.pressByKeyboard(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.none)]);
    try expectEqual(.offer, fixture.stage());
    try fixture.expectSays(&harness, &.{ "Codex, by OpenAI", "a free account" });
    try fixture.pressByKeyboard(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try fixture.pressByKeyboard(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .link);
    try fixture.pressByKeyboard(&harness, agent_card.open_link_tag);
    try expect(std.mem.startsWith(u8, fixture.recorder.opened(), "https://auth.openai.com/oauth/"));
    try fixture.computer.browserAnswers();
    try fixture.waitFor(&harness, .answers);
}

test "agent card: one that works is simply used, and of two the one used last, with the other a click away" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
            try computer.put(.codex, .{ .version = "codex-cli 0.180.0" });
            // Only Codex was ever worked with here.
            try computer.write(".codex/history.jsonl", "");
        }
        const fixture = try Fixture.create(computer, null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .answers);
        try expectEqual(.codex, fixture.agent.provider);
        try expect(!try fixture.drawn(&harness, agent_card.card_tag));
        try fixture.expectSays(&harness, &.{ "Codex is ready.", "Use Claude Code" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "two-work");
        try fixture.press(&harness, agent_card.use_other_tag);
        try fixture.waitFor(&harness, .answers);
        try expectEqual(.claude, fixture.agent.provider);
        try fixture.expectSays(&harness, &.{"Claude Code is ready."});
    }
}

test "agent card: an empty chat says from its first frame that zigame looks, and who is ready in the same place" {
    const Case = struct { width: f32, scale: f32, newcomer: bool, agents: usize };
    for ([_]Case{
        .{ .width = column_width, .scale = 1.75, .newcomer = false, .agents = 2 },
        .{ .width = column_width, .scale = 1, .newcomer = false, .agents = 1 },
        // The longest answer, in the usual width and in the least, beside a button and without.
        .{ .width = column_width, .scale = 1.75, .newcomer = true, .agents = 2 },
        .{ .width = column_width, .scale = 1, .newcomer = true, .agents = 1 },
        .{ .width = Shell.chat_min_width, .scale = 1.75, .newcomer = true, .agents = 2 },
        .{ .width = Shell.chat_min_width, .scale = 1, .newcomer = true, .agents = 1 },
    }) |case| for ([_]bool{ false, true }) |is_late| {
        errdefer std.debug.print("{any}, late: {}\n", .{ case, is_late });
        var harness = try openWide(case.width, column_height, case.scale);
        defer harness.deinit();
        harness.drawn = false;
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        fixture.settings.current.tour_done = !case.newcomer;
        fixture.pane.settings_store = &fixture.settings;
        for (offered[0..case.agents]) |one| try fixture.computer.put(one.provider, .{ .version = one.version });

        // The look is under way: the line is there at once, and the prompts are not.
        fixture.looks = false;
        try harness.settle(fixture, 1);
        try fixture.expectSays(&harness, &.{agent_card.looking_words});
        try harness.settle(fixture, 3);
        const line = (try fixture.placeOf(&harness, agent_card.ready_tag)) orelse return error.NoLine;
        try expect(!try fixture.drawn(&harness, prompt_chips.group_tag));
        fixture.ctx.now += chat_setup.prompts_wait - 0.1;
        try harness.settle(fixture, 4);
        try expect(!try fixture.drawn(&harness, prompt_chips.group_tag));

        // It hangs: they come without it.
        if (is_late) {
            fixture.ctx.now += 0.2;
            try harness.settle(fixture, 4);
            try expect(try fixture.drawn(&harness, prompt_chips.group_tag));
            try fixture.expectSays(&harness, &.{agent_card.looking_words});
            try fixture.expectClean(&harness);
        }
        try expect(fixture.agent.looking);
        try expectEqual(line, try fixture.placeOf(&harness, agent_card.ready_tag));
        const words = try fixture.topOfWords(&harness, agent_card.looking_words);

        try fixture.answered(&harness, .answers);
        try fixture.expectSays(&harness, &.{ "Claude Code is ready.", if (case.agents > 1) "Use Codex" else "Ask anything" });
        try expect(!try fixture.says(&harness, agent_card.looking_words));
        try expect(try fixture.drawn(&harness, prompt_chips.group_tag));
        try fixture.expectClean(&harness);
        const after = (try fixture.placeOf(&harness, agent_card.ready_tag)) orelse return error.NoLine;
        try std.testing.expectApproxEqAbs(words, try fixture.topOfWords(&harness, "Claude Code is ready."), 1);
        // (In the least width a short answer leaves lines over: with nothing under it yet, they go.)
        if (is_late or case.width == column_width) try expectEqual(line, after) else try expectEqual(line.top, after.top);
    };
}

test "agent card: where there is no agent the setup card comes without a flash of prompts, and takes their place when it is late" {
    for ([_]bool{ false, true }) |is_late| {
        errdefer std.debug.print("late: {}\n", .{is_late});
        var harness = try openHarness(1.75);
        defer harness.deinit();
        harness.drawn = false;
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        fixture.looks = false;
        try harness.settle(fixture, 4);
        try expect(try fixture.drawn(&harness, agent_card.ready_tag));
        if (is_late) fixture.ctx.now += 2;
        try harness.settle(fixture, 4);
        try expectEqual(is_late, try fixture.drawn(&harness, prompt_chips.group_tag));
        try fixture.answered(&harness, .{ .stage = .choose });
        for ([_][]const u8{ prompt_chips.group_tag, agent_card.ready_tag }) |tag| try expect(!try fixture.drawn(&harness, tag));
        try expect(try fixture.drawn(&harness, agent_card.card_tag));
    }
}

test "agent card: while zigame looks it is said once, and what is written meanwhile is kept" {
    var harness = try openHarness(1);
    defer harness.deinit();
    harness.drawn = false;
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    fixture.looks = false;
    try harness.settle(fixture, 4);
    // Over an empty chat the line says it, and the box invites as ever, without a model.
    try expectEqual(1, try fixture.timesSaid(&harness, agent_card.looking_words));
    try fixture.expectSays(&harness, &.{"Ask anything"});
    try expect(!try fixture.drawn(&harness, chat_pane.model_pill_tag));
    const words = "Make a red ball bounce";
    try fixture.typeInto(&harness, chat_pane.composer_tag, words);
    try fixture.expectSays(&harness, &.{ chat_composer.still_looking, words });
    try expect(!fixture.pane.hasUserMessage());

    // In a chat with a talk in it there is no such line: the box says it.
    const talk = try Fixture.create(try .init(), null);
    defer talk.destroy();
    talk.looks = false;
    try talk.pane.convo.appendUser(words);
    try harness.settle(talk, 4);
    try expect(!try talk.drawn(&harness, agent_card.ready_tag));
    try expectEqual(1, try talk.timesSaid(&harness, agent_card.looking_words));
}

// ─── Every state has a next step ─────────────────────────────────────────────

/// One computer, and where the card has to be on it.
const State = struct {
    name: []const u8,
    make: *const fn (*StandIn) anyerror!void,
    chosen: ?Provider = null,
    stage: StageName,
    says: []const []const u8,
    /// The words on its first button.
    button: []const u8,
};

const npm_folder = if (is_windows) "AppData/Roaming/npm" else ".npm-global/lib/node_modules/@openai/codex/bin";
const own_codex_folder = if (is_windows) "AppData/Local/Programs/OpenAI/Codex/bin" else ".local/bin";

const states = [_]State{
    .{ .name = "nothing", .stage = .choose, .says = &.{setup_offers.question}, .button = "", .make = struct {
        fn make(_: *StandIn) anyerror!void {}
    }.make },
    .{ .name = "signed-out", .stage = .sign_in, .says = &.{"Sign in to Claude Code"}, .button = "Sign in", .make = struct {
        fn make(computer: *StandIn) anyerror!void {
            try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false });
        }
    }.make },
    .{ .name = "too-old", .stage = .trouble, .says = &.{ "version 0.30.0", "too old for zigame", "0.122.0 or later" }, .button = "Update it", .make = struct {
        fn make(computer: *StandIn) anyerror!void {
            try computer.put(.codex, .{ .version = "codex-cli 0.30.0", .folder = own_codex_folder });
        }
    }.make },
    .{
        .name = "too-old-npm",
        .chosen = .codex,
        .stage = .trouble,
        .says = &.{ "It came with npm", "npm install -g @openai/codex@latest" },
        .button = "Look again",
        .make = struct {
            fn make(computer: *StandIn) anyerror!void {
                try computer.put(.codex, .{ .version = "codex-cli 0.30.0", .folder = npm_folder });
                // As npm does: a link in its bin folder.
                if (!is_windows) try computer.tmp.dir.symLink(io, try computer.join(npm_folder ++ "/codex"), "bin/codex", .{});
            }
        }.make,
    },
    .{ .name = "broken", .stage = .trouble, .says = &.{"it does not start"}, .button = "Install it again", .make = struct {
        fn make(computer: *StandIn) anyerror!void {
            try computer.put(.claude, .{ .version = "", .broken = true, .folder = ".local/bin" });
        }
    }.make },
    .{ .name = "same-name", .stage = .choose, .says = &.{setup_offers.question}, .button = "", .make = struct {
        fn make(computer: *StandIn) anyerror!void {
            try computer.put(.codex, .{ .version = "Codex Library Manager" });
        }
    }.make },
    .{ .name = "gone", .chosen = .claude, .stage = .instead, .says = &.{ "worked on with Claude Code", "Codex is, and it can go on" }, .button = "Use Codex", .make = struct {
        fn make(computer: *StandIn) anyerror!void {
            try computer.put(.codex, .{ .version = "codex-cli 0.180.0" });
        }
    }.make },
};

test "agent card: every state a computer can be in has its sentence and its next button, in the narrowest chat too" {
    for (states, 0..) |state, index| {
        errdefer std.debug.print("state \"{s}\"\n", .{state.name});
        const narrow = index % 2 == 0;
        var harness = try openWide(if (narrow) Shell.chat_min_width else column_width, 1100, scales[index / 2 % scales.len]);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try state.make(&computer);
        }
        const fixture = try Fixture.create(computer, state.chosen);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = state.stage });
        try fixture.expectSays(&harness, state.says);
        if (state.button.len > 0) {
            try expect(try fixture.drawn(&harness, agent_card.primary_tag));
            try fixture.expectSays(&harness, &.{state.button});
        } else for (agent_card.account_tags) |tag| try expect(try fixture.drawn(&harness, tag));
        // The chat box says it too, and its button leads here.
        try expect(try fixture.drawn(&harness, chat_pane.model_pill_tag));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, state.name);
    }
}

test "agent card: no trouble is without a sentence and a button, for any agent, in the narrowest chat" {
    for (scales) |scale| {
        var harness = try openWide(Shell.chat_min_width, 1100, scale);
        defer harness.deinit();
        harness.drawn = false;
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .choose });
        for (offered) |one| for (std.enums.values(setup_trouble.Trouble)) |trouble| {
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(one.provider), @tagName(trouble) });
            fixture.pane.agent_card.trouble = .{ .provider = one.provider, .trouble = trouble };
            try harness.settle(fixture, 6);
            var buffer: [setup_trouble.max_sentence]u8 = undefined;
            const sentence = setup_trouble.sentence(&buffer, trouble, fixture.pane.agent_card.computer.?.about(one.provider));
            // The dump keeps the first 256 bytes of a text.
            try fixture.expectSays(&harness, &.{sentence[0..@min(sentence.len, 200)]});
            try expect(try fixture.drawn(&harness, agent_card.primary_tag));
            try fixture.expectClean(&harness);
        };
    }
}

// ─── Installing ──────────────────────────────────────────────────────────────

test "agent card: an install that fails says why, keeps the installer's words a click away, and Try again goes on" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    try fixture.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .folder = "shelf" });
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer("echo 'curl: (6) Could not resolve host: claude.ai'; exit 1", "Write-Output 'curl: (6) Could not resolve host: claude.ai'; exit 1");
    try fixture.waitFor(&harness, .{ .stage = .choose });
    try fixture.press(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.claude)]);
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{ "zigame could not reach claude.ai", "Try again", "Another agent" });
    // Its own words are for who asks.
    try expect(!try fixture.says(&harness, "Could not resolve host"));
    try fixture.press(&harness, agent_card.details_tag);
    try fixture.expectSays(&harness, &.{"Could not resolve host"});
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "failed-details");
    try expect(!try fixture.says(&harness, "gets its proxy from a script"));
    fixture.pane.agent_card.computer.?.proxy_by_script = true;
    try fixture.expectSays(&harness, &.{"This computer gets its proxy from a script, which zigame cannot read"});
    try fixture.expectClean(&harness);

    try fixture.installerBrings(.claude);
    try fixture.press(&harness, agent_card.primary_tag);
    // This one knew an account: nothing more to do.
    try fixture.waitFor(&harness, .answers);
}

test "agent card: too little room is said before anything runs" {
    var harness = try openHarness(1.75);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer("echo ran > \"$home_folder/ran\"", "Set-Content \"$home_folder\\ran\" ran");
    fixture.pane.agent_card.install_options.needs_free_mb = null;
    fixture.pane.agent_card.install_options.free_bytes = 40 * 1000 * 1000;
    try fixture.waitFor(&harness, .{ .stage = .choose });
    try fixture.press(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.chatgpt)]);
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{ "too little room", "40 MB are free" });
    try expect(!fixture.computer.exists("ran"));
}

test "agent card: while it installs the bar moves, and Cancel ends it with nothing left behind" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    try fixture.computer.tmp.dir.createDirPath(io, ".claude/downloads");
    fixture.pane.agent_card.install_options.expected_mb = 8;
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer(
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 4000000
        \\sleep 60
    ,
        \\$loaded = hold "$home_folder\.claude\downloads\claude-9.9.9" 4000000; Start-Sleep -Seconds 60
    );
    try fixture.waitFor(&harness, .{ .stage = .choose });
    try fixture.press(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.claude)]);
    try fixture.press(&harness, agent_card.primary_tag);
    var patience: Patience = .start(io, "the first half of the download");
    while (fixture.pane.agent_card.install.?.progress().arrived < 4_000_000) {
        try harness.settle(fixture, 1);
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try harness.settle(fixture, 3);
    try expectEqual(.installing, fixture.stage());
    try fixture.expectSays(&harness, &.{ "Installing Claude Code", "4 of about 8 MB" });
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "installing");
    try fixture.press(&harness, agent_card.cancel_tag);
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{ "nothing is left behind", "Try again" });
    try expect(!fixture.computer.exists(".claude/downloads/claude-9.9.9"));
}

// ─── Signing in ──────────────────────────────────────────────────────────────

test "agent card: a sign-in whose browser never opens has its whole link, a field for the code, and starts again" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false, .login = .code });
        }
        const fixture = try Fixture.create(computer, null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        // Whole, on lines a person can read, and handed over whole.
        try fixture.expectSays(&harness, &.{StandIn.linkOf(.claude)[0..200]});
        try fixture.expectClean(&harness);
        try fixture.press(&harness, agent_card.copy_link_tag);
        try expectEqualStrings(StandIn.linkOf(.claude), fixture.recorder.copied());
        try fixture.press(&harness, agent_card.open_link_tag);
        try expectEqualStrings(StandIn.linkOf(.claude), fixture.recorder.opened());

        // A wrong code ends it, and says what to do.
        try fixture.typeInto(&harness, agent_card.code_tag, "CODE-9999");
        try fixture.waitFor(&harness, .{ .stage = .trouble });
        try fixture.expectSays(&harness, &.{ "The sign-in ended before Claude Code knew your account", "Sign in again" });
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);

        // "Start again" is another run of it.
        const runs = try fixture.computer.signIns();
        try fixture.press(&harness, agent_card.again_tag);
        try fixture.waitFor(&harness, .link);
        try expectEqual(.signing_in, fixture.stage());
        try expectEqual(runs + 1, try fixture.computer.signIns());

        try fixture.typeInto(&harness, agent_card.code_tag, StandIn.code);
        try fixture.waitFor(&harness, .answers);
        // The code is nobody's to read afterwards.
        try expect(std.mem.allEqual(u8, &fixture.pane.agent_card.code, 0));
    }
}

test "agent card: an API key is another way in, goes to the CLI alone, and is not kept" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try fixture.press(&harness, agent_card_more.ways_tag);
    try fixture.waitForTag(&harness, sign_in_ways.wayTag("key"));
    try fixture.press(&harness, sign_in_ways.wayTag("key"));
    try expectEqual(.key, fixture.stage());
    try fixture.expectSays(&harness, &.{ "which pays by use", "zigame hands it to Codex, which keeps it" });
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "key");
    const secret = "sk-stand-in-0123456789";
    try fixture.typeInto(&harness, agent_card.key_tag, secret);
    try expect(std.mem.allEqual(u8, &fixture.pane.agent_card.key, 0));
    try fixture.waitFor(&harness, .answers);
    var buffer: [64]u8 = undefined;
    const got = try fixture.computer.tmp.dir.readFile(io, "key-codex", &buffer);
    try expectEqualStrings(secret, std.mem.trim(u8, got, " \r\n"));
    for (fixture.pane.convo.entries.items) |entry| switch (entry) {
        .system => |line| try expect(std.mem.find(u8, line.text, secret) == null),
        else => {},
    };
}

test "agent card: paying by use at the two others: a page of the maker's, and an account with a key" {
    inline for (.{
        // `asked`: one that comes with the program's own help. The list is whole then, and nothing in it moves any more.
        .{ .provider = Provider.claude, .way = "console", .asked = "console", .version = "2.1.357 (Claude Code)", .stage = StageName.signing_in, .says = "Go on in your browser" },
        .{ .provider = Provider.antigravity, .way = "key", .asked = "link", .version = "1.6.3", .stage = StageName.sign_in, .says = "modelProvider" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{@tagName(case.provider)});
        var harness = try openHarness(1);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(case.provider, .{ .version = case.version, .signed_in = false });
        }
        const fixture = try Fixture.create(computer, null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card_more.ways_tag);
        try fixture.waitForTag(&harness, sign_in_ways.wayTag(case.asked));
        try fixture.press(&harness, sign_in_ways.wayTag(case.way));
        try expectEqual(case.stage, fixture.stage());
        // The page's address comes when the CLI says it, and the card grows for it: not
        // while it is measured.
        if (case.stage == .signing_in) try fixture.waitFor(&harness, .link);
        try fixture.expectSays(&harness, &.{case.says});
        try fixture.expectClean(&harness);
    }
}

// ─── Waiting, and coming back ────────────────────────────────────────────────

test "agent card: Later folds it into the chat box, whose button brings it back into view" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .choose });
        try fixture.press(&harness, agent_card.later_tag);
        try expect(!try fixture.drawn(&harness, agent_card.card_tag));
        try fixture.expectSays(&harness, &.{ "First set up an agent", "Set up an agent" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "later");
        // It never comes back by itself.
        try harness.settle(fixture, 20);
        try expect(!try fixture.drawn(&harness, agent_card.card_tag));
        try fixture.press(&harness, chat_pane.model_pill_tag);
        try harness.settle(fixture, 4);
        try expect(try fixture.onScreen(&harness, agent_card.account_tags[0]));
    }
}

test "agent card: brought back over a talk, it is read from its title" {
    var harness = try openWide(column_width, 400, 1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    for (0..12) |_| {
        try fixture.pane.convo.appendUser("Make a red ball bounce on the ground");
        try fixture.pane.convo.appendAssistant("It bounces.");
    }
    try fixture.waitFor(&harness, .{ .stage = .choose });
    const card = &fixture.pane.agent_card;
    try card.apply(&fixture.pane, fixture.agent, .later);
    fixture.pane.stick_to_bottom = true;
    try harness.settle(fixture, 60);
    try expect(!try fixture.drawn(&harness, agent_card.card_tag));
    try card.apply(&fixture.pane, fixture.agent, .show);
    try harness.settle(fixture, 60);
    try harness.open();
    defer harness.close() catch {};
    defer fixture.draw();
    const at = dvui.tagGet(agent_card.card_tag) orelse return error.NotDrawn;
    const list = dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList;
    try expect(at.visible and at.rect.y >= list.rect.y - 1);
}

test "agent card: /setup_agent sets up another agent beside the one that works, and the chat goes on meanwhile" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false, .folder = "shelf" });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.installerBrings(.codex);
    try fixture.waitFor(&harness, .answers);
    try fixture.typeInto(&harness, chat_pane.composer_tag, "/setup_agent");
    try expectEqual(.list, fixture.stage());
    try fixture.expectSays(&harness, &.{ "Pick an agent", "Claude Code, by Anthropic: ready", "Codex, by OpenAI: not installed", "Ask anything" });
    // The card says it, so the line of an empty chat does not.
    try expectEqual(@as(usize, 0), try fixture.timesSaid(&harness, " is ready."));
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "list");
    // Later: nothing was missing, so nothing waits.
    try fixture.press(&harness, agent_card.later_tag);
    try expect(!try fixture.drawn(&harness, agent_card.card_tag));
    try expect(fixture.answers());

    try fixture.typeInto(&harness, chat_pane.composer_tag, "/setup_agent");
    try fixture.press(&harness, agent_card.agent_tags[@backingInt(Provider.codex)]);
    try expectEqual(.offer, fixture.stage());
    try expect(fixture.answers());
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expect(fixture.answers() and fixture.agent.provider == .claude);
    try fixture.computer.browserAnswers();
    try fixture.press(&harness, agent_card.primary_tag);
    var patience: Patience = .start(io, "the agent that was set up beside the other");
    while (fixture.agent.provider != .codex) {
        try harness.settle(fixture, 1);
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try fixture.waitFor(&harness, .answers);
}

test "agent card: what is put right outside zigame is found by Look again" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.codex, .{ .version = "codex-cli 0.30.0" });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{"Look again"});
    try fixture.computer.put(.codex, .{ .version = "codex-cli 0.180.0" });
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .answers);
}

test "agent card: one installed by hand after an installer that left nothing is asked to sign in by Look again" {
    for ([_]bool{ true, false }) |by_account| {
        errdefer std.debug.print("chosen by the account: {}\n", .{by_account});
        var harness = try openHarness(1);
        defer harness.deinit();
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        // It says that it is done, and the program is not where it goes.
        fixture.pane.agent_card.install_options.argv = try fixture.computer.installer("exit 0", "exit 0");
        try fixture.waitFor(&harness, .{ .stage = .choose });
        if (by_account) {
            try fixture.press(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.claude)]);
        } else {
            try fixture.press(&harness, agent_card.other_tag);
            try fixture.press(&harness, agent_card.agent_tags[@backingInt(Provider.claude)]);
        }
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .{ .stage = .trouble });
        try expectEqual(.not_found_after, (fixture.pane.agent_card.trouble orelse return error.NoTrouble).trouble);
        try fixture.expectSays(&harness, &.{"Look again"});

        // As new as after any install: nobody has signed in yet.
        try fixture.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false });
        try fixture.press(&harness, agent_card.primary_tag);
        try untilQuiet(fixture, &harness);
        try harness.settle(fixture, 6);
        try expect(try fixture.drawn(&harness, agent_card.card_tag));
        try expectEqual(.sign_in, fixture.stage());
        try fixture.expectSays(&harness, &.{"Sign in to Claude Code"});
        for ([_][]const u8{ "Agent not running", "Restart agent" }) |words| try expect(!try fixture.says(&harness, words));
    }
}

test "agent card: a CLI that ends at once over an option it does not know is too old, whatever its version says" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "1.0.2 (Claude Code)", .knows_editor = false, .folder = ".local/bin" });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{ "too old for zigame", "Update it" });
}

test "agent card: the keyboard's focus ring stays inside the list when its button is scrolled out of view" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        fixture.ring = true;
        // A conversation long enough to scroll the card well out of view.
        for (0..60) |_| try fixture.pane.convo.appendSystem("a note from earlier in the conversation, long enough to take a line of its own");
        try fixture.waitFor(&harness, .{ .stage = .choose });
        const button = agent_card.account_tags[0];
        for (0..40) |_| {
            try harness.open();
            const there = if (dvui.tagGet(button)) |found| dvui.focusedWidgetId() == found.id else false;
            if (!there) try harness.pressKey(.tab);
            fixture.draw();
            try harness.close();
            try harness.settle(fixture, 1);
            if (there) break;
        } else return error.NotReachable;
        for (0..60) |_| {
            try harness.open();
            const list = dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList;
            const found = dvui.tagGet(button) orelse return error.NoButton;
            // The card is the first thing in the chat, so it leaves at the top.
            const gone = found.rect.y + found.rect.h < list.rect.y;
            if (!gone) {
                try harness.moveTo(list.rect.x + 3, list.rect.center().y);
                try harness.wheel(-30);
            }
            fixture.draw();
            try harness.close();
            try harness.settle(fixture, 2);
            if (gone) break;
        } else return error.NeverScrolledOut;
        try harness.settle(fixture, 4);

        // The same frame with the keyboard on the button, and with it nowhere.
        try harness.open();
        const list_rect = (dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList).rect;
        fixture.draw();
        try harness.close();
        const focused = try harness.readback(allocator);
        defer allocator.free(focused);
        try harness.open();
        dvui.focusWidget(null, null, null);
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 3);
        const unfocused = try harness.readback(allocator);
        defer allocator.free(unfocused);
        const outside = differOutside(focused, unfocused, harness.width, list_rect);
        if (outside > 0) {
            std.debug.print("@{d}: the ring of a button scrolled out of the list changed {d} pixels outside it\n", .{ scale, outside });
            return error.RingOutsideItsScrollArea;
        }
    }
}

/// Pixels that differ between two readbacks outside `keep` (physical), past a small
/// tolerance per channel.
fn differOutside(before: []const u8, after: []const u8, width: u32, keep: dvui.Rect.Physical) usize {
    var count: usize = 0;
    for (0..before.len / 4) |index| {
        const x: f32 = @floatFromInt(index % width);
        const y: f32 = @floatFromInt(index / width);
        if (x >= keep.x and x < keep.x + keep.w and y >= keep.y and y < keep.y + keep.h) continue;
        for (before[index * 4 ..][0..4], after[index * 4 ..][0..4]) |was, is| if (@max(was, is) - @min(was, is) > 8) {
            count += 1;
            break;
        };
    }
    return count;
}

// ─── Beside the straight way ─────────────────────────────────────────────────

/// Frames until nothing of the card's own is under way.
fn untilQuiet(fixture: *Fixture, harness: *Harness) !void {
    for (0..4000) |_| {
        try harness.settle(fixture, 1);
        if (!fixture.pane.agent_card.works() and fixture.pane.agent_card.looker == null) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NeverQuiet;
}

pub const turn_done: agent_mod.Event = .{ .result = .{ .ok = true, .text = "Done", .num_turns = 1, .cost_usd = 0, .duration_ms = 5, .session_id = "setup-test" } };

test "agent card: Codex on a provider of the person's own can be talked to, whatever its sign-in status says" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        // `codex login status` knows OpenAI's account alone; the turn itself works.
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    }
    const fixture = try Fixture.create(computer, .codex);
    defer fixture.destroy();
    fixture.pane.check_sign_in_at_start = true;
    fixture.pane.settings_store = &fixture.settings;
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expect(fixture.agent.isRunning());
    // The doubt is the card's; the box takes a message as always and says nothing else.
    try expect(fixture.pane.mayAnswer());
    // The tour's words go by this.
    try expectEqual(.nothing, fixture.pane.agentNeed());
    try fixture.expectSays(&harness, &.{ "Sign in to Codex", "Codex says you're not signed in", "just write", "Ask anything" });
    // Its button is the model's name (the stand-in calls it "codex").
    try fixture.expectSays(&harness, &.{"codex"});
    try expect(!try fixture.says(&harness, "First sign in"));
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "says-signed-out");
    // Put away, the way to the sign-in is in the box, and its words stay.
    try fixture.press(&harness, agent_card.later_tag);
    try expect(!try fixture.drawn(&harness, agent_card.card_tag));
    try fixture.expectSays(&harness, &.{ "Ask anything", "Sign in" });
    try fixture.press(&harness, chat_pane.model_pill_tag);
    try harness.settle(fixture, 4);
    try expect(try fixture.onScreen(&harness, agent_card.primary_tag));
    // The pointer leaves the button, whose tooltip lies over the box.
    try harness.open();
    try harness.moveTo(1, 1);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 4);
    // Nothing under the card announces it as if it were well.
    try expect(!try fixture.says(&harness, "Codex CLI · MCP configured"));
    try fixture.typeInto(&harness, chat_pane.composer_tag, "make the ball bounce");
    try expect(fixture.pane.isBusy());
    try expect(fixture.pane.setupCardShown());
    // It answered: the card was wrong about it, and does not come back.
    try fixture.pane.foldEventForTest(turn_done);
    try harness.settle(fixture, 3);
    try expect(!try fixture.drawn(&harness, agent_card.card_tag));
    try expect(fixture.answers());

    // For good: not another day either, though the status still says the same.
    try fixture.reopen(.codex);
    try untilQuiet(fixture, &harness);
    try expect(!fixture.pane.setupNeeded());
    try fixture.waitFor(&harness, .answers);
    for (0..400) |_| {
        try harness.settle(fixture, 1);
        try expect(!fixture.pane.setupCardShown());
        if (fixture.pane.probe == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // Until a turn fails for want of a sign-in.
    fixture.pane.noteSignInFailed(.codex);
    try harness.settle(fixture, 3);
    try expectEqual(.sign_in, fixture.stage());
    try expect(fixture.pane.setupCardShown());
    // Now it is known, and the box says it too.
    try expect(!fixture.pane.mayAnswer());
    try expectEqual(.sign_in, fixture.pane.agentNeed());
    try fixture.expectSays(&harness, &.{ "Sign in to Codex", "First sign in to your agent" });
    try expect(!try fixture.says(&harness, "just write"));
    try fixture.reopen(.codex);
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
}

test "agent card: an agent that is signed out and has no other way to work is not started" {
    for (offered) |one| {
        if (one.provider == .codex) continue; // the test above
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var harness = try openHarness(1);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(one.provider, .{ .version = one.version, .signed_in = false });
        }
        const fixture = try Fixture.create(computer, one.provider);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try expectEqual(@as(u32, 0), fixture.agent.spawns);
        // Nor by Look again, while it is still signed out.
        try fixture.pane.agent_card.apply(&fixture.pane, fixture.agent, .look_again);
        try untilQuiet(fixture, &harness);
        try expectEqual(@as(u32, 0), fixture.agent.spawns);
        // Once it is signed in it starts.
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        try fixture.computer.browserAnswers();
        try fixture.waitFor(&harness, .answers);
    }
}

test "agent card: the trust card's answer starts a signed-out agent only when it can work so" {
    for (offered) |one| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var harness = try openHarness(1);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(one.provider, .{ .version = one.version, .signed_in = false });
        }
        const fixture = try Fixture.create(computer, one.provider);
        defer fixture.destroy();
        fixture.agent.trust = .pending;
        fixture.pane.trust_prompt = (try trust_card.Prompt.forProject(allocator, io, fixture.session.project.root, try fixture.computer.join("trusted.json"))) orelse return error.NoTrustCard;
        try untilQuiet(fixture, &harness);
        try expect(!fixture.agent.looking);
        try expectEqual(@as(u32, 0), fixture.agent.spawns);
        try fixture.pane.answerTrust(.trust);
        try harness.settle(fixture, 4);
        try expectEqual(one.provider == .codex, fixture.agent.spawns > 0);
        // The card is next, and once the person is signed in the agent runs.
        try expect(fixture.has(.{ .stage = .sign_in }));
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        try fixture.computer.browserAnswers();
        try fixture.waitFor(&harness, .answers);
    }
}

test "agent card: Restart agent starts one that was signed out meanwhile only when it can work so" {
    for (offered) |one| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var harness = try openHarness(1);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            try computer.put(one.provider, .{ .version = one.version });
        }
        // Nobody chose an agent for this project: the one that works is used.
        const fixture = try Fixture.create(computer, null);
        defer fixture.destroy();
        try fixture.waitFor(&harness, .answers);
        try expectEqual(one.provider, fixture.agent.provider);

        // It ended and is signed in: it runs again, and no card comes.
        fixture.agent.stop();
        var before = fixture.agent.spawns;
        try fixture.press(&harness, chat_composer.restart_tag);
        if (fixture.pane.agent_card.isStartingAgain()) try expect(!try fixture.drawn(&harness, chat_composer.restart_tag));
        try fixture.waitFor(&harness, .answers);
        try expectEqual(before + 1, fixture.agent.spawns);

        // Signed out elsewhere, while another one came that works: this one is meant.
        fixture.agent.stop();
        before = fixture.agent.spawns;
        const other = offered[if (one.provider == .claude) 1 else 0];
        try fixture.computer.put(other.provider, .{ .version = other.version });
        fixture.computer.signOut(one.provider);
        try fixture.press(&harness, chat_composer.restart_tag);
        try untilQuiet(fixture, &harness);
        try harness.settle(fixture, 4);
        try expectEqual(one.provider, fixture.agent.provider);
        try expect(fixture.has(.{ .stage = .sign_in }));
        try expectEqual(before + @intFromBool(one.provider == .codex), fixture.agent.spawns);

        // Signed in elsewhere since, the card goes with the restart (a script error offers it too).
        fixture.agent.stop();
        before = fixture.agent.spawns;
        try fixture.computer.signIn(one.provider);
        try fixture.pane.applyLive(fixture.agent, .restart);
        try untilQuiet(fixture, &harness);
        try harness.settle(fixture, 4);
        // Looked at, not waited for: a card that stands now stays.
        try expect(fixture.has(.answers) and !fixture.pane.setupCardShown());
        try expectEqual(before + 1, fixture.agent.spawns);
    }
}

test "agent card: picking an agent that is signed out starts it only when it can work so" {
    for (offered[1..]) |one| {
        // Signed in elsewhere since the last look, it is simply used.
        for ([_]bool{ false, true }) |signed_in_since| {
            errdefer std.debug.print("{s}, signed in since: {}\n", .{ @tagName(one.provider), signed_in_since });
            var harness = try openHarness(1);
            defer harness.deinit();
            var computer = try StandIn.init();
            {
                errdefer computer.deinit();
                try computer.put(.claude, .{ .version = offered[0].version });
                try computer.put(one.provider, .{ .version = one.version, .signed_in = false });
            }
            const fixture = try Fixture.create(computer, .claude);
            defer fixture.destroy();
            try fixture.waitFor(&harness, .answers);
            const before = fixture.agent.spawns;
            if (signed_in_since) try fixture.computer.signIn(one.provider);
            try fixture.pane.applyLive(fixture.agent, .{ .switch_provider = one.provider });
            try untilQuiet(fixture, &harness);
            try harness.settle(fixture, 4);
            try expectEqual(one.provider, fixture.agent.provider);
            // Looked at, not waited for: what does not come by itself now never does.
            try expect(fixture.has(if (signed_in_since) .answers else .{ .stage = .sign_in }));
            try expectEqual(signed_in_since or one.provider == .codex, fixture.agent.spawns > before);
        }
    }
}

test "agent card: an agent at work is not stopped when the other one is set up, and Use changes over afterwards" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .folder = "shelf" });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer(
        "while [ ! -e \"$home_folder/go\" ]; do sleep 0.05; done\ncp \"$home_folder/shelf/codex\" \"$home_folder/bin/codex\"",
        "while (-not (Test-Path \"$home_folder\\go\")) { Start-Sleep -Milliseconds 50 }; Copy-Item \"$home_folder\\shelf\\codex.cmd\" \"$home_folder\\bin\\codex.cmd\"",
    );
    try fixture.waitFor(&harness, .answers);
    try fixture.typeInto(&harness, chat_pane.composer_tag, "/setup_agent");
    try fixture.press(&harness, agent_card.agent_tags[@backingInt(Provider.codex)]);
    try fixture.press(&harness, agent_card.primary_tag);
    try expectEqual(.installing, fixture.stage());
    // The chat goes on meanwhile.
    try fixture.typeInto(&harness, chat_pane.composer_tag, "make the ball bounce");
    try expect(fixture.pane.isBusy() and fixture.agent.provider == .claude);
    try fixture.computer.write("go", "");
    try untilQuiet(fixture, &harness);
    try harness.settle(fixture, 5);
    try expect(fixture.agent.provider == .claude and fixture.agent.isRunning() and fixture.pane.isBusy());
    try fixture.waitFor(&harness, .{ .stage = .ready });
    try fixture.expectSays(&harness, &.{ "Codex is ready", "still at work", "Use Codex" });
    try fixture.expectClean(&harness);
    try fixture.picture(&harness, "ready-beside");
    // Its turn is not over: the button waits for that.
    try fixture.press(&harness, agent_card.primary_tag);
    try expectEqual(.claude, fixture.agent.provider);
    try fixture.pane.foldEventForTest(turn_done);
    try harness.settle(fixture, 3);
    try fixture.expectSays(&harness, &.{"You can change over now"});
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .answers);
    try expectEqual(.codex, fixture.agent.provider);
}

test "agent card: /setup_agent and /login do not throw away an install that is under way" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer("sleep 60", "Start-Sleep 60");
    try fixture.waitFor(&harness, .{ .stage = .choose });
    try fixture.press(&harness, agent_card.account_tags[0]);
    try fixture.press(&harness, agent_card.primary_tag);
    try expectEqual(.installing, fixture.stage());
    const card = &fixture.pane.agent_card;
    const one = card.install.?;
    try fixture.typeInto(&harness, chat_pane.composer_tag, "/setup_agent");
    try card.apply(&fixture.pane, fixture.agent, .{ .pick = .codex });
    try card.apply(&fixture.pane, fixture.agent, .{ .sign_in = .codex });
    try harness.settle(fixture, 3);
    try expectEqual(.installing, fixture.stage());
    try expect(card.install.? == one and one.ended == null);
}

test "agent card: /login on one that works, stopped again, changes nothing about it" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .answers);
    try fixture.typeInto(&harness, chat_pane.composer_tag, "/login");
    try fixture.waitFor(&harness, .link);
    try fixture.press(&harness, agent_card.cancel_tag);
    try harness.settle(fixture, 4);
    try expectEqual(.sign_in, fixture.stage());
    try expect(fixture.agent.isRunning());
    // It is signed in: neither the card nor the box says otherwise.
    try fixture.expectSays(&harness, &.{ "Sign in to Claude Code", "Ask anything" });
    try expect(!try fixture.says(&harness, "not signed in") and !try fixture.says(&harness, "First sign in"));
    // Later is the end of it, with nothing left waiting in the box.
    try fixture.press(&harness, agent_card.later_tag);
    try expect(fixture.answers());
    try fixture.expectSays(&harness, &.{ "Claude Code is ready.", "Default model" });
}

test "agent card: a sign-in that failed is not called ready over credentials that ran out" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        // `auth status` reads what is on the disk; the page was closed.
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .login = .refused });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .answers);
    // A turn said that the login ran out.
    fixture.pane.noteSignInFailed(.claude);
    try harness.settle(fixture, 4);
    try expectEqual(.sign_in, fixture.stage());
    try fixture.press(&harness, agent_card.primary_tag);
    try untilQuiet(fixture, &harness);
    try expectEqual(.trouble, fixture.stage());
    try expectEqual(.sign_in_ended, (fixture.pane.agent_card.trouble orelse return error.NoTrouble).trouble);
    try expect(fixture.pane.setupCardShown());
}

test "agent card: Cancel a moment after it was done does not say that nothing was installed" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    try fixture.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .folder = "shelf" });
    try fixture.installerBrings(.claude);
    try fixture.waitFor(&harness, .{ .stage = .choose });
    const card = &fixture.pane.agent_card;
    try card.apply(&fixture.pane, fixture.agent, .{ .install = .claude });
    // It ends between two frames.
    for (0..2000) |_| {
        if (card.install.?.process.?.snapshotStatus().status != .running) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try card.apply(&fixture.pane, fixture.agent, .cancel);
    try fixture.waitFor(&harness, .answers);
}

test "agent card: an install that had put the program in its place before Cancel is told as it is" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const fixture = try Fixture.create(try .init(), null);
    defer fixture.destroy();
    try fixture.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false, .folder = "shelf" });
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer(
        "cp \"$home_folder/shelf/claude\" \"$home_folder/bin/claude\"; echo x > \"$home_folder/there\"; sleep 60",
        "Copy-Item \"$home_folder\\shelf\\claude.cmd\" \"$home_folder\\bin\\claude.cmd\"; Set-Content \"$home_folder\\there\" x; Start-Sleep 60",
    );
    try fixture.waitFor(&harness, .{ .stage = .choose });
    const card = &fixture.pane.agent_card;
    try card.apply(&fixture.pane, fixture.agent, .{ .install = .claude });
    for (0..6000) |_| {
        if (fixture.computer.exists("there")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    } else return error.NothingCame;
    try card.apply(&fixture.pane, fixture.agent, .cancel);
    try untilQuiet(fixture, &harness);
    try expectEqual(.sign_in, fixture.stage());
}

test "agent card: Look again shows that it looks, and a program that never answers has a sentence" {
    if (is_windows) return error.SkipZigTest;
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        computer.answer_limit_ms = 3000;
        try computer.write("bin/codex", "#!/bin/sh\n[ -e \"$0.slow\" ] && exec sleep 60\necho 'codex-cli 0.30.0'\n");
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.computer.write("bin/codex.slow", "");
    try fixture.press(&harness, agent_card.primary_tag);
    try expect(fixture.pane.agent_card.looker != null);
    try expectEqual(.looking, fixture.stage());
    try fixture.expectSays(&harness, &.{"One moment"});
    try fixture.picture(&harness, "looking-again");
    try untilQuiet(fixture, &harness);
    try expectEqual(.no_answer, (fixture.pane.agent_card.trouble orelse return error.NoTrouble).trouble);
    try fixture.expectSays(&harness, &.{ "it does not answer", "Look again" });
}

test "agent card: the proxy the system names reaches the turns of every agent, not its install alone" {
    if (is_windows) return error.SkipZigTest;
    for ([_]struct { provider: Provider, version: []const u8, account: []const u8 }{
        .{ .provider = .claude, .version = "2.1.357 (Claude Code)", .account = "{\"loggedIn\": true}" },
        .{ .provider = .antigravity, .version = "1.6.3", .account = "Signed in" },
    }) |one| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        program_path.forget();
        defer program_path.forget();
        var harness = try openHarness(1);
        defer harness.deinit();
        var computer = try StandIn.init();
        {
            errdefer computer.deinit();
            computer.proxy = .{ .address = "http://proxy.example:8080", .past = "gateway.example" };
            var name: [32]u8 = undefined;
            try computer.write(try std.fmt.bufPrint(&name, "bin/{s}", .{stand_ins.nameOf(one.provider)}), try std.fmt.allocPrint(computer.arena.allocator(),
                \\#!/bin/sh
                \\case "$*" in
                \\  --version) echo '{s}'; exit 0 ;;
                \\  'auth status'*|'login --status'*) echo '{s}'; exit 0 ;;
                \\esac
                \\printf '%s' "${{HTTPS_PROXY:-none}} past ${{NO_PROXY:-none}}" > '{s}/turns.half'
                \\mv '{s}/turns.half' '{s}/turns'
                \\while read line; do :; done
                \\
            , .{ one.version, one.account, computer.path, computer.path, computer.path }));
        }
        const fixture = try Fixture.create(computer, one.provider);
        defer fixture.destroy();
        for (0..2000) |_| {
            try harness.settle(fixture, 1);
            if (fixture.computer.exists("turns")) break;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        var turns: [128]u8 = undefined;
        try expectEqualStrings("http://proxy.example:8080 past localhost,127.0.0.1,::1,gateway.example", try fixture.computer.tmp.dir.readFile(io, "turns", &turns));
    }
}

test "agent card: a broken Antigravity CLI makes room for the new one" {
    var harness = try openHarness(1);
    defer harness.deinit();
    const folder = if (is_windows) "AppData/Local/agy/bin" else ".local/bin";
    const name = stand_ins.nameOf(.antigravity);
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.antigravity, .{ .version = "", .broken = true, .folder = folder });
        try computer.put(.antigravity, .{ .version = "1.6.3", .folder = "shelf" });
    }
    const fixture = try Fixture.create(computer, .antigravity);
    defer fixture.destroy();
    const arena = fixture.computer.arena.allocator();
    // Its maker's installer touches nothing that it finds, and says that all is well.
    fixture.pane.agent_card.install_options.argv = try fixture.computer.installer(
        try std.fmt.allocPrint(arena, "[ -e \"$home_folder/{s}/{s}\" ] && exit 0\ncp \"$home_folder/shelf/{s}\" \"$home_folder/{s}/{s}\"", .{ folder, name, name, folder, name }),
        try std.fmt.allocPrint(arena, "if (Test-Path \"$home_folder/{s}/{s}\") {{ exit 0 }}; Copy-Item \"$home_folder/shelf/{s}\" \"$home_folder/{s}/{s}\"", .{ folder, name, name, folder, name }),
    );
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectSays(&harness, &.{"Install it again"});
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .answers);
}

test "agent card: the sign-in runs beside the agent's program, never in the project's folder" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false });
    }
    const fixture = try Fixture.create(computer, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .link);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const at = std.mem.trim(u8, try fixture.computer.tmp.dir.readFile(io, "sign-ins-at", &buffer), " \r\n");
    errdefer std.debug.print("it ran in {s}\n", .{at});
    try expectEqualStrings("bin", std.fs.path.basename(at));
}

test "agent card: in a chat too low for the card each step begins at its title" {
    for (scales) |scale| {
        var harness = try openWide(Shell.chat_min_width, 330, scale);
        defer harness.deinit();
        const fixture = try Fixture.create(try .init(), null);
        defer fixture.destroy();
        try fixture.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false, .folder = "shelf" });
        try fixture.installerBrings(.claude);
        try fixture.waitFor(&harness, .{ .stage = .choose });
        try passTime(fixture, &harness);
        try expectFromItsTitle(fixture, &harness);
        try fixture.press(&harness, agent_card.account_tags[@backingInt(setup_offers.Account.claude)]);
        try passTime(fixture, &harness);
        try expectFromItsTitle(fixture, &harness);
        // Install is under the fold: the wheel brings it, and the next step begins at its own title.
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try passTime(fixture, &harness);
        try expectFromItsTitle(fixture, &harness);
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        // It grew by its link: that moves nothing.
        try passTime(fixture, &harness);
        try expectFromItsTitle(fixture, &harness);
        // Scrolled down, and asked for from the chat box.
        try fixture.scrollTo(&harness, agent_card.again_tag);
        try fixture.pane.agent_card.apply(&fixture.pane, fixture.agent, .show);
        try harness.settle(fixture, 4);
        try expectFromItsTitle(fixture, &harness);
    }
}

/// Two seconds of frames: long past the moment in which a chat that is at its end begins to
/// follow it again.
fn passTime(fixture: *Fixture, harness: *Harness) !void {
    for (0..40) |_| {
        fixture.ctx.now += 0.05;
        try harness.settle(fixture, 1);
    }
}

/// The card's top is where the list's is: its title is what is read first.
fn expectFromItsTitle(fixture: *Fixture, harness: *Harness) !void {
    try harness.open();
    defer harness.close() catch {};
    defer fixture.draw();
    const card = dvui.tagGet(agent_card.card_tag) orelse return error.NoCard;
    const list = dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList;
    const down = (card.rect.y - list.rect.y) / harness.scale;
    if (down > -1 and down < 24) return;
    std.debug.print("@{d}: at {s} the card begins {d:.1} px under the list's top\n", .{ harness.scale, @tagName(fixture.stage()), down });
    return error.NotFromItsTitle;
}
