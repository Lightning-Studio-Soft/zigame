//! **Smooth motion through a real Session** (docs/RENDERING.md -> "Smooth
//! motion"): what a window host's frame DRAWS — the renderer's matrix pass
//! and the camera's door, handed `Session.presentation()` exactly as the
//! editor's preview hands them — while `advance` is fed the real intervals of
//! a 144 Hz panel, a 59.94 Hz one and a 60 Hz panel behind a
//! 144 Hz compositor. A runner walks at a constant 3 m/s with a
//! `FollowCamera` on it, so an even game draws it advancing the same amount
//! every frame; drawn as the last step left it, it stood still on some frames
//! and jumped two steps on others. And none of it reaches the simulation: the
//! digests are the same with it on and off.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const FrameClock = @import("../runtime/frame_clock.zig").FrameClock;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The runner's speed, metres a second.
const speed: f64 = 3;
const runner_id: api.Entity = 1;
const camera_id: api.Entity = 0;

const scene =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Camera", "parent": null, "components": {
    \\        "Transform": { "position": [0, 3, 6] },
    \\        "Camera": { "mode": "perspective", "fov": 50, "active": true },
    \\        "FollowCamera": { "target": 1, "preset": "third_person", "offset": [0, 3, 6], "damping": 8, "look_ahead": 0, "fade_occluders": false } } },
    \\    { "id": 1, "name": "Runner", "parent": null, "components": {
    \\        "Transform": { "position": [0, 0, 0] },
    \\        "Mover": { "mode": "waypoints", "speed": 3, "wait": 0, "loop": "once", "points": [ { "position": [0, 0, 0] }, { "position": [500, 0, 0] } ] } } }
    \\  ]
    \\}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pass: world_matrices.WorldMatrices,

    fn init(template: []const u8, smooth: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "Smooth", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        session.present_smoothly = smooth;
        return .{ .tmp = tmp, .root = root, .session = session, .pass = world_matrices.WorldMatrices.init(allocator) };
    }

    /// The runner scene, playing.
    fn runner(smooth: bool) !Fixture {
        var fixture = try init("empty", smooth);
        errdefer fixture.deinit();
        try fixture.session.project.writeFile("scenes/run.json", scene);
        try fixture.session.ops().loadScene("scenes/run.json");
        try fixture.session.ops().setPlayState(.playing);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.pass.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Where this frame draws the runner and the camera, along x: through the
    /// renderer's pass and the camera's door, with the session's presentation
    /// — what `PreviewScene.render` hands both.
    fn drawn(self: *Fixture) !struct { runner: f64, camera: f64 } {
        const view = self.session.presentation();
        _ = try self.pass.updateWith(&self.session.world, view);
        const runner_at: [4]f32 = self.pass.positionOf(runner_id);
        const camera_at: [4]f32 = smooth_motion.transformOf(&self.session.world, view, camera_id).position;
        return .{ .runner = runner_at[0], .camera = camera_at[0] };
    }
};

/// The largest relative difference between a frame's drawn advance and the
/// one an even game would draw for that frame (`expected` metres), over the
/// frames from `from` on; and whether every advance was forward.
const Evenness = struct { worst: f64 = 0, forward: bool = true };

fn evenness(advances: []const f64, expected: []const f64, from: usize) Evenness {
    var result = Evenness{};
    for (advances[from..], expected[from..]) |advance, want| {
        if (advance < 0) result.forward = false;
        result.worst = @max(result.worst, @abs(advance - want) / want);
    }
    return result;
}

/// Drive `fixture` with `intervals` of real time (through the host's clock
/// when `clocked`), noting how far each frame drew the runner and the camera
/// move, and how far an even frame would have moved it.
fn drive(fixture: *Fixture, intervals: []const f64, clocked: bool, runner_moves: []f64, camera_moves: []f64, expected: []f64) !void {
    var clock = FrameClock{};
    var last = try fixture.drawn();
    for (intervals, 0..) |interval, frame| {
        const seconds = if (clocked) clock.next(interval) else interval;
        _ = fixture.session.advance(seconds);
        const now = try fixture.drawn();
        runner_moves[frame] = now.runner - last.runner;
        camera_moves[frame] = now.camera - last.camera;
        expected[frame] = speed * seconds;
        last = now;
    }
}

fn constant(buffer: []f64, interval: f64) []f64 {
    @memset(buffer, interval);
    return buffer;
}

test "a 144 Hz panel draws a constant-speed runner and its camera advancing evenly, frame after frame" {
    var fixture = try Fixture.runner(true);
    defer fixture.deinit();
    var intervals: [720]f64 = undefined;
    var runner_moves: [720]f64 = undefined;
    var camera_moves: [720]f64 = undefined;
    var expected: [720]f64 = undefined;
    try drive(&fixture, constant(&intervals, 1.0 / 144.0), false, &runner_moves, &camera_moves, &expected);
    // A step every 2.4 frames: drawn as the last step left it, the runner
    // stood still on three frames in five and jumped 5 cm on the others.
    // (From the eighth frame: Play draws the scene as it is until two whole
    // steps have been recorded, a one-off step of latency.)
    const runner = evenness(&runner_moves, &expected, 8);
    try expect(runner.forward);
    try expect(runner.worst < 0.05);
    // The camera too: it moves inside the step, so it judders with it
    // unless it is drawn between steps as well (once it has caught up).
    const camera = evenness(&camera_moves, &expected, 360);
    try expect(camera.forward);
    try expect(camera.worst < 0.05);
}

test "a 59.94 Hz panel never shows the same step twice or two steps at once" {
    var fixture = try Fixture.runner(true);
    defer fixture.deinit();
    // 25 seconds: the accumulator's phase crosses a step boundary once
    // every 16.7 s on this panel — the moment a raw host skips a step.
    var intervals: [1500]f64 = undefined;
    var runner_moves: [1500]f64 = undefined;
    var camera_moves: [1500]f64 = undefined;
    var expected: [1500]f64 = undefined;
    try drive(&fixture, constant(&intervals, 1001.0 / 60000.0), false, &runner_moves, &camera_moves, &expected);
    const runner = evenness(&runner_moves, &expected, 4);
    try expect(runner.forward);
    try expect(runner.worst < 0.05);
}

/// A person's machine, measured (docs/RENDERING.md -> "Smooth motion"): a
/// 59.94 Hz panel whose frames Windows composes at 144 Hz. Frame `n` is shown
/// on refresh `n`, and the loop wakes on the first compositor tick after it —
/// 13.9 or 20.8 ms after the last, while every frame is one 16.68 ms refresh.
fn ownersDisplay(buffer: []f64) []f64 {
    const refresh = 1001.0 / 60000.0;
    const tick = 1.0 / 144.0009;
    var last: f64 = 0;
    for (buffer, 1..) |*interval, frame| {
        const wake = @ceil(@as(f64, @floatFromInt(frame)) * refresh / tick) * tick;
        interval.* = wake - last;
        last = wake;
    }
    return buffer;
}

test "a 59.94 Hz panel behind a 144 Hz compositor: through the host's clock every frame advances one refresh" {
    var fixture = try Fixture.runner(true);
    defer fixture.deinit();
    // 25 seconds, so the accumulator's phase crosses a step boundary.
    var intervals: [1500]f64 = undefined;
    var runner_moves: [1500]f64 = undefined;
    var camera_moves: [1500]f64 = undefined;
    var expected: [1500]f64 = undefined;
    try drive(&fixture, ownersDisplay(&intervals), true, &runner_moves, &camera_moves, &expected);
    // Even against the refresh, not the loop's jitter: 5 cm a frame.
    var refresh: [1500]f64 = undefined;
    @memset(&refresh, speed * 1001.0 / 60000.0);
    const runner = evenness(&runner_moves, &refresh, 60);
    try expect(runner.forward);
    try expect(runner.worst < 0.05);
    const camera = evenness(&camera_moves, &refresh, 400);
    try expect(camera.worst < 0.05);
}

test "an op's write between frames is drawn at once, and Stop draws the restored scene, never a blend" {
    var fixture = try Fixture.runner(true);
    defer fixture.deinit();
    for (0..30) |_| _ = fixture.session.advance(1.0 / 144.0);
    try expect(fixture.session.presentation() != null);
    // The agent (or the gizmo) moves the runner 40 m mid-play.
    try fixture.session.ops().setComponent(.{ .entity = runner_id, .component = "Transform", .fields_json = "{\"position\":[40,0,0]}" });
    try std.testing.expectEqual(@as(f64, 40), (try fixture.drawn()).runner);
    // Stop: the scene as it was at Play, exactly.
    try fixture.session.ops().setPlayState(.stopped);
    try std.testing.expect(fixture.session.presentation() == null);
    try std.testing.expectEqual(@as(f64, 0), (try fixture.drawn()).runner);
    // Play again: nothing to blend until a whole step has run.
    try fixture.session.ops().setPlayState(.playing);
    try std.testing.expect(fixture.session.presentation() == null);
}

test "drawing between steps changes no digest: the same play, smooth or not, frame by frame" {
    var digests: [2][240]u64 = undefined;
    for ([_]bool{ false, true }, 0..) |smooth, run| {
        var fixture = try Fixture.init("platformer", smooth);
        defer fixture.deinit();
        try fixture.session.loadDefaultScene();
        try fixture.session.ops().setPlayState(.playing);
        try fixture.session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        var clock = FrameClock{};
        for (&digests[run], 0..) |*digest, frame| {
            if (frame % 40 == 10) try fixture.session.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .press, .frames = 6 });
            // The same compositor pattern again: uneven frames, filtered.
            _ = fixture.session.advance(clock.next(@as(f64, @floatFromInt(([_]u8{ 2, 3, 2, 3, 2 })[frame % 5])) / 144.0));
            // Draw it the way the window does, every frame.
            _ = try fixture.drawn();
            digest.* = fixture.session.stateDigest();
        }
    }
    try std.testing.expectEqualSlices(u64, &digests[0], &digests[1]);
}

test "resuming from a pause draws on from the paused picture, never behind it" {
    var fixture = try Fixture.runner(true);
    defer fixture.deinit();
    for (0..40) |_| _ = fixture.session.advance(1.0 / 144.0);
    try fixture.session.ops().setPlayState(.paused);
    // Paused: the world as it stands, and still while the display runs on.
    const paused = (try fixture.drawn()).runner;
    for (0..37) |_| _ = fixture.session.advance(1.0 / 144.0);
    try std.testing.expectEqual(paused, (try fixture.drawn()).runner);
    // Play again: the very next frames move on from there. Drawn between
    // the last steps before the pause, the runner hopped back for a frame.
    try fixture.session.ops().setPlayState(.playing);
    var last = paused;
    for (0..30) |_| {
        _ = fixture.session.advance(1.0 / 144.0);
        const now = (try fixture.drawn()).runner;
        try expect(now >= last);
        last = now;
    }
    try expect(last > paused);
}
