//! The agent picker of a person with two accounts at one agent, on a computer made of
//! stand-ins: a button for each, a question before a conversation is left behind, and the
//! models they named.
const std = @import("std");
const account_choice = @import("account_choice.zig");
const accounts = @import("../agent/accounts.zig");
const card_tests = @import("agent_card_tests.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const ds = @import("dvui_ds");
const picker_accounts = @import("picker_accounts.zig");
const session_accounts_tests = @import("session_accounts_tests.zig");
const Harness = @import("pane_test_harness.zig").Harness;
const StandIn = @import("../agent/setup_stand_ins.zig").StandIn;

const state_file = @import("../agent/state_file.zig").state_file;
const Fixture = card_tests.Fixture;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Claude Code with the person's own account and another, Work, both signed in.
fn twoAccounts() !*Fixture {
    var computer = try StandIn.init();
    var place: accounts.Place = .none;
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        place = .{ .folder = try computer.join("settings"), .home = computer.path };
        const saved = try accounts.save(allocator, io, place, .{ .agent = .claude, .name = "Work", .folder = "~/.claude-work", .models = &.{"claude-of-the-studio"} });
        allocator.free(saved.done);
        try computer.tmp.dir.createDirPath(io, ".claude-work");
        try computer.tmp.dir.writeFile(io, .{ .sub_path = ".claude-work/signed-in", .data = "ok" });
    }
    return Fixture.createIn(computer, null, place);
}

/// Codex with the person's own account and another, Work, both signed out.
fn twoSignedOut() !*Fixture {
    var computer = try StandIn.init();
    var place: accounts.Place = .none;
    {
        errdefer computer.deinit();
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
        place = .{ .folder = try computer.join("settings"), .home = computer.path };
        const saved = try accounts.save(allocator, io, place, .{ .agent = .codex, .name = "Work", .folder = "~/.codex-work" });
        allocator.free(saved.done);
        try computer.tmp.dir.createDirPath(io, ".codex-work");
    }
    return Fixture.createIn(computer, null, place);
}

fn click(fixture: *Fixture, harness: *Harness, tag: []const u8) !void {
    try harness.open();
    errdefer harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 4);
}

test "agent picker: a button for each account, and a question before the conversation is left" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try card_tests.openWide(900, 700, scale);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try fixture.waitFor(&harness, .answers);
        const buttons = ds.chat.agentPickerProviderTags;

        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 6);
        // Claude Code, Work, Codex, Gemini CLI, Antigravity CLI.
        try expect(try fixture.drawn(&harness, buttons[4]));
        try expect(!try fixture.drawn(&harness, buttons[5]));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "picker");
        // Nothing was said yet: it changes at once.
        try click(fixture, &harness, buttons[1]);
        try fixture.waitFor(&harness, .answers);
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude) orelse "the usual one");
        try fixture.expectSays(&harness, &.{"Using Work."});

        // The person's own model is in the list of that account.
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 6);
        try fixture.expectSays(&harness, &.{ "Claude Code: Work", "claude-of-the-studio" });
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 2);

        // With a conversation it asks, and does nothing before the answer.
        try fixture.agent.rememberSessionId("of-work");
        fixture.agent.awaiting_first_turn = false;
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 6);
        try click(fixture, &harness, buttons[0]);
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude) orelse "the usual one");
        try fixture.expectSays(&harness, &.{ "Claude Code keeps its own conversations. This one stays with Claude Code: Work", "Go on with Claude Code" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "picker-asks");
        try click(fixture, &harness, chat_model_picker.model_tags[0]);
        try fixture.waitFor(&harness, .answers);
        try expect(fixture.agent.accounts.idOf(.claude) == null);
        try expect(!fixture.agent.hasConversation());
    }
}

/// Whether a tooltip is up with the pointer at rest where it is.
fn tooltipUp(fixture: *Fixture, harness: *Harness) !bool {
    try harness.settle(fixture, 30);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| if (widget.visible and std.mem.indexOf(u8, widget.name, "ooltip") != null) return true;
    return false;
}

test "agent picker: nothing lies over the first words of the question" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try card_tests.openWide(900, 700, scale);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try fixture.waitFor(&harness, .answers);
        const buttons = ds.chat.agentPickerProviderTags;
        _ = try fixture.agent.switchAccount(.claude, "claude-2");
        try fixture.waitFor(&harness, .answers);
        try fixture.agent.rememberSessionId("of-work");
        fixture.agent.awaiting_first_turn = false;
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 6);
        // The pointer stays on the button, whose name is the title beside it.
        try click(fixture, &harness, buttons[0]);
        try expect(!try tooltipUp(fixture, &harness));
        try fixture.expectSays(&harness, &.{"Claude Code keeps its own conversations."});
        // Another button's name stands nowhere else.
        try harness.open();
        try harness.moveToTag(buttons[2]);
        fixture.draw();
        try harness.close();
        try expect(try tooltipUp(fixture, &harness));
    }
}

test "agent picker: once the project's account is removed, the one that is left can be picked" {
    var harness = try card_tests.openWide(900, 700, 1);
    defer harness.deinit();
    const fixture = try twoAccounts();
    defer fixture.destroy();
    try fixture.waitFor(&harness, .answers);
    const buttons = ds.chat.agentPickerProviderTags;
    _ = try fixture.agent.switchAccount(.claude, "claude-2");
    try fixture.waitFor(&harness, .answers);
    try fixture.agent.rememberSessionId("of-work");
    fixture.agent.awaiting_first_turn = false;
    try accounts.remove(allocator, io, fixture.place.?, "claude-2");
    try fixture.waitFor(&harness, .{ .stage = .which_account });

    fixture.pane.toggleAgentPicker(null);
    try harness.settle(fixture, 6);
    // Claude Code, Codex, Gemini CLI, Antigravity CLI.
    try expect(try fixture.drawn(&harness, buttons[3]));
    try expect(!try fixture.drawn(&harness, buttons[4]));
    try click(fixture, &harness, buttons[0]);
    try fixture.expectSays(&harness, &.{ "Claude Code keeps its own conversations. This one stays with the account it had, which can't be used now.", "Go on with Claude Code" });
    try fixture.expectClean(&harness);
    try click(fixture, &harness, chat_model_picker.model_tags[0]);
    try fixture.waitFor(&harness, .answers);
    try expect(fixture.agent.accounts.idOf(.claude) == null);
    try expect(fixture.agent.accountStopped() == null);
    try expect(!fixture.agent.hasConversation());
}

test "agent picker: an account that answers although its status says signed out is believed, and the one beside it still gets its card" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    const fixture = try twoSignedOut();
    defer fixture.destroy();
    fixture.pane.settings_store = &fixture.settings;
    const known = &fixture.settings.current.accounts_that_answer;
    known.add("codex");
    try fixture.waitFor(&harness, .answers);
    try account_choice.use(&fixture.pane, fixture.agent, &.init(.codex, "codex-2"));
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expect(!known.has("codex-2"));
    // Its folder may name a provider of the person's own: it is started, and may be written to.
    try expect(fixture.agent.isRunning() and fixture.pane.mayAnswer());
    // A turn of its own goes well: now this one is believed as well.
    try fixture.pane.foldEventForTest(card_tests.turn_done);
    try harness.settle(fixture, 3);
    try expect(known.has("codex") and known.has("codex-2"));
    try expect(!fixture.pane.setupCardShown());
    // And one that fails takes back its own word, not the other's.
    fixture.pane.noteSignInFailed(.codex);
    try expect(known.has("codex") and !known.has("codex-2"));
}

test "agent picker: an account that is signed out and has no other way to work is not started" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    const fixture = try twoAccounts();
    defer fixture.destroy();
    try fixture.computer.tmp.dir.deleteFile(io, ".claude-work/signed-in");
    try fixture.waitFor(&harness, .answers);
    const starts = fixture.agent.spawns;
    try account_choice.use(&fixture.pane, fixture.agent, &.init(.claude, "claude-2"));
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expectEqual(starts, fixture.agent.spawns);
    try expect(!fixture.agent.isRunning() and !fixture.pane.mayAnswer());
    try fixture.expectSays(&harness, &.{ "Sign in to Claude Code: Work", "First sign in to your agent" });
    // The one beside it still works.
    try account_choice.use(&fixture.pane, fixture.agent, &.init(.claude, "claude"));
    try fixture.waitFor(&harness, .answers);
}

test "agent card: which account is asked where only the project names one, and where the one in use is gone" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try card_tests.openHarness(scale);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try fixture.session.project.writeFile(state_file, "{\"provider\":\"claude\",\"account\":\"claude-2\"}");
        fixture.agent.readAccounts();
        try fixture.waitFor(&harness, .{ .stage = .which_account });
        try fixture.expectSays(&harness, &.{ "Which account?", "This project's files name your account Work", "Look again" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "which-account");
        try expect(!fixture.agent.isRunning());
        // Nothing is wrong with Work: it can be the answer.
        try fixture.press(&harness, account_choice.account_tags[1]);
        try fixture.waitFor(&harness, .answers);
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude).?);

        try accounts.remove(allocator, io, fixture.place.?, "claude-2");
        try fixture.waitFor(&harness, .{ .stage = .which_account });
        try fixture.expectSays(&harness, &.{"Work is no longer set up."});
        try expect(!try fixture.drawn(&harness, account_choice.account_tags[1]));
        try fixture.press(&harness, account_choice.account_tags[0]);
        try fixture.waitFor(&harness, .answers);
        try expect(fixture.agent.accounts.idOf(.claude) == null);
    }
}

test "agent card: with an accounts file nobody can read, the agent as it is found is still an answer" {
    // One that is damaged, and one that a newer zigame wrote.
    for ([_][]const u8{ "{\"zigame_agents\":1,\"accounts\":[", "{\"zigame_agents\":2,\"accounts\":[]}" }) |text| {
        var harness = try card_tests.openHarness(1);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try fixture.computer.tmp.dir.writeFile(io, .{ .sub_path = "settings/" ++ accounts.file_name, .data = text });
        fixture.agent.readAccounts();
        try fixture.waitFor(&harness, .{ .stage = .which_account });
        try fixture.expectClean(&harness);
        try expect(fixture.agent.spawns == 0);
        try fixture.press(&harness, account_choice.account_tags[0]);
        try fixture.waitFor(&harness, .answers);
        try expect(fixture.agent.accountStopped() == null);
    }
}

test "agent picker: with more accounts than its rail holds, the one in use and every agent stay, and the rest are under All accounts" {
    var fixture = try session_accounts_tests.Fixture.init();
    defer fixture.deinit();
    var last: []const u8 = "";
    for (0..14) |index| {
        var name: [16]u8 = undefined;
        last = try fixture.save(.{ .agent = .claude, .name = try std.fmt.bufPrint(&name, "Studio {d}", .{index}) });
    }
    const agent = try fixture.open();
    defer agent.destroy();
    _ = try agent.switchAccount(.claude, last);
    var rail: picker_accounts.Rail = .{};
    rail.fill(agent, .{ .models = .claude }, &noPicture);
    try expectEqual(@as(usize, picker_accounts.max_buttons), rail.count);
    try expect(rail.selected < rail.count);
    try expectEqualStrings(last, rail.entries[rail.selected].id);
    try expectEqualStrings("Studio 13, Claude Code", rail.buttons[rail.selected].name);
    try expectEqual(.antigravity, rail.entries[rail.count - 2].provider);
    // The last button has them all, and is up for one that has no button.
    try expectEqual(rail.count - 1, rail.all_at.?);
    rail.fill(agent, .accounts, &noPicture);
    try expectEqual(rail.all_at.?, rail.selected);
    const without: account_choice.Pick = .init(.claude, "claude-14");
    for (rail.entries[0..rail.all_at.?]) |entry| try expect(!std.mem.eql(u8, entry.id, without.id()));
    rail.fill(agent, .{ .question = &without }, &noPicture);
    try expectEqual(rail.all_at.?, rail.selected);

    // Every one is found, by its name or its agent's, the best first.
    const arena = fixture.arena.allocator();
    try expectEqual(@as(usize, 14 + 4), (try picker_accounts.Everyone.find(agent, arena, "")).entries.len);
    const ones = try picker_accounts.Everyone.find(agent, arena, "studio 1");
    try expectEqual(@as(usize, 5), ones.rows.len);
    try expectEqualStrings("Studio 1", ones.rows[0].label);
    try expectEqualStrings("Claude Code", ones.rows[0].detail);
    try expect(!ones.rows[0].checked and ones.rows[4].checked);
    const codex = try picker_accounts.Everyone.find(agent, arena, "codex");
    try expectEqual(@as(usize, 1), codex.entries.len);
    try expectEqual(.codex, codex.entries[0].provider);
}

test "agent picker: as many accounts as its rail holds all have a button" {
    var fixture = try session_accounts_tests.Fixture.init();
    defer fixture.deinit();
    var last: []const u8 = "";
    for (0..picker_accounts.max_buttons - 4) |index| {
        var name: [16]u8 = undefined;
        last = try fixture.save(.{ .agent = .claude, .name = try std.fmt.bufPrint(&name, "Studio {d}", .{index}) });
    }
    const agent = try fixture.open();
    defer agent.destroy();
    var rail: picker_accounts.Rail = .{};
    for ([_][]const u8{ "claude", last }) |id| {
        _ = try agent.switchAccount(.claude, id);
        rail.fill(agent, .{ .models = .claude }, &noPicture);
        try expectEqual(@as(usize, picker_accounts.max_buttons), rail.count);
        try expect(rail.all_at == null);
        try expect(rail.selected < rail.count);
        try expectEqualStrings(id, rail.entries[rail.selected].id);
    }
}

test "agent picker: with twelve accounts every one is found under All accounts, by typing" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try card_tests.openWide(900, 700, scale);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try fixture.waitFor(&harness, .answers);
        try saveTenMore(fixture.place.?);
        const buttons = ds.chat.agentPickerProviderTags;
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(fixture, 6);
        try expect(try fixture.drawn(&harness, buttons[picker_accounts.max_buttons - 1]));
        try expect(!try fixture.drawn(&harness, buttons[picker_accounts.max_buttons]));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "picker-many");

        try click(fixture, &harness, buttons[picker_accounts.max_buttons - 1]);
        try fixture.expectSays(&harness, &.{ "All accounts", "Search accounts…", "Amber" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "picker-all-accounts");
        try typeWords(fixture, &harness, "nobody");
        try fixture.expectSays(&harness, &.{"No account matches"});
        @memset(&fixture.pane.picker.search, 0);
        try harness.settle(fixture, 2);
        // The words are found in any case, and Enter takes the one that is left.
        try typeWords(fixture, &harness, "wor");
        try expect(try fixture.drawn(&harness, chat_model_picker.model_tags[0]));
        try expect(!try fixture.drawn(&harness, chat_model_picker.model_tags[1]));
        try fixture.key(&harness, .enter);
        try fixture.waitFor(&harness, .answers);
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude) orelse "the usual one");
        try expect(!fixture.pane.picker.open);
    }
}

test "agent card: which of twelve accounts is found by typing, and Esc brings them all back" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try card_tests.openWide(900, 700, scale);
        defer harness.deinit();
        const fixture = try twoAccounts();
        defer fixture.destroy();
        try saveTenMore(fixture.place.?);
        try fixture.session.project.writeFile(state_file, "{\"provider\":\"claude\",\"account\":\"claude-2\"}");
        fixture.agent.readAccounts();
        try fixture.waitFor(&harness, .{ .stage = .which_account });
        try expect(try fixture.drawn(&harness, account_choice.account_tags[5]));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "which-of-twelve");
        try fixture.press(&harness, account_choice.search_tag);
        try typeWords(fixture, &harness, "nobody");
        try expect(!try fixture.drawn(&harness, account_choice.account_tags[0]));
        try fixture.expectSays(&harness, &.{"No account matches"});
        try fixture.key(&harness, .escape);
        try expect(try fixture.drawn(&harness, account_choice.account_tags[5]));
        try expectEqual(.which_account, fixture.stage());
        try typeWords(fixture, &harness, "wor");
        try expect(try fixture.drawn(&harness, account_choice.account_tags[0]));
        try expect(!try fixture.drawn(&harness, account_choice.account_tags[1]));
        try fixture.key(&harness, .enter);
        try fixture.waitFor(&harness, .answers);
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude) orelse "the usual one");
    }
}

/// With Claude Code's own and Work: twelve.
fn saveTenMore(place: accounts.Place) !void {
    for ([_][]const u8{ "Amber", "Birch", "Cedar", "Dune", "Ember", "Fjord", "Grove", "Heath", "Isle", "Jade" }) |name| {
        var folder: [32]u8 = undefined;
        const saved = try accounts.save(allocator, io, place, .{ .agent = .claude, .name = name, .folder = try std.fmt.bufPrint(&folder, "~/.claude-{s}", .{name}) });
        allocator.free(saved.done);
    }
}

/// Type where the keyboard is.
fn typeWords(fixture: *Fixture, harness: *Harness, words: []const u8) !void {
    try harness.open();
    try harness.typeText(words);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

fn noPicture(_: @import("../agent/api.zig").Provider) ds.Source {
    return ds.Source.namedIcon("bot", ds.icons.bot);
}
