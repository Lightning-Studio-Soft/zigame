//! **The add palette's destination row, measured**:
//! two radios, "under <selection>" and "at the scene root", each a
//! real click, and the drawer's layout lint at zero at 1.0 and 1.75 in both
//! states — the row replaced a line and a checkbox that said the scene root
//! twice (live drive, 2026-09-24).
const std = @import("std");
const dvui = @import("dvui");

const ui_dump = @import("ui_dump.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;

test "the palette's two destinations are radios that switch, and the drawer lints clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        defer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "platformer", "Palette", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var scene = try ui_dump.Scene.init(allocator, &harness, session);
        defer scene.deinit();

        // "Platform 1" selected, the drawer open on the palette.
        var iterator = session.world.entityIterator();
        const platform = while (iterator.next()) |entity| {
            if (std.mem.eql(u8, session.world.getName(entity) orelse "", "Platform 1")) break entity;
        } else return error.NoPlatform;
        scene.preview.drawer.state.selectAndOpen(platform);
        scene.preview.drawer.palette_at_root = false;
        scene.preview.drawer.openPalette();
        try harness.settle(&scene, ui_dump.Run.settle_frames);

        for ([_]bool{ false, true }) |at_root| {
            if (at_root) {
                // Click the second radio's label: the whole radio is the hit area.
                const found = try findLabel(&harness, &scene, "at the scene root");
                try harness.clickAt(&scene, found.x, found.y);
                try std.testing.expect(scene.preview.drawer.palette_at_root);
                try std.testing.expectEqual(@as(?u32, null), scene.preview.drawer.paletteParent());
            } else {
                try std.testing.expectEqual(@as(?u32, platform), scene.preview.drawer.paletteParent());
            }
            var lint = try harness.lintUi(&scene, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            // The whole shell's frame, palette open: nothing, in either state.
            for (lint.findings.items) |finding| {
                std.debug.print("palette @{d} at_root={}: {s}:{d} {s} {s}: {s}\n", .{ scale, at_root, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
            }
            try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        }
        // …and the first radio puts it back under the selection.
        const under = try findLabel(&harness, &scene, "under Platform 1");
        try harness.clickAt(&scene, under.x, under.y);
        try std.testing.expect(!scene.preview.drawer.palette_at_root);
    }
}

/// The centre of a destination radio, by its tag.
fn findLabel(harness: *harness_mod.Harness, scene: *ui_dump.Scene, text: []const u8) !struct { x: f32, y: f32 } {
    const tag = if (std.mem.startsWith(u8, text, "at ")) inspect_drawer.palette_at_root_tag else inspect_drawer.palette_under_tag;
    // Inside a frame: dvui answers tags only between `begin` and `end`.
    try harness.open();
    const found = dvui.tagGet(tag);
    scene.draw();
    try harness.close();
    const centre = (found orelse return error.NoRadio).rect.center();
    return .{ .x = centre.x, .y = centre.y };
}
