//! **The 2D preview: what the editor shows of a top-down or side-scrolling
//! project, and that it shows anything at all.**
//!
//! The report (2026-09-06): a fresh `top_down_2d` project opened in the
//! editor draws a BLACK picture, while `zigame screenshot --camera game` of the
//! same project renders the scene correctly. The cause was numeric and total —
//! the editor camera's view matrix was NaN — so every test here is a number
//! rather than a look:
//!
//!  - `FlyCamera.viewMatrix` used `lookAtRh(pos, pos + forward, vec3_up)`. On a
//!    top-down project `forward` is (3.8e-15, -1, -4.4e-8) and `pos + forward`
//!    ROUNDS BACK in f32 (4.2 + 3.8e-15 is 4.2), so `eye - focus` came out
//!    exactly (0, 1, 0) — parallel to the world up. `cross3(up, az)` is then the
//!    zero vector, `normalize3` of it is NaN, and the NaN spreads through every
//!    row of the matrix. Nothing rasterises and nothing says why.
//!  - `syncProjection` aimed the fly camera with `lookingAt(pos, pos + forward)`,
//!    whose `atan2(-0.0, -0.0)` is -pi: a top-down project would have come up
//!    rotated 180 degrees from what the game camera sees, and from wherever the
//!    fly camera happened to be left rather than from the game's own vantage.
//!
const std = @import("std");
const math = @import("../math/vec.zig");
const preview_scene = @import("preview_scene.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const components = @import("../components/mod.zig");
const ui_dump = @import("ui_dump.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const FlyCamera = preview_scene.FlyCamera;
const Session = ops_mod.Session;
const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// The scene camera a `top_down_2d` project carries: 14 m up, looking straight
/// down, `-z` up the screen (`src/templates/top_down_2d/scenes/main.json`, and
/// the pose `world_renderer.EntityCamera.fromTransform` builds from it).
fn topDownGameCamera() world_renderer.EntityCamera {
    return .{
        .pos = math.vec3(0, 14, 0),
        .forward = math.vec3(0, -1, 0),
        .up = math.vec3(0, 0, -1),
        .fov_y = math.toRadians(50.0),
        .near = 0.1,
        .far = 1000,
        .mode = .orthographic,
        .ortho_size = 7,
    };
}

/// ⚠ `inline for`: a `@Vector` may only be indexed by a comptime-known value,
/// and a plain `for (0..4)` gives a runtime one.
fn isFinite(matrix: math.Mat) bool {
    inline for (0..4) |row| {
        inline for (0..4) |column| {
            if (!std.math.isFinite(matrix[row][column])) return false;
        }
    }
    return true;
}

test "a straight-down 2D editor camera still has a view matrix" {
    var camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    camera.adoptProjection(topDownGameCamera());
    // The control first: the numbers this test is about are real.
    try std.testing.expectEqual(components.ProjectionMode.orthographic, camera.mode);
    try std.testing.expectApproxEqAbs(@as(f32, -1), camera.forward()[1], 1e-5);
    // …and the matrix built from them is a matrix.
    try std.testing.expect(isFinite(camera.viewMatrix()));
    try std.testing.expect(isFinite(camera.projectionMatrix(1.7778)));
    // **The proof it can say no**, spelled out at the vantage the editor
    // actually opened at: `lookAtRh(pos, pos + forward, vec3_up)` from
    // (4.2, 3.0, 5.2) looking straight down is NaN in all sixteen entries,
    // because `4.2 + 3.8e-15` is `4.2` and `5.2 - 4.4e-8` is `5.2`, so the
    // subtraction inside `lookAtRh` gives back exactly the up vector.
    var was = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    was.pitch = -std.math.pi / 2.0;
    was.yaw = -std.math.pi;
    try std.testing.expect(!isFinite(math.lookAtRh(was.pos, was.pos + was.forward(), math.vec3_up)));
    // …and the same pose through the fix is finite.
    try std.testing.expect(isFinite(was.viewMatrix()));
}

test "a horizon camera's view matrix is exactly what it always was" {
    // The fix must not move the 3-D case by a float: `lookToRh(pos, forward(),
    // up())` and `lookAtRh(pos, pos + forward(), vec3_up)` are the same basis
    // whenever the pitch is off the poles, and every existing fixture depends
    // on that.
    var camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    const wanted = math.lookAtRh(camera.pos, camera.pos + camera.forward(), math.vec3_up);
    const got = camera.viewMatrix();
    inline for (0..4) |row| {
        inline for (0..4) |column| {
            try std.testing.expectApproxEqAbs(wanted[row][column], got[row][column], 1e-5);
        }
    }
    // And the derived up IS the world up while the camera is level.
    camera.pitch = 0;
    const level = camera.up();
    try std.testing.expectApproxEqAbs(@as(f32, 0), level[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), level[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), level[2], 1e-5);
}

test "the 2D editor camera comes up where the game camera is, facing the same way" {
    var camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    const game = topDownGameCamera();
    camera.adoptProjection(game);
    // The POSE, not just the projection: the editor should open on what the
    // game sees, not on wherever the fly camera was left.
    try std.testing.expectApproxEqAbs(game.pos[0], camera.pos[0], 1e-4);
    try std.testing.expectApproxEqAbs(game.pos[1], camera.pos[1], 1e-4);
    try std.testing.expectApproxEqAbs(game.pos[2], camera.pos[2], 1e-4);
    try std.testing.expectApproxEqAbs(game.ortho_size, camera.ortho_size, 1e-4);
    // Looking the same way…
    const facing = camera.forward();
    try std.testing.expect(math.dot3(facing, game.forward)[0] > 0.9999);
    // …and with the same side up, which is what decides whether the picture is
    // the game's or the game's turned upside down.
    const up = camera.up();
    try std.testing.expect(math.dot3(up, game.up)[0] > 0.9999);
}

test "a 2D project's world axes land where the game camera puts them" {
    var camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    const game = topDownGameCamera();
    camera.adoptProjection(game);
    var game_camera = game;
    const editor_vp = math.mul(camera.viewMatrix(), camera.projectionMatrix(1.7778));
    const game_vp = math.mul(game_camera.viewMatrix(), game_camera.projectionMatrix(1.7778));
    // Four points of the plane the game is played on, through both cameras.
    for ([_]math.Vec{
        math.vec3(3, 0, 0),
        math.vec3(-3, 0, 0),
        math.vec3(0, 0, 3),
        math.vec3(0, 0, -3),
    }) |point| {
        const mine = math.mul(math.vec4(point[0], point[1], point[2], 1), editor_vp);
        const theirs = math.mul(math.vec4(point[0], point[1], point[2], 1), game_vp);
        try std.testing.expectApproxEqAbs(theirs[0], mine[0], 1e-3);
        try std.testing.expectApproxEqAbs(theirs[1], mine[1], 1e-3);
    }
}

test "the wheel still zooms and a drag still pans the 2D view from the game's pose" {
    var camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    camera.adoptProjection(topDownGameCamera());

    // Zoom: the wheel shrinks the orthographic half-height and keeps the point
    // under the cursor where it is (`zoomAt`), from a camera looking straight
    // down — the case that used to be NaN.
    const focus = math.vec3(2, 0, -1);
    const before = camera.ortho_size;
    camera.zoomAt(focus, 1);
    try std.testing.expect(camera.ortho_size < before);
    try std.testing.expect(std.math.isFinite(camera.pos[0]));
    const ratio = camera.ortho_size / before;
    try std.testing.expectApproxEqAbs(2 * ratio, focus[0] - camera.pos[0], 1e-3);

    // Pan: dragging right slides the camera left (so the picture follows the
    // pointer), and dragging DOWN slides it toward the top of the screen —
    // which, looking straight down with -z up, is -z. The height never moves:
    // panning a 2D view must not fly out of the plane.
    var panned = camera;
    panned.panScreen(100, 0, 0.01);
    try std.testing.expectApproxEqAbs(camera.pos[0] - 1, panned.pos[0], 1e-3);
    try std.testing.expectApproxEqAbs(camera.pos[1], panned.pos[1], 1e-3);
    panned = camera;
    panned.panScreen(0, 100, 0.01);
    try std.testing.expectApproxEqAbs(camera.pos[2] - 1, panned.pos[2], 1e-3);
    try std.testing.expectApproxEqAbs(camera.pos[1], panned.pos[1], 1e-3);
}

// ─── Through the pane, on a real device ─────────────────────────────────────

/// A `top_down_2d` project in a temporary folder with its default scene
/// loaded — the project made when the picture came up black.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "TopDown", .{ .git = false });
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

test "the 2D preview renders what the game camera renders" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    var run = try ui_dump.Run.open(allocator, fixture.session, .preview, 1.75, .rest);
    defer run.deinit();
    run.scene.live_preview = true;
    try run.settle(ui_dump.Run.settle_frames);
    // The session's screenshot backend is the preview's own scene, so
    // `camera = .editor` below is the very fly camera the pane draws with
    // (`project_runtime.zig` wires the same pair in the editor).
    fixture.session.setRenderer(run.scene.preview.scene.sessionRenderer());
    defer fixture.session.setRenderer(null);

    const game = try fixture.session.ops().probePixels(.{
        .render_width = 320,
        .render_height = 180,
        .camera = .game,
    });
    // The control: the game camera really does show a lit grey plane, so a dark
    // answer below is the editor's fault and not the scene's.
    try std.testing.expect(game.luma_mean > 0.25);

    const editor = try fixture.session.ops().probePixels(.{
        .render_width = 320,
        .render_height = 180,
        .camera = .editor,
    });
    // Before the fix this was the clear colour, because the view matrix was NaN.
    try std.testing.expect(std.math.isFinite(editor.luma_mean));
    try std.testing.expect(editor.luma_mean > 0.25);
    try std.testing.expectApproxEqAbs(game.luma_mean, editor.luma_mean, 0.12);
    // …and it is the ground's neutral grey, not a wash of one channel.
    try std.testing.expectApproxEqAbs(editor.red_mean, editor.blue_mean, 0.08);
}

test "Play moves the player in the 2D preview" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    var run = try ui_dump.Run.open(allocator, fixture.session, .preview, 1.75, .rest);
    defer run.deinit();
    run.scene.live_preview = true;
    try run.settle(4);
    fixture.session.setRenderer(run.scene.preview.scene.sessionRenderer());
    defer fixture.session.setRenderer(null);

    // The player is the blue cube at the centre of the plane; measure the patch
    // it starts in through the EDITOR camera, which is what a person is
    // looking at when they press Play.
    const patch: api.ProbeRequest = .{
        .x = 144,
        .y = 76,
        .width = 32,
        .height = 28,
        .render_width = 320,
        .render_height = 180,
        .camera = .editor,
    };
    const before = try fixture.session.ops().probePixels(patch);
    // It really is blue to start with, or this test would pass on a blank frame.
    try std.testing.expect(before.blue_mean > before.red_mean + 0.05);

    try fixture.session.ops().setPlayState(.playing);
    // Walk right for half a second of simulated time. `inject_input` takes
    // effect on the next stepped frame, so the pair is inject-then-step.
    try fixture.session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 30 });
    for (0..30) |_| fixture.session.tick(Session.fixed_dt);

    const after = try fixture.session.ops().probePixels(patch);
    // The cube left the patch: what is there now is the plain grey ground.
    try std.testing.expect(after.blue_mean <= after.red_mean + 0.02);
    try std.testing.expect(@abs(after.blue_mean - before.blue_mean) > 0.02);
    try fixture.session.ops().setPlayState(.stopped);
}
