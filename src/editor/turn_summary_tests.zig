//! The turn's caption and its next steps, as words and rules (the pane that
//! draws them is `chat_turn_tests.zig`).
const std = @import("std");
const turn_summary = @import("turn_summary.zig");

const TurnFacts = turn_summary.TurnFacts;
const Action = turn_summary.Action;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectActions(expected: []const Action, got: turn_summary.Suggestions) !void {
    if (!std.mem.eql(Action, expected, got.slice())) {
        std.debug.print("expected {any}, got {any}\n", .{ expected, got.slice() });
        return error.WrongSuggestions;
    }
}

test "the caption is money, time and tools for a provider that reports money" {
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("$0.04 · 12 s · 3 tools", turn_summary.caption(&buffer, .{
        .cost_usd = 0.0412,
        .reports_cost = true,
        .duration_ms = 12_300,
        .tools = 3,
        // Tokens are not the number that matters when money is reported.
        .tokens = 30_000,
    }));
    try expectEqualStrings("<$0.01 · 0.8 s · 1 tool", turn_summary.caption(&buffer, .{ .cost_usd = 0.003, .reports_cost = true, .duration_ms = 800, .tools = 1 }));
    try expectEqualStrings("$0.00 · 4.2 s · no tools", turn_summary.caption(&buffer, .{ .cost_usd = 0, .reports_cost = true, .duration_ms = 4_200 }));
    try expectEqualStrings("$1.25 · 2 min 5 s · 14 tools", turn_summary.caption(&buffer, .{ .cost_usd = 1.25, .reports_cost = true, .duration_ms = 125_000, .tools = 14 }));
}

test "nothing is invented: an unknown cost and a provider without money show no money column" {
    var buffer: [96]u8 = undefined;
    // Claude, but the turn's cost could not be known (a resume with no saved
    // total): no "$0.00" standing in for it.
    try expectEqualStrings("12 s · 3 tools", turn_summary.caption(&buffer, .{ .reports_cost = true, .duration_ms = 12_000, .tools = 3 }));
    // Codex reports tokens, never money: the captured turn's 14,724.
    try expectEqualStrings("3.1 s · 1 tool · 14.7k tokens", turn_summary.caption(&buffer, .{ .duration_ms = 3_100, .tools = 1, .tokens = 14_724 }));
    try expectEqualStrings("3.1 s · no tools · 940 tokens", turn_summary.caption(&buffer, .{ .duration_ms = 3_100, .tokens = 940 }));
    try expectEqualStrings("3.1 s · no tools · 1.2M tokens", turn_summary.caption(&buffer, .{ .duration_ms = 3_100, .tokens = 1_200_000 }));
    // A provider that reports neither.
    try expectEqualStrings("3.1 s · 2 tools", turn_summary.caption(&buffer, .{ .duration_ms = 3_100, .tools = 2 }));
    // No duration either: tools alone.
    try expectEqualStrings("2 tools", turn_summary.caption(&buffer, .{ .tools = 2 }));
}

test "a turn that changed files suggests playing it, testing it, looking at it" {
    var facts: TurnFacts = .{};
    facts.noteToolUse("spawn", "{\"name\":\"Ball\"}");
    facts.noteToolUse("Write", "{\"file_path\":\"scripts/ball.lua\",\"content\":\"...\"}");
    try expectEqual(@as(u32, 2), facts.tools);
    try std.testing.expect(facts.scripts_touched);
    try expectActions(&.{ .play, .run_tests, .screenshot }, turn_summary.suggest(&facts, .{ .files_changed = 2, .has_tests = true, .can_undo = true }));
    // No tests in the project: the look, and the way back.
    try expectActions(&.{ .play, .screenshot, .undo }, turn_summary.suggest(&facts, .{ .files_changed = 2, .can_undo = true }));
    // Already playing and already screenshotted: test it, undo it.
    facts.noteToolUse("screenshot", "{}");
    try expectActions(&.{ .run_tests, .undo }, turn_summary.suggest(&facts, .{ .files_changed = 2, .has_tests = true, .playing = true, .can_undo = true }));
}

test "a turn that changed nothing suggests looking, testing and checking" {
    const facts: TurnFacts = .{};
    try expectActions(&.{ .screenshot, .run_tests, .check }, turn_summary.suggest(&facts, .{ .has_tests = true }));
    try expectActions(&.{ .screenshot, .check }, turn_summary.suggest(&facts, .{}));
    // There are always at least two.
    var looked: TurnFacts = .{};
    looked.noteToolUse("screenshot", "{}");
    try expectActions(&.{ .check, .screenshot }, turn_summary.suggest(&looked, .{}));
}

test "a turn that looked with play_look is not offered another picture, and is still offered Play: the game was stopped again" {
    var facts: TurnFacts = .{};
    facts.noteToolUse("spawn", "{\"name\":\"Ball\"}");
    facts.noteToolUse("play_look", "{\"moments\":[{\"frames\":30}]}");
    try expectActions(&.{ .play, .undo }, turn_summary.suggest(&facts, .{ .files_changed = 1, .can_undo = true }));
}

test "an error comes first and fills the composer; an interrupt is not an error" {
    var facts: TurnFacts = .{};
    facts.noteToolUse("set_component", "{}");
    facts.noteToolError("set_component", "unknown component: RigidBdy\nat line 1");
    const failed = turn_summary.suggest(&facts, .{ .files_changed = 1, .can_undo = true });
    try expectActions(&.{ .fix_error, .play, .screenshot }, failed);
    try std.testing.expect(!Action.fix_error.isFree());
    try std.testing.expect(Action.play.isFree());
    var buffer: [320]u8 = undefined;
    try expectEqualStrings("The last turn hit an error: set_component: unknown component: RigidBdy\nFix it, then check.", turn_summary.fixPrompt(&buffer, &facts));

    // A failed turn with no failing tool: the turn's own text.
    var turn_failed: TurnFacts = .{};
    turn_failed.noteFailedTurn("Reached max turns (3)\ndetails");
    try expectEqualStrings("Reached max turns (3)", turn_failed.firstError());
    try expectActions(&.{ .fix_error, .screenshot, .check }, turn_summary.suggest(&turn_failed, .{ .ok = false }));

    // Stopped by the person: nothing to fix.
    try expectActions(&.{ .screenshot, .check }, turn_summary.suggest(&turn_failed, .{ .ok = false, .interrupted = true }));
}

test "a turn its step limit stopped offers Carry on first, and Fix the error only for a failed tool" {
    // `--max-turns` ran out: a budget, not a failure.
    const facts: TurnFacts = .{};
    const capped = turn_summary.suggest(&facts, .{ .ok = false, .turn_limit = true, .files_changed = 3, .can_undo = true });
    try expectActions(&.{ .carry_on, .play, .screenshot }, capped);
    try std.testing.expect(!Action.carry_on.isFree());
    try std.testing.expect(Action.carry_on.isTurnScoped());
    // A tool that failed on the way is still worth fixing, after carrying on.
    var stumbled: TurnFacts = .{};
    stumbled.noteToolError("set_component", "unknown component: RigidBdy");
    try expectActions(&.{ .carry_on, .fix_error, .play }, turn_summary.suggest(&stumbled, .{ .ok = false, .turn_limit = true, .files_changed = 1 }));
    try std.testing.expect(std.mem.indexOf(u8, turn_summary.carry_on_prompt, "step limit") != null);
}

test "the first error is kept whole on a code point and never overflows" {
    var facts: TurnFacts = .{};
    // 300 × "é" (two bytes each), so every cut but an even one splits one.
    const long = comptime blk: {
        var out: [600]u8 = undefined;
        for (0..300) |index| {
            out[2 * index] = 0xC3;
            out[2 * index + 1] = 0xA9;
        }
        break :blk out;
    };
    facts.noteToolError("Bash", &long);
    const kept = facts.firstError();
    try std.testing.expect(kept.len <= turn_summary.error_text_max);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
    // Only the first error is kept.
    facts.noteToolError("Other", "second");
    try std.testing.expect(std.mem.startsWith(u8, facts.firstError(), "Bash: "));
    try expectEqual(@as(u32, 2), facts.tool_errors);
}

test "a used chip goes and the others keep their order" {
    var facts: TurnFacts = .{};
    facts.noteToolError("spawn", "no");
    var chips = turn_summary.suggest(&facts, .{ .files_changed = 1, .can_undo = true });
    try expectActions(&.{ .fix_error, .play, .screenshot }, chips);
    chips.remove(.play);
    try expectActions(&.{ .fix_error, .screenshot }, chips);
    chips.remove(.check);
    try expectActions(&.{ .fix_error, .screenshot }, chips);
}

test "every chip has words" {
    for (std.enums.values(Action)) |action| try std.testing.expect(action.label().len > 0);
}

test "a turn that failed to sign in offers the setup card's Sign in and Check again, and nothing else" {
    // The live gate (24-after-send.png) was offered "Fix the error" — a paid
    // turn that fails the same way — and "Take a screenshot".
    var facts: TurnFacts = .{};
    facts.noteFailedTurn("Not logged in · Please run /login");
    try expectActions(&.{ .sign_in, .check_again }, turn_summary.suggest(&facts, .{ .ok = false, .auth_error = true }));
    try std.testing.expect(Action.sign_in.isFree() and Action.check_again.isFree());
}

test "when the history moves on, the chips about that turn go and the free looks stay" {
    var facts: TurnFacts = .{};
    facts.noteToolError("spawn", "no");
    var chips = turn_summary.suggest(&facts, .{ .files_changed = 1 });
    try expectActions(&.{ .fix_error, .play, .screenshot }, chips);
    chips.removeTurnScoped();
    try expectActions(&.{ .play, .screenshot }, chips);
    var undoable = turn_summary.suggest(&.{}, .{ .files_changed = 1, .can_undo = true });
    try expectActions(&.{ .play, .screenshot, .undo }, undoable);
    undoable.removeTurnScoped();
    try expectActions(&.{ .play, .screenshot }, undoable);
}

test "an error a later check and play tests answered is not one to fix: the Windows 1.0 session's \"add a score\"" {
    // The turn met a failing tool on the way, then its play tests (all 7) and
    // `check` passed and it ended OK — and the chips still offered "Fix the
    // error" (2026-12-05). A passing check or run_tests answers what came
    // before it.
    var facts: TurnFacts = .{};
    facts.noteToolUse("set_component", "{}");
    facts.noteToolResult("set_component", "unknown component: Scroe", true, 0);
    facts.noteToolUse("Write", "{\"file_path\":\"scripts/mushroom.lua\"}");
    facts.noteToolUse("run_tests", "{}");
    facts.noteToolResult("run_tests", "{\"ok\":true,\"passed\":7,\"failed\":0,\"skipped\":0}", false, 0);
    facts.noteToolUse("check", "{}");
    facts.noteToolResult("check", "{\"ok\":true,\"diagnostics\":[]}", false, 0);
    const situation: turn_summary.Situation = .{ .files_changed = 5, .can_undo = true, .has_tests = true };
    try expectActions(&.{ .play, .run_tests, .screenshot }, turn_summary.suggest(&facts, situation));
    try expectEqual(@as(u32, 1), facts.tool_errors);

    // A tool that fails AFTER the last passing check is still there.
    var later = facts;
    later.noteToolResult("spawn", "no such mesh: cyllinder", true, 0);
    try expectActions(&.{ .fix_error, .play, .run_tests }, turn_summary.suggest(&later, situation));
    var buffer: [320]u8 = undefined;
    try expectEqualStrings("The last turn hit an error: spawn: no such mesh: cyllinder\nFix it, then check.", turn_summary.fixPrompt(&buffer, &later));

    // The LAST check failing is an error to fix, whatever passed before it;
    // the prompt names it.
    var broken = facts;
    broken.noteToolUse("check", "{}");
    broken.noteToolResult("check", "{\"ok\":false,\"diagnostics\":[{\"severity\":\"error\",\"message\":\"unknown asset\"}]}", false, 0);
    try expectActions(&.{ .fix_error, .play, .run_tests }, turn_summary.suggest(&broken, situation));
    try std.testing.expect(std.mem.startsWith(u8, turn_summary.fixPrompt(&buffer, &broken), "The last turn hit an error: check: {\"ok\":false"));
    // …and so is a run_tests that comes back as an error.
    var refused = facts;
    refused.noteToolResult("run_tests", "tests/pickup.lua: syntax error", true, 0);
    try expectActions(&.{ .fix_error, .play, .run_tests }, turn_summary.suggest(&refused, situation));

    // Errors the status bar gained after the last passing check (a script
    // that breaks in play) are still there; ones it had before are not.
    var quiet: TurnFacts = .{ .log_errors_seen = 2 };
    quiet.noteToolResult("check", "{\"ok\":true,\"diagnostics\":[]}", false, 3);
    try expectEqual(@as(usize, 0), quiet.newLogErrors(3));
    try expectEqual(@as(usize, 1), quiet.newLogErrors(4));
    // The drawer's "clear" emptied it: what is there now is new.
    try expectEqual(@as(usize, 1), quiet.newLogErrors(1));
    try expectActions(&.{ .play, .screenshot, .undo }, turn_summary.suggest(&quiet, situation));
    var live = situation;
    live.new_log_errors = quiet.newLogErrors(4);
    try expectActions(&.{ .fix_error, .play, .screenshot }, turn_summary.suggest(&quiet, live));

    // A turn that did not end OK is offered the fix whatever passed in it —
    // not a stopped one, and not one its step limit cut off.
    var failed = facts;
    failed.noteFailedTurn("API Error: 500");
    try expectActions(&.{ .fix_error, .play, .run_tests }, turn_summary.suggest(&failed, .{ .ok = false, .files_changed = 5, .has_tests = true }));
    try expectEqualStrings("API Error: 500", failed.firstError());
    try expectActions(&.{ .play, .run_tests, .screenshot }, turn_summary.suggest(&failed, .{ .ok = false, .interrupted = true, .files_changed = 5, .has_tests = true }));
    try expectActions(&.{ .carry_on, .play, .run_tests }, turn_summary.suggest(&facts, .{ .ok = false, .turn_limit = true, .files_changed = 5, .has_tests = true }));
}
