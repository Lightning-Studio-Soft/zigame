//! **The inspect drawer is one rounded panel**: its top corners are as round as
//! its bottom ones.
//!
//! The drawer is a `ds.glass` panel rounded on all four corners, but its header
//! bar painted a square, opaque background over the top two, so the panel read
//! as rounded at the bottom and cut square at the top; with an entity selected
//! the footer did the same to the bottom two. Measured in pixels, with nothing
//! selected and with an entity selected: the pixel just inside each corner of
//! the panel's rect lies outside the rounded edge, so it shows what is behind
//! the panel, the same at the top as at the bottom of the same side.
const std = @import("std");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;

fn luma(shot: ui_dump.Shot, x: f32, y: f32) f32 {
    const px: usize = @intFromFloat(@floor(x));
    const py: usize = @intFromFloat(@floor(y));
    const index = (py * shot.width + px) * 4;
    return 0.299 * @as(f32, @floatFromInt(shot.pixels[index])) +
        0.587 * @as(f32, @floatFromInt(shot.pixels[index + 1])) +
        0.114 * @as(f32, @floatFromInt(shot.pixels[index + 2]));
}

test "the inspect drawer's top corners are as round as its bottom ones at 1.0 and 1.75" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Corners", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var cube: ?u32 = null;
    var iterator = session.world.entityIterator();
    while (iterator.next()) |entity| {
        const name = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, name, "Cube")) cube = entity;
    }

    for ([_]f32{ 1, 1.75 }) |scale| for ([_]bool{ false, true }) |selected| {
        var run = try ui_dump.Run.open(allocator, session, .shell, scale, .rest);
        defer run.deinit();
        run.scene.openDrawer();
        run.scene.preview.drawer.reveal = 1;
        // Nothing selected: the header is drawn over the top corners and the
        // glass's own edge is the bottom. An entity selected: the footer is
        // drawn over the bottom ones too.
        run.scene.preview.drawer.state.selection.clear();
        if (selected) run.scene.preview.drawer.state.selection.set(cube orelse return error.NoCube);
        try run.settle(ui_dump.Run.settle_frames);

        var dump = try run.capture(allocator);
        defer dump.deinit();
        var panel: ?ui_lint.Rect = null;
        for (dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.tag, inspect_drawer.glass_tag)) panel = widget.physical;
        }
        const rect = panel orelse return error.NoDrawer;
        var image = try run.shot(allocator);
        defer image.deinit(allocator);

        // One physical pixel in from each corner of the panel's rect: outside
        // a rounded edge, inside a square one.
        const left = rect.x + 1;
        const right = rect.x + rect.w - 2;
        const top = rect.y + 1;
        const bottom = rect.y + rect.h - 2;
        const pairs = [_]struct { side: []const u8, top: f32, bottom: f32 }{
            .{ .side = "left", .top = luma(image, left, top), .bottom = luma(image, left, bottom) },
            .{ .side = "right", .top = luma(image, right, top), .bottom = luma(image, right, bottom) },
        };
        for (pairs) |pair| {
            if (@abs(pair.top - pair.bottom) > 4) {
                std.debug.print("@{d}, {s}: the drawer's top-{s} corner pixel is {d:.0} bright, its bottom-{s} {d:.0}\n", .{ scale, if (selected) "an entity selected" else "nothing selected", pair.side, pair.top, pair.side, pair.bottom });
                return error.SquareCorner;
            }
        }
    };
}
