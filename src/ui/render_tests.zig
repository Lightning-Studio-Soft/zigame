//! **Gate 11 step 9: a screenshot fixture per screen** (`src/ops/gate11_tests.zig`).
//!
//! Every other clause of the Phase 11 gate is a number — a rectangle, a fill, a
//! finding — and belongs in the core-tier gate file. This one is a picture, so
//! it lives here, needs a GPU and a display, and is named from
//! `gpu/hud_dvui.zig` so `test:all` runs it.
//!
//! What it proves that the layout tests cannot: that the widgets are actually
//! **painted** — the panel's fill, the button's focus ring, the bar's filled
//! part and the words on it — through the same dvui window and the same second
//! encoder the HUD's labels have used since D14.
//!
//! Recorded as `tests/ui/screen_<name>.png`, one picture for every machine
//! (`gpu/reference_picture.zig`).
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const layout_mod = @import("layout.zig");

const allocator = std.testing.allocator;
const Session = ops_mod.Session;

const picture_compare = @import("../image/compare.zig");
const reference_picture = @import("../gpu/reference_picture.zig");

/// Small on purpose: a fixture is evidence that the widgets are painted, not a
/// wallpaper, and every pixel of it is compared.
const width: u32 = 480;
const height: u32 = 270;

/// The four every template ships.
const screens = [_][]const u8{ "title", "hud", "pause", "game_over" };

/// `tests/ui/screen_<name>.png`.
fn checkScreen(name: []const u8, pixels: []const u8) !reference_picture.Outcome {
    var buffer: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, "screen_{s}", .{name});
    return reference_picture.check(.ui, key, .{ .pixels = pixels, .width = width, .height = height });
}

test "gate 11 step 9: a screenshot fixture per screen" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the screen fixtures\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    const overlay = hud_dvui.HudOverlay.create(
        allocator,
        device.device,
        device.queue,
        world_renderer.target_format,
        true,
    ) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "top_down_2d", "Screens", .{ .git = false });
    project.deinit();

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    overlay.asset_root = session.project.root;

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(session.project.root);

    var nodes: std.ArrayList(layout_mod.Node) = .empty;
    defer nodes.deinit(allocator);
    // Playing, so the UI phase runs and the focus lands on the first button:
    // the ring is the one thing a picture proves and a rectangle cannot.
    try session.ops().setPlayState(.playing);

    var wrong: usize = 0;
    for (screens) |name| {
        // One screen at a time, over the game's own view: what a player sees.
        session.screens.clear();
        try session.showScreenNamed(name, false);
        const instance = session.screens.find(name).?;
        // A focused button, so the fixture carries the focus ring — the one
        // thing a person cannot check by reading rectangles.
        session.ui_width = width;
        session.ui_height = height;
        session.tick(Session.fixed_dt);

        nodes.clearRetainingCapacity();
        try session.layoutScreen(instance, width, height, &nodes);

        var target = try world_renderer.ColorTarget.create(device.device, width, height);
        defer target.deinit();
        var camera = world_renderer.gameCamera(&session.world);
        try renderer.render(&session.world, camera.camera(), &target, 0);
        overlay.drawWorldAndScreens(&session.world, nodes.items, target.view, width, height);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(pixels);

        if (!(try checkScreen(name, pixels)).ok()) wrong += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a screen actually paints: its widgets change the picture" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    const overlay = hud_dvui.HudOverlay.create(
        allocator,
        device.device,
        device.queue,
        world_renderer.target_format,
        true,
    ) catch return error.SkipZigTest;
    defer overlay.destroy();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "top_down_2d", "Screens", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(session.project.root);
    var camera = world_renderer.gameCamera(&session.world);

    // The same frame twice: once bare, once with the title screen over it.
    var bare_target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer bare_target.deinit();
    try renderer.render(&session.world, camera.camera(), &bare_target, 0);
    const bare = try headless.readback(allocator, device.instance, device.device, device.queue, &bare_target);
    defer allocator.free(bare);

    try session.showScreenNamed("title", false);
    const instance = session.screens.find("title").?;
    session.ui_width = width;
    session.ui_height = height;
    session.tick(Session.fixed_dt);
    var nodes: std.ArrayList(layout_mod.Node) = .empty;
    defer nodes.deinit(allocator);
    try session.layoutScreen(instance, width, height, &nodes);
    try std.testing.expect(nodes.items.len >= 4);

    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    try renderer.render(&session.world, camera.camera(), &target, 0);
    overlay.drawScreens(nodes.items, target.view, width, height);
    const painted = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(painted);

    // A full-screen menu covers most of the frame; anything under a third
    // would mean the widgets were laid out and then not drawn.
    const drawn = picture_compare.compare(
        .{ .pixels = bare, .width = width, .height = height },
        .{ .pixels = painted, .width = width, .height = height },
        picture_compare.standard,
    );
    try std.testing.expect(drawn.past > drawn.total / 3);
}

// ─── The slot picker, painted (docs/UI.md -> "Saved games") ────────────────

/// Save `slot` and pin its modified time, so which one is newest is the
/// test's decision and not the clock's (`src/ops/save_picker_tests.zig`).
fn saveAt(session: *Session, root: []const u8, slot: []const u8, seconds: i64) !void {
    try session.ops().saveGame(.{ .slot = slot });
    var name_buffer: [96]u8 = undefined;
    const relative = try std.fmt.bufPrint(&name_buffer, "saves/{s}.json", .{slot});
    const absolute = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(absolute);
    const file = try std.Io.Dir.cwd().openFile(std.testing.io, absolute, .{ .mode = .read_write });
    defer file.close(std.testing.io);
    const stamp = std.Io.Timestamp.fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
    try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = stamp } });
}

test "the slot picker paints: the title with a Continue and two saves, one asking to be deleted" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "top_down_2d", "Screens", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    overlay.asset_root = session.project.root;
    try saveAt(session, root, "alpha", 1_758_700_000);
    try saveAt(session, root, "bravo", 1_758_700_060);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(session.project.root);
    try session.ops().setPlayState(.playing);
    try session.showScreenNamed("title", false);
    const instance = session.screens.find("title").?;
    session.ui_width = width;
    session.ui_height = height;
    // The focus lands on Continue; then the list's last Delete is pressed
    // once, so the fixture carries the question as well as the rows.
    session.tick(Session.fixed_dt);
    var nodes: std.ArrayList(layout_mod.Node) = .empty;
    defer nodes.deinit(allocator);
    try session.layoutScreen(instance, width, height, &nodes);
    var delete_centre: ?[2]f32 = null;
    for (nodes.items) |node| {
        if (std.mem.eql(u8, node.name, "alpha.delete")) delete_centre = .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
    }
    const point = delete_centre orelse return error.NoDeleteButton;
    try session.ops().injectInput(.{ .kind = .mouse_move, .x = point[0], .y = point[1] });
    try session.ops().step(1);
    try session.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .x = point[0], .y = point[1], .phase = .press, .frames = 1 });
    try session.ops().step(2);

    nodes.clearRetainingCapacity();
    try session.layoutScreen(instance, width, height, &nodes);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    var camera = world_renderer.gameCamera(&session.world);
    try renderer.render(&session.world, camera.camera(), &target, 0);
    overlay.drawWorldAndScreens(&session.world, nodes.items, target.view, width, height);
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(pixels);
    try std.testing.expect((try checkScreen("title_saves", pixels)).ok());
}
