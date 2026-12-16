//! **Phase 13's perf overlay, as a scenario test** (docs/TESTING.md).
//!
//! The item reads: *frame time split by system against a budget, draw calls,
//! entities, memory; a red budget line turns into a chat warning card with the
//! offending entity.* This file performs that sentence through the whole shell
//! — the chat and the preview side by side, at 100 % and 175 %, with a real
//! mouse and real keys — over a scene with one deliberately slow script
//! (`Tower`) and two idle ones:
//!
//!   1. the tool bar's chip opens the overlay and `F3` closes and reopens it;
//!   2. Play (the tool bar's own chip) runs the scene; the budget line is
//!      crossed on every frame, and **exactly one** warning card arrives in
//!      the chat, naming `Tower` and `scripts/slow.lua` — not a coin — and it
//!      stays one card however long the game keeps being slow;
//!   3. the overlay shows the numbers `Session.timings` holds, and the frame
//!      measures clean under the layout lint;
//!   4. the card's **Select** puts `Tower` in the shared selection and **Fix
//!      it** is sent (the demo pane answers it with its note);
//!   5. a steady scene, played as long, raises no card at all.
//!
//! Every frame is timed on the fixture's virtual Lua clock, so "crossed on
//! every frame" and "exactly one" are the same numbers on any machine.
const std = @import("std");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const preview_pane = @import("preview_pane.zig");
const chat_pane = @import("chat_pane.zig");
const harness = @import("../harness/harness.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "gate 13: a slow script turns the red budget line into one chat card naming it, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = Fixture.open(scale, true) catch |err| switch (err) {
            error.NoGpu => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        const preview = &fixture.run.scene.preview;
        const chat = &fixture.run.scene.chat;

        // 1. The chip opens it; F3 (the one shortcuts table) closes and reopens it.
        try expect(!preview.perf_overlay.open);
        try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
        try expect(preview.perf_overlay.open);
        try fixture.hoverPicture();
        try fixture.pressKey(.f3);
        try expect(!preview.perf_overlay.open);
        try fixture.pressKey(.f3);
        try expect(preview.perf_overlay.open);

        // 2. Play from the tool bar, and let the slow game run for two seconds.
        try fixture.clickTag(preview_pane.Tool.play.tagName().?);
        try expectEqual(@import("../ops/api.zig").PlayState.playing, fixture.session.play_state);
        try fixture.settle(120);
        try expectEqual(@as(usize, 1), fixture.perfCards());
        const card = lastPerfCard(fixture) orelse return error.NoCard;
        try expectEqualStrings("scripts", card.system);
        try expectEqual(@as(?harness.perf.Entity, fixture.tower), card.entity);
        for (fixture.coins) |coin| try expect(card.entity != coin);
        try expectEqualStrings("Tower", card.entity_name);
        try expect(std.mem.indexOf(u8, card.offender, "scripts/slow.lua") != null);
        try expect(std.mem.indexOf(u8, card.prompt, "Tower") != null);
        try expect(std.mem.indexOf(u8, card.prompt, "scripts/slow.lua") != null);
        // Another second of the same slowness is the same one card.
        try fixture.settle(60);
        try expectEqual(@as(usize, 1), fixture.perfCards());

        // 3. Freeze the numbers (Pause), then read the overlay back.
        try fixture.clickTag(preview_pane.Tool.pause.tagName().?);
        // Off the chip, so no tooltip is up in the frame that is measured.
        try fixture.hoverPicture();
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        _ = perf_fixture.tagged(&dump, perf_overlay.panel_tag) orelse return error.NoOverlay;
        const timings = &fixture.session.timings;
        var buffer: [24]u8 = undefined;
        const scripts_avg = perf_fixture.tagged(&dump, perf_overlay.averageTag(.scripts)) orelse return error.NoScriptsRow;
        try expectEqualStrings(perf_overlay.formatMs(&buffer, timings.msPerFrame(.scripts)), scripts_avg.text);
        try expect(timings.msPerFrame(.scripts) > 16.6);
        const summary = perf_fixture.tagged(&dump, perf_overlay.summary_tag) orelse return error.NoSummary;
        try expect(std.mem.indexOf(u8, summary.text, "budget 16.6") != null);
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            std.debug.print("@{d}: {s}:{d} {s} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
        }
        try expectEqual(@as(usize, 0), findings.items.len);

        // 4. Select puts Tower in the shared selection; Fix it is sent.
        try fixture.clickTag(chat_pane.perf_select_tag);
        const selection = preview.drawer.state.selection.slice();
        try expectEqual(@as(usize, 1), selection.len);
        try expectEqual(fixture.tower, selection[0]);
        // The note Select appended scrolls the column; let it come to rest
        // before aiming at the next button.
        try fixture.settle(30);
        try fixture.clickTag(chat_pane.perf_fix_tag);
        const fixed = lastPerfCard(fixture) orelse return error.NoCard;
        try expect(fixed.fix_requested);
        try expect(chat.convo.count() > 0);
    }
}

test "gate 13: a steady scene played as long raises no card" {
    const fixture = Fixture.open(1, false) catch |err| switch (err) {
        error.NoGpu => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(180);
    try expectEqual(@as(usize, 0), fixture.perfCards());
    try expectEqual(@as(u32, 0), fixture.session.perf.overInWindow());
}

fn lastPerfCard(fixture: *Fixture) ?*chat_pane_card {
    const entries = fixture.run.scene.chat.convo.entries.items;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        switch (entries[index]) {
            .perf_warning => |*card| return card,
            else => {},
        }
    }
    return null;
}

const chat_pane_card = @import("conversation.zig").PerfWarning;
