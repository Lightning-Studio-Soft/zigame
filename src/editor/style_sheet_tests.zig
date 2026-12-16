//! **The `/style` sheet** through both panes with a real mouse:
//! `/style` asks for it, every style's swatch is
//! rendered through the session's renderer and each one is a different
//! picture, a click dresses the game through `set_art_style` and says so,
//! the mark follows the project, the layout lints clean at 1.0 and 1.75, and
//! Esc closes it.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const style_sheet = @import("style_sheet.zig");
const art_styles = @import("../project/art_styles.zig");
const art_style_ops = @import("../ops/art_style_ops.zig");
const components = @import("../components/mod.zig");

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(900 * scale));
    harness.scale = scale;
    return harness;
}

/// Click a tagged widget in one frame (press) and the next (release).
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

test "/style: every swatch rendered and distinct, a click dresses the game, lint clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        // The editor hands the session its preview's renderer (project_runtime).
        fixture.session.setRenderer(fixture.preview.scene.sessionRenderer());
        defer fixture.session.setRenderer(null);
        try fixture.settle(6);

        // The chat's bare `/style` asks for the sheet; the shell hands it over.
        try fixture.typeInComposer("/style");
        try fixture.chord(.enter, .none);
        const request = fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.style, request.which);
        fixture.preview.openStyle();
        try fixture.settle(style_sheet.choices.len + 4);
        try expect(harness.window().tags.get(style_sheet.sheet_tag) != null);

        // One swatch a frame: all made, each its own picture.
        const sheet = &fixture.preview.style_sheet;
        try expect(sheet.swatchesDone());
        for (sheet.thumbs, 0..) |thumb, index| {
            const bytes = thumb orelse {
                std.debug.print("no swatch for {s}\n", .{style_sheet.choices[index].name()});
                return error.TestUnexpectedResult;
            };
            for (sheet.thumbs[index + 1 ..]) |other| try expect(!std.mem.eql(u8, bytes, other.?));
        }
        inline for (style_sheet.choices) |choice| {
            try expect(harness.window().tags.get(comptime style_sheet.buttonTag(choice)) != null);
        }

        // The layout, with every swatch drawn.
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "style_sheet.zig")) continue;
            std.debug.print("style sheet lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);

        // A click on Toon: the project wears it, the scene's things carry its
        // line, and the sheet says what changed.
        try expect(art_style_ops.current(fixture.session) == null);
        try click(&fixture, comptime style_sheet.buttonTag(.{ .style = .toon }));
        try expectEqual(art_styles.Style.toon, art_style_ops.current(fixture.session).?);
        try expect(fixture.session.world.entitiesWith(components.Outline).len > 0);
        try expect(harness.window().tags.get(style_sheet.result_tag) != null);
        try expectEqual(art_styles.Style.toon, sheet.wearing.?);

        // The mark follows a change made elsewhere (the agent, the CLI).
        const answer = try fixture.session.ops().setArtStyle(allocator, .{ .style = "pixel" });
        allocator.free(answer);
        try fixture.settle(2);
        try expectEqual(art_styles.Style.pixel, sheet.wearing.?);

        // Esc closes it.
        try fixture.chord(.escape, .none);
        try expect(!sheet.open);
    }
}
