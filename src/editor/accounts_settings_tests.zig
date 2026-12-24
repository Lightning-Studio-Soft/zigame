//! **Settings → Coding agents**, clicked through on a computer made of stand-ins: every
//! account with how it stands, signing in and out, adding, changing and removing one.
//! Measured and drawn at 1.0 and 1.75.
const std = @import("std");
const account_form = @import("account_form.zig");
const account_look = @import("../agent/account_look.zig");
const accounts = @import("../agent/accounts.zig");
const accounts_settings = @import("accounts_settings.zig");
const chat_pane = @import("chat_pane.zig");
const compact_tests = @import("settings_compact_tests.zig");
const harness_mod = @import("pane_test_harness.zig");
const settings_sheet = @import("settings_sheet.zig");
const sign_in_panel = @import("sign_in_panel.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const ui_dump = @import("ui_dump.zig");
const Patience = @import("../harness/patience.zig").Patience;
const Shell = @import("shell.zig").Shell;
const StandIn = @import("../agent/setup_stand_ins.zig").StandIn;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The editor's own window with Settings open on the page, over a scratch computer.
const Page = struct {
    computer: StandIn,
    fixture: compact_tests.Fixture,
    harness: *harness_mod.Harness,
    recorder: chat_pane.LinkRecorder = .{},

    /// Claude signed in, its account Work signed out, Codex signed out, the third not there.
    fn init(self: *Page, harness: *harness_mod.Harness) !void {
        self.* = .{ .computer = try StandIn.init(), .fixture = undefined, .harness = harness };
        errdefer self.computer.deinit();
        try self.computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        try self.computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
        const place: accounts.Place = .{ .folder = try self.computer.join("settings"), .home = self.computer.path };
        const saved = try accounts.save(allocator, io, place, .{ .agent = .claude, .name = "Work", .folder = "~/.claude-work", .variables = &.{.{ .name = "TOKEN", .value = "marker-of-a-secret", .secret = true }} });
        allocator.free(saved.done);
        self.fixture = try compact_tests.Fixture.init(harness);
        errdefer self.fixture.deinit();
        const section = self.shown();
        section.options = try self.computer.options();
        section.test_place = place;
        try self.fixture.settle(4);
        self.fixture.preview.openSettings();
        self.fixture.preview.settings_sheet.go(.agent, self.fixture.session, allocator);
        try self.waitForLook();
    }

    fn deinit(self: *Page) void {
        self.fixture.deinit();
        self.computer.deinit();
    }

    fn shown(self: *Page) *accounts_settings.Section {
        return &self.fixture.preview.settings_sheet.agent_page.accounts;
    }

    fn panel(self: *Page) *sign_in_panel.Panel {
        const one = self.shown().open.panel;
        one.recorder = &self.recorder;
        return one;
    }

    /// The accounts as the page has them, once nothing is being looked at.
    fn waitForLook(self: *Page) !void {
        var patience: Patience = .start(io, "the look at every account");
        while (self.shown().asked != null or self.shown().found == null) {
            try self.fixture.settle(1);
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try self.fixture.settle(4);
    }

    fn waitForEnd(self: *Page) !void {
        var patience: Patience = .start(io, "the end of the sign-in");
        while (self.panel().step != .ended) {
            try self.fixture.settle(1);
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try self.waitForLook();
    }

    fn standing(self: *Page, id: []const u8) ?*const account_look.Standing {
        for (self.shown().found.?.all) |*one| if (std.mem.eql(u8, one.id, id)) return one;
        return null;
    }

    fn press(self: *Page, tag: []const u8) !void {
        self.fixture.preview.settings_sheet.agent_page.scroll.scrollToOffset(.vertical, 0);
        try self.fixture.settle(3);
        try self.fixture.click(tag);
    }

    fn typeInto(self: *Page, tag: []const u8, text: []const u8) !void {
        try self.press(tag);
        try self.harness.open();
        try self.harness.typeText(text);
        self.fixture.draw();
        try self.harness.close();
        try self.fixture.settle(3);
    }

    fn expectSays(self: *Page, needles: []const []const u8) !void {
        var lint = try self.harness.lintUi(&self.fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (needles) |needle| {
            const there = for (lint.dump.frame.widgets) |widget| {
                if (std.mem.find(u8, widget.text, needle) != null) break true;
            } else false;
            if (!there) {
                std.debug.print("@{d}: the page does not say \"{s}\"\n", .{ self.harness.scale, needle });
                return error.NotSaid;
            }
        }
        // Never a secret, whatever is on the page.
        for (lint.dump.frame.widgets) |widget| try expect(std.mem.find(u8, widget.text, "marker-of-a-secret") == null);
    }

    fn expectClean(self: *Page, name: []const u8) !void {
        var lint = try self.harness.lintUi(&self.fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!settings_sheet.isOwnSource(finding.src_file)) continue;
            std.debug.print("accounts, {s} @{d}: {s}:{d} {s}: {s}\n", .{ name, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        // A picture is drawn, and the blur under the sheet shows from the second frame on.
        self.harness.drawn = true;
        defer self.harness.drawn = false;
        try self.fixture.settle(2);
        const pixels = try self.harness.readback(allocator);
        defer allocator.free(pixels);
        var path: [128]u8 = undefined;
        try ui_dump.writeShot(allocator, .{ .width = self.harness.width, .height = self.harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/accounts-{s}-{d}.png", .{ name, self.harness.scale }));
        try expectEqual(@as(usize, 0), ours);
    }
};

fn openHarness(scale: f32) !harness_mod.Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * scale), @intFromFloat(900 * scale));
    harness.scale = scale;
    return harness;
}

test "coding agents page: every account with how it stands, and one form or panel at a time" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var page: Page = undefined;
        try page.init(&harness);
        defer page.deinit();
        // Claude Code, Work, Codex, Gemini CLI, Antigravity CLI.
        try expectEqual(@as(usize, 5), page.shown().found.?.all.len);
        try page.expectSays(&.{ "Ready", "Not signed in", "Folder ~/.claude-work", "Sets TOKEN", "Work", "Codex", "Gemini CLI", "Antigravity CLI", "Not installed" });
        try page.expectClean("page");
        // Signed in: Sign out. Signed out: Sign in. Not there: neither. As found: nothing to remove.
        const tags = harness.window().tags;
        try expect(tags.get(accounts_settings.sign_out_tags[0]) != null and tags.get(accounts_settings.sign_in_tags[0]) == null);
        try expect(tags.get(accounts_settings.sign_in_tags[1]) != null and tags.get(accounts_settings.remove_tags[1]) != null);
        try expect(tags.get(accounts_settings.sign_in_tags[2]) != null and tags.get(accounts_settings.remove_tags[2]) == null);
        for ([_]usize{ 3, 4 }) |row| try expect(tags.get(accounts_settings.sign_in_tags[row]) == null and tags.get(accounts_settings.sign_out_tags[row]) == null);
        // Not there: "Set up", and only there.
        for (0..5) |row| try expectEqual(row >= 3, tags.get(accounts_settings.set_up_tags[row]) != null);

        try page.press(accounts_settings.change_tags[1]);
        try page.expectSays(&.{ "Set. Type a new one to replace it", "Config folder" });
        try page.expectClean("change");
        // What is typed over it is on the screen for nobody, and in no dump of it.
        try page.typeInto(account_form.variable_value_tags[0], "marker-of-a-secret");
        try expectEqualStrings("marker-of-a-secret", std.mem.sliceTo(&page.shown().open.form.variables[0].value, 0));
        try page.expectSays(&.{"Config folder"});
        var dump: std.Io.Writer.Allocating = .init(allocator);
        defer dump.deinit();
        try harness.dumpUi(&page.fixture, &dump.writer, .json);
        try expect(std.mem.find(u8, dump.written(), "marker-of-a-secret") == null);
        try page.press(accounts_settings.add_tags[@backingInt(@import("../agent/api.zig").Provider.codex)]);
        try expect(page.shown().open.form.agent == .codex and !page.shown().open.form.isChange());
        // The page left: what was typed goes.
        page.fixture.preview.settings_sheet.go(.appearance, page.fixture.session, allocator);
        try page.fixture.settle(3);
        try expect(page.shown().open == .nothing);
    }
}

test "coding agents page: one of twelve accounts is found by typing, whatever agent it is of" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var page: Page = undefined;
        try page.init(&harness);
        defer page.deinit();
        // Five are read at a glance.
        try expect(harness.window().tags.get(accounts_settings.search_tag) == null);
        for ([_][]const u8{ "Amber", "Birch", "Cedar", "Dune", "Ember", "Fjord", "Grove" }, 0..) |name, index| {
            const saved = try accounts.save(allocator, io, page.shown().test_place.?, .{ .agent = if (index % 2 == 0) .claude else .codex, .name = name, .folder = "~/.another" });
            allocator.free(saved.done);
        }
        try page.fixture.settle(2);
        try page.waitForLook();
        try expectEqual(@as(usize, 12), page.shown().found.?.all.len);
        try page.expectClean("twelve");

        try page.typeInto(accounts_settings.search_tag, "DUNE");
        const tags = harness.window().tags;
        try expect(tags.get(accounts_settings.change_tags[0]) != null and tags.get(accounts_settings.change_tags[1]) == null);
        try page.expectSays(&.{ "Dune", "Codex" });
        try page.expectClean("found");
        // What stands open stays, whatever is typed next.
        try page.press(accounts_settings.change_tags[0]);
        try expect(page.shown().open.form.agent == .codex);
        page.shown().search.set("nobody");
        try page.fixture.settle(3);
        try page.expectSays(&.{ "Dune", "Config folder" });
        page.shown().forget();
        try page.fixture.settle(3);
        try page.expectSays(&.{"No account matches"});
        // Esc brings them back before it closes Settings.
        try harness.open();
        try harness.pressKey(.escape);
        page.fixture.draw();
        try harness.close();
        try page.fixture.settle(3);
        try expect(page.fixture.preview.settings_sheet.open);
        try expect(harness.window().tags.get(accounts_settings.change_tags[11]) != null);
    }
}

test "coding agents page: Set up closes Settings, and the chat has the rest" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var page: Page = undefined;
        try page.init(&harness);
        defer page.deinit();
        // The first of the two that aren't there: Gemini CLI.
        try page.press(accounts_settings.set_up_tags[3]);
        const preview = &page.fixture.preview;
        try expect(!preview.settings_sheet.open);
        try expect(preview.set_up_request == .gemini);
        var chat = try chat_pane.ChatPane.initDemo(allocator, page.fixture.session);
        defer chat.deinit();
        Shell.handOverSheets(&chat, preview);
        // The scripted demo has nobody to set up, and says so. What a real chat does with it
        // is in `agent_card_more_tests.zig`.
        const said = for (chat.convo.entries.items) |entry| {
            if (entry == .system and std.mem.find(u8, entry.system.text, "no agent to set up") != null) break true;
        } else false;
        try expect(said);
        // Asked once.
        try expect(preview.takeSetUpRequest() == null);
    }
}

test "coding agents page: what is said about an agent that isn't there names no command" {
    var buffer: [640]u8 = undefined;
    const usual: account_look.Standing = .{ .provider = .codex, .id = "codex", .name = "Codex", .account = null, .condition = .missing };
    try expectEqualStrings("Not installed.", accounts_settings.helpOf(&buffer, &usual, true));
    // No chat is there to bring the card.
    try expectEqualStrings("Not installed. Open a project to set it up.", accounts_settings.helpOf(&buffer, &usual, false));
    var old = usual;
    old.condition = .too_old;
    old.version = "0.30.0";
    try expectEqualStrings("Too old, 0.30.0.", accounts_settings.helpOf(&buffer, &old, true));
    old.condition = .signed_out;
    try expectEqualStrings("Not signed in, 0.30.0.", accounts_settings.helpOf(&buffer, &old, false));
}

test "coding agents page: in with the maker's page, and out again" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var page: Page = undefined;
        try page.init(&harness);
        defer page.deinit();
        const before = accounts.signInCount();
        // The account Work, in its own folder.
        try page.press(accounts_settings.sign_in_tags[1]);
        // With the recorder in it, nothing reaches a browser or the clipboard.
        _ = page.panel();
        var patience: Patience = .start(io, "the maker's page");
        while (harness.window().tags.get(sign_in_panel.link_tag) == null) {
            try page.fixture.settle(1);
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try page.fixture.settle(3);
        try page.expectSays(&.{ "Go on in your browser", "claude auth login", "Set its secret variables there yourself" });
        try page.expectClean("sign-in");
        try page.press(sign_in_panel.copy_link_tag);
        try expectEqualStrings(StandIn.linkOf(.claude), page.recorder.copied());
        try page.computer.browserAnswers();
        try page.waitForEnd();
        try page.expectSays(&.{"Work is signed in."});
        try page.expectClean("signed-in");
        try expectEqual(.ready, page.standing("claude-2").?.condition.?);
        try expect(page.computer.exists(".claude-work/signed-in"));
        try expect(accounts.signInCount() > before);

        try page.press(sign_in_panel.close_tag);
        try page.waitForLook();
        try page.press(accounts_settings.sign_out_tags[1]);
        try page.waitForEnd();
        try page.expectSays(&.{"Work is signed out."});
        try expectEqual(.signed_out, page.standing("claude-2").?.condition.?);
        // The usual one is as it was.
        try expectEqual(.ready, page.standing("claude").?.condition.?);
    }
}

test "coding agents page: an account with another's folder says so, and does not sign that one out" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var page: Page = undefined;
    try page.init(&harness);
    defer page.deinit();
    const saved = try accounts.save(allocator, io, page.shown().test_place.?, .{ .agent = .claude, .name = "Quiet", .variables = &.{.{ .name = "DISABLE_TELEMETRY", .value = "1" }} });
    allocator.free(saved.done);
    try page.fixture.settle(2);
    try page.waitForLook();
    try expectEqual(.ready, page.standing("claude-3").?.condition.?);
    try page.expectSays(&.{"Same folder and sign-in as Claude Code."});
    // Claude Code, Work, Quiet.
    const tags = harness.window().tags;
    try expect(tags.get(accounts_settings.sign_out_tags[0]) != null and tags.get(accounts_settings.sign_out_tags[2]) == null);
    try expect(tags.get(accounts_settings.change_tags[2]) != null);
}

test "coding agents page: an account is added, changed and taken out, and its folder stays" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var page: Page = undefined;
    try page.init(&harness);
    defer page.deinit();
    try page.press(accounts_settings.add_tags[@backingInt(@import("../agent/api.zig").Provider.codex)]);
    try page.typeInto(account_form.name_tag, "Studio");
    // A name alone would be Codex's own account once more: said at the folder.
    try page.press(account_form.save_tag);
    try page.expectSays(&.{"it would be the same account again"});
    try expect(page.shown().open == .form);
    try page.typeInto(account_form.folder_tag, "~/.codex-studio");
    // A key is hidden as soon as its name says so; what the person unticks stays.
    for ([_][]const u8{ "STUDIO_KEY", "STUDIO_KEYBOARD", "LAYOUT_TOKEN" }, 0..) |name, index| {
        try page.press(account_form.add_variable_tag);
        try page.typeInto(account_form.variable_name_tags[index], name);
    }
    const typed = &page.shown().open.form.variables;
    try expect(typed[0].secret and !typed[1].secret and typed[2].secret);
    try page.press(account_form.variable_secret_tags[2]);
    try page.typeInto(account_form.variable_value_tags[2], "narrow");
    try expect(!typed[2].secret);
    try page.typeInto(account_form.variable_value_tags[0], "marker-of-a-secret");
    try page.expectSays(&.{"Variables"});
    try page.press(account_form.save_tag);
    try page.waitForLook();
    try expect(page.standing("codex-2").?.account.?.variables[0].secret);
    try expect(page.shown().open == .nothing);
    try expectEqualStrings("Studio", page.standing("codex-2").?.name);
    try page.computer.tmp.dir.createDirPath(io, ".codex-studio");

    // Its row is the one after Codex's own.
    try page.press(accounts_settings.remove_tags[3]);
    try page.expectSays(&.{"Its secrets go, its folder and its conversations stay."});
    try page.expectClean("remove");
    try page.press(accounts_settings.remove_no_tag);
    try expect(page.standing("codex-2") != null);
    try page.press(accounts_settings.remove_tags[3]);
    try page.press(accounts_settings.remove_yes_tag);
    try page.waitForLook();
    try expect(page.standing("codex-2") == null);
    try expect(page.computer.exists(".codex-studio"));
}
