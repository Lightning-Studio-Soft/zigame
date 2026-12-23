//! **The performance panel's "Why" page**: it names what costs the most, with
//! its line and the next step, selects its entity, asks for nothing while it
//! is not on the screen, and measures clean at 1.0 and 1.75.
//!
//! Driven through the whole shell with a real mouse, over the fixture's slow
//! script on its virtual clock (`perf_test_fixture.zig`).
const std = @import("std");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const why_page = @import("perf_why_page.zig");
const preview_pane = @import("preview_pane.zig");
const api = @import("../ops/api.zig");
const frame_report = @import("../harness/frame_report.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn openPanel(scale: f32) !*Fixture {
    const fixture = Fixture.open(scale, true) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
    errdefer fixture.deinit();
    fixture.session.setRenderer(fixture.run.scene.preview.scene.sessionRenderer());
    // The pane draws the world, as in the real shell.
    fixture.run.scene.live_preview = true;
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    return fixture;
}

test "the Why page names the slow script, its entity and its line, and selects the entity" {
    const fixture = try openPanel(1);
    defer fixture.deinit();
    const overlay = &fixture.run.scene.preview.perf_overlay;
    // Two hundred seconds a frame. The picture is timed on this computer's
    // card, or on a processor that does a card's work and may be busy: no
    // picture takes that long there.
    fixture.clock.each_ns = 10_000 * perf_fixture.ns_per_instruction;
    try fixture.clickTag(perf_overlay.Page.why.tagName());
    try expectEqual(perf_overlay.Page.why, overlay.page);
    {
        var dump = try fixture.capture();
        defer dump.deinit();
        const verdict = perf_fixture.tagged(&dump, why_page.verdict_tag) orelse return error.NoVerdict;
        try expectEqualStrings("Press Play: the page says what a frame's time goes to.", verdict.text);
        try expectEqual(null, perf_fixture.tagged(&dump, why_page.nameTag(0)));
    }
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    // A report of the first frames, one with the graphics card's side, and
    // one with the line.
    try fixture.settle(80);
    {
        var dump = try fixture.capture();
        defer dump.deinit();
        const verdict = perf_fixture.tagged(&dump, why_page.verdict_tag) orelse return error.NoVerdict;
        errdefer std.debug.print("{s}\n", .{verdict.text});
        try expect(std.mem.startsWith(u8, verdict.text, "Too slow: a frame takes "));
        try expect(std.mem.indexOf(u8, verdict.text, " ms on the CPU, and 60 pictures a second leave 16.6 ms.") != null);
        const name = perf_fixture.tagged(&dump, why_page.nameTag(0)) orelse return error.NoCulprit;
        try expectEqualStrings("scripts/slow.lua", name.text);
        const next = perf_fixture.tagged(&dump, why_page.next_tag) orelse return error.NoNextStep;
        try expect(std.mem.startsWith(u8, next.text, "Open scripts/slow.lua:3 and do less there every frame"));
        try expect(std.mem.indexOfScalar(u8, next.text, '`') == null);
    }
    const report = &overlay.why.report.?.report;
    try std.testing.expectApproxEqAbs(200_000, report.culprit().?.ms, 2_000);
    try expect(report.gpu_ms != null);
    const selection = &fixture.run.scene.preview.drawer.state.selection;
    try expectEqual(null, selection.primary());
    try fixture.clickTag(why_page.selectTag(0));
    try expectEqual(@as(?u32, fixture.tower), selection.primary());
}

test "nothing is asked for while the Why page is not on the screen" {
    const fixture = try openPanel(1);
    defer fixture.deinit();
    const overlay = &fixture.run.scene.preview.perf_overlay;
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(70);
    // On its first page: no report, and no script watched.
    try expectEqual(null, overlay.why.report);
    try expectEqual(null, fixture.session.scripts.?.finder);
    try fixture.clickTag(perf_overlay.Page.why.tagName());
    try fixture.settle(2);
    try expect(overlay.why.report != null);
    // Closed on that page: what it had is let go.
    try fixture.clickTag(perf_overlay.close_tag);
    try fixture.settle(2);
    try expectEqual(null, overlay.why.report);
}

/// A report of `facts` on the page in place of the game's own, until the page
/// is closed. What a picture costs the graphics card is another number on every
/// computer, and with it how much there is to tell.
fn show(fixture: *Fixture, facts: *const frame_report.Facts) !void {
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const report = try frame_report.judge(arena.allocator(), facts);
    const page = &fixture.run.scene.preview.perf_overlay.why;
    page.deinit();
    page.* = .{ .report = .{ .arena = arena, .report = report }, .good_for = std.math.maxInt(u32) };
}

const slow_script: frame_report.Script = .{
    .path = "scripts/slow.lua",
    .ms = 19.9,
    .who = .{ .entity = 3, .name = "Tower" },
    .dearest_ms = 19.9,
    .line = .{ .path = "scripts/slow.lua", .line = 3, .share = 0.9 },
};

const one_thing: frame_report.Facts = .{ .budget_ms = 16.6, .frames = 60, .tick_ms = 20.1, .scripts = &.{slow_script} };

/// As many as the report tells, and more than there is room for.
const many_things: frame_report.Facts = .{
    .budget_ms = 16.6,
    .frames = 60,
    .tick_ms = 32,
    .draw_ms = 2,
    .gpu_ms = 12,
    .systems = &.{ .{ .system = .physics, .ms = 5 }, .{ .system = .animation, .ms = 3 } },
    // The second one's path is longer than its row.
    .scripts = &.{ slow_script, .{ .path = "scripts/characters/the_guard_of_the_northern_gate/behaviour.lua", .ms = 4 } },
    .passes = &.{ .{ .name = "main", .ms = 6 }, .{ .name = "ssao", .ms = 4 }, .{ .name = "sun_shadow", .ms = 2 } },
};

/// What is measured, whatever there is to tell.
const look: perf_fixture.PageLook = .{ .at_edge = &.{ why_page.verdict_tag, why_page.next_tag }, .paragraphs = &.{ why_page.verdict_tag, why_page.next_tag } };

test "with one thing to tell, the panel is as tall as the Why page needs" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = try openPanel(scale);
        defer fixture.deinit();
        try fixture.clickTag(perf_overlay.Page.why.tagName());
        try show(fixture, &one_thing);
        // Off the button, so no tooltip is up in the frame that is measured.
        try fixture.hoverPicture();
        try fixture.settle(8);
        {
            var dump = try fixture.capture();
            defer dump.deinit();
            try expect(perf_fixture.tagged(&dump, why_page.nameTag(0)) != null);
            try expectEqual(null, perf_fixture.tagged(&dump, why_page.nameTag(1)));
            try perf_fixture.expectPageLook(&dump, scale, look);
        }
        // Its first page needs all of the height.
        try fixture.clickTag(perf_overlay.Page.frames.tagName());
        try fixture.settle(4);
        var dump = try fixture.capture();
        defer dump.deinit();
        try std.testing.expectApproxEqAbs(perf_overlay.panelHeight(scale), perf_fixture.tagged(&dump, perf_overlay.panel_tag).?.border.h, 0.01);
    }
}

test "with more to tell than there is room for, the Why page measures clean at 1.0 and 1.75" {
    var goes_on = look;
    goes_on.all_shown = false;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = try openPanel(scale);
        defer fixture.deinit();
        try fixture.clickTag(perf_overlay.Page.why.tagName());
        try show(fixture, &many_things);
        try fixture.hoverPicture();
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        try expectEqual(frame_report.max_findings, fixture.run.scene.preview.perf_overlay.why.report.?.report.findings.len);
        try expect(perf_fixture.tagged(&dump, why_page.nameTag(1)) != null);
        try perf_fixture.expectPageLook(&dump, scale, goes_on);
    }
}

test "a row of the Why page keeps its number and its button, however long its name is" {
    const long_names: frame_report.Facts = .{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = 40,
        .scripts = &.{
            .{ .path = perf_fixture.long_path, .ms = 20, .who = .{ .entity = 3, .name = "Archer" }, .dearest_ms = 20 },
            .{ .path = perf_fixture.wide_path, .ms = 12, .who = .{ .entity = 4, .name = "Gate" }, .dearest_ms = 12 },
        },
        .gpu_ms = 9,
        .emitters = &.{.{ .who = .{ .entity = 5, .name = perf_fixture.long_entity }, .alive = 90_000, .ms = 7 }},
    };
    var goes_on = look;
    goes_on.all_shown = false;
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        const fixture = try openPanel(scale);
        defer fixture.deinit();
        try fixture.clickTag(perf_overlay.Page.why.tagName());
        try show(fixture, &long_names);
        try fixture.hoverPicture();
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        try expectEqualStrings(perf_fixture.long_entity, perf_fixture.tagged(&dump, why_page.nameTag(2)).?.text);
        for (0..3) |index| try expect(perf_fixture.tagged(&dump, why_page.selectTag(index)) != null);
        try perf_fixture.expectPageLook(&dump, scale, goes_on);
        try perf_fixture.expectSaysWhichFile(&dump, why_page.nameTag(0), perf_fixture.long_path, "");
        try perf_fixture.expectSaysWhichFile(&dump, why_page.nameTag(1), perf_fixture.wide_path, "");
    }
}

test "opened again, the panel is as tall as what the Why page has now, and in no frame lower" {
    const fixture = try openPanel(1);
    defer fixture.deinit();
    const fit = &fixture.run.scene.preview.perf_overlay.fit;
    try fixture.clickTag(perf_overlay.Page.why.tagName());
    try show(fixture, &many_things);
    // For longer than the panel follows the press that opened the page.
    try fixture.settle(perf_overlay.Fit.follow_frames);
    const tall = fit.height;
    try fixture.clickTag(perf_overlay.close_tag);
    // The game's own report from here: it is stopped, and there is a line to read.
    try fixture.pressTag(preview_pane.Tool.perf.tagName().?);
    var least = fit.height;
    for (0..6) |_| {
        try fixture.settle(1);
        least = @min(least, fit.height);
    }
    try fixture.hoverPicture();
    try fixture.settle(2);
    var dump = try fixture.capture();
    defer dump.deinit();
    try perf_fixture.expectPageLook(&dump, 1, .{ .at_edge = &.{why_page.verdict_tag}, .paragraphs = &.{why_page.verdict_tag} });
    try expect(fit.height < tall);
    try expectEqual(fit.height, least);
}

test "closed, the panel fades out with what the Why page said, and lets go of it then" {
    const fixture = try openPanel(1);
    defer fixture.deinit();
    try fixture.clickTag(perf_overlay.Page.why.tagName());
    try show(fixture, &one_thing);
    try fixture.settle(perf_overlay.Fit.follow_frames);
    try perf_fixture.expectFadesOutAsItWas(fixture, &.{ why_page.verdict_tag, why_page.nameTag(0), why_page.next_tag });
    try fixture.settle(1);
    try expectEqual(null, fixture.run.scene.preview.perf_overlay.why.report);
}
