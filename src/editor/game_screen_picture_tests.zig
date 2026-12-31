//! **A game screen that takes the input owns the picture**.
//!
//! Found on the Phase 11 live drive at 175 % (2026-09-24): a click on the
//! playing picture selected a platform, and when the pause screen came up the
//! platform's gizmo was drawn OVER the pause menu — handles a person could see
//! and could not use, because every click on the picture already went to the
//! menu. The rule these tests hold, at 1.0 and 1.75:
//!
//!  - while a screen that captures input (pause, title, game over, a slot
//!    picker) is shown and the game is playing OR paused from the tool bar, a
//!    press on the picture belongs to the screen: no selection change, no box
//!    select, no gizmo grab, no camera gesture;
//!  - the editor's gizmo and selection outline are HIDDEN while it is up, and
//!    come back with the screen gone — a HUD (which takes no input) keeps them;
//!  - a gizmo drag the screen interrupts is cancelled, never left stuck on a
//!    release the screen swallowed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const gizmo_mod = @import("gizmo.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Point = struct { x: f32, y: f32 };

/// The platformer (it ships a pause screen and a HUD), playing in the whole
/// shell with one static platform selected.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    fn open(scale: f32) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Picture", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = try harness_mod.openShared(allocator, width, height),
            .scene = undefined,
        };
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.scene = try ui_dump.Scene.create(allocator, &self.harness, session);
        // The shell claims the window chords (F1 among them) before either
        // pane draws.
        self.scene.claim_window_keys = true;
        try self.settle(ui_dump.Run.settle_frames);
        return self;
    }

    fn close(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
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

    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    /// Play, let the player land, and select a platform (static, so the
    /// numbers below are not moved by physics).
    fn playWithPlatformSelected(self: *Fixture) !Entity {
        try self.session.ops().setPlayState(.playing);
        try self.settle(30);
        const platform = try self.entityNamed("Platform 1");
        self.preview().drawer.state.select(platform);
        try self.settle(3);
        return platform;
    }

    fn showPause(self: *Fixture) !void {
        try self.session.ops().showScreen(.{ .name = "pause" });
        try self.settle(3);
        try expect(self.session.screens.isShown("pause"));
    }

    fn view(self: *Fixture) !gizmo_mod.View {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const matrices = self.preview().scene.cameraMatrices(rect.w / rect.h);
        return .{ .view = matrices.view, .proj = matrices.proj, .width = rect.w, .height = rect.h, .scale = 1 };
    }

    fn gizmoShown(self: *Fixture) !bool {
        return self.preview().gizmoFrame(try self.view()) != null;
    }

    /// A pixel the editor's own hit test says is the X arrow.
    fn arrowPoint(self: *Fixture) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const camera = try self.view();
        const frame = self.preview().gizmoFrame(camera) orelse return error.NoGizmo;
        const direction = frame.axisDir(.x);
        var along: f32 = gizmo_mod.handle_start_px + 4;
        while (along <= gizmo_mod.handle_length_px) : (along += 3) {
            const point = frame.origin + direction * math.splat3(frame.px(along));
            const projected = camera.project(point) orelse continue;
            const hit = gizmo_mod.hitTest(.translate, frame, camera, projected.x, projected.y) orelse continue;
            if (!hit.eql(.{ .axis = .x })) continue;
            return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
        }
        return error.ArrowNotFound;
    }

    fn entityPoint(self: *Fixture, entity: Entity) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const camera = try self.view();
        const position = world_matrices.transformOf(&self.session.world, entity).position;
        const projected = camera.project(position) orelse return error.EntityOffScreen;
        return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
    }

    /// The middle of a thing of the level that no button of `screen` is over:
    /// with the screen away, a press there is the level's.
    fn thingBeside(self: *Fixture, screen: []const u8) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = screen, .width = self.session.ui_width, .height = self.session.ui_height });
        defer Session.freeScreenLayout(allocator, laid);
        for ([_][]const u8{ "Player", "Platform 2", "Platform 3", "Platform 4", "Platform 5", "Summit" }) |name| {
            const point = self.entityPoint(try self.entityNamed(name)) catch continue;
            if (!preview_pane_mod.scenePoint(rect, self.preview().bar_rect, .{ .x = point.x, .y = point.y })) continue;
            const x = point.x - rect.x;
            const y = point.y - rect.y;
            const covered = for (laid.widgets) |found| {
                if (!std.mem.eql(u8, found.kind, "Button")) continue;
                if (x >= found.x and x < found.x + found.w and y >= found.y and y < found.y + found.h) break true;
            } else false;
            if (!covered) return point;
        }
        return error.NothingBesideTheScreen;
    }

    /// Where a widget of a shown screen is, in window pixels.
    fn widgetPoint(self: *Fixture, screen: []const u8, widget: []const u8) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = screen, .width = self.session.ui_width, .height = self.session.ui_height });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |found| {
            if (!std.mem.eql(u8, found.name, widget)) continue;
            return .{ .x = rect.x + found.x + found.w / 2, .y = rect.y + found.y + found.h / 2 };
        }
        return error.NoSuchWidget;
    }

    /// Pixels of the picture drawn in the selection outline's accent. The
    /// picture itself is the "preparing preview…" placeholder here (no live
    /// render), so the outline is the only accent ink inside it. Draws two more
    /// frames for it; the ones between two looks are only measured.
    fn accentPixels(self: *Fixture) !usize {
        self.harness.drawn = true;
        defer self.harness.drawn = false;
        try self.settle(2);
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const pixels = try self.harness.readback(allocator);
        defer allocator.free(pixels);
        const accent = ds.tokens.current.accent;
        const x0: usize = @intFromFloat(@max(0, rect.x));
        const y0: usize = @intFromFloat(@max(0, rect.y));
        const x1: usize = @min(self.harness.width, @as(u32, @intFromFloat(rect.x + rect.w)));
        const y1: usize = @min(self.harness.height, @as(u32, @intFromFloat(rect.y + rect.h)));
        var count: usize = 0;
        for (y0..y1) |y| {
            for (x0..x1) |x| {
                const at = (y * self.harness.width + x) * 4;
                if (near(pixels[at], accent.r) and near(pixels[at + 1], accent.g) and near(pixels[at + 2], accent.b)) count += 1;
            }
        }
        return count;
    }

    fn near(value: u8, want: u8) bool {
        return @abs(@as(i16, value) - @as(i16, want)) <= 6;
    }

    /// A press, `steps` frames of motion, then the release — with `between`
    /// run after the second motion frame, while the button is still down.
    fn dragAcross(self: *Fixture, from: Point, to: Point, mod: dvui.enums.Mod, between: ?*const fn (*Fixture) anyerror!void) !void {
        try self.harness.open();
        if (mod != .none) try self.harness.holdMod(mod);
        try self.harness.moveTo(from.x, from.y);
        try self.harness.press();
        self.scene.draw();
        try self.harness.close();
        const steps: usize = 4;
        for (1..steps + 1) |step| {
            const fraction = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            try self.harness.open();
            try self.harness.moveTo(from.x + (to.x - from.x) * fraction, from.y + (to.y - from.y) * fraction);
            self.scene.draw();
            try self.harness.close();
            if (step == 2) {
                if (between) |run| try run(self);
            }
        }
        try self.harness.open();
        try self.harness.release();
        if (mod != .none) try self.harness.releaseMod(mod);
        self.scene.draw();
        try self.harness.close();
        try self.settle(2);
    }
};

const scales = [_]f32{ 1, 1.75 };

test "a capturing game screen hides the gizmo and the selection outline; a HUD does not" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        _ = try fixture.playWithPlatformSelected();

        // The control: playing, selected, nothing over the picture.
        try expect(try fixture.gizmoShown());
        try expect(!fixture.preview().overlay.isEmpty());
        const outline = try fixture.accentPixels();
        if (outline == 0) return error.ControlOutlineNotDrawn;

        try fixture.showPause();
        const hidden = try fixture.accentPixels();
        if (try fixture.gizmoShown() or !fixture.preview().overlay.isEmpty() or hidden != 0) {
            std.debug.print("@{d}: pause up, gizmo {} overlay empty {} outline pixels {d} (was {d})\n", .{ scale, try fixture.gizmoShown(), fixture.preview().overlay.isEmpty(), hidden, outline });
            return error.EditorChromeOverTheGameScreen;
        }
        // The selection itself is untouched: the chrome comes back with the
        // screen gone.
        try expect(fixture.preview().drawer.state.selection.primary() != null);
        _ = fixture.session.hideScreenNamed("pause");
        try fixture.settle(3);
        try expect(try fixture.gizmoShown());
        try expect(try fixture.accentPixels() > 0);

        // A HUD takes no input, so the picture stays the editor's.
        try fixture.session.ops().showScreen(.{ .name = "hud" });
        try fixture.settle(3);
        try expect(try fixture.gizmoShown());
        try expect(!fixture.preview().overlay.isEmpty());

        // Paused from the tool bar with the pause screen up: still hidden.
        _ = fixture.session.hideScreenNamed("hud");
        try fixture.showPause();
        fixture.preview().scene.pause();
        try fixture.settle(3);
        try expect(!try fixture.gizmoShown());
        try expect(try fixture.accentPixels() == 0);
    }
}

test "while a capturing screen is up, a press on the picture goes to the screen only" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        const platform = try fixture.playWithPlatformSelected();
        const before = world_matrices.transformOf(&fixture.session.world, platform).position;
        const arrow = try fixture.arrowPoint();
        const rect = fixture.preview().content_rect.?;
        const empty: Point = .{ .x = rect.x + rect.w * 0.1, .y = rect.y + rect.h * 0.9 };
        try fixture.showPause();
        const thing = try fixture.thingBeside("pause");

        // Playing: a click on empty picture, a click on a thing of the level, a
        // Ctrl box and a drag from where the X arrow was — nothing changes.
        for ([_]Point{ empty, thing }) |point| {
            try fixture.harness.clickAt(fixture.scene, point.x, point.y);
            try std.testing.expectEqual(@as(?Entity, platform), fixture.preview().drawer.state.selection.primary());
        }
        try fixture.dragAcross(empty, thing, @import("shortcuts.zig").primary_mod, null);
        try std.testing.expectEqual(@as(usize, 1), fixture.preview().drawer.state.selection.slice().len);
        try fixture.dragAcross(arrow, .{ .x = arrow.x + 120, .y = arrow.y }, .none, null);
        try std.testing.expectEqual(before, world_matrices.transformOf(&fixture.session.world, platform).position);
        try expect(fixture.session.screens.isShown("pause"));

        // Paused from the tool bar, the screen still owns the picture: the
        // click that used to clear the selection (the menu covers the level)
        // does nothing at all.
        fixture.preview().scene.pause();
        try fixture.settle(2);
        for ([_]Point{ empty, thing }) |point| {
            try fixture.harness.clickAt(fixture.scene, point.x, point.y);
            if (fixture.preview().drawer.state.selection.primary() != platform) {
                std.debug.print("@{d}: a click on the paused pause screen changed the selection\n", .{scale});
                return error.ClickReachedTheScene;
            }
        }
        try expect(fixture.session.screens.isShown("pause"));

        // Playing again, the same click on Resume is the screen's.
        fixture.preview().scene.play();
        try fixture.settle(2);
        try std.testing.expectEqualStrings("pause", fixture.session.screens.front().?.name());
        const resume_point = try fixture.widgetPoint("pause", "ResumeButton");
        try fixture.harness.clickAt(fixture.scene, resume_point.x, resume_point.y);
        try fixture.settle(2);
        try expect(!fixture.session.screens.isShown("pause"));
        try std.testing.expectEqual(@as(?Entity, platform), fixture.preview().drawer.state.selection.primary());
    }
}

fn showPauseMidDrag(fixture: *Fixture) anyerror!void {
    try fixture.session.ops().showScreen(.{ .name = "pause" });
}

test "a gizmo drag the pause screen interrupts is cancelled, not left holding the handle" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        const platform = try fixture.playWithPlatformSelected();
        const before = world_matrices.transformOf(&fixture.session.world, platform).position;
        const arrow = try fixture.arrowPoint();
        // The press grabs the X arrow; two frames in, the game puts its pause
        // screen up (Esc, a script, a death); the release lands on the screen.
        try fixture.dragAcross(arrow, .{ .x = arrow.x + 160, .y = arrow.y }, .none, &showPauseMidDrag);
        if (fixture.preview().gizmo.isDragging()) {
            std.debug.print("@{d}: the gizmo is still dragging after the release\n", .{scale});
            return error.GizmoDragStuck;
        }
        try std.testing.expectEqual(before, world_matrices.transformOf(&fixture.session.world, platform).position);
        // …and with the screen gone, moving the mouse moves nothing.
        _ = fixture.session.hideScreenNamed("pause");
        try fixture.settle(2);
        try fixture.harness.open();
        try fixture.harness.moveTo(arrow.x + 40, arrow.y + 40);
        fixture.scene.draw();
        try fixture.harness.close();
        try std.testing.expectEqual(before, world_matrices.transformOf(&fixture.session.world, platform).position);
    }
}

// ─── Keys follow the same rule ─────────────────────────────────────────────

/// One key chord in its own frame, then two frames to settle.
fn press(fixture: *Fixture, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
    try fixture.harness.open();
    try fixture.harness.pressKeyMod(code, mod);
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

/// Everything the picture's shortcuts could change, in one comparable value.
const PictureState = struct {
    mode: gizmo_mod.Mode,
    space: gizmo_mod.Space,
    entities: usize,
    selected: usize,
    position: math.Vec,
    camera: [@sizeOf(@import("preview_scene.zig").FlyCamera)]u8,

    fn of(fixture: *Fixture, platform: Entity) PictureState {
        const pane = fixture.preview();
        return .{
            .mode = pane.gizmo.mode,
            .space = pane.gizmo.space,
            .entities = fixture.session.world.entityCount(),
            .selected = pane.drawer.state.selection.count(),
            .position = if (fixture.session.world.isAlive(platform)) world_matrices.transformOf(&fixture.session.world, platform).position else math.vec3(-999, -999, -999),
            .camera = std.mem.toBytes(pane.scene.editor_camera),
        };
    }

    fn eql(self: PictureState, other: PictureState) bool {
        return self.mode == other.mode and self.space == other.space and self.entities == other.entities and
            self.selected == other.selected and @reduce(.And, self.position == other.position) and
            std.mem.eql(u8, &self.camera, &other.camera);
    }
};

/// The picture's shortcuts, one each: W E R Q X, F, Home, End, Delete,
/// Ctrl+D, Ctrl+A.
const picture_keys = [_]struct { code: dvui.enums.Key, mod: dvui.enums.Mod }{
    .{ .code = .e, .mod = .none },
    .{ .code = .r, .mod = .none },
    .{ .code = .q, .mod = .none },
    .{ .code = .w, .mod = .none },
    .{ .code = .x, .mod = .none },
    .{ .code = .f, .mod = .none },
    .{ .code = .home, .mod = .none },
    .{ .code = .end, .mod = .none },
    .{ .code = .delete, .mod = .none },
    .{ .code = .d, .mod = @import("shortcuts.zig").primary_mod },
    .{ .code = .a, .mod = @import("shortcuts.zig").primary_mod },
};

test "while a capturing screen is up, the picture's shortcuts do nothing and the rest still work" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        const platform = try fixture.playWithPlatformSelected();
        const rect = fixture.preview().content_rect.?;
        // The preview owns the keys while the pointer is over the picture.
        try fixture.harness.open();
        try fixture.harness.moveTo(rect.x + rect.w * 0.5, rect.y + rect.h * 0.8);
        fixture.scene.draw();
        try fixture.harness.close();
        try fixture.settle(2);

        // The control: with nothing over the picture the same keys act.
        try press(fixture, .e, .none);
        try std.testing.expectEqual(gizmo_mod.Mode.rotate, fixture.preview().gizmo.mode);
        try press(fixture, .w, .none);

        for ([_]bool{ false, true }) |paused_from_the_bar| {
            try fixture.showPause();
            if (paused_from_the_bar) {
                fixture.preview().scene.pause();
                try fixture.settle(2);
            }
            const before = PictureState.of(fixture, platform);
            for (picture_keys) |key| {
                try press(fixture, key.code, key.mod);
                if (!before.eql(PictureState.of(fixture, platform))) {
                    std.debug.print("@{d} paused={}: {s}{s} changed the picture under the pause screen\n", .{ scale, paused_from_the_bar, if (key.mod == .none) "" else "Ctrl+", @tagName(key.code) });
                    return error.ShortcutReachedThePicture;
                }
            }
            try expect(fixture.session.world.isAlive(platform));
            try expect(fixture.session.screens.isShown("pause"));

            // A shortcut that is not the picture's still works: F1.
            try expect(!fixture.preview().show_shortcuts);
            try press(fixture, .f1, .none);
            try expect(fixture.preview().show_shortcuts);
            try press(fixture, .f1, .none);
            try expect(!fixture.preview().show_shortcuts);

            if (paused_from_the_bar) {
                fixture.preview().scene.play();
                try fixture.settle(2);
            }
            _ = fixture.session.hideScreenNamed("pause");
            try fixture.settle(2);
        }

        // With the screen gone the picture's keys are the editor's again.
        try press(fixture, .e, .none);
        try std.testing.expectEqual(gizmo_mod.Mode.rotate, fixture.preview().gizmo.mode);
    }
}
