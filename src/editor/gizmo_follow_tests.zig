//! **The handles follow the thing they are moving.**
//!
//! Reported by during a gizmo drag the arrows stay where
//! the press was and only jump onto the entity when the mouse is released. The
//! object slides out from under its own handles, which reads as "the gizmo is
//! broken" long before anybody works out that the transform is perfectly
//! correct.
//!
//! The cause is one line. `PreviewPane.gizmoFrame` answers with
//! `Gizmo.dragFrame()` while a drag is live — the frame CAPTURED at the press —
//! and `PreviewPane.buildOverlay` draws from whatever that answers, so the
//! geometry is pinned to the press position for the whole gesture and
//! `Gizmo.endDrag` (which clears the drag) is what "releases" it back onto the
//! entity.
//!
//! The captured frame still has a job: it is the BASIS the drag maths run in,
//! and `applyGizmoDrag` reads it straight from `Gizmo.dragFrame()`, so
//! reproducibility, snapping and Esc-restore are untouched by anything here.
//! What changes is only what is DRAWN: the captured basis, at the live
//! centroid.
//!
//! The claim is measured in PIXELS, because that is the complaint: the drawn
//! origin projects to where the entity projects, on the frames in the middle of
//! the drag as well as on the one after the release.
const std = @import("std");
const dvui = @import("dvui");

const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const gizmo_mod = @import("gizmo.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const reference_picture = @import("../gpu/reference_picture.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const Transform = components.Transform;
const allocator = std.testing.allocator;

/// A display, and the scale the editor was driven at.
const scale: f32 = 1.75;
/// How far the pointer travels, in physical pixels. Far enough that a gizmo
/// left at the press position is unmistakably somewhere else.
const drag_pixels: f32 = 120;
/// How close the drawn origin has to project to the entity. One physical pixel:
/// the claim is "the handles are ON the object", and a pixel is the smallest
/// thing that can be said about a picture.
const slop: f32 = 1.0;

/// A point of the window, in physical pixels.
const Point = struct { x: f32, y: f32 };

/// The sandbox scene, both panes, and one entity selected — the smallest thing
/// that can be dragged by its handles.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    fn open() !Fixture {
        return openTemplate("sandbox3d");
    }

    fn openTemplate(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        // No git: nothing here reads the history, and a checkpoint strip costs
        // a `git init` per run.
        var project = try Project.createWithOptions(allocator, root, template, "GizmoFollow", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        const scene = try ui_dump.Scene.create(allocator, &harness, session);
        errdefer scene.destroy();
        var fixture: Fixture = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = harness,
            .scene = scene,
        };
        try fixture.settle(ui_dump.Run.settle_frames);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn preview(self: *Fixture) *preview_pane_mod.PreviewPane {
        return &self.scene.preview;
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    /// One frame with the pointer at `point` and the button still down.
    fn moveFrame(self: *Fixture, point: Point) !void {
        try self.harness.open();
        try self.harness.moveTo(point.x, point.y);
        self.scene.draw();
        try self.harness.close();
    }

    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    fn select(self: *Fixture, name: []const u8) !Entity {
        const entity = try self.entityNamed(name);
        self.preview().drawer.state.select(entity);
        try self.settle(2);
        return entity;
    }

    /// The camera the gizmo is drawn with, rebuilt as `PreviewPane.gizmoView`
    /// does. Scale 1, because every number here is already physical.
    fn view(self: *Fixture) !gizmo_mod.View {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const matrices = self.preview().scene.cameraMatrices(rect.w / rect.h);
        return .{
            .view = matrices.view,
            .proj = matrices.proj,
            .width = rect.w,
            .height = rect.h,
            .scale = 1,
        };
    }

    /// Where the gizmo's origin lands on screen THIS frame, in window pixels —
    /// the thing a person sees the handles drawn around.
    fn drawnOrigin(self: *Fixture) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const camera = try self.view();
        const frame = self.preview().gizmoFrame(camera) orelse return error.NoGizmo;
        const projected = camera.project(frame.origin) orelse return error.OriginOffScreen;
        return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
    }

    /// …and where the ENTITY lands, which is where the handles belong.
    fn entityPoint(self: *Fixture, entity: Entity) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const camera = try self.view();
        const position = world_matrices.transformOf(&self.session.world, entity).position;
        const projected = camera.project(position) orelse return error.EntityOffScreen;
        return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
    }

    /// **A pixel the editor's own hit test says is that arrow.** Walking the
    /// handle's geometry and then asking `gizmo.hitTest` is what makes this a
    /// test of the drag rather than of the test's arithmetic — the same rule
    /// `gate7_tests.handlePoint` follows.
    fn arrowPoint(self: *Fixture, axis: gizmo_mod.Axis) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const camera = try self.view();
        const frame = self.preview().gizmoFrame(camera) orelse return error.NoGizmo;
        const direction = frame.axisDir(axis);
        var along: f32 = gizmo_mod.handle_start_px + 4;
        while (along <= gizmo_mod.handle_length_px) : (along += 3) {
            const point = frame.origin + direction * math.splat3(frame.px(along));
            const projected = camera.project(point) orelse continue;
            const hit = gizmo_mod.hitTest(.translate, frame, camera, projected.x, projected.y) orelse continue;
            if (!hit.eql(.{ .axis = axis })) continue;
            return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
        }
        return error.ArrowNotFound;
    }
};

test "background deselection: clicking the top-down floor removes the cube gizmo and its pixels" {
    for ([_]f32{ 1.75, 1 }) |display_scale| {
        var fixture = try Fixture.openTemplate("top_down_2d");
        defer fixture.deinit();
        fixture.harness.scale = display_scale;
        fixture.scene.live_preview_2d = true;
        try fixture.settle(12);
        const scene = &fixture.preview().scene;
        const headless = @import("../gpu/headless.zig");
        const target = &scene.target.?;
        const before = try headless.readback(allocator, scene.instance, scene.device, scene.renderer.queue, target);
        defer allocator.free(before);
        const player = try fixture.entityNamed("Player");
        const center = try fixture.entityPoint(player);
        try fixture.harness.clickAt(fixture.scene, center.x, center.y);
        try std.testing.expectEqual(player, fixture.preview().drawer.state.selection.primary().?);
        try std.testing.expect(!fixture.preview().overlay.isEmpty());

        // These are actual gray floor pixels, not empty sky. Clicking the
        // floor again after clearing must not reselect Ground at the origin.
        for ([_]math.Vec{ math.vec3(0.45, 0, -0.45), math.vec3(-2, 0, 2), math.vec3(2, 0, -2) }) |position| {
            const view = try fixture.view();
            const point = view.project(position).?;
            const rect = fixture.preview().content_rect.?;
            try fixture.harness.clickAt(fixture.scene, rect.x + point.x, rect.y + point.y);
            if (fixture.preview().drawer.state.selection.primary()) |selected| {
                std.debug.print("background click selected {s}\n", .{fixture.session.world.getName(selected) orelse "unknown"});
            }
            const after = try headless.readback(allocator, scene.instance, scene.device, scene.renderer.queue, target);
            defer allocator.free(after);
            if (display_scale == 1.75) {
                const png = @import("../image/png.zig");
                const bytes = try png.encodeRgba(allocator, target.width, target.height, after);
                defer allocator.free(bytes);
                try std.Io.Dir.cwd().createDirPath(blocking_io.io(), ".zig-cache/ui-review");
                try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = ".zig-cache/ui-review/background-deselected.png", .data = bytes });
            }
            try std.testing.expect(fixture.preview().drawer.state.selection.isEmpty());
            try std.testing.expect(fixture.preview().overlay.isEmpty());
            try reference_picture.expectSame(before, after);
        }
        // Ground is still editable through the object list selection path.
        const ground = try fixture.entityNamed("Ground");
        fixture.preview().drawer.state.select(ground);
        try fixture.settle(2);
        try std.testing.expectEqual(ground, fixture.preview().drawer.state.selection.primary().?);
        try std.testing.expect(!fixture.preview().overlay.isEmpty());
    }
}

test "background deselection: a Ctrl-click toggles the cube without starting a box drag" {
    var fixture = try Fixture.openTemplate("top_down_2d");
    defer fixture.deinit();
    fixture.scene.live_preview_2d = true;
    try fixture.settle(12);
    const player = try fixture.select("Player");
    var view = try fixture.view();
    view.scale = fixture.harness.scale;
    const point = view.project(math.vec3(-0.28, 0.9, -0.28)).?;
    const frame = fixture.preview().gizmoFrame(view).?;
    // Stay on the cube, away from its handles: Ctrl-dragging a handle must
    // retain its existing snapping gesture.
    try std.testing.expect(gizmo_mod.hitTest(.translate, frame, view, point.x, point.y) == null);
    try std.testing.expectEqual(player, inspect_drawer.pick(&fixture.session.world, view.ray(point.x, point.y)).?);
    const rect = fixture.preview().content_rect.?;
    try fixture.harness.open();
    try fixture.harness.holdMod(@import("shortcuts.zig").primary_mod);
    try fixture.harness.moveTo(rect.x + point.x, rect.y + point.y);
    try fixture.harness.press();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.harness.open();
    try fixture.harness.release();
    fixture.scene.draw();
    try fixture.harness.releaseMod(@import("shortcuts.zig").primary_mod);
    try fixture.harness.close();
    try fixture.settle(2);
    try std.testing.expect(fixture.preview().drawer.state.selection.isEmpty());
    try std.testing.expect(fixture.preview().overlay.isEmpty());
    try std.testing.expect(fixture.preview().box_origin == null);
}

/// How far apart two points are, in pixels.
fn distance(one: Point, other: Point) f32 {
    const dx = one.x - other.x;
    const dy = one.y - other.y;
    return @sqrt(dx * dx + dy * dy);
}

test "visual quality: clearing selection releases a captured gizmo and removes its geometry" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    const cube = try fixture.select("Cube");
    const arrow = try fixture.arrowPoint(.y);
    try fixture.harness.open();
    try fixture.harness.moveTo(arrow.x, arrow.y);
    try fixture.harness.press();
    fixture.scene.draw();
    try fixture.harness.close();
    try std.testing.expect(fixture.preview().gizmo.isDragging());
    try std.testing.expect(!fixture.preview().overlay.isEmpty());

    // An agent, tree action, reload or deletion can clear selection while the
    // preview still owns a captured mouse gesture.
    fixture.preview().drawer.state.selection.clear();
    const before = fixture.session.world.getComponent(cube, Transform).?.*;
    try fixture.moveFrame(.{ .x = arrow.x, .y = arrow.y - 80 });
    try std.testing.expect(fixture.preview().gizmoFrame(try fixture.view()) == null);
    try std.testing.expect(fixture.preview().overlay.isEmpty());
    try std.testing.expect(!fixture.preview().gizmo.isDragging());
    try std.testing.expectEqualDeep(before, fixture.session.world.getComponent(cube, Transform).?.*);
    try fixture.harness.open();
    try fixture.harness.release();
    fixture.scene.draw();
    try fixture.harness.close();
}

test "visual quality: deselecting removes gizmo pixels from the reused preview target" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    fixture.scene.live_preview = true;
    _ = try fixture.select("Cube");
    try fixture.settle(3);
    try std.testing.expect(!fixture.preview().overlay.isEmpty());

    // Click empty sky using the same press/release route as the editor.
    const rect = fixture.preview().content_rect.?;
    try fixture.harness.open();
    try fixture.harness.moveTo(rect.x + rect.w * 0.5, rect.y + 12);
    try fixture.harness.press();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.harness.open();
    try fixture.harness.release();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.settle(2);
    try std.testing.expect(fixture.preview().drawer.state.selection.isEmpty());
    try std.testing.expect(fixture.preview().overlay.isEmpty());
    const headless = @import("../gpu/headless.zig");
    const scene = &fixture.preview().scene;
    const target = &scene.target.?;
    const after = try headless.readback(allocator, scene.instance, scene.device, scene.renderer.queue, target);
    defer allocator.free(after);
    scene.renderer.overlay_batch = null;
    try scene.render();
    const clean = try headless.readback(allocator, scene.instance, scene.device, scene.renderer.queue, target);
    defer allocator.free(clean);
    try reference_picture.expectSame(clean, after);
}

test "the gizmo follows the entity through the drag, not just after it" {
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    const cube = try fixture.select("Cube");
    const before = fixture.session.world.getComponent(cube, Transform).?.position;

    // Grab the +Y arrow and pull upwards, one frame at a time, so the middle of
    // the gesture can be looked at. `Harness.dragTo` would release at the end,
    // and the release is exactly what used to make it look right.
    const arrow = try fixture.arrowPoint(.y);
    try fixture.harness.open();
    try fixture.harness.moveTo(arrow.x, arrow.y);
    try fixture.harness.press();
    fixture.scene.draw();
    try fixture.harness.close();
    if (!fixture.preview().gizmo.isDragging()) return error.DragNeverStarted;

    const steps: usize = 6;
    var worst: f32 = 0;
    for (1..steps + 1) |step| {
        const fraction = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
        try fixture.moveFrame(.{ .x = arrow.x, .y = arrow.y - drag_pixels * fraction });
        // MID-DRAG: the handles are drawn around the gizmo's origin, and the
        // entity is where the drag has put it. They are the same place.
        const drawn = try fixture.drawnOrigin();
        const wanted = try fixture.entityPoint(cube);
        worst = @max(worst, distance(drawn, wanted));
    }
    if (worst > slop) {
        std.debug.print(
            "mid-drag, the gizmo is drawn {d:.1} px from the entity it is moving\n",
            .{worst},
        );
        return error.GizmoLeftBehind;
    }

    // The drag really moved something, or the claim above is about a gizmo that
    // had no reason to go anywhere.
    const during = fixture.session.world.getComponent(cube, Transform).?.position;
    try std.testing.expect(@abs(during[1] - before[1]) > 0.1);

    // …and the release keeps the same equality, which is all it ever had.
    try fixture.harness.open();
    try fixture.harness.release();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.settle(2);
    try std.testing.expect(!fixture.preview().gizmo.isDragging());
    const settled = try fixture.drawnOrigin();
    const rested = try fixture.entityPoint(cube);
    try std.testing.expect(distance(settled, rested) <= slop);
}
