//! **What a headless `--camera editor` shot shows**.
//!
//! The editor's preview opens a 2D project — one whose active `Camera` is
//! orthographic — in that camera's own pose and projection
//! (`FlyCamera.adoptProjection`, `editor/preview_2d_tests.zig`). A host with no
//! editor has no fly camera to ask, and `gpu/headless.SessionRenderer` used to
//! answer `camera = editor` with the editor's 3-D default vantage every time: a
//! perspective view from (4.2, 3.0, 5.2) of a game that is played from straight
//! above, with the horizon and the clear colour across the top of the picture.
//! `zigame screenshot --camera editor`, the `screenshot` tool and `probe_pixels`
//! all took that path, so the agent's picture of "what the editor shows" was a
//! picture the editor never shows.
//!
//! The rule is `headless.editorCamera`: the view the editor OPENS on. Every
//! test here is a number, never a look.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const golden = @import("../harness/golden.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const preview_scene = @import("../editor/preview_scene.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;

/// A project from `template` in a temporary folder, its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, template, "Shot", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const shot_width: u32 = 320;
const shot_height: u32 = 180;
const columns: u32 = 4;
const rows: u32 = 3;

test "a headless editor-camera shot of a 2D project shows what the game camera shows" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, fixture.session.project.root);
    defer renderer.deinit();
    fixture.session.setRenderer(renderer.renderer());
    defer fixture.session.setRenderer(null);

    // The control: the game camera shows the lit ground from above, top to
    // bottom — there is no horizon in a top-down picture.
    const top_strip = try fixture.session.ops().probePixels(.{
        .height = shot_height / rows,
        .render_width = shot_width,
        .render_height = shot_height,
        .camera = .game,
    });
    try std.testing.expect(top_strip.luma_mean > 0.25);

    // Twelve cells, the same cell through both cameras, the way the agent
    // would ask (`probe_pixels`). Before the fix the top row was the clear
    // colour beyond a perspective horizon and the rest a foreshortened plane.
    const cell_width = shot_width / columns;
    const cell_height = shot_height / rows;
    for (0..rows) |row| {
        for (0..columns) |column| {
            var cell: api.ProbeRequest = .{
                .x = @intCast(column * cell_width),
                .y = @intCast(row * cell_height),
                .width = cell_width,
                .height = cell_height,
                .render_width = shot_width,
                .render_height = shot_height,
                .camera = .game,
            };
            const game = try fixture.session.ops().probePixels(cell);
            cell.camera = .editor;
            const editor = try fixture.session.ops().probePixels(cell);
            errdefer std.debug.print("cell ({d},{d}): game rgb {d:.3} {d:.3} {d:.3}, editor rgb {d:.3} {d:.3} {d:.3}\n", .{
                column,
                row,
                game.red_mean,
                game.green_mean,
                game.blue_mean,
                editor.red_mean,
                editor.green_mean,
                editor.blue_mean,
            });
            try std.testing.expectApproxEqAbs(game.red_mean, editor.red_mean, 0.02);
            try std.testing.expectApproxEqAbs(game.green_mean, editor.green_mean, 0.02);
            try std.testing.expectApproxEqAbs(game.blue_mean, editor.blue_mean, 0.02);
        }
    }
}

test "a headless editor-camera shot is the picture the editor's own preview opens on" {
    const device = try headless.sharedDevice();
    // Both cases: a 2D project (the preview adopts the game camera) and a 3-D
    // one (the preview keeps its default vantage). A headless shot that only
    // agreed with the game camera would pass the first and fail the second.
    for ([_][]const u8{ "top_down_2d", "sandbox3d" }) |template| {
        var fixture = try Fixture.init(template);
        defer fixture.deinit();

        var preview = preview_scene.PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
        defer preview.deinit();
        // What the pane runs every frame before it draws.
        preview.syncProjection();
        preview.active_camera = .editor;
        // The two hosts theme their HUD differently (the editor keeps its own
        // design-system theme), and the HUD is not what this test is about.
        preview.show_hud = false;
        const from_preview = try preview.sessionRenderer().renderSession(allocator, fixture.session, .editor, shot_width, shot_height);
        defer allocator.free(from_preview);

        var renderer = try headless.SessionRenderer.initOn(allocator, device, fixture.session.project.root);
        defer renderer.deinit();
        const overlay = renderer.overlay;
        renderer.overlay = null;
        defer renderer.overlay = overlay;
        const from_headless = try renderer.renderer().renderSession(allocator, fixture.session, .editor, shot_width, shot_height);
        defer allocator.free(from_headless);

        const difference = try golden.compare(from_preview, from_headless, shot_width, shot_height, golden.default_tolerance);
        errdefer std.debug.print("{s}: mean delta {d:.4}, {d:.1}% of pixels differ, worst {d:.3} at ({d},{d})\n", .{
            template,
            difference.mean_delta,
            difference.differing_ratio * 100,
            difference.max_delta,
            difference.worst_x,
            difference.worst_y,
        });
        // The same view to within float noise along an edge: the fly camera
        // rebuilds its basis from a yaw and a pitch, the headless one takes the
        // scene camera's vectors directly.
        try std.testing.expect(difference.mean_delta < 0.004);
        try std.testing.expect(difference.differing_ratio < 0.02);
    }
}

/// A side-scroller's camera, built by hand: orthographic, looking down -Z with
/// +Y up — the other way round from the top-down template's.
fn sideScrollerWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, Transform, Transform.ident.translate(math.vec3(1, 2, 12)));
    try world.setComponent(camera, components.CameraComponent, .{ .mode = .orthographic, .ortho_size = 4, .near = 0.5, .far = 40 });
    return world;
}

test "the editor camera without an editor: the default vantage in 3-D, the game's pose in 2D" {
    // No camera at all, and a perspective one: the editor's default vantage,
    // exactly — that part of `--camera editor` never changed.
    var empty = World.init(allocator);
    defer empty.deinit();
    const fallback = world_renderer.EntityCamera.fallback();
    try std.testing.expectEqual(fallback, headless.editorCamera(&empty));

    // A 2D world: the game camera's position, direction, up and size, in
    // orthographic — and the editor's own clip range, which is what the fly
    // camera keeps when it adopts the pose.
    var world = try sideScrollerWorld();
    defer world.deinit();
    const game = world_renderer.gameCamera(&world);
    const editor = headless.editorCamera(&world);
    try std.testing.expectEqual(components.ProjectionMode.orthographic, editor.mode);
    try std.testing.expectEqual(game.pos, editor.pos);
    try std.testing.expectEqual(game.forward, editor.forward);
    try std.testing.expectEqual(game.up, editor.up);
    try std.testing.expectEqual(game.ortho_size, editor.ortho_size);
    try std.testing.expectEqual(fallback.near, editor.near);
    try std.testing.expectEqual(fallback.far, editor.far);

    // …and it is the fly camera's matrix, point for point: four points of the
    // play plane land in the same place through both. This is the tie to
    // `FlyCamera.adoptProjection`; if the editor's opening rule changes, so
    // must this one.
    var fly = preview_scene.FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    fly.adoptProjection(game);
    var headless_camera = editor;
    const aspect: f32 = 16.0 / 9.0;
    const fly_vp = math.mul(fly.viewMatrix(), fly.projectionMatrix(aspect));
    const headless_vp = math.mul(headless_camera.viewMatrix(), headless_camera.projectionMatrix(aspect));
    for ([_]math.Vec{ math.vec3(3, 0, 0), math.vec3(-3, 1, 0), math.vec3(0, 3, 0), math.vec3(2, -2, 0) }) |point| {
        const mine = math.mul(math.vec4(point[0], point[1], point[2], 1), headless_vp);
        const theirs = math.mul(math.vec4(point[0], point[1], point[2], 1), fly_vp);
        try std.testing.expectApproxEqAbs(theirs[0], mine[0], 1e-4);
        try std.testing.expectApproxEqAbs(theirs[1], mine[1], 1e-4);
        try std.testing.expectApproxEqAbs(theirs[2], mine[2], 1e-4);
    }
    // The fly camera's 3-D default is the same vantage as the fallback's.
    const level = preview_scene.FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    var default_camera = headless.editorCamera(&empty);
    const level_vp = math.mul(level.viewMatrix(), level.projectionMatrix(aspect));
    const default_vp = math.mul(default_camera.viewMatrix(), default_camera.projectionMatrix(aspect));
    inline for (0..4) |row| {
        inline for (0..4) |column| {
            try std.testing.expectApproxEqAbs(level_vp[row][column], default_vp[row][column], 1e-4);
        }
    }
}
