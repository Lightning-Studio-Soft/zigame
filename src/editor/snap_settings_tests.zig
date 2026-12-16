//! **The gizmo's snapping steps, from `/settings` to the handles**
//! (docs/PROJECT_FORMAT.md → "`editor`").
//!
//! Two claims, each through the real panes with a real synthetic mouse:
//!
//! 1. **A step saved while the editor is open is the next Ctrl-drag's step.**
//!    Before 2026-09-24 the preview read `editor.snap` out of `project.json`
//!    ONCE, on its first frame, so a step saved afterwards — by the sheet, by
//!    `zigame snap`, by the agent — did nothing until the project was reopened.
//!    Written against that code first, it failed with `expected 2, found 0.5`:
//!    after `set_snap_settings {"grid":2}` the handles were still on the grid
//!    they read at the first frame. The drag that follows is the proof in the
//!    person's terms — a Cube Ctrl-dragged 1.3 m along X lands on 2.
//! 2. **Settings → General → Snapping… is a draft with an Apply**, like every
//!    other project-settings page: an invalid step is explained in place and
//!    writes nothing, a valid one is one direct edit, Reset puts the defaults
//!    back (written as nulls, so the file lists only what the project changed),
//!    and the page passes the layout lint at 1.0 and 1.75.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane_mod = @import("preview_pane.zig");
const settings_sheet = @import("settings_sheet.zig");
const snap_page = @import("snap_settings_page.zig");
const context_mod = @import("context.zig");
const gizmo_mod = @import("gizmo.zig");
const ops_mod = @import("../ops/ops.zig");
const editor_settings = @import("../project/editor_settings.zig");
const blocking_io = @import("../util/blocking_io.zig");
const math = @import("../math/vec.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const fixtures = @import("input_sheet_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── 1. The handles use the step that was just saved ────────────────────────

/// Both panes over a sandbox project (`ui_dump.Scene`, the shell's layout).
const DragFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: ui_dump.Scene,

    fn open(scale: f32) !DragFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Snap", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        var scene = try ui_dump.Scene.init(allocator, &harness, session);
        errdefer scene.deinit();
        var fixture: DragFixture = .{ .tmp = tmp, .root = root, .session = session, .harness = harness, .scene = scene };
        try fixture.settle(ui_dump.Run.settle_frames);
        return fixture;
    }

    fn deinit(self: *DragFixture) void {
        self.scene.deinit();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn preview(self: *DragFixture) *preview_pane_mod.PreviewPane {
        return &self.scene.preview;
    }

    fn settle(self: *DragFixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn entityNamed(self: *DragFixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    /// The camera the gizmo is drawn with, as `PreviewPane.gizmoView` builds
    /// it, in physical pixels.
    fn view(self: *DragFixture) !gizmo_mod.View {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const matrices = self.preview().scene.cameraMatrices(rect.w / rect.h);
        return .{ .view = matrices.view, .proj = matrices.proj, .width = rect.w, .height = rect.h, .scale = self.harness.scale };
    }

    /// A window pixel the editor's own hit test calls the X arrow
    /// (`gizmo_follow_tests.arrowPoint`'s rule), and the window pixel one
    /// metre further along the axis from it.
    fn arrowAndMetre(self: *DragFixture) ![2][2]f32 {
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
            const further = camera.project(point + direction) orelse return error.ArrowOffScreen;
            return .{
                .{ rect.x + projected.x, rect.y + projected.y },
                .{ rect.x + further.x, rect.y + further.y },
            };
        }
        return error.ArrowNotFound;
    }
};

test "a snap step saved while the editor is open is the next Ctrl-drag's step" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var fixture = try DragFixture.open(scale);
        defer fixture.deinit();
        const cube = try fixture.entityNamed("Cube");
        fixture.preview().drawer.state.select(cube);
        try fixture.settle(2);
        try expectEqual(@as(f32, 0), world_matrices.transformOf(&fixture.session.world, cube).position[0]);
        try expectEqual(@as(f32, 0.5), fixture.preview().gizmo.snap.grid);

        // The agent's tool, `zigame snap` through this session and the sheet's
        // Apply are all this one call.
        try fixture.session.ops().setSnapSettings("{\"grid\":2}");
        try fixture.settle(2);
        try expectEqual(@as(f32, 2), fixture.preview().gizmo.snap.grid);

        // Ctrl-drag the X arrow 1.3 m. A 2 m grid lands the Cube on 2; the old
        // read-once 0.5 m grid landed it on 1.5.
        const points = try fixture.arrowAndMetre();
        const from = points[0];
        const metre = points[1];
        const to = .{ from[0] + (metre[0] - from[0]) * 1.3, from[1] + (metre[1] - from[1]) * 1.3 };
        try fixture.harness.open();
        try fixture.harness.holdMod(@import("shortcuts.zig").primary_mod);
        fixture.scene.draw();
        try fixture.harness.close();
        try fixture.harness.dragTo(&fixture.scene, from[0], from[1], to[0], to[1], 6);
        try fixture.harness.open();
        try fixture.harness.releaseMod(@import("shortcuts.zig").primary_mod);
        fixture.scene.draw();
        try fixture.harness.close();
        try fixture.settle(2);

        const moved = world_matrices.transformOf(&fixture.session.world, cube).position;
        try std.testing.expectApproxEqAbs(@as(f32, 2), moved[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0), moved[2], 1e-4);
    }
}

// ─── 2. The page ─────────────────────────────────────────────────────────────

/// The preview alone, the way the other `/settings` tests draw it.
const SheetFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !SheetFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Snap", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *SheetFixture) void {
        self.preview.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *SheetFixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *SheetFixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn tagged(self: *SheetFixture, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    fn click(self: *SheetFixture, tag: []const u8) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(4);
    }

    fn type_(self: *SheetFixture, tag: []const u8, value: []const u8) !void {
        try self.click(tag);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(value);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn file(self: *SheetFixture) ![]u8 {
        return self.session.project.readFile(allocator, "project.json", 1 << 20);
    }

    fn liveSnap(self: *SheetFixture) editor_settings.Snap {
        return editor_settings.snapOf(self.session.project.manifest().editor);
    }
};

test "Settings > General > Snapping drafts, explains, applies and resets the steps at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try SheetFixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);

        // General says what a Ctrl-drag snaps to now, and opens the page.
        try expect(fixture.tagged(snap_page.open_tag) != null);
        try fixture.click(snap_page.open_tag);
        try expect(fixture.tagged(snap_page.apply_tag) != null);
        try expect(fixture.tagged("snap.grid") != null);

        // An invalid step is explained in place and writes nothing.
        const before = try fixture.file();
        defer allocator.free(before);
        try fixture.type_("snap.grid", "0");
        try fixture.click(snap_page.apply_tag);
        try expect(fixture.tagged(snap_page.problem_tag) != null);
        const unchanged = try fixture.file();
        defer allocator.free(unchanged);
        try expectEqualStrings(before, unchanged);
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());

        // A valid draft is one Apply, one direct edit, and the gizmo's step.
        try fixture.type_("snap.grid", "0.25");
        try fixture.type_("snap.angle_degrees", "45");
        try fixture.click(snap_page.apply_tag);
        try expect(fixture.tagged(snap_page.problem_tag) == null);
        try expectEqual(editor_settings.Snap{ .grid = 0.25, .angle_degrees = 45 }, fixture.liveSnap());
        try expectEqual(@as(f32, 0.25), fixture.preview.gizmo.snap.grid);
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        const saved = try fixture.file();
        defer allocator.free(saved);
        // Only what differs from the defaults is in the file.
        try expect(std.mem.indexOf(u8, saved, "\"grid\": 0.25") != null);
        try expect(std.mem.indexOf(u8, saved, "\"scale_step\"") == null);

        // The layout, at this scale: nothing of this page's own is off the
        // grid, clipped or overlapping.
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "snap_settings_page.zig")) continue;
            std.debug.print("snap page lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "settings_snap@1.75", settings_sheet.sheet_tag, 8, &.{ "settings_sheet.zig", "snap_settings_page.zig" }, 0);
        }

        // Reset puts the defaults in the draft; Apply writes them as nulls.
        try fixture.click(snap_page.reset_tag);
        try fixture.click(snap_page.apply_tag);
        try expectEqual(editor_settings.Snap{}, fixture.liveSnap());
        const reset = try fixture.file();
        defer allocator.free(reset);
        try expect(std.mem.indexOf(u8, reset, "\"grid\"") == null);

        // Back returns to General, where the summary reads the live steps.
        try fixture.click(snap_page.back_tag);
        try expect(fixture.tagged(snap_page.open_tag) != null);
        try expect(fixture.tagged(snap_page.apply_tag) == null);
    }
}

test "the General tab's Snapping row passes the layout lint at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try SheetFixture.init(&harness);
        defer fixture.deinit();
        try fixture.session.ops().setSnapSettings("{\"grid\":0.25,\"angle_degrees\":45}");
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(12);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "settings_sheet.zig")) continue;
            std.debug.print("general tab lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
    }
}
