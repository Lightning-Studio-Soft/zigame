//! **Editing in a lane's view, as the person sees it**:
//! the pane with pretend lanes (`ui dump --pane
//! views`), lane 1 focused with a lane played in this process behind it
//! (`lane_views_edit_tests.PretendLane`), its entity selected and the drawer
//! open over its picture. Measured by the lint at 1.0 and 1.75, never by eye.
const std = @import("std");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const lane_views = @import("lane_views.zig");
const demo_mod = @import("lane_views_demo.zig");
const Demo = demo_mod.Demo;
const PretendLane = @import("lane_views_edit_tests.zig").PretendLane;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

test "lane_views_edit: a lane's view focused, its entity selected and its drawer open over it, passes the lint at 1.0 and 1.75 (pictures with ZIGAME_LANE_VIEWS_SHOTS=<folder>)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    const lane_root = try std.fs.path.join(allocator, &.{ root, ".claude", "worktrees", demo_mod.ui_dump_lanes[0].name });
    defer allocator.free(lane_root);
    for ([_][]const u8{ root, lane_root }) |folder| {
        var project = try project_mod.Project.createWithOptions(allocator, folder, "sandbox3d", "LaneViews", .{ .git = false });
        project.deinit();
    }
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var lane: PretendLane = .{ .session = try ops_mod.Session.open(allocator, blocking_io.io(), lane_root), .door = .{ .allocator = allocator, .io = io } };
    defer {
        lane.door.deinit();
        lane.session.deinit();
    }
    try lane.session.loadDefaultScene();

    const folder: ?[]const u8 = if (std.c.getenv("ZIGAME_LANE_VIEWS_SHOTS")) |value| std.mem.span(value) else null;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try ui_dump.Run.open(allocator, session, .views, scale, .rest);
        defer run.deinit();
        const views = run.scene.preview.lane_views.?;
        const demo: *Demo = @ptrCast(@alignCast(views.source.ctx));
        demo.lane_workers = lane.workers();
        views.focusView(1);
        var frames: usize = 0;
        while (views.editing() == null and frames < 60) : (frames += 1) try run.settle(1);
        const edit = views.editing() orelse return error.NeverEditing;

        // Its first entity with a mesh, selected in that copy; the drawer open.
        var picked: ?u32 = null;
        var entities = edit.mirror.world.entityIterator();
        while (entities.next()) |entity| {
            if (!edit.mirror.world.hasComponent(entity, components.MeshRenderer)) continue;
            picked = entity;
            break;
        }
        edit.selection.set(picked orelse return error.NoMesh);
        run.scene.preview.drawer.state.open = true;
        try run.settle(ui_dump.Run.settle_frames);

        // The drawer is over the lane's picture, not the main one's.
        const picture = views.focusedPicture() orelse return error.NotShown;
        const glass = run.harness.window().tags.get(inspect_drawer.glass_tag) orelse return error.NoDrawer;
        try expect(glass.visible);
        try expect(glass.rect.x >= picture.x - 1 and glass.rect.x + glass.rect.w <= picture.x + picture.w + 1);
        try expectEqual(@as(?u32, picked), edit.selection.primary());

        var dump = try run.capture(allocator);
        defer dump.deinit();
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        if (findings.items.len > 0) {
            var report: std.Io.Writer.Allocating = .init(allocator);
            defer report.deinit();
            try ui_lint.writeReport(&findings, dump.frame, &report.writer);
            std.debug.print("lane focused at {d}:\n{s}", .{ scale, report.written() });
        }
        try expectEqual(@as(usize, 0), findings.items.len);
        if (folder) |dir| {
            var image = try run.shot(allocator);
            defer image.deinit(allocator);
            var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrint(&name_buffer, "{s}/views-lane-edit@{d:.2}.png", .{ dir, scale });
            try ui_dump.writeShot(allocator, image, path);
            std.debug.print("wrote {s}\n", .{path});
        }
    }
}
