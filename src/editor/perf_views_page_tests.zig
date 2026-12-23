//! **The performance panel's "Views" page**: a press shows the picture in the
//! colours of what it costs, and the page says what each colour is; a view the
//! agent asks for opens the page; closing the panel gives the game its picture
//! back; and it measures clean at 1.0 and 1.75.
//!
//! Driven through the whole shell with a real mouse, over a picture the pane
//! draws itself.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const preview_pane = @import("preview_pane.zig");
const Shell = @import("shell.zig").Shell;
const ui_dump = @import("ui_dump.zig");
const views = @import("../debug_draw/views.zig");
const views_page = @import("perf_views_page.zig");

const Fixture = perf_fixture.Fixture;
const View = views.View;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The colour of the words the game has on its screen.
const words_color = [3]u8{ 255, 0, 255 };

/// The shell, stopped, with a cube before its camera.
fn openShell(scale: f32) !*Fixture {
    const fixture = Fixture.open(scale, false) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
    errdefer fixture.deinit();
    // The pane draws the world, as in the real shell.
    fixture.run.scene.live_preview = true;
    _ = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    // The pane makes its picture once its size has stood still for a while.
    try fixture.settle(ui_dump.Run.settle_frames);
    return fixture;
}

/// What the pane shows of the game right now.
fn pictureOf(fixture: *Fixture) ![]u8 {
    const scene = &fixture.run.scene.preview.scene;
    return headless.readback(allocator, scene.instance, scene.device, scene.renderer.queue, &(scene.target orelse return error.NoPicture));
}

fn shows(picture: []const u8, color: [3]u8) bool {
    var at: usize = 0;
    while (at < picture.len) : (at += 4) if (std.mem.eql(u8, picture[at..][0..3], &color)) return true;
    return false;
}

test "the Views page shows what somebody presses in the picture's place, until the panel is closed" {
    const fixture = try openShell(1);
    defer fixture.deinit();
    const overlay = &fixture.run.scene.preview.perf_overlay;
    _ = try fixture.session.ops().spawn(.{ .name = "Score", .components_json = "{\"Label\":{\"text\":\"SCORE\",\"size\":200,\"color\":[1,0,1,1]}}" });
    try fixture.settle(ui_dump.Run.settle_frames);
    const before = try pictureOf(fixture);
    defer allocator.free(before);
    try expect(!shows(before, views.empty_color));
    try expect(shows(before, words_color));

    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(perf_overlay.Page.views.tagName());
    try expectEqual(View.none, fixture.session.debug_view);
    try fixture.clickTag(views_page.buttonTag(.overdraw));
    try expectEqual(View.overdraw, fixture.session.debug_view);
    {
        const picture = try pictureOf(fixture);
        defer allocator.free(picture);
        // The background is no surface, and the crate is drawn once.
        try expect(shows(picture, views.empty_color));
        try expect(shows(picture, View.overdraw.steps()[0].color));
        // Nothing of the game's own screens lies over it.
        try expect(!shows(picture, words_color));
        var dump = try fixture.capture();
        defer dump.deinit();
        for (View.overdraw.steps(), 0..) |step, index| {
            const row = perf_fixture.tagged(&dump, views_page.stepTag(index)) orelse return error.NoLegend;
            try std.testing.expectEqualStrings(step.says, row.text);
        }
        try expect(perf_fixture.tagged(&dump, views_page.stepTag(View.overdraw.steps().len)) == null);
        try expect(perf_fixture.tagged(&dump, views_page.advice_tag) != null);
    }
    // On another page it is still shown; without the panel it is not.
    try fixture.clickTag(perf_overlay.Page.frames.tagName());
    try expectEqual(View.overdraw, fixture.session.debug_view);
    try fixture.clickTag(perf_overlay.close_tag);
    try fixture.settle(2);
    try expect(!overlay.open);
    try expectEqual(View.none, fixture.session.debug_view);
    const after = try pictureOf(fixture);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "closed while a view is on, the panel is as tall as it was until it has faded out" {
    const fixture = try openShell(1);
    defer fixture.deinit();
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(perf_overlay.Page.views.tagName());
    // It has more to say than the page of the game's own picture.
    try fixture.clickTag(views_page.buttonTag(.overdraw));
    try fixture.settle(perf_overlay.Fit.follow_frames);
    try perf_fixture.expectFadesOutAsItWas(fixture, &.{views_page.shows_tag});
    try expectEqual(View.none, fixture.session.debug_view);
}

test "a view the agent asks for opens the panel on the page that says what its colours are" {
    const fixture = try openShell(1);
    defer fixture.deinit();
    const overlay = &fixture.run.scene.preview.perf_overlay;
    try expect(!overlay.open);
    try expectEqual(View.lights, try fixture.session.ops().debugView(.lights));
    // The panel comes in over a few frames.
    try fixture.settle(20);
    try expect(overlay.open);
    {
        var dump = try fixture.capture();
        defer dump.deinit();
        const last = perf_fixture.tagged(&dump, views_page.stepTag(View.lights.steps().len - 1)) orelse return error.NoLegend;
        try std.testing.expectEqualStrings("ten or more", last.text);
    }
    // It takes it back: the panel stays, with the game behind it.
    try expectEqual(View.none, try fixture.session.ops().debugView(.none));
    try fixture.settle(2);
    try expect(overlay.open);
    // And the person ends the next one, by key.
    _ = try fixture.session.ops().debugView(.shadows);
    try fixture.settle(2);
    try fixture.hoverPicture();
    try fixture.pressKey(.f3);
    try expect(!overlay.open);
    try expectEqual(View.none, fixture.session.debug_view);
}

test "in the smallest window every page and every view has a button that can be pressed" {
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        const window = [2]u32{ @intFromFloat(@ceil(Shell.min_window_width)), Shell.min_window_height };
        const fixture = Fixture.openIn(.{ .scale = scale, .window = window }, false) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
        defer fixture.deinit();
        fixture.run.scene.live_preview = true;
        try fixture.settle(ui_dump.Run.settle_frames);
        try fixture.hoverPicture();
        try fixture.pressKey(.f3);
        for (std.enums.values(perf_overlay.Page)) |page| {
            errdefer std.debug.print("@{d}: {t}\n", .{ scale, page });
            try fixture.clickTag(page.tagName());
            try expectEqual(page, fixture.run.scene.preview.perf_overlay.page);
            if (page != .views) try expectWhole(fixture, scale);
        }
        for (std.enums.values(View)) |view| {
            errdefer std.debug.print("@{d}: {t}\n", .{ scale, view });
            try fixture.clickTag(views_page.buttonTag(view));
            try expectEqual(view, fixture.session.debug_view);
            try expectWhole(fixture, scale);
        }
    }
}

/// Every button of the panel has the room its word needs, and the panel is
/// laid out as in a large window. A page that has no room there is scrolled.
fn expectWhole(fixture: *Fixture, scale: f32) !void {
    try fixture.hoverPicture();
    try fixture.settle(8);
    var dump = try fixture.capture();
    defer dump.deinit();
    for (std.enums.values(perf_overlay.Page)) |page| if (perf_fixture.tagged(&dump, page.tagName()) == null) return error.NoButton;
    try perf_fixture.expectPageLook(&dump, scale, .{ .all_shown = false });
}

test "what the textures view advises goes by whether their budget has room for what is seen" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        // Nothing draws the world here, so what the session was told stands.
        const fixture = Fixture.open(scale, false) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
        defer fixture.deinit();
        try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
        try fixture.clickTag(perf_overlay.Page.views.tagName());
        try fixture.clickTag(views_page.buttonTag(.textures));
        for ([_]bool{ false, true }) |no_room| {
            errdefer std.debug.print("@{d}: without room {}\n", .{ scale, no_room });
            fixture.session.noteRender(.{ .textures = .{ .streaming = true, .streamed = 1, .short_bytes = if (no_room) 4096 else 0 } });
            try fixture.hoverPicture();
            try fixture.settle(8);
            var dump = try fixture.capture();
            defer dump.deinit();
            for ([_][]const u8{ views.advice.too_fine, views.advice.too_coarse, views.advice.no_room }, [_]bool{ true, !no_room, no_room }) |advice, wanted| {
                const words = try std.mem.replaceOwned(u8, allocator, advice, "`", "");
                defer allocator.free(words);
                errdefer std.debug.print("{s}\n", .{words});
                try expectEqual(wanted, perf_fixture.isSeen(&dump, words));
            }
            try perf_fixture.expectPageLook(&dump, scale, .{ .paragraphs = &.{ views_page.shows_tag, views_page.advice_tag } });
        }
    }
}

test "the Views page measures clean at 1.0 and 1.75, whatever it shows" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = try openShell(scale);
        defer fixture.deinit();
        try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
        try fixture.clickTag(perf_overlay.Page.views.tagName());
        for (std.enums.values(View)) |view| {
            errdefer std.debug.print("@{d}: {s}\n", .{ scale, @tagName(view) });
            // A real press, so each button has to be where a pointer can be.
            try fixture.clickTag(views_page.buttonTag(view));
            try expectEqual(view, fixture.session.debug_view);
            try fixture.hoverPicture();
            try fixture.settle(8);
            var dump = try fixture.capture();
            defer dump.deinit();
            try perf_fixture.expectPageLook(&dump, scale, .{
                .at_edge = &.{ views_page.buttonTag(.none), views_page.shows_tag },
                .paragraphs = if (view == .none) &.{views_page.shows_tag} else &.{ views_page.shows_tag, views_page.advice_tag },
            });
        }
    }
}
