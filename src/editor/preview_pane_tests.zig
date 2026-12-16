//! What a gizmo drag does to the world, driven end to end against a real
//! `Session` over a real project — the layer immediately below
//! `PreviewPane.processInput`.
//!
//! **Why not `processInput` itself.** It needs a live `dvui.Window` (to read
//! `dvui.events()` and mark them handled), a `WidgetData` to capture the mouse
//! against, and a `PreviewPane`, which owns a `PreviewScene` and therefore a
//! wgpu device and an offscreen target. None of that exists in a unit test, and
//! standing it up would test dvui's event plumbing rather than the engine's.
//! What `processInput` actually *does* on a press / move / release is four
//! calls, in this order:
//!
//! ```
//! gizmo.beginDrag(frame, view, x, y)      // press: pick the handle
//! <capture each selected entity's Transform>
//! gizmo.dragDelta(view, x, y, snapping)   // move: where the drag stands
//! preview_pane.applyDragToWorld(...)      //       one setComponent per entity
//! ```
//!
//! and that is exactly what these tests drive, so the assertion is on the world
//! delta of a crate dragged by a known number of pixels — 1e-3 metres.
const std = @import("std");
const dvui = @import("dvui");
const preview_pane = @import("preview_pane.zig");
const gizmo = @import("gizmo.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const context_mod = @import("context.zig");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const history = @import("../history/history.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_scene = @import("preview_scene.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

const view_width: f32 = 800;
const view_height: f32 = 450;
/// The orthographic camera below spans 20 world units over 800 pixels, so one
/// pixel is exactly 0.025 m and an expected answer can be written by hand.
const world_per_pixel: f32 = 20.0 / view_width;
const center_x: f32 = view_width / 2;
const center_y: f32 = view_height / 2;

fn orthoView() gizmo.View {
    return .{
        .view = math.lookAtRh(math.vec3(0, 0, 10), math.vec3(0, 0, 0), math.vec3_up),
        // ⚠ TOP before BOTTOM (not glOrtho's order).
        .proj = math.orthographicOffCenterRh(-10, 10, 5.625, -5.625, 0.1, 100),
        .width = view_width,
        .height = view_height,
    };
}

/// A sandbox project in a temp directory, opened as a session — the same
/// fixture `ops_tests.zig` uses, without git (slow, and it leaves read-only
/// objects behind).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.fs.path.join(allocator, &.{ buf[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A cube at `position`, the thing a person drags.
    fn addCrate(self: *Fixture, name: []const u8, position: math.Vec) !api.Entity {
        const entity = try self.session.world.createNamedEntity(name);
        try self.session.world.setComponent(entity, Transform, .{ .position = position });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try self.session.world.setComponent(entity, components.MeshRenderer, mesh);
        return entity;
    }

    fn transformOf(self: *Fixture, entity: api.Entity) Transform {
        return (self.session.world.getComponent(entity, Transform) orelse &Transform.ident).*;
    }
};

/// One synthetic press / move / release, exactly the sequence `processInput`
/// runs. Returns the caption the release would have written.
fn dragOnce(
    fixture: *Fixture,
    live: *gizmo.Gizmo,
    view: gizmo.View,
    entities: []const api.Entity,
    press_x: f32,
    press_y: f32,
    release_x: f32,
    release_y: f32,
    snapping: bool,
    caption_buffer: []u8,
) ![]const u8 {
    // The frame the gizmo sits in: the centroid of the selection.
    var total = math.vec3(0, 0, 0);
    for (entities) |entity| total += fixture.transformOf(entity).position;
    const origin = total / math.splat3(@floatFromInt(entities.len));
    const frame = gizmo.Frame.world(origin, view);

    // Press.
    if (!live.beginDrag(frame, view, press_x, press_y)) return error.TestNoHandleUnderPress;

    // Capture, exactly as `PreviewPane.captureDragStart` does.
    var starts: [8]Transform = undefined;
    for (entities, 0..) |entity, index| starts[index] = fixture.transformOf(entity);

    // Move.
    const delta = live.dragDelta(view, release_x, release_y, snapping) orelse return error.TestNoDelta;
    preview_pane.applyDragToWorld(fixture.session, entities, starts[0..entities.len], frame, delta, null);

    // Release.
    var writer = std.Io.Writer.fixed(caption_buffer);
    const name = fixture.session.world.getName(entities[0]) orelse "";
    try gizmo.writeCaption(&writer, delta, name, entities.len);
    live.endDrag();
    return writer.buffered();
}

test "dragging the X arrow 200 px moves the crate exactly 5 metres" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(0, 0, 0));

    var live: gizmo.Gizmo = .{ .mode = .translate };
    var caption_buffer: [96]u8 = undefined;
    const caption = try dragOnce(
        &fixture,
        &live,
        orthoView(),
        &.{crate},
        center_x + 50,
        center_y,
        center_x + 250,
        center_y,
        false,
        &caption_buffer,
    );

    const moved = fixture.transformOf(crate);
    try std.testing.expectApproxEqAbs(200 * world_per_pixel, moved.position[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved.position[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved.position[2], 1e-3);
    try std.testing.expectEqualStrings("Moved Crate by (5.00, 0.00, 0.00)", caption);
}

test "a translate drag writes only the position lane" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(1, 2, 3));
    // A rotated, scaled crate: the drag must leave both alone.
    try fixture.session.world.setComponent(crate, Transform, .{
        .position = math.vec3(1, 2, 3),
        .rotation = math.quatFromAxisAngle(math.vec3_up, math.toRadians(30.0)),
        .scale = math.vec3(2, 2, 2),
    });
    const before = fixture.transformOf(crate);

    var live: gizmo.Gizmo = .{ .mode = .translate };
    var caption_buffer: [96]u8 = undefined;
    const view = orthoView();
    const start = view.project(before.position).?;
    _ = try dragOnce(&fixture, &live, view, &.{crate}, start.x + 50, start.y, start.x + 90, start.y, false, &caption_buffer);

    const after = fixture.transformOf(crate);
    try std.testing.expectApproxEqAbs(before.position[0] + 40 * world_per_pixel, after.position[0], 1e-3);
    // A `@Vector` cannot be indexed by a runtime value on this Zig; compare
    // through array copies.
    const before_rotation: [4]f32 = before.rotation;
    const after_rotation: [4]f32 = after.rotation;
    const before_scale: [4]f32 = before.scale;
    const after_scale: [4]f32 = after.scale;
    for (0..4) |lane| {
        try std.testing.expectApproxEqAbs(before_rotation[lane], after_rotation[lane], 1e-6);
    }
    for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(before_scale[lane], after_scale[lane], 1e-6);
    }
}

test "snapping puts the crate on the grid, whatever pixel the drag ended on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(0.17, 0, 0));

    var live: gizmo.Gizmo = .{ .mode = .translate, .snap = .{ .grid = 0.5 } };
    var caption_buffer: [96]u8 = undefined;
    const view = orthoView();
    const start = view.project(math.vec3(0.17, 0, 0)).?;
    _ = try dragOnce(&fixture, &live, view, &.{crate}, start.x + 50, start.y, start.x + 50 + 124, start.y, true, &caption_buffer);

    const moved = fixture.transformOf(crate);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), moved.position[0], 1e-4);
}

test "a rotate drag lands on exactly 45 degrees with snapping" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(0, 0, 0));

    var live: gizmo.Gizmo = .{ .mode = .rotate, .snap = .{ .angle_degrees = 15 } };
    var caption_buffer: [96]u8 = undefined;
    const view = orthoView();
    // Press on the right edge of the Z ring, release 47° round it: snapping
    // rounds that to 45.
    const angle = math.toRadians(47.0);
    const caption = try dragOnce(
        &fixture,
        &live,
        view,
        &.{crate},
        center_x + gizmo.ring_radius_px,
        center_y,
        center_x + gizmo.ring_radius_px * @cos(angle),
        center_y - gizmo.ring_radius_px * @sin(angle),
        true,
        &caption_buffer,
    );

    const turned = fixture.transformOf(crate);
    // 45° about +Z: the quaternion's z lane is sin(22.5°), w is cos(22.5°).
    try std.testing.expectApproxEqAbs(@sin(math.toRadians(22.5)), turned.rotation[2], 1e-4);
    try std.testing.expectApproxEqAbs(@cos(math.toRadians(22.5)), turned.rotation[3], 1e-4);
    try std.testing.expectEqualStrings("Rotated Crate by 45° about Z", caption);
}

test "a scale drag multiplies one lane and says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(0, 0, 0));

    var live: gizmo.Gizmo = .{ .mode = .scale };
    var caption_buffer: [96]u8 = undefined;
    const caption = try dragOnce(&fixture, &live, orthoView(), &.{crate}, center_x + 40, center_y, center_x + 60, center_y, false, &caption_buffer);

    const scaled = fixture.transformOf(crate);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), scaled.scale[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), scaled.scale[1], 1e-3);
    try std.testing.expectEqualStrings("Scaled Crate ×1.50 on X", caption);
}

test "a set moves as one and rotates about its centroid" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const left = try fixture.addCrate("Left", math.vec3(-2, 0, 0));
    const middle = try fixture.addCrate("Middle", math.vec3(0, 0, 0));
    const right = try fixture.addCrate("Right", math.vec3(2, 0, 0));
    const set = [_]api.Entity{ left, middle, right };

    // Move the three of them 80 px right: every one moves by the same 2 m.
    var mover: gizmo.Gizmo = .{ .mode = .translate };
    var caption_buffer: [96]u8 = undefined;
    const caption = try dragOnce(&fixture, &mover, orthoView(), &set, center_x + 50, center_y, center_x + 130, center_y, false, &caption_buffer);
    try std.testing.expectEqualStrings("Moved 3 entities by (2.00, 0.00, 0.00)", caption);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fixture.transformOf(left).position[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.transformOf(middle).position[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 4), fixture.transformOf(right).position[0], 1e-3);

    // Now turn them 90° about the centroid (which is Middle, at x = 2): Left
    // and Right swing onto the Z axis, Middle stays put.
    var turner: gizmo.Gizmo = .{ .mode = .rotate, .snap = .{ .angle_degrees = 15 } };
    const view = orthoView();
    const centroid = view.project(math.vec3(2, 0, 0)).?;
    _ = try dragOnce(
        &fixture,
        &turner,
        view,
        &set,
        centroid.x + gizmo.ring_radius_px,
        centroid.y,
        centroid.x,
        centroid.y - gizmo.ring_radius_px,
        true,
        &caption_buffer,
    );
    // +90° about +Z takes (x, 0, 0) relative to the pivot onto (0, x, 0).
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.transformOf(middle).position[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.transformOf(left).position[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -2), fixture.transformOf(left).position[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.transformOf(right).position[1], 1e-3);
}

test "Esc during a drag puts the crate back exactly" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(1.25, -3, 0.5));
    const before = fixture.transformOf(crate);

    const view = orthoView();
    const start = view.project(before.position).?;
    var live: gizmo.Gizmo = .{ .mode = .translate };
    const frame = gizmo.Frame.world(before.position, view);
    try std.testing.expect(live.beginDrag(frame, view, start.x + 50, start.y));
    const starts = [_]Transform{before};

    // A few frames of motion, then the cancel: the same write path with the
    // captured start values, which is what `cancelGizmoDrag` does.
    const moved = live.dragDelta(view, start.x + 300, start.y, false).?;
    preview_pane.applyDragToWorld(fixture.session, &.{crate}, &starts, frame, moved, null);
    try std.testing.expect(fixture.transformOf(crate).position[0] != before.position[0]);

    preview_pane.writeTransformTo(fixture.session, crate, before, .{ .position = true, .rotation = true, .scale = true }, null);
    const restored = fixture.transformOf(crate);
    const before_position: [4]f32 = before.position;
    const before_scale: [4]f32 = before.scale;
    const restored_position: [4]f32 = restored.position;
    const restored_scale: [4]f32 = restored.scale;
    for (0..3) |lane| {
        try std.testing.expectEqual(before_position[lane], restored_position[lane]);
        try std.testing.expectEqual(before_scale[lane], restored_scale[lane]);
    }
}

test "a drag while playing is recorded for the Keep card, and not while stopped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.addCrate("Crate", math.vec3(0, 0, 0));
    var log: context_mod.PlayEditLog = .{};

    const view = orthoView();
    const frame = gizmo.Frame.world(math.vec3(0, 0, 0), view);
    const starts = [_]Transform{fixture.transformOf(crate)};

    // Stopped: nothing is recorded, because Stop will not throw it away.
    var live: gizmo.Gizmo = .{ .mode = .translate };
    _ = live.beginDrag(frame, view, center_x + 50, center_y);
    const first = live.dragDelta(view, center_x + 90, center_y, false).?;
    preview_pane.applyDragToWorld(fixture.session, &.{crate}, &starts, frame, first, &log);
    try std.testing.expect(log.isEmpty());
    live.endDrag();

    // Playing: every frame of the drag coalesces into ONE entry.
    try fixture.session.ops().setPlayState(.playing);
    var playing: gizmo.Gizmo = .{ .mode = .translate };
    _ = playing.beginDrag(frame, view, center_x + 50, center_y);
    for ([_]f32{ 60, 80, 120 }) |pixel| {
        const delta = playing.dragDelta(view, center_x + pixel, center_y, false).?;
        preview_pane.applyDragToWorld(fixture.session, &.{crate}, &starts, frame, delta, &log);
    }
    playing.endDrag();
    try std.testing.expectEqual(@as(usize, 1), log.count());
    try std.testing.expectEqualStrings("Transform", log.slice()[0].componentName());
    try std.testing.expectEqual(crate, log.slice()[0].entity);
    // And the recorded JSON is a PARTIAL update: only the lane that changed.
    try std.testing.expect(std.mem.indexOf(u8, log.slice()[0].json(), "position") != null);
    try std.testing.expect(std.mem.indexOf(u8, log.slice()[0].json(), "scale") == null);

    // Stop restores the world; re-applying the log is what the Keep card does.
    try fixture.session.ops().setPlayState(.stopped);
    for (log.slice()) |edit| {
        try fixture.session.ops().setComponent(.{
            .entity = edit.entity,
            .component = edit.componentName(),
            .fields_json = edit.json(),
        });
    }
    try std.testing.expectApproxEqAbs(70 * world_per_pixel, fixture.transformOf(crate).position[0], 1e-3);
}

test "a direct edit's checkpoint prefix comes from the history model, not from here" {
    // docs/HISTORY.md classifies a checkpoint by its subject prefix. The two
    // the editor writes must be exactly the model's, and neither may be retyped
    // (`src/history/history_tests.zig` asserts the agent one against
    // `Session.checkpoint_prefix`; this is the direct-edit half).
    try std.testing.expectEqualStrings(history.prefix.direct_edit, preview_pane.direct_edit_prefix);
    try std.testing.expectEqualStrings("edit: ", preview_pane.direct_edit_prefix);
    try std.testing.expectEqualStrings(history.prefix.agent_turn, Session.checkpoint_prefix);
    // A caption never carries a prefix of its own: the ops layer adds exactly
    // one, and "agent: edit: Moved …" would be neither.
    var buffer: [96]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try gizmo.writeCaption(&writer, .{ .translate = math.vec3(1, 0, 0) }, "Crate", 1);
    const caption = writer.buffered();
    try std.testing.expect(!std.mem.startsWith(u8, caption, history.prefix.direct_edit));
    try std.testing.expect(!std.mem.startsWith(u8, caption, history.prefix.agent_turn));
}

// ─── The chrome over the picture ────────────────────────────────────────────

test "Ctrl+S three times over: the strip names the real file every time" {
    // ⚠ `Ctrl+S` used to pass `Session.scene_path` — the session's own buffer —
    // into `ops.saveScene`, which re-remembers the name by duping it and
    // freeing "the old one", i.e. the argument. The status strip then formatted
    // freed bytes (`Saved UUUU…`) or the op's own log line crashed
    // (gate run 2026-09-04). The pane now hands over a copy; the op no longer
    // reads the argument after remembering.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var buffer: [128]u8 = undefined;

    for (0..3) |_| {
        const open = fixture.session.scene_path.?;
        var path_buffer: [256]u8 = undefined;
        const path = path_buffer[0..open.len];
        @memcpy(path, open);
        try fixture.session.ops().saveScene(path);
        try std.testing.expectEqualStrings("Saved scenes/main.json", preview_pane.savedNotice(&buffer, path));
        try std.testing.expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);
    }

    // A path longer than the strip can hold is truncated, never a crash.
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings("Saved", preview_pane.savedNotice(&tiny, "scenes/a-very-long-name.json"));
}

test "the overlay bar is a solid hit target, gaps included" {
    const viewport: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    const bar: dvui.Rect.Physical = .{ .x = 700, .y = 10, .w = 280, .h = 40 };

    // Over the picture: the scene gets it.
    try std.testing.expect(preview_pane.scenePoint(viewport, bar, .{ .x = 300, .y = 300 }));
    // Over a BUTTON of the bar, and over the gap between two of them: neither
    // reaches the scene. The gaps were the bug — a click between two buttons
    // fell straight through and picked whatever was drawn behind the bar.
    try std.testing.expect(!preview_pane.scenePoint(viewport, bar, .{ .x = 710, .y = 20 }));
    try std.testing.expect(!preview_pane.scenePoint(viewport, bar, .{ .x = 850, .y = 30 }));
    // Just below the bar is picture again.
    try std.testing.expect(preview_pane.scenePoint(viewport, bar, .{ .x = 850, .y = 80 }));
    // Outside the viewport (the chat pane, the status strip) is never the scene.
    try std.testing.expect(!preview_pane.scenePoint(viewport, bar, .{ .x = -5, .y = 300 }));
    try std.testing.expect(!preview_pane.scenePoint(viewport, bar, .{ .x = 300, .y = 700 }));
    // Faded out, the bar is not there to click: null means no chrome.
    try std.testing.expect(preview_pane.scenePoint(viewport, null, .{ .x = 850, .y = 30 }));
}

test "a Ctrl-drag is a box select only once the pointer has travelled" {
    const origin: dvui.Point.Physical = .{ .x = 400, .y = 300 };
    // A Ctrl-click that missed a gizmo handle draws no marquee. Its release
    // stays a click, which can toggle the object under it.
    try std.testing.expect(!preview_pane.boxTravelled(origin, origin));
    try std.testing.expect(!preview_pane.boxTravelled(origin, .{ .x = 402, .y = 301 }));
    // A real drag.
    try std.testing.expect(preview_pane.boxTravelled(origin, .{ .x = 460, .y = 340 }));
    // Backwards counts the same.
    try std.testing.expect(preview_pane.boxTravelled(origin, .{ .x = 340, .y = 260 }));
}

// ─── A checkpoint costs 131 ms, so a burst of edits is one ──────────────────

test "a burst of edits becomes one checkpoint, in one verb's words" {
    var pending: preview_pane.PendingCheckpoint = .{};
    var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;

    // Nothing owed.
    try std.testing.expect(!pending.isPending());
    try std.testing.expect(!pending.isDue(10));
    try std.testing.expectEqual(@as(?[]const u8, null), pending.take(&buffer));

    // One edit keeps its own words.
    pending.add("Added Cube", 0, 1.0);
    try std.testing.expect(pending.isPending());
    try std.testing.expect(!pending.isDue(1.2));
    try std.testing.expect(pending.isDue(1.0 + 0.7));
    try std.testing.expectEqualStrings("Added Cube", pending.take(&buffer).?);
    try std.testing.expect(!pending.isPending());

    // Five palette clicks in a second are ONE checkpoint that says what they
    // were, not five stalls of 131 ms each. The same words five times are said
    // as a repeat, because "Added 5 entities" describes one action on five
    // things and that is not what happened.
    for (0..5) |index| pending.add("Added Cube", 0, 2.0 + @as(f64, @floatFromInt(index)) * 0.1);
    try std.testing.expectEqualStrings("Added Cube ×5", pending.take(&buffer).?);

    // The quiet window restarts on every edit: a slow, steady hand is not
    // committed halfway through.
    pending.add("Deleted Crate", 0, 10.0);
    try std.testing.expect(!pending.isDue(10.5));
    pending.add("Deleted Crate_2", 0, 10.5);
    try std.testing.expect(!pending.isDue(11.0));
    try std.testing.expect(pending.isDue(11.3));
    // Different subjects, one verb: counted rather than invented.
    try std.testing.expectEqualStrings("Deleted 2 entities", pending.take(&buffer).?);
}

test "one field edited over and over is ONE edit, not a burst" {
    // A slider dragged for a second writes a `set_component` every frame, and
    // each write records a caption. Keyed by the field it touched
    // (`inspect_drawer.fieldEditKey`), they replace one another: the checkpoint
    // says what the value ENDED at, and the count never moves.
    var pending: preview_pane.PendingCheckpoint = .{};
    var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
    const mass: u64 = 0x1234;
    const drag: u64 = 0x5678;

    pending.add("Set Ball Rigidbody.mass to 1", mass, 1.0);
    pending.add("Set Ball Rigidbody.mass to 2.4", mass, 1.05);
    pending.add("Set Ball Rigidbody.mass to 3.2", mass, 1.1);
    try std.testing.expect(pending.isPending());
    try std.testing.expectEqualStrings("Set Ball Rigidbody.mass to 3.2", pending.take(&buffer).?);

    // A DIFFERENT field in the same burst still counts as its own edit.
    pending.add("Set Ball Rigidbody.mass to 3.2", mass, 2.0);
    pending.add("Set Ball Rigidbody.drag to 0.1", drag, 2.1);
    pending.add("Set Ball Rigidbody.drag to 0.4", drag, 2.2);
    try std.testing.expectEqualStrings("2 edits", pending.take(&buffer).?);

    // A key of 0 never coalesces: two adds of the same entity are two edits.
    pending.add("Added Cube", 0, 3.0);
    pending.add("Added Cube", 0, 3.1);
    try std.testing.expectEqualStrings("Added Cube ×2", pending.take(&buffer).?);
}

test "a burst of DIFFERENT verbs counts instead of inventing a sentence" {
    var pending: preview_pane.PendingCheckpoint = .{};
    var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;

    pending.add("Added Cube", 0, 1.0);
    pending.add("Renamed Cube to Pile", 0, 1.1);
    pending.add("Hid Pile", 0, 1.2);
    // "Added 3 entities" would be false, and a row that says something false is
    // worse than a row that counts.
    try std.testing.expectEqualStrings("3 edits", pending.take(&buffer).?);

    // A verb that only LOOKS the same is not the same.
    pending.add("Moved Cube by (1.00, 0.00, 0.00)", 0, 2.0);
    pending.add("Moved 3 entities by (0.00, 1.00, 0.00)", 0, 2.1);
    try std.testing.expectEqualStrings("Moved 2 entities", pending.take(&buffer).?);
}

test "a drag on a parented entity is world space in, local space out" {
    // The drag used to snapshot the entity's LOCAL Transform and apply the
    // delta against the gizmo's WORLD pivot. Translation survived a parent with
    // no rotation or scale, and nothing else did.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();

    // A parent at (1, 0, 0), turned a quarter turn about Y: its local +X now
    // points along world −Z.
    const pile = try ops.spawn(.{
        .name = "Pile",
        .components_json = "{\"Transform\":{\"position\":[1,0,0],\"rotation\":[0,0.70710678,0,0.70710678]}}",
    });
    const crate = try ops.spawn(.{
        .name = "Crate",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]}}",
    });
    // Not `keep_world`: the crate's local (0,0,0) is meant to put it AT the
    // parent, so the pivot and the child are the same world point.
    try ops.reparent(.{ .entity = crate, .parent = pile, .keep_world = false });

    // Where the crate is in the world, and the gizmo's pivot: the same point.
    const before = world_matrices.transformOf(&session.world, crate);
    try std.testing.expectApproxEqAbs(@as(f32, 1), before.position[0], 1e-5);

    // Drag it two metres along WORLD +X.
    const start = world_matrices.transformOf(&session.world, crate);
    const frame: gizmo.Frame = .{ .origin = before.position, .unit = 1 };
    const delta: gizmo.Delta = .{ .translate = math.vec3(2, 0, 0) };
    preview_pane.applyDragToWorld(session, &.{crate}, &.{start}, frame, delta, null);

    // In the world it moved along X, as asked…
    const after = world_matrices.transformOf(&session.world, crate);
    try std.testing.expectApproxEqAbs(@as(f32, 3), after.position[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), after.position[2], 1e-4);
    // …and what the scene FILE stores is the local, which under a parent turned
    // 90° about Y means the change landed on Z, not on X. This is the assertion
    // the old mixed-space drag could not make.
    const local = session.world.getComponent(crate, Transform).?.*;
    try std.testing.expectApproxEqAbs(@as(f32, 0), local.position[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2), @abs(local.position[2]), 1e-4);

    // A rotate about the pivot keeps the crate where it is (it IS the pivot)
    // and turns it: with a local start it used to fly off, because
    // `start.position - pivot` mixed the two spaces.
    const turn: gizmo.Delta = .{ .rotate = .{ .axis = math.vec3(0, 1, 0), .radians = std.math.pi * 0.5, .label = "Y" } };
    preview_pane.applyDragToWorld(session, &.{crate}, &.{start}, frame, turn, null);
    const turned = world_matrices.transformOf(&session.world, crate);
    inline for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(before.position[lane], turned.position[lane], 1e-4);
    }
}

// ─── `Home` frames the scene, not the backdrop ──────────────────────────────

test "Home frames what the scene is made of, from above the ground" {
    // The sandbox template: a 10 m ground plane, a platform and a ball, plus
    // the crates a person places on it. Framing the union of the pick spheres
    // (the old `boundsOf`) makes the FLOOR the object: its sphere is 7.07 m
    // across and centred on the origin, so `Home` answered from three times the
    // distance the content needed, looking at mostly nothing.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    const bounds = preview_pane.sceneBounds(&session.world).?;
    // Everything drawable and not-ground is inside the sphere it answers with.
    var iterator = session.world.entityIterator();
    var counted: usize = 0;
    while (iterator.next()) |entity| {
        const sphere = inspect_drawer.entitySphere(&session.world, entity) orelse continue;
        if (sphere.ground) continue;
        counted += 1;
        const reach = math.length3(sphere.center - bounds.center)[0] + sphere.radius;
        try std.testing.expect(reach <= bounds.radius + 1e-3);
    }
    try std.testing.expect(counted > 0);

    // …and the ground is NOT what sized it. The sandbox's floor alone would
    // give a 7 m radius; the content is a fraction of that.
    try std.testing.expect(bounds.radius < 4);

    // What the camera does with it: a perspective fit puts it
    // `radius / sin(fov/2) * 1.15` back, so a tighter sphere is a nearer look.
    var camera = preview_scene.FlyCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 0, 0));
    camera.frameSphere(bounds.center, bounds.radius);
    const distance = math.length3(bounds.center - camera.position())[0];
    try std.testing.expect(distance < 12);
    // The old rule, for the record: the same fit around a sphere that includes
    // the floor is more than twice as far away.
    var wide = preview_scene.FlyCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 0, 0));
    wide.frameSphere(bounds.center, 7.07);
    try std.testing.expect(math.length3(bounds.center - wide.position())[0] > distance * 2);
}

test "Home tips a level camera down, and leaves a deliberate angle alone" {
    // Level with the floor, the whole scene projects onto one stripe across the
    // middle of the picture: the gate run called it "edge-on to the ground".
    try std.testing.expectApproxEqAbs(math.toRadians(-30.0), preview_pane.framingPitch(0), 1e-5);
    try std.testing.expectApproxEqAbs(math.toRadians(-30.0), preview_pane.framingPitch(math.toRadians(2)), 1e-5);
    try std.testing.expectApproxEqAbs(math.toRadians(-30.0), preview_pane.framingPitch(math.toRadians(-3)), 1e-5);
    // Anything a person aimed on purpose is kept: looking down at a top-down
    // map, or up at a tower.
    try std.testing.expectApproxEqAbs(math.toRadians(-60.0), preview_pane.framingPitch(math.toRadians(-60)), 1e-5);
    try std.testing.expectApproxEqAbs(math.toRadians(20.0), preview_pane.framingPitch(math.toRadians(20)), 1e-5);
}
