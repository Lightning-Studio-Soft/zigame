//! **A theme edited by hand in `project.json`, painted** (docs/UI.md →
//! "Theme", docs/PROJECT_FORMAT.md → "Hot reload").
//!
//! `ops/hot_reload_tests.zig` proves the session's theme and the layout's
//! nodes follow a hand edit; this proves the PICTURE does — the shown title
//! screen drawn through the same HUD window every host draws with, before and
//! after `project.json`'s `theme.background` is rewritten on disk, with only
//! the watcher's scans and one `pump` in between. Written before the fix
//! (2026-10-13): the second frame was still the clean theme's dark backdrop.
//!
//! `ZIGAME_HOT_RELOAD_CAPTURES=<folder>` writes both frames there as PNGs.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const png = @import("../image/png.zig");
const layout_mod = @import("layout.zig");

const allocator = std.testing.allocator;
const Session = ops_mod.Session;

const width: u32 = 480;
const height: u32 = 270;

/// One frame of the session's game view with its shown screens over it.
fn frame(
    device: *headless.HeadlessDevice,
    overlay: *hud_dvui.HudOverlay,
    renderer: *world_renderer.WorldRenderer,
    session: *Session,
    nodes: *std.ArrayList(layout_mod.Node),
) ![]u8 {
    session.tick(Session.fixed_dt);
    nodes.clearRetainingCapacity();
    try session.presentationNodes(width, height, nodes);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    var camera = world_renderer.gameCamera(&session.world);
    try renderer.render(&session.world, camera.camera(), &target, 0);
    overlay.drawWorldAndScreens(&session.world, nodes.items, target.view, width, height);
    return headless.readback(allocator, device.instance, device.device, device.queue, &target);
}

fn keep(pixels: []const u8, name: []const u8) !void {
    const folder = std.c.getenv("ZIGAME_HOT_RELOAD_CAPTURES") orelse return;
    const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
    defer allocator.free(path);
    const encoded = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(encoded);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded });
    std.debug.print("wrote {s}\n", .{path});
}

/// The RGBA at (x, y).
fn at(pixels: []const u8, x: u32, y: u32) [4]u8 {
    const index = (@as(usize, y) * width + x) * 4;
    return pixels[index..][0..4].*;
}

test "a theme written into project.json by hand repaints the shown screen" {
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
    var project = try project_mod.Project.createWithOptions(allocator, root, "top_down_2d", "Restyle", .{ .git = false });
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

    try session.showScreenNamed("title", false);
    session.ui_width = width;
    session.ui_height = height;
    const before = try frame(device, overlay, &renderer, session, &nodes);
    defer allocator.free(before);
    try keep(before, "theme_before.png");

    // The backdrop (a full-window Panel in the `background` role) turned
    // magenta by a text editor: the bytes, straight onto the disk.
    const manifest = try session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    const closing = std.mem.lastIndexOfScalar(u8, manifest, '}') orelse return error.NotAnObject;
    const edited = try std.fmt.allocPrint(allocator, "{s},\n  \"theme\": {{ \"background\": \"#ff00ffff\" }}\n}}\n", .{std.mem.trimEnd(u8, manifest[0..closing], " \t\r\n")});
    defer allocator.free(edited);
    const manifest_path = try std.fs.path.join(allocator, &.{ root, "project.json" });
    defer allocator.free(manifest_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = edited });
    const watcher = session.watcher orelse return error.NoWatcher;
    watcher.scanOnce();
    watcher.scanOnce();
    _ = session.pump();

    const after = try frame(device, overlay, &renderer, session, &nodes);
    defer allocator.free(after);
    try keep(after, "theme_after.png");

    // A corner only the backdrop covers.
    const was = at(before, 6, 6);
    const now = at(after, 6, 6);
    try std.testing.expect(!(was[0] > 200 and was[1] < 60 and was[2] > 200));
    try std.testing.expect(now[0] > 200 and now[1] < 60 and now[2] > 200);
}
