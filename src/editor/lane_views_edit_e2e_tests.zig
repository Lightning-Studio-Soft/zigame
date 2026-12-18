//! **Editing in a lane's view against a real worker** (`lane_views_edit.zig`
//! over `lanes/person_door.zig`): the editor's copy of the lane's world, a
//! click, a drawer field, a drag of the handles and Undo, each changing only
//! that lane, on its trail for its agent, the main copy untouched. Starts the
//! zigame executable this build makes, so it is the GPU tier's.
const std = @import("std");
const components = @import("../components/mod.zig");
const git_mod = @import("../history/git.zig");
const gizmo_mod = @import("gizmo.zig");
const math = @import("../math/vec.zig");
const lane_edit = @import("lane_views_edit.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const LaneFixture = @import("../lanes/person_door_e2e_tests.zig").Fixture;
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const LaneEdit = lane_edit.LaneEdit;

/// Frames, 20 ms apart, until everything sent is answered and the copy is
/// the lane's world: the worker answers when it gets to it.
fn settle(edit: *LaneEdit, now: *f64) !void {
    var patience: Patience = .start(io, "the lane's worker to answer");
    while (true) {
        now.* += 0.02;
        edit.tick(now.*);
        if (edit.settled()) return;
        _ = patience.due();
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

fn xOf(edit: *LaneEdit, entity: u32) f32 {
    return edit.mirror.world.getComponent(entity, components.Transform).?.position[0];
}

test "lane_views_edit e2e: a click, a drawer field, a drag and Undo in a lane's view change only that lane, and its agent is told" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane("a");
    const arena = fixture.arena_state.allocator();
    var now: f64 = 0;

    // The lane's agent makes a crate, as its subagent would.
    const spawned = try fixture.call("spawn", "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}},\"lane\":\"a\"}");
    const at = std.mem.indexOf(u8, spawned, "\"entity\":") orelse return error.NoEntity;
    var end = at + "\"entity\":".len;
    while (end < spawned.len and std.ascii.isDigit(spawned[end])) end += 1;
    const crate = try std.fmt.parseInt(u32, spawned[at + "\"entity\":".len .. end], 10);
    _ = try fixture.call("checkpoint", "{\"summary\":\"a crate\",\"lane\":\"a\"}");

    // The lane's view takes the focus: the editor's copy of its world.
    const folder = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees", "a" });
    const scene_file = try std.fs.path.join(arena, &.{ fixture.base, "lane-a.world.json" });
    const edit = try LaneEdit.open(allocator, io, fixture.workers.laneWorkers(), "a", folder, scene_file);
    defer edit.close();
    try settle(edit, &now);
    try testing.expectEqualStrings("Crate", edit.mirror.world.getName(crate).?);

    // A click on its pixel selects it in that copy.
    const view = lane_edit.viewOf(.{ .position = .{ 0, 4, 9 }, .forward = .{ 0, -0.4, -0.92 }, .up = .{ 0, 1, 0 } }, 800, 600, 1);
    const pixel = view.project(math.vec3(0, 0.5, 0)).?;
    edit.click(view, pixel.x, pixel.y, .none, now);
    try testing.expectEqual(@as(?u32, crate), edit.selection.primary());

    // A drawer field: its op on the copy, its trail entry, its caption.
    try edit.mirror.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[2,0.5,0]}" });
    edit_trail_ops.recordPerson(edit.mirror, .{ .key = 7, .entity = crate, .name = "Crate", .component = "Transform", .field = "position", .old = "(0, 0.5, 0)", .new = "(2, 0.5, 0)" });
    edit.noteEdit("Set Crate's position to (2, 0.5, 0)", 7, now);
    // Quiet for the checkpoint's wait, then settled.
    now += 2;
    try settle(edit, &now);
    const read = try fixture.call("get_entity", try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"lane\":\"a\"}}", .{crate}));
    try expect(std.mem.indexOf(u8, read, "zigame edit trail:") != null);
    try expect(std.mem.indexOf(u8, read, "(2, 0.5, 0)") != null);
    var lane_git: git_mod.Runner = .{ .io = io, .root = folder };
    const subject = try lane_git.output(arena, &.{ "log", "-1", "--format=%s" });
    try testing.expectEqualStrings("edit: Set Crate's position to (2, 0.5, 0)", std.mem.trim(u8, subject, " \r\n"));

    // A drag of the X arrow: previews while it lasts, one edit at the release.
    const frame = edit.gizmoFrame(view) orelse return error.NoGizmo;
    var arrow: ?[2]f32 = null;
    var along: f32 = gizmo_mod.handle_start_px + 4;
    while (along <= gizmo_mod.handle_length_px and arrow == null) : (along += 3) {
        const point = frame.origin + frame.axisDir(.x) * math.splat3(frame.px(along));
        const projected = view.project(point) orelse continue;
        const hit = gizmo_mod.hitTest(.translate, frame, view, projected.x, projected.y) orelse continue;
        if (hit.eql(.{ .axis = .x })) arrow = .{ projected.x, projected.y };
    }
    const start = arrow orelse return error.ArrowNotFound;
    try expect(edit.press(view, start[0], start[1]));
    for (1..6) |step| {
        edit.dragTo(view, start[0] + @as(f32, @floatFromInt(step)) * 12, start[1], false);
        now += 0.016;
        edit.tick(now);
        try io.sleep(.fromMilliseconds(16), .awake);
    }
    edit.release(now);
    const dragged_to = xOf(edit, crate);
    try expect(dragged_to > 2.2);
    now += 2;
    try settle(edit, &now);
    try testing.expectEqual(dragged_to, xOf(edit, crate));
    const moved = try fixture.call("get_entity", try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"lane\":\"a\"}}", .{crate}));
    try expect(std.mem.indexOf(u8, moved, "moved Crate to") != null);
    const drag_subject = try lane_git.output(arena, &.{ "log", "-1", "--format=%s" });
    try expect(std.mem.startsWith(u8, std.mem.trim(u8, drag_subject, " \r\n"), "edit: Moved Crate"));

    // Undo in the view takes the drag back in the lane, and the copy follows.
    edit.history(false);
    try settle(edit, &now);
    try testing.expectEqual(@as(f32, 2), xOf(edit, crate));
    try expect(std.mem.startsWith(u8, edit.takeNotice() orelse "", "a: Undid Moved Crate"));

    // The main copy has no crate and nothing on its trail.
    const listed = try fixture.call("list_entities", "{}");
    try expect(std.mem.indexOf(u8, listed, "Crate") == null);
    try expect(!fixture.session.edit_trail.hasUntold());
}
