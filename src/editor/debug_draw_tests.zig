//! **The debug-draw toggles in the tool bar, driven with a real mouse**,
//! through the pane harness at
//! 1.0 and 1.75:
//!
//! 1. the bug chip opens the menu, a row switches its layer through the op,
//!    Esc closes it, and the menu passes the layout lint with no finding;
//! 2. the LIVE picture then carries the collider lines where the collider is,
//!    and loses them when the layer goes off;
//! 3. the agent's `set_debug_draw` reaches the same picture, and what is on
//!    is kept in the PROJECT (`.zigame/debug_draw.json`) and put back the next
//!    time that project opens — never in another one;
//! 4. a narrow bar folds the chip into `⋯`, whose menu still opens it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane = @import("preview_pane.zig");
const debug_menu = @import("debug_menu.zig");
const settings_mod = @import("settings.zig");
const headless = @import("../gpu/headless.zig");
const ops_mod = @import("../ops/ops.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const debug_draw_file = @import("../project/debug_draw_file.zig");
const blocking_io = @import("../util/blocking_io.zig");
const math = @import("../math/vec.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const Transform = @import("../math/transform.zig").Transform;
const components = @import("../components/mod.zig");
const nav_ops = @import("../ops/nav_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Run = ui_dump.Run;
const Tool = preview_pane.Tool;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A sandbox project — a ground plane, a crate and a ball with colliders.
const Project3d = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Project3d {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Debug", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Project3d) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Press and release on a tagged widget, one frame each, then settle.
fn click(run: *Run, tag: []const u8) !void {
    try run.harness.open();
    errdefer if (run.harness.encoder != null) run.harness.close() catch {};
    try run.harness.moveToTag(tag);
    try run.harness.press();
    run.scene.draw();
    try run.harness.close();
    try run.harness.open();
    try run.harness.release();
    run.scene.draw();
    try run.harness.close();
    try run.settle(3);
}

fn pressKey(run: *Run, key: dvui.enums.Key) !void {
    try run.harness.open();
    try run.harness.pressKey(key);
    run.scene.draw();
    try run.harness.close();
    try run.settle(2);
}

/// Whether the last frame drew a tagged widget, read after the frame (the
/// window keeps the last frame's tags; `dvui.tagGet` needs a frame open).
fn tagShown(harness: *harness_mod.Harness, name: []const u8) bool {
    const found = harness.window().tags.get(name) orelse return false;
    return found.visible;
}

fn taggedRect(harness: *harness_mod.Harness, name: []const u8) !dvui.Rect.Physical {
    const found = harness.window().tags.get(name) orelse return error.TagNotFound;
    return found.rect;
}

test "the bug chip opens the debug-draw menu, a row switches its layer, Esc closes it: 1.0 and 1.75, lint clean" {
    for (ui_dump.scales) |scale| {
        var project = try Project3d.init();
        defer project.deinit();
        var run = try Run.open(allocator, project.session, .preview, scale, .rest);
        defer run.deinit();
        const pane = &run.scene.preview;
        try expect(!project.session.debug_draw.any());
        try expect(!tagShown(&run.harness, debug_menu.menu_tag));

        try click(&run, Tool.debug.tagName().?);
        try expect(pane.show_debug_menu);
        try expect(tagShown(&run.harness, debug_menu.menu_tag));
        // Every layer has its row.
        for (std.meta.tags(debug_draw.Layer)) |layer| try expect(tagShown(&run.harness, debug_menu.rowTag(layer)));

        try click(&run, debug_menu.rowTag(.colliders));
        try expect(project.session.debug_draw.eql(.{ .colliders = true }));
        // The menu stays open for the next tick.
        try expect(tagShown(&run.harness, debug_menu.menu_tag));
        try click(&run, debug_menu.rowTag(.contacts));
        try expect(project.session.debug_draw.eql(.{ .colliders = true, .contacts = true }));

        // The menu's layout at this scale: no finding anywhere in the pane.
        var lint = try run.harness.lintUi(run.scene, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("debug menu lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
        // The menu as pixels, recorded with `ZIGAME_UI_FIXTURES=write`.
        if (scale == 1.75) {
            try run.settle(ui_dump.Run.settle_frames);
            try @import("input_sheet_tests.zig").blessPopover(&run.harness, run.scene, "debug_menu@1.75", debug_menu.menu_tag, ds.tokens.current.radius_md, &.{ "debug_menu.zig", "preview_pane.zig" });
        }
        // …and it clears the drawer-free area it hangs in (inside the picture).
        const menu = try taggedRect(&run.harness, debug_menu.menu_tag);
        const picture = pane.content_rect.?;
        try expect(menu.x >= picture.x - 0.5 and menu.x + menu.w <= picture.x + picture.w + 0.5);
        try expect(menu.y >= picture.y - 0.5 and menu.y + menu.h <= picture.y + picture.h + 0.5);
        // Every row whole and inside the panel. Sized for control-height rows,
        // the panel was too short and dvui squeezed the LAST row to what was
        // left — its box drawn, its label gone (the fixture showed it; neither
        // the lint nor a containment check did, since the squeezed row still
        // fits). So every row must be as tall as the first.
        const first = try taggedRect(&run.harness, debug_menu.rowTag(.colliders));
        for (std.meta.tags(debug_draw.Layer)) |layer| {
            const row = try taggedRect(&run.harness, debug_menu.rowTag(layer));
            try std.testing.expectApproxEqAbs(first.h, row.h, 1.0);
            try expect(row.y >= menu.y - 0.5 and row.y + row.h <= menu.y + menu.h + 0.5);
        }

        // A second click on a row clears it; the chip closes the menu.
        try click(&run, debug_menu.rowTag(.contacts));
        try expect(project.session.debug_draw.eql(.{ .colliders = true }));
        try click(&run, Tool.debug.tagName().?);
        try expect(!pane.show_debug_menu);
        // Esc closes it too.
        try click(&run, Tool.debug.tagName().?);
        try expect(pane.show_debug_menu);
        // The pointer over the picture, so the preview owns the keys.
        try run.harness.open();
        try run.harness.moveTo(picture.x + picture.w / 2, picture.y + picture.h * 0.8);
        run.scene.draw();
        try run.harness.close();
        try pressKey(&run, .escape);
        try expect(!pane.show_debug_menu);
        // Closing the menu leaves the layers as they were.
        try expect(project.session.debug_draw.eql(.{ .colliders = true }));
    }
}

fn entityNamed(session: *Session, name: []const u8) !u32 {
    var iterator = session.world.entityIterator();
    while (iterator.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) return entity;
    }
    return error.NoSuchEntity;
}

/// The preview's own render target, read back.
fn picturePixels(run: *Run) ![]u8 {
    const scene = &run.scene.preview.scene;
    const target = &(scene.target orelse return error.NoTarget);
    return headless.readback(allocator, run.harness.device.instance, run.harness.device.device, run.harness.device.queue, target);
}

/// Where a world point lands in the preview's target, through the camera the
/// pane draws with.
fn targetPixel(run: *Run, point: math.Vec) [2]usize {
    const scene = &run.scene.preview.scene;
    const target = scene.target.?;
    const width: f32 = @floatFromInt(target.width);
    const height: f32 = @floatFromInt(target.height);
    const matrices = scene.cameraMatrices(width / height);
    const view = debug_draw.View.init(matrices.view, matrices.proj, width, height);
    const at = view.project(point).?;
    return .{ @intFromFloat(std.math.clamp(at[0], 3, width - 4)), @intFromFloat(std.math.clamp(at[1], 3, height - 4)) };
}

/// The largest channel change in the 7 x 7 patch around `pixel`.
fn changeAround(before: []const u8, after: []const u8, width: usize, pixel: [2]usize) u32 {
    var best: u32 = 0;
    var row = pixel[1] - 3;
    while (row <= pixel[1] + 3) : (row += 1) {
        var column = pixel[0] - 3;
        while (column <= pixel[0] + 3) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| {
                const a: i32 = before[index + channel];
                const b: i32 = after[index + channel];
                best = @max(best, @abs(a - b));
            }
        }
    }
    return best;
}

test "the live picture draws the colliders where they are, and nothing once the layer is off" {
    for (ui_dump.scales) |scale| {
        var project = try Project3d.init();
        defer project.deinit();
        var run = try Run.open(allocator, project.session, .preview, scale, .rest);
        defer run.deinit();
        run.scene.live_preview = true;
        try run.settle(ui_dump.Run.settle_frames);
        const width = run.scene.preview.scene.target.?.width;

        const off = try picturePixels(&run);
        defer allocator.free(off);
        try click(&run, Tool.debug.tagName().?);
        try click(&run, debug_menu.rowTag(.colliders));
        // Close the menu so the picture under it is the whole picture.
        try click(&run, Tool.debug.tagName().?);
        try run.settle(2);
        const on = try picturePixels(&run);
        defer allocator.free(on);

        // The crate's collider: the middles of two of its top face's edges,
        // through the crate's own (turned) transform.
        const crate = try entityNamed(project.session, "Crate");
        const placed = project.session.world.getComponent(crate, Transform).?.*;
        for ([_]math.Vec{ math.vec3(0, 0.5, 0.5), math.vec3(0.5, 0.5, 0) }) |local| {
            const point = placed.position + math.rotate(placed.rotation, local);
            try expect(changeAround(off, on, width, targetPixel(&run, point)) > 40);
        }
        // The ground plane's grid, on the floor well away from anything else.
        try expect(changeAround(off, on, width, targetPixel(&run, math.vec3(2, 0, 2))) > 40);
        // The sky above the scene is untouched.
        try expect(changeAround(off, on, width, .{ width / 2, 6 }) <= 16);
        // The overlay batch the renderer drew is the debug draw's: colliders
        // only, nothing is selected so there is no gizmo in it.
        try expect(!run.scene.preview.overlay.isEmpty());

        // Off again: the picture is the one without.
        try click(&run, Tool.debug.tagName().?);
        try click(&run, debug_menu.rowTag(.colliders));
        try click(&run, Tool.debug.tagName().?);
        try run.settle(2);
        const again = try picturePixels(&run);
        defer allocator.free(again);
        try reference_picture.expectSame(off, again);
        try expect(run.scene.preview.overlay.isEmpty());
    }
}

test "the agent's set_debug_draw reaches the picture, and what is on is kept in the project" {
    var project = try Project3d.init();
    defer project.deinit();
    var settings = try ScratchSettings.init(null);
    defer settings.deinit();
    // Last session, the person had contacts on in THIS project.
    try debug_draw_file.write(&project.session.project, allocator, .{ .contacts = true });

    var run = try Run.open(allocator, project.session, .preview, 1.75, .rest);
    defer run.deinit();
    run.scene.preview.settings_store = &settings.store;
    try run.settle(2);
    // Put back into the session on the first frame with a store.
    try expect(project.session.debug_draw.eql(.{ .contacts = true }));

    // The agent turns colliders on (the MCP tool is this op through the
    // mailbox): the pane draws them on its next frame…
    _ = try project.session.ops().setDebugDraw(.{ .show = .{ .colliders = true } });
    try run.settle(2);
    try expect(!run.scene.preview.overlay.isEmpty());
    // …and what is on is written down in the project for the next open.
    try expect(debug_draw_file.read(&project.session.project, allocator).eql(.{ .colliders = true, .contacts = true }));

    // The person's click goes the same way.
    try click(&run, Tool.debug.tagName().?);
    try click(&run, debug_menu.rowTag(.contacts));
    try expect(debug_draw_file.read(&project.session.project, allocator).eql(.{ .colliders = true }));
}

test "over hills the live picture gets the walkable ground a little at a time, and all of it in the end" {
    var project = try Project3d.init();
    defer project.deinit();
    const session = project.session;
    const hills = try session.world.createNamedEntity("Hills");
    try session.world.setComponent(hills, Transform, .{ .position = math.vec3(0, -6, 0) });
    try session.world.setComponent(hills, components.Terrain, .{ .size = 90, .resolution = 64, .height = 9, .frequency = 0.07, .seed = 5 });
    var run = try Run.open(allocator, session, .preview, 1, .rest);
    defer run.deinit();
    try run.settle(2);
    _ = try session.ops().setDebugDraw(.{ .only = .{ .nav_mesh = true } });
    // All of the ground is known at once: only to cut it is left.
    nav_ops.show(session, null, std.math.maxInt(usize));
    const cuts = &run.scene.preview.scene.debug.builder.ground.cuts;
    try run.settle(1);
    try expect(cuts.behind and cuts.looks > 0);
    try expect(cuts.looks < 4 * debug_draw.ground_looks_a_frame);
    const first = run.scene.preview.overlay.triangles.items.len;
    try expect(first > 0);
    var frames: usize = 1;
    while (cuts.behind) : (frames += 1) {
        try expect(frames < 300);
        try run.settle(1);
    }
    try expect(run.scene.preview.overlay.triangles.items.len > first);
    // The layer off: nothing of it stays in memory.
    _ = try session.ops().setDebugDraw(.{ .only = .{} });
    try run.settle(1);
    try expectEqual(0, cuts.list.capacity);
    try expectEqual(0, run.scene.preview.scene.debug.builder.ground.triangles.capacity);
}

/// A person's `editor.json` in a scratch folder, read the way the editor
/// reads its own (`Store.loadPath`) — never this machine's real one.
const ScratchSettings = struct {
    tmp: std.testing.TmpDir,
    store: settings_mod.Store,

    /// `text` is the file's content; null starts with no file at all.
    fn init(text: ?[]const u8) !ScratchSettings {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings_mod.file_name });
        defer allocator.free(file);
        if (text) |contents| try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = contents });
        return .{ .tmp = tmp, .store = settings_mod.Store.loadPath(allocator, file) };
    }

    fn deinit(self: *ScratchSettings) void {
        self.store.deinit();
        self.tmp.cleanup();
    }
};

/// A person's `editor.json` on 2026-10-10: two layers a live drive of the
/// physics kit left on, in another project, weeks before.
const editor_json_with_layers =
    \\{"split_ratio":0.38,"debug_draw":{"motors":true,"ropes":true},"tour_done":true}
;

test "a fresh project opens with no debug lines, whatever another project left on" {
    // The baseline run (docs/GAME_QUALITY.md, shortfall 6): every one of the
    // agent's screenshots of a fresh platformer came back with
    // "debug: motors,ropes" — the editor put the person's layers from
    // `editor.json` into every project it opened.
    var settings = try ScratchSettings.init(editor_json_with_layers);
    defer settings.deinit();
    var project = try Project3d.init();
    defer project.deinit();
    var run = try Run.open(allocator, project.session, .preview, 1.0, .rest);
    defer run.deinit();
    run.scene.preview.settings_store = &settings.store;
    try run.settle(3);
    if (project.session.debug_draw.any()) {
        var buffer: [debug_draw.toggles.max_list_len]u8 = undefined;
        std.debug.print("a fresh project opened with debug layers on: {s}\n", .{project.session.debug_draw.format(&buffer)});
        return error.DebugLayersLeaked;
    }
    // …so an agent's screenshot that names none carries none.
    try expect(!(try project.session.ops().getDebugDraw()).any());
}

test "the layers a person turns on come back to that project, and to no other" {
    var settings = try ScratchSettings.init(null);
    defer settings.deinit();
    var first = try Project3d.init();
    defer first.deinit();
    {
        var run = try Run.open(allocator, first.session, .preview, 1.0, .rest);
        defer run.deinit();
        run.scene.preview.settings_store = &settings.store;
        try run.settle(2);
        try expect(!first.session.debug_draw.any());
        // The person (or the agent) turns colliders on while debugging here.
        _ = try first.session.ops().setDebugDraw(.{ .show = .{ .colliders = true } });
        try run.settle(2);
    }
    // The editor opens the same folder again: the colliders are back.
    {
        const again = try Session.open(allocator, blocking_io.io(), first.root);
        defer again.deinit();
        try again.loadDefaultScene();
        var run = try Run.open(allocator, again, .preview, 1.0, .rest);
        defer run.deinit();
        run.scene.preview.settings_store = &settings.store;
        try run.settle(2);
        try expect(again.debug_draw.eql(.{ .colliders = true }));
    }
    // Another project, the same person: nothing on.
    var second = try Project3d.init();
    defer second.deinit();
    {
        var run = try Run.open(allocator, second.session, .preview, 1.0, .rest);
        defer run.deinit();
        run.scene.preview.settings_store = &settings.store;
        try run.settle(2);
        if (second.session.debug_draw.any()) {
            std.debug.print("one project's debug layers reached another\n", .{});
            return error.DebugLayersLeaked;
        }
    }
}

test "an editor screenshot carries the layers it asked for and never the gizmo" {
    var project = try Project3d.init();
    defer project.deinit();
    var run = try Run.open(allocator, project.session, .preview, 1.0, .rest);
    defer run.deinit();
    run.scene.live_preview = true;
    // The session's screenshot backend is the preview's own scene, as the
    // editor wires it (`project_runtime.zig`).
    project.session.setRenderer(run.scene.preview.scene.sessionRenderer());
    defer project.session.setRenderer(null);
    try run.settle(ui_dump.Run.settle_frames);
    const path = ".zigame/screenshots/debug-editor.png";

    const shoot = struct {
        fn pixels(session: *Session, debug: ?debug_draw.Toggles) ![]u8 {
            try session.ops().screenshot(.{ .path = path, .width = 320, .height = 180, .camera = .editor, .debug_draw = debug });
            const bytes = try session.project.readFile(allocator, path, 16 << 20);
            defer allocator.free(bytes);
            var image = try @import("../image/png.zig").decode(allocator, bytes);
            const copy = try allocator.dupe(u8, image.rgba);
            image.deinit(allocator);
            return copy;
        }
    };

    const plain = try shoot.pixels(project.session, null);
    defer allocator.free(plain);
    // Select the crate: the pane's own overlay now holds its gizmo…
    run.scene.preview.drawer.state.select(try entityNamed(project.session, "Crate"));
    try run.settle(3);
    try expect(!run.scene.preview.overlay.isEmpty());
    // …and the screenshot does not: the handles are sized for the preview's
    // camera, and the picture is the game's.
    const selected = try shoot.pixels(project.session, null);
    defer allocator.free(selected);
    try reference_picture.expectSame(plain, selected);
    // Asked for colliders, it carries them.
    const with_lines = try shoot.pixels(project.session, .{ .colliders = true });
    defer allocator.free(with_lines);
    try reference_picture.expectNotSame(plain, with_lines);
    // …and the pane's overlay is back in place for the next live frame.
    try expect(run.scene.preview.scene.renderer.overlay_batch == @as(?*const debug_draw.Batch, &run.scene.preview.overlay));
}

test "a narrow bar folds the bug chip into ⋯, whose menu still opens the debug-draw menu" {
    var project = try Project3d.init();
    defer project.deinit();
    const scale: f32 = 1.75;
    // 760 logical wide: the chat keeps its 320-pixel minimum (`Shell.clampRatio`,
    // which the scene applies as the shell does), so the preview is ~430 px,
    // under the wide bar's ~500. (It said 640 until the scene clamped: 30 % of
    // 640 was a 190-pixel chat no shell ever draws.)
    var harness = try harness_mod.openShared(allocator, @intFromFloat(760 * scale), @intFromFloat(640 * scale));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    const scene = try ui_dump.Scene.create(allocator, &harness, project.session);
    defer scene.destroy();
    try harness.settle(scene, ui_dump.Run.settle_frames);
    // Narrow: no bug chip on the bar, a `⋯` instead.
    try expect(!tagShown(&harness, Tool.debug.tagName().?));
    try expect(tagShown(&harness, Tool.overflow.tagName().?));

    try harness.open();
    try harness.moveToTag(Tool.overflow.tagName().?);
    try harness.press();
    try harness.release();
    scene.draw();
    try harness.close();
    try harness.settle(scene, 3);
    try expect(scene.preview.show_overflow);

    // The `⋯` menu's "Debug draw…" row, found by its text's widget: it is the
    // row whose button carries the `overflow_debug` icon, pressed by position
    // through the dump rather than guessed.
    var dump = try ui_dump.captureUi(allocator, &harness, scene, .{ .scale = scale });
    defer dump.deinit();
    var row_rect: ?@import("ui_lint.zig").Rect = null;
    for (dump.frame.widgets) |widget| {
        if (std.mem.indexOf(u8, widget.text, "Debug draw") != null) row_rect = widget.physical;
    }
    const rect = row_rect orelse return error.NoDebugRow;
    try harness.clickAt(scene, rect.x + rect.w / 2, rect.y + rect.h / 2);
    try harness.settle(scene, 3);
    try expect(!scene.preview.show_overflow);
    try expect(scene.preview.show_debug_menu);
    try expect(tagShown(&harness, debug_menu.menu_tag));
    // It hangs from the `⋯`, inside the picture.
    const menu = try taggedRect(&harness, debug_menu.menu_tag);
    const picture = scene.preview.content_rect.?;
    try expect(menu.x >= picture.x - 0.5 and menu.x + menu.w <= picture.x + picture.w + 0.5);
    // And its rows work like the wide bar's.
    try harness.open();
    try harness.moveToTag(debug_menu.rowTag(.triggers));
    try harness.press();
    try harness.release();
    scene.draw();
    try harness.close();
    try harness.settle(scene, 3);
    try expect(project.session.debug_draw.eql(.{ .triggers = true }));
}
