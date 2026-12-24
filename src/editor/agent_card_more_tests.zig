//! What folds open under the setup card's button, clicked through on a computer made of
//! stand-ins: the other ways to sign in, and the person's own set-up.
const std = @import("std");
const account_form = @import("account_form.zig");
const accounts = @import("../agent/accounts.zig");
const agent_card = @import("agent_card.zig");
const agent_card_more = @import("agent_card_more.zig");
const card_tests = @import("agent_card_tests.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const stand_ins = @import("../agent/setup_stand_ins.zig");
const ui_dump = @import("ui_dump.zig");
const Shell = @import("shell.zig").Shell;

const Fixture = card_tests.Fixture;
const StandIn = stand_ins.StandIn;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1, 1.75 };

/// A computer with one agent that is signed out, and a place for accounts.
fn signedOut(provider: @import("../agent/api.zig").Provider, version: []const u8) !*Fixture {
    var computer = try StandIn.init();
    var place: accounts.Place = .none;
    {
        errdefer computer.deinit();
        try computer.put(provider, .{ .version = version, .signed_in = false });
        place = .{ .folder = try computer.join("settings"), .home = computer.path };
    }
    return Fixture.createIn(computer, null, place);
}

test "agent card: a code for another device is shown to copy, with the same line for a terminal" {
    for (scales) |scale| {
        var harness = try card_tests.openHarness(scale);
        defer harness.deinit();
        const fixture = try signedOut(.codex, "codex-cli 0.180.0");
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card_more.ways_tag);
        try fixture.waitForTag(&harness, sign_in_ways.wayTag("device"));
        // A way is offered when the program's own help names its argument.
        try fixture.expectSays(&harness, &.{ "ChatGPT account", "Code on another device", "API key", "Gateway or router", "Or in a terminal instead" });
        try expect(!try fixture.drawn(&harness, sign_in_ways.wayTag("token")));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "ways");

        try fixture.press(&harness, sign_in_ways.wayTag("device"));
        try fixture.waitForTag(&harness, sign_in_ways.code_tag);
        try fixture.waitFor(&harness, .link);
        try fixture.expectSays(&harness, &.{ "ABCD-12345", "codex login --device-auth" });
        // The code goes to the page: none is asked for here.
        try expect(!try fixture.drawn(&harness, agent_card.code_tag));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "device");
        try fixture.press(&harness, sign_in_ways.copy_code_tag);
        try expectEqualStrings("ABCD-12345", fixture.recorder.copied());
        try fixture.press(&harness, sign_in_ways.copy_terminal_tag);
        try expectEqualStrings("codex login --device-auth", fixture.recorder.copied());

        // Once more from its beginning goes the same way.
        const runs = try fixture.computer.signIns();
        try fixture.press(&harness, agent_card.again_tag);
        // Every way has its page, and this one alone a code.
        try fixture.waitFor(&harness, .link);
        try expect(try fixture.drawn(&harness, sign_in_ways.code_tag));
        try expectEqual(runs + 1, try fixture.computer.signIns());
        try fixture.computer.browserAnswers();
        try fixture.waitFor(&harness, .answers);
    }
}

test "agent card: the other ways, the form and a code fit the narrowest chat" {
    for (scales) |scale| {
        var harness = try card_tests.openWide(Shell.chat_min_width, 1500, scale);
        defer harness.deinit();
        const fixture = try signedOut(.codex, "codex-cli 0.180.0");
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card_more.ways_tag);
        // The gateway is there at once; this one comes with the program's own help, and the
        // card is measured when nothing more comes.
        try fixture.waitForTag(&harness, sign_in_ways.wayTag("device"));
        try fixture.expectClean(&harness);
        // A gateway is an account of its own: its form, with the variable it needs.
        try fixture.press(&harness, sign_in_ways.wayTag("gateway"));
        try fixture.expectSays(&harness, &.{"In the launch arguments, put your gateway's address in place of"});
        try expectEqualStrings("GATEWAY_KEY", std.mem.sliceTo(&fixture.pane.agent_card.more.form.?.variables[0].name, 0));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "narrow-gateway");
        try fixture.press(&harness, account_form.cancel_tag);
        try fixture.press(&harness, agent_card_more.ways_tag);
        try fixture.waitForTag(&harness, sign_in_ways.wayTag("device"));
        try fixture.press(&harness, sign_in_ways.wayTag("device"));
        try fixture.waitForTag(&harness, sign_in_ways.code_tag);
        try fixture.waitFor(&harness, .link);
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "narrow-device");
    }
}

test "agent card: my own set-up becomes an account of its own, and the card signs in to that one" {
    for (scales) |scale| {
        var harness = try card_tests.openHarness(scale);
        defer harness.deinit();
        const fixture = try signedOut(.claude, "2.1.357 (Claude Code)");
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card_more.set_up_tag);
        try fixture.expectSays(&harness, &.{ "Config folder", "Launch arguments", "Add a variable" });
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "own-set-up");

        try fixture.typeInto(&harness, account_form.name_tag, "Work");
        try fixture.typeInto(&harness, account_form.folder_tag, "claude-work");
        try fixture.press(&harness, account_form.save_tag);
        // Not a whole path: said at the field, and nothing begins.
        try expect(try fixture.drawn(&harness, account_form.problem_tag));
        try fixture.expectClean(&harness);
        try fixture.picture(&harness, "own-set-up-wrong");
        const form = fixture.pane.agent_card.more.form.?;
        @memset(&form.folder, 0);
        try fixture.typeInto(&harness, account_form.folder_tag, "~/.claude-work");
        try fixture.press(&harness, account_form.save_tag);

        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.expectSays(&harness, &.{ "Sign in to Claude Code: Work", "Using Work" });
        try expectEqualStrings("claude-2", fixture.agent.accounts.idOf(.claude).?);
        try fixture.press(&harness, agent_card.primary_tag);
        try fixture.waitFor(&harness, .link);
        try fixture.computer.browserAnswers();
        try fixture.waitFor(&harness, .answers);
        // That one knows an account now, and the usual one still knows none.
        try expect(fixture.computer.exists(".claude-work/signed-in"));
        try expect(!fixture.computer.exists("account-claude"));
    }
}

test "agent card: a Codex that was just brought can't answer signed out, one with a folder of its own may" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    const fixture = try signedOut(.codex, "codex-cli 0.180.0");
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expect(fixture.pane.mayAnswer());
    // As if Install had been pressed for it: nobody has settings for it yet.
    fixture.pane.agent_card.brought = .codex;
    try expect(!fixture.pane.mayAnswer());
    // Its card says so in fewer words, and what stands under them moves.
    try harness.settle(fixture, 3);
    // The folder a person names may well have some.
    try fixture.press(&harness, agent_card_more.set_up_tag);
    try fixture.typeInto(&harness, account_form.name_tag, "Studio");
    try fixture.typeInto(&harness, account_form.folder_tag, "~/.codex-studio");
    try fixture.press(&harness, account_form.save_tag);
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try expectEqualStrings("codex-2", fixture.agent.accounts.idOf(.codex).?);
    try expect(fixture.pane.mayAnswer());
    try fixture.expectSays(&harness, &.{ "Sign in to Codex: Studio", "just write", "Ask anything" });
    try fixture.expectClean(&harness);
}

test "agent card: a sign-in that ended without an account leads to the other ways" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false, .login = .refused });
    }
    const fixture = try Fixture.createIn(computer, null, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try fixture.press(&harness, agent_card.primary_tag);
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try fixture.expectClean(&harness);
    try fixture.press(&harness, agent_card_more.ways_tag);
    try expectEqual(.sign_in, fixture.stage());
    try fixture.waitForTag(&harness, sign_in_ways.wayTag("device"));
}

test "agent card: signed in from Settings, the card goes by itself" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    const fixture = try signedOut(.codex, "codex-cli 0.180.0");
    defer fixture.destroy();
    try fixture.waitFor(&harness, .{ .stage = .sign_in });
    try fixture.computer.signIn(.codex);
    try harness.settle(fixture, 10);
    try expectEqual(.sign_in, fixture.stage());
    accounts.noteSignIn();
    // The very next frame looks, and nobody pressed anything.
    try harness.settle(fixture, 1);
    try expect(fixture.pane.agent_card.looker != null);
    try fixture.waitFor(&harness, .answers);
}

test "agent card: Set up in Settings brings the card for that agent, as the computer is now" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0" });
    }
    const fixture = try Fixture.createIn(computer, .claude, null);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .answers);
    try expect(!try fixture.drawn(&harness, agent_card.card_tag));
    // Not there: what it costs, and Install.
    fixture.pane.setUpAgent(.antigravity);
    try fixture.waitFor(&harness, .{ .stage = .offer });
    try fixture.expectSays(&harness, &.{ "Antigravity CLI, by Google", "Install" });
    try fixture.expectClean(&harness);

    // Codex worked when the card last looked, and an older one is there by now. What the
    // card knew is not gone by: this project would have changed over to it.
    try fixture.computer.put(.codex, .{ .version = "codex-cli 0.30.0" });
    fixture.pane.setUpAgent(.codex);
    try harness.settle(fixture, 2);
    try expectEqual(.claude, fixture.agent.provider);
    try fixture.waitFor(&harness, .{ .stage = .trouble });
    try expect(fixture.agent.provider == .claude and fixture.agent.isRunning());
    try fixture.expectSays(&harness, &.{ "Codex is not ready yet", "too old for zigame" });
    try fixture.expectClean(&harness);
}

test "agent card: Set up in Settings does not change over to an account that brings its own program" {
    var harness = try card_tests.openHarness(1);
    defer harness.deinit();
    var computer = try StandIn.init();
    var place: accounts.Place = .none;
    var studio: []const u8 = "";
    {
        errdefer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
        // Not where a program is looked for: the plain Codex is not installed.
        try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .folder = "studio-programs" });
        place = .{ .folder = try computer.join("settings"), .home = computer.path };
        const program = try std.fs.path.join(computer.arena.allocator(), &.{ computer.path, "studio-programs", stand_ins.nameOf(.codex) });
        const saved = try accounts.save(allocator, io, place, .{ .agent = .codex, .name = "Studio", .program = program });
        studio = saved.done;
    }
    defer allocator.free(studio);
    const fixture = try Fixture.createIn(computer, .claude, place);
    defer fixture.destroy();
    try fixture.waitFor(&harness, .answers);
    try fixture.agent.accounts.choose(fixture.agent.project, .codex, studio);
    fixture.pane.setUpAgent(.codex);
    try harness.settle(fixture, 4);
    try expectEqual(.list, fixture.stage());
    try expectEqual(.claude, fixture.agent.provider);
    try expect(fixture.agent.isRunning());
}

test "agent card: a button without a frame that begins a line has its words on the edge of the text" {
    for (scales) |scale| {
        var harness = try card_tests.openHarness(scale);
        defer harness.deinit();
        const fixture = try signedOut(.codex, "codex-cli 0.180.0");
        defer fixture.destroy();
        try fixture.waitFor(&harness, .{ .stage = .sign_in });
        try fixture.press(&harness, agent_card_more.ways_tag);
        try fixture.waitForTag(&harness, sign_in_ways.wayTag("device"));
        var lint = try harness.lintUi(fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        const edge = try leftOf(&lint.dump, "Or in a terminal instead");
        for ([_][]const u8{ "Other ways to sign in", "Copy the command", "Look again", "I have my own set-up" }) |words| {
            const left = try leftOf(&lint.dump, words);
            if (@abs(left - edge) < 0.5) continue;
            std.debug.print("@{d}: \"{s}\" begins at {d:.2}, the text at {d:.2}\n", .{ scale, words, left, edge });
            return error.NotInLine;
        }
    }
}

/// Where the letters of the text with `needle` in it begin, in logical pixels.
fn leftOf(dump: *const ui_dump.Dump, needle: []const u8) !f32 {
    var left: ?f32 = null;
    // A button has its label's words too: the innermost is where they are drawn.
    for (dump.frame.widgets) |widget| if (std.mem.find(u8, widget.text, needle) != null) {
        left = @max(left orelse widget.content.x, widget.content.x);
    };
    return left orelse error.NotSaid;
}
