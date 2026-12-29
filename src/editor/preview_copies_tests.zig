//! Copies of a model placed and removed with a real synthetic mouse, at both scales (`preview_copies.zig`).
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const preview_copies = @import("preview_copies.zig");
const fixtures = @import("../assets/fixtures.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const api = @import("../ops/api.zig");

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Press where the pointer is in one frame and let go in the next.
fn pressHere(fixture: *Fixture) !void {
    const harness = fixture.harness;
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

fn clickTag(fixture: *Fixture, tag: []const u8) !void {
    try fixture.harness.open();
    try fixture.harness.moveToTag(tag);
    try pressHere(fixture);
}

/// Turn the wheel over the drawer until the button is in sight: the card is longer than the room under the tree.
fn scrollToButton(fixture: *Fixture) !void {
    const harness = fixture.harness;
    for (0..60) |_| {
        const button = harness.window().tags.get(preview_copies.button_tag) orelse return error.NoButton;
        const room = fixture.preview.drawer.panelMeasure().viewport;
        // All of it: the middle of one that is half out of sight can't be clicked.
        if (button.rect.y >= room.y and button.rect.y + button.rect.h <= room.y + room.h) return;
        try harness.open();
        try harness.moveTo(button.rect.x + 4, room.center().y);
        try harness.wheel(-2);
        fixture.draw();
        try harness.close();
        try fixture.settle(2);
    }
    return error.NotOnScreen;
}

fn clickAt(fixture: *Fixture, at: dvui.Point.Physical, with_shift: bool) !void {
    const harness = fixture.harness;
    try harness.open();
    try harness.moveTo(at.x, at.y);
    fixture.draw();
    try harness.close();
    try harness.open();
    if (with_shift) try harness.holdMod(.lshift);
    try pressHere(fixture);
    if (!with_shift) return;
    try harness.open();
    try harness.releaseMod(.lshift);
    fixture.draw();
    try harness.close();
}

/// The pixel of a point of the level.
fn pixelOf(fixture: *Fixture, point: math.Vec) dvui.Point.Physical {
    const rect = fixture.preview.content_rect.?;
    const matrices = fixture.preview.scene.cameraMatrices(rect.w / rect.h);
    const clip = zm.mul(zm.mul(zm.f32x4(point[0], point[1], point[2], 1), matrices.view), matrices.proj);
    return .{ .x = rect.x + rect.w * (0.5 + 0.5 * clip[0] / clip[3]), .y = rect.y + rect.h * (0.5 - 0.5 * clip[1] / clip[3]) };
}

test "copies are placed and removed with the mouse while the card's button is on, and Esc ends it" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const session = fixture.session;
        const mesh = try fixtures.boxGlb(allocator, .{ 0.2, 0.4, 0.2 });
        defer allocator.free(mesh);
        try session.project.writeFile("assets/post.glb", mesh);
        const posts = try session.ops().spawn(.{ .name = "Posts", .components_json = "{\"Transform\":{},\"ModelScatter\":{\"mesh\":\"assets/post.glb\",\"solid\":true}}" });
        fixture.preview.drawer.state.selectAndOpen(posts);
        try fixture.settle(60);
        const drawer = &fixture.preview.drawer;
        try expect(harness.window().tags.get(preview_copies.hint_tag) == null);
        try scrollToButton(&fixture);
        try clickTag(&fixture, preview_copies.button_tag);
        try expectEqual(@as(?api.Entity, posts), drawer.placing_copies);
        try fixture.settle(20);
        try expect(harness.window().tags.get(preview_copies.hint_tag) != null);

        const spots = [_][3]f32{ .{ -1.5, 0, 1 }, .{ -0.8, 0, 1.6 } };
        for (spots) |spot| try clickAt(&fixture, pixelOf(&fixture, math.vec3(spot[0], spot[1], spot[2])), false);
        {
            const told = try session.ops().copies(allocator, .{ .entity = posts, .most_listed = 10 });
            defer told.deinit();
            errdefer std.debug.print("@{d}: {s} {any}\n", .{ scale, fixture.preview.notice, told.rows });
            try expectEqual(2, told.rows.len);
            // It stands where the pointer was: its own middle is 0.4 m above its foot.
            for (spots, told.rows) |spot, row| {
                for ([_]usize{ 0, 2 }) |axis| try std.testing.expectApproxEqAbs(spot[axis], row.position[axis], 0.05);
                try std.testing.expectApproxEqAbs(spot[1] + 0.4, row.position[1], 0.05);
            }
        }
        // The selection is what it was, and nothing was committed yet: a burst is one step of Undo.
        try expectEqual(posts, drawer.state.selection.primary().?);
        try expect(fixture.preview.pending.count > 0);

        try clickAt(&fixture, pixelOf(&fixture, math.vec3(-1.5, 0.4, 1)), true);
        {
            const told = try session.ops().copies(allocator, .{ .entity = posts, .most_listed = 10 });
            defer told.deinit();
            try expectEqual(1, told.rows.len);
            try std.testing.expectApproxEqAbs(@as(f32, -0.8), told.rows[0].position[0], 0.05);
        }
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "preview_copies.zig")) continue;
            std.debug.print("@{d}: {s}:{d}: {s}\n", .{ scale, finding.src_file, finding.src_line, finding.message });
            return error.LayoutFinding;
        }

        try harness.open();
        try harness.pressKey(.escape);
        fixture.draw();
        try harness.close();
        try fixture.settle(20);
        try expect(drawer.placing_copies == null);
        try expect(harness.window().tags.get(preview_copies.hint_tag) == null);
        // A click selects again, and places nothing.
        try clickAt(&fixture, pixelOf(&fixture, math.vec3(-2.5, 0, 1)), false);
        const told = try session.ops().copies(allocator, .{ .entity = posts });
        defer told.deinit();
        try expectEqual(1, told.total);
        try expect(drawer.state.selection.primary() != posts);
    }
}
