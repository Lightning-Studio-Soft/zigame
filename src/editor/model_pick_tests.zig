//! **A glTF model is hit where it is drawn** — by a click, a box select, a
//! dropped file, `End` and the framing keys — not by a 0.75 m sphere around its
//! entity's origin.
//!
//! Every hit test in the preview reads one entity's space through
//! `inspect_drawer` (`pick`, `entitySphere`, `entityBounds`, `rayHit`). A cube
//! has used its transformed box since 2026-09-07; a model file could not be
//! measured there, so it kept `unknown_mesh_radius`: a 0.75 m ball wherever
//! the entity's origin was, whatever the model's size, its import sidecar's
//! `scale`, or where the file put its origin. A 2.4 m post whose origin is at
//! its foot could only be clicked near the floor, and clicking the air beside
//! its foot selected it.
//!
//! The model here is exactly that post: a 0.2 m × 2 m × 0.2 m box whose node
//! stands it on its origin, brought to 2.4 m by `"scale": 1.2` in its sidecar
//! — so the entity's `Transform` alone says nothing about how tall it is.
//! Every interaction is a real synthetic mouse through the pane harness, at
//! 1.0 and at 1.75.
const std = @import("std");

const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const preview_scene = @import("preview_scene.zig");
const gizmo_mod = @import("gizmo.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const math = @import("../math/vec.zig");
const model_bounds = @import("../assets/model_bounds.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const Transform = components.Transform;
const allocator = std.testing.allocator;

/// The post's height once its sidecar has scaled it, and its half width.
const post_height: f32 = 2.4;
const post_half: f32 = 0.12;

/// A window point, in physical pixels.
const Point = struct { x: f32, y: f32 };

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    downloads: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,
    post: Entity,

    fn open(display_scale: f32) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const downloads = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads" });
        errdefer allocator.free(downloads);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), downloads);
        // The empty template: a camera and a sun, nothing else to hit.
        var project = try Project.createWithOptions(allocator, root, "empty", "ModelPick", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        // 0.2 × 2 × 0.2 in the file, standing on its origin; 1.2 × that on load.
        const post_bytes = try fixtures.boxGlbAt(allocator, .{ 0.1, 1.0, 0.1 }, .{ 0, 1.0, 0 });
        defer allocator.free(post_bytes);
        try session.project.writeFile("assets/models/post.glb", post_bytes);
        try session.project.writeFile("assets/models/post.glb.import.json", "{\"scale\": 1.2}\n");
        const post = try session.ops().spawn(.{ .name = "Post", .components_json =
            \\{"Transform":{},"MeshRenderer":{"mesh":"assets/models/post.glb"}}
        });

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * display_scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * display_scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = display_scale;
        harness.fixed_clock = true;
        const scene = try ui_dump.Scene.create(allocator, &harness, session);
        errdefer scene.destroy();
        var fixture: Fixture = .{
            .tmp = tmp,
            .root = root,
            .downloads = downloads,
            .session = session,
            .harness = harness,
            .scene = scene,
            .post = post,
        };
        fixture.look(math.vec3(0, 1.2, 6), math.vec3(0, 1.2, 0));
        try fixture.settle(ui_dump.Run.settle_frames);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.downloads);
        self.tmp.cleanup();
    }

    fn preview(self: *Fixture) *preview_pane_mod.PreviewPane {
        return &self.scene.preview;
    }

    fn look(self: *Fixture, eye: math.Vec, target: math.Vec) void {
        self.preview().scene.editor_camera = preview_scene.FlyCamera.lookingAt(eye, target);
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    /// Where a world point lands in the window, through the picture's camera.
    fn screen(self: *Fixture, world_point: math.Vec) !Point {
        const rect = self.preview().content_rect orelse return error.NoPicture;
        const matrices = self.preview().scene.cameraMatrices(rect.w / rect.h);
        const view: gizmo_mod.View = .{ .view = matrices.view, .proj = matrices.proj, .width = rect.w, .height = rect.h, .scale = 1 };
        const projected = view.project(world_point) orelse return error.OffScreen;
        return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
    }

    fn click(self: *Fixture, world_point: math.Vec) !void {
        const point = try self.screen(world_point);
        try self.harness.clickAt(self.scene, point.x, point.y);
    }

    fn selected(self: *Fixture) ?Entity {
        return self.preview().drawer.state.selection.primary();
    }

    fn clearSelection(self: *Fixture) !void {
        self.preview().drawer.state.selection.clear();
        try self.settle(2);
    }

    fn entityNamed(self: *Fixture, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return null;
    }
};

const scales = [_]f32{ 1.0, 1.75 };

test "the models' boxes are measured once a frame, on the settle pass" {
    // The editor draws every frame twice (`src/game.zig`), and the box sync
    // walks every MeshRenderer and hashes its mesh name: 0.42 ms a pass in a
    // Debug build over run 2's 310 entities, paid again by the visible pass,
    // which handles no input and builds no overlay — nothing in it reads a box
    // the settle pass did not already measure.
    var fixture = try Fixture.open(1.0);
    defer fixture.deinit();
    const second = try fixture.session.ops().spawn(.{ .name = "Second post", .components_json =
        \\{"Transform":{"position":[2,0,0]},"MeshRenderer":{"mesh":"assets/models/post.glb"}}
    });
    try std.testing.expect(fixture.session.world.getComponent(second, model_bounds.MeshBounds) == null);

    // The visible pass: no box work.
    fixture.scene.ctx.settle_pass = false;
    try fixture.settle(1);
    const after_visible = fixture.session.world.getComponent(second, model_bounds.MeshBounds) != null;
    if (after_visible) std.debug.print("the visible pass measured the new model's box\n", .{});
    try std.testing.expect(!after_visible);

    // The settle pass measures it.
    fixture.scene.ctx.settle_pass = true;
    try fixture.settle(1);
    try std.testing.expect(fixture.session.world.getComponent(second, model_bounds.MeshBounds) != null);
}

test "a click near the top of a model selects it, and a click in the air beside its foot does not" {
    for (scales) |display_scale| {
        var fixture = try Fixture.open(display_scale);
        defer fixture.deinit();

        // On the post's face, 2.2 m up: inside the model, far outside a 0.75 m
        // ball around its origin at the floor.
        try fixture.click(math.vec3(0, 2.2, post_half));
        if (fixture.selected() != fixture.post) {
            std.debug.print("@{d}: a click on the post's top selected {?d}\n", .{ display_scale, fixture.selected() });
            return error.ModelNotPicked;
        }

        // Beside its foot, 0.5 m to the side and 0.3 m up: inside the old ball,
        // nowhere near the post. It is empty space, and a click there clears.
        try fixture.clearSelection();
        try fixture.click(math.vec3(0.5, 0.3, 0));
        if (fixture.selected()) |wrong| {
            std.debug.print("@{d}: a click in the air beside the post selected {d}\n", .{ display_scale, wrong });
            return error.AirPicked;
        }
    }
}

test "a box around the top half of a model selects it, though its origin is outside the box" {
    for (scales) |display_scale| {
        var fixture = try Fixture.open(display_scale);
        defer fixture.deinit();
        const from = try fixture.screen(math.vec3(-0.6, 2.6, 0));
        const to = try fixture.screen(math.vec3(0.6, 0.9, 0));
        const harness = &fixture.harness;
        try harness.open();
        try harness.holdMod(@import("shortcuts.zig").primary_mod);
        try harness.moveTo(from.x, from.y);
        try harness.press();
        fixture.scene.draw();
        try harness.close();
        for (1..5) |step| {
            const fraction = @as(f32, @floatFromInt(step)) / 4;
            try harness.open();
            try harness.moveTo(from.x + (to.x - from.x) * fraction, from.y + (to.y - from.y) * fraction);
            fixture.scene.draw();
            try harness.close();
        }
        try harness.open();
        try harness.release();
        fixture.scene.draw();
        try harness.releaseMod(@import("shortcuts.zig").primary_mod);
        try harness.close();
        try fixture.settle(2);
        if (fixture.selected() != fixture.post) {
            std.debug.print("@{d}: the box selected {?d}\n", .{ display_scale, fixture.selected() });
            return error.BoxMissedModel;
        }
    }
}

test "a model dropped onto a scaled model stands on its top face" {
    for (scales) |display_scale| {
        var fixture = try Fixture.open(display_scale);
        defer fixture.deinit();
        // From above, so the pointer is over the post's top face.
        fixture.look(math.vec3(0, 6, 3), math.vec3(0, post_height, 0));
        try fixture.settle(2);
        const crate_bytes = try fixtures.cubeGlb(allocator);
        defer allocator.free(crate_bytes);
        const source = try std.fs.path.join(allocator, &.{ fixture.downloads, "crate.glb" });
        defer allocator.free(source);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = source, .data = crate_bytes });

        const top = try fixture.screen(math.vec3(0, post_height, 0));
        fixture.preview().dropFiles(&.{source}, .{ .x = top.x, .y = top.y });
        try fixture.settle(2);
        const crate = fixture.entityNamed("Crate") orelse return error.NothingDropped;
        const position = fixture.session.world.getComponent(crate, Transform).?.position;
        // A 1 m crate standing on a 2.4 m post: its origin half a metre above.
        if (@abs(position[1] - (post_height + 0.5)) > 0.02) {
            std.debug.print("@{d}: the crate landed at y = {d}, not on the post's top at {d}\n", .{ display_scale, position[1], post_height + 0.5 });
            return error.NotOnTop;
        }
    }
}

test "End drops a crate onto the model's top, and the framing sphere holds the model's real height" {
    var fixture = try Fixture.open(1.75);
    defer fixture.deinit();
    const crate = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json =
        \\{"Transform":{"position":[0,6,0]},"MeshRenderer":{"mesh":"cube"}}
    });
    try fixture.settle(2);
    switch (inspect_drawer.dropToSurface(&fixture.session.world, crate, &.{})) {
        .fall => |distance| {
            // Its bottom is at 5.5; the post's top is at 2.4.
            if (@abs(distance - (5.5 - post_height)) > 0.01) {
                std.debug.print("End would drop the crate {d} m, onto y = {d}\n", .{ distance, 5.5 - distance });
                return error.NotOnTop;
            }
        },
        else => return error.NoSurface,
    }

    // The sphere `F`, `Home`, the selection outline and box select all read
    // is around the measured box: centred half way up, big enough to hold the
    // whole 2.4 m — not a 0.75 m ball at the floor.
    const sphere = inspect_drawer.entitySphere(&fixture.session.world, fixture.post) orelse return error.NoSphere;
    try std.testing.expectApproxEqAbs(@as(f32, post_height / 2), sphere.center[1], 1e-4);
    try std.testing.expect(sphere.radius >= post_height / 2);
    try std.testing.expect(sphere.radius < post_height / 2 + 0.2);
}
