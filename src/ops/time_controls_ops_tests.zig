//! **Time controls over a real `Session`** (docs/TESTING.md → "Time controls"):
//! slow motion and fast-forward run fewer or more
//! fixed steps per real second and land on the real-time digest; pause on
//! error stops on the failing frame with the entity selected; play from here
//! is a play-only camera override Stop undoes; restart from the last
//! checkpoint plays the committed scene and writes nothing.
//!
//! The clock is INJECTED: every "real second" below is sixty
//! `Session.advance(1/60)` calls, the call the editor's frame loop makes once
//! per rendered frame. Nothing waits on a wall clock.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const harness = @import("../harness/harness.zig");
const events_mod = @import("../harness/events.zig");
const world_label = @import("../ui/world_label.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;

/// One frame of the editor's loop at 60 fps.
const real_frame: f64 = 1.0 / 60.0;

/// A project in a temp directory, opened with its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        return initWith(template, false);
    }

    fn initWith(template: []const u8, git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = git });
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

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn entity(self: *Fixture, name: []const u8) !api.Entity {
        return self.session.findEntityByName(name) orelse error.EntityMissing;
    }

    /// `seconds` of wall time, frame by frame; answers the steps simulated.
    fn realSeconds(self: *Fixture, seconds: usize) u32 {
        var steps: u32 = 0;
        for (0..seconds * 60) |_| steps += self.session.advance(real_frame);
        return steps;
    }

    fn realFrames(self: *Fixture, frames: usize) u32 {
        var steps: u32 = 0;
        for (0..frames) |_| steps += self.session.advance(real_frame);
        return steps;
    }

    fn write(self: *Fixture, relative: []const u8, contents: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
        try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
    }

    fn read(self: *Fixture, relative: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 22));
    }

    fn attachScript(self: *Fixture, target: api.Entity, path: []const u8) !void {
        var script = components.ScriptComponent{};
        script.setPath(path);
        try self.session.world.setComponent(target, components.ScriptComponent, script);
    }
};

/// True when this machine has a usable `git` (CI and the dev box do).
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

// ─── Slow motion and fast-forward ────────────────────────────────────────────

test "0.25x runs a quarter of the fixed steps per real second and lands on the 1x digest" {
    var real_time = try Fixture.init("sandbox3d");
    defer real_time.deinit();
    var slow = try Fixture.init("sandbox3d");
    defer slow.deinit();
    const start = real_time.session.stateDigest();
    try expectEqual(start, slow.session.stateDigest());

    try real_time.ops().setPlayState(.playing);
    try slow.ops().setTimeControls(.{ .scale = 0.25 });
    try slow.ops().setPlayState(.playing);

    // One real second each: sixty steps at real time, fifteen in slow motion.
    try expectEqual(@as(u32, 60), real_time.realSeconds(1));
    try expectEqual(@as(u32, 15), slow.realSeconds(1));
    try expectEqual(@as(u64, 15), slow.session.frame);

    // Three more real seconds bring slow motion to the same frame, and the
    // same frame is the same world: the step never changed size.
    try expectEqual(@as(u32, 45), slow.realSeconds(3));
    try expectEqual(@as(u64, 60), slow.session.frame);
    try expectEqual(real_time.session.frame, slow.session.frame);
    try expectEqual(real_time.session.stateDigest(), slow.session.stateDigest());
    // Something moved (bodies fell, the Mover moved), or this proves nothing.
    try expect(real_time.session.stateDigest() != start);
}

test "4x runs four times the fixed steps per real second and lands on the 1x digest" {
    var real_time = try Fixture.init("sandbox3d");
    defer real_time.deinit();
    var fast = try Fixture.init("sandbox3d");
    defer fast.deinit();
    try real_time.ops().setPlayState(.playing);
    try fast.ops().setTimeControls(.{ .scale = 4 });
    try fast.ops().setPlayState(.playing);

    try expectEqual(@as(u32, 120), real_time.realFrames(120));
    // Thirty real frames at 4x are the same 120 steps.
    try expectEqual(@as(u32, 120), fast.realFrames(30));
    try expectEqual(real_time.session.frame, fast.session.frame);
    try expectEqual(real_time.session.stateDigest(), fast.session.stateDigest());
}

test "the scale only applies while playing, never to step, and survives Stop" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setTimeControls(.{ .scale = 0.25 });

    // Stopped: the preview ticks at real time (audio, bindings) and the
    // simulation does not move at all.
    try expectEqual(@as(u32, 60), fixture.realSeconds(1));
    try expectEqual(@as(u64, 0), fixture.session.frame);

    // `step` is exact frames whatever the speed.
    try ops.step(12);
    try expectEqual(@as(u64, 12), fixture.session.frame);
    // Paused (step leaves it paused): real time, and still no frames.
    try expectEqual(@as(u32, 60), fixture.realSeconds(1));
    try expectEqual(@as(u64, 12), fixture.session.frame);

    // Stop resets the frame, not the speed: it is the session's, not the run's.
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try expectEqual(@as(u32, 15), fixture.realSeconds(1));
    const state = try ops.getState(allocator, .{});
    defer Session.freeStateResult(allocator, state);
    try expectEqual(@as(f32, 0.25), state.time_scale);
    try expect(!state.pause_on_error);
}

test "a speed out of range is refused and changes nothing" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setTimeControls(.{ .scale = 2, .pause_on_error = true });
    for ([_]f32{ 0, -1, 0.01, 9, std.math.inf(f32), std.math.nan(f32) }) |bad| {
        try expectError(error.InvalidField, ops.setTimeControls(.{ .scale = bad, .pause_on_error = false }));
    }
    // A refused request is refused whole: pause_on_error was not switched off.
    try expectEqual(@as(f32, 2), fixture.session.time_scale);
    try expect(fixture.session.pause_on_error);
    // Null leaves a field alone.
    try ops.setTimeControls(.{});
    try expectEqual(@as(f32, 2), fixture.session.time_scale);
}

test "a replay recorded in slow motion replays exactly at 1x" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const ops = fixture.ops();
    var recording = try harness.Replay.init(allocator, .{
        .project = "proj",
        .scene = "scenes/main.json",
        .seed = fixture.session.seed,
        .step = Session.fixed_dt,
    });
    defer recording.deinit();
    fixture.session.setRecorder(&recording);
    defer fixture.session.setRecorder(null);

    try ops.setTimeControls(.{ .scale = 0.25 });
    try ops.setPlayState(.playing);
    // Forty real frames at quarter speed are ten steps; then the player is
    // pushed right for twenty frames and the run goes on.
    try expectEqual(@as(u32, 10), fixture.realFrames(40));
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 20 });
    try expectEqual(@as(u32, 40), fixture.realFrames(160));
    try expectEqual(@as(u64, 50), fixture.session.frame);
    try recording.addDigest(fixture.session.frame, fixture.session.stateDigest());
    try expectEqual(@as(u64, 10), recording.entries.items[0].frame);

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try fixture.write("replays/slow.replay", text);
    // The `replay` op runs at no speed at all — frame after frame in a second
    // session — and the slow-motion recording reproduces there.
    const result = try ops.replay(allocator, .{ .path = "replays/slow.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expect(result.reproduced());
    try expectEqual(@as(?u64, null), result.diverged_frame);
}

// ─── Pause on error ──────────────────────────────────────────────────────────

/// A script that fails on its tenth update.
const failing_script =
    \\function on_update(self, dt)
    \\  self.state.frames = (self.state.frames or 0) + 1
    \\  if self.state.frames == 10 then
    \\    error("the tenth frame")
    \\  end
    \\end
;

test "a script error pauses on its frame with the entity selected" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try fixture.write("scripts/fails.lua", failing_script);
    const cube = try fixture.entity("Cube");
    try fixture.attachScript(cube, "scripts/fails.lua");
    try ops.setTimeControls(.{ .pause_on_error = true });
    const revision = fixture.session.selection_revision;

    try ops.setPlayState(.playing);
    // A whole real second goes by; the game stops ten frames in.
    _ = fixture.realSeconds(1);
    try expectEqual(api.PlayState.paused, ops.getPlayState());
    try expectEqual(@as(u64, 10), fixture.session.frame);
    try expectEqual(@as(usize, 1), fixture.session.scriptErrors().len);

    // The failing frame, named the way the trace names it.
    var errors: [4]events_mod.Record = undefined;
    const failed = fixture.session.event_log.collect(.{ .kind = .script_error, .max = errors.len }, &errors);
    try expectEqual(@as(usize, 1), failed.len);
    const pause = fixture.session.error_pause orelse return error.NotPausedOnError;
    try expectEqual(api.ErrorPauseKind.script_error, pause.kind);
    try expectEqual(failed[0].frame, pause.frame);
    try expectEqual(@as(?api.Entity, cube), pause.entity);

    // Highlighted: the session's selection is the entity, and the revision
    // moved so the editor mirrors it.
    try expect(fixture.session.selection_revision != revision);
    const selection = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try expectEqual(@as(usize, 1), selection.entities.len);
    try expectEqual(cube, selection.entities[0]);

    // get_state says why it is paused, and a `play_state` row does too.
    const state = try ops.getState(allocator, .{});
    defer Session.freeStateResult(allocator, state);
    try expectEqual(pause.frame, state.error_pause.?.frame);
    var rows: [8]events_mod.Record = undefined;
    var found_reason = false;
    for (fixture.session.event_log.collect(.{ .kind = .play_state, .max = rows.len }, &rows)) |*row| {
        if (std.mem.indexOf(u8, row.detail(), "\"reason\":\"script_error\"") != null) found_reason = true;
    }
    try expect(found_reason);

    // Play goes on: the failed instance is skipped, nothing pauses again.
    try ops.setPlayState(.playing);
    try expect(fixture.session.error_pause == null);
    try expectEqual(@as(u32, 60), fixture.realSeconds(1));
    try expectEqual(@as(u64, 70), fixture.session.frame);
    try expectEqual(api.PlayState.playing, ops.getPlayState());
}

test "without pause_on_error a script error is reported and the game plays on" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.write("scripts/fails.lua", failing_script);
    try fixture.attachScript(try fixture.entity("Cube"), "scripts/fails.lua");
    try fixture.ops().setPlayState(.playing);
    _ = fixture.realSeconds(1);
    try expectEqual(api.PlayState.playing, fixture.ops().getPlayState());
    try expectEqual(@as(u64, 60), fixture.session.frame);
    try expectEqual(@as(usize, 1), fixture.session.scriptErrors().len);
    try expect(fixture.session.error_pause == null);
}

test "a long step stops on the frame a script failed" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.write("scripts/fails.lua", failing_script);
    try fixture.attachScript(try fixture.entity("Cube"), "scripts/fails.lua");
    try fixture.ops().setTimeControls(.{ .pause_on_error = true });
    try fixture.ops().step(60);
    try expectEqual(@as(u64, 10), fixture.session.frame);
    try expect(fixture.session.error_pause != null);
    // The next step goes past it (the instance is skipped from now on).
    try fixture.ops().step(5);
    try expectEqual(@as(u64, 15), fixture.session.frame);
}

test "a value going non-finite pauses on the scan that found it" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.write("scripts/nan.lua",
        \\function on_update(self, dt)
        \\  self.state.frames = (self.state.frames or 0) + 1
        \\  if self.state.frames == 5 then
        \\    local t = self:get("Transform")
        \\    self:set("Transform", { position = { x = 0/0, y = t.position.y, z = t.position.z } })
        \\  end
        \\end
    );
    // The Cube: no RigidBody, so nothing writes a finite position back over it.
    const cube = try fixture.entity("Cube");
    try fixture.attachScript(cube, "scripts/nan.lua");
    try fixture.ops().setTimeControls(.{ .pause_on_error = true });
    try fixture.ops().setPlayState(.playing);
    _ = fixture.realSeconds(1);
    try expectEqual(api.PlayState.paused, fixture.ops().getPlayState());
    const pause = fixture.session.error_pause orelse return error.NotPausedOnError;
    try expectEqual(api.ErrorPauseKind.nan_guard, pause.kind);
    try expectEqual(@as(?api.Entity, cube), pause.entity);
    // The guard walks every `nan_scan_interval` frames: the first walk after
    // frame 5 is the one that stops the game.
    try expectEqual(Session.nan_scan_interval, fixture.session.frame);
}

test "a play test is not paused by pause_on_error, and the switch comes back after" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try fixture.write("scripts/fails.lua", failing_script);
    try fixture.attachScript(try fixture.entity("Cube"), "scripts/fails.lua");
    try ops.saveScene("scenes/main.json");
    try fixture.write("tests/through_an_error.lua",
        \\test("steps through a script error", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(30)
        \\  t.expect(t.frame() == 30, "stopped at frame " .. t.frame())
        \\end)
    );
    try ops.setTimeControls(.{ .pause_on_error = true });
    const result = try ops.runTests(allocator, .{ .dir = "tests", .filter = "through" });
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(usize, 1), result.cases.len);
    if (result.cases[0].outcome != .passed) {
        std.debug.print("play test failed: {s}\n", .{result.cases[0].message});
        return error.PlayTestStopped;
    }
    try expect(fixture.session.pause_on_error);
}

// ─── Play from here ──────────────────────────────────────────────────────────

/// A view somewhere the sandbox's own camera is not, looking down at the pile.
const here: api.CameraPose = .{ .position = .{ 6, 7, -8 }, .forward = .{ -0.5, -0.6, 0.6 }, .up = .{ 0, 1, 0 } };

fn expectLane(expected: f32, actual: f32) !void {
    try expectApproxEqAbs(expected, actual, 1e-4);
}

/// The game camera's view exactly as every renderer picks it.
fn gameView(fixture: *Fixture) !world_label.CameraView {
    return world_label.activeCamera(&fixture.session.world) orelse error.NoCamera;
}

test "play from here puts the game camera at the view, and Stop puts the scene's camera back" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    const camera = try fixture.entity("Camera");
    const before = fixture.session.world.getComponent(camera, Transform).?.*;
    const lens = fixture.session.world.getComponent(camera, components.CameraComponent).?.*;

    try ops.playFromHere(.{ .pose = here });
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    try expectEqual(@as(u64, 0), fixture.session.frame);
    // The first frame is drawn from the view: the camera the renderer picks
    // stands where the pose stands and looks where it looks.
    const view = try gameView(&fixture);
    inline for (0..3) |lane| try expectLane(here.position[lane], view.position[lane]);
    const forward = math.normalize3(math.vec3(here.forward[0], here.forward[1], here.forward[2]));
    inline for (0..3) |lane| try expectLane(forward[lane], view.forward[lane]);
    try expect(view.up[1] > 0);
    // Only its place and aim: the lens is still the game's.
    try expectEqual(lens.fov, fixture.session.world.getComponent(camera, components.CameraComponent).?.fov);

    _ = fixture.realFrames(10);
    try ops.setPlayState(.stopped);
    const after = fixture.session.world.getComponent(camera, Transform).?.*;
    inline for (0..3) |lane| try expectEqual(before.position[lane], after.position[lane]);
    inline for (0..4) |lane| try expectEqual(before.rotation[lane], after.rotation[lane]);
    // Nothing was written: the scene on disk never had the override.
    const text = try fixture.read("scenes/main.json");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"position\": [6, 7, -8]") == null);
}

test "play from here with no view uses the editor camera the host reported, and needs one" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    // A headless host has no editor camera: the op says so and nothing starts.
    try expectError(error.NotSupported, ops.playFromHere(.{}));
    try expectEqual(api.PlayState.stopped, ops.getPlayState());

    fixture.session.host_view = here;
    try ops.playFromHere(.{});
    const view = try gameView(&fixture);
    inline for (0..3) |lane| try expectLane(here.position[lane], view.position[lane]);
}

test "play from here takes a saved camera view, and a missing one leaves the game running" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setCameraBookmark("{\"slot\":2,\"name\":\"Tower\",\"position\":[0,20,0.01],\"look_at\":[0,0,0]}");
    try ops.setPlayState(.playing);
    try ops.step(7);

    try expectError(error.NotFound, ops.playFromHere(.{ .bookmark = "Nowhere" }));
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    try expectEqual(@as(u64, 7), fixture.session.frame);

    // A running game restarts from a fresh Play at the saved view.
    try ops.playFromHere(.{ .bookmark = "Tower" });
    try expectEqual(@as(u64, 0), fixture.session.frame);
    const view = try gameView(&fixture);
    try expectLane(20, view.position[1]);
    try expect(view.forward[1] < -0.99);
}

test "a scene without a camera gets a temporary one that Stop removes" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.destroy(try fixture.entity("Camera"));
    const count = fixture.session.world.entityCount();

    try ops.playFromHere(.{ .pose = here });
    try expectEqual(count + 1, fixture.session.world.entityCount());
    const made = try fixture.entity("Play from here");
    try expect(fixture.session.world.getComponent(made, components.CameraComponent) != null);
    const view = try gameView(&fixture);
    inline for (0..3) |lane| try expectLane(here.position[lane], view.position[lane]);

    try ops.setPlayState(.stopped);
    try expectEqual(count, fixture.session.world.entityCount());
    try expect(fixture.session.findEntityByName("Play from here") == null);
}

test "a camera under a moved parent still ends up exactly at the view" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    const rig = try ops.spawn(.{ .name = "Rig", .components_json = "{\"Transform\":{\"position\":[3,1,-2],\"rotation\":[0,0.3826834,0,0.9238795]}}" });
    const camera = try fixture.entity("Camera");
    try ops.reparent(.{ .entity = camera, .parent = rig, .keep_world = true });

    try ops.playFromHere(.{ .pose = here });
    const placed = world_matrices.transformOf(&fixture.session.world, camera);
    inline for (0..3) |lane| try expectLane(here.position[lane], placed.position[lane]);
    const forward = math.normalize3(math.vec3(here.forward[0], here.forward[1], here.forward[2]));
    inline for (0..3) |lane| try expectLane(forward[lane], placed.forward()[lane]);
}

test "a view that cannot be one is refused before anything stops" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(3);
    try expectError(error.InvalidField, ops.playFromHere(.{ .pose = .{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 0, 0 }, .up = .{ 0, 1, 0 } } }));
    try expectEqual(@as(u64, 3), fixture.session.frame);
    try expectEqual(api.PlayState.playing, ops.getPlayState());
}

test "the camera play from here moves is the one the renderer draws from" {
    // Two active cameras at the same priority: the renderer takes the LOWER
    // id, and so must play from here — or the override lands on a camera
    // nobody is looking through.
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    const original = try fixture.entity("Camera");
    const second = try ops.spawn(.{ .name = "Second", .components_json = "{\"Transform\":{\"position\":[0,50,0]},\"Camera\":{}}" });
    try expect(second > original);
    // Put the original's Camera BEHIND the second one in the store, so "the
    // first one found" and "the lowest id" are different cameras.
    const lens = fixture.session.world.getComponent(original, components.CameraComponent).?.*;
    try ops.removeComponent(original, "Camera");
    try fixture.session.world.setComponent(original, components.CameraComponent, lens);
    try expectEqual(second, fixture.session.world.entitiesWith(components.CameraComponent)[0]);
    try ops.playFromHere(.{ .pose = here });
    const view = try gameView(&fixture);
    inline for (0..3) |lane| try expectLane(here.position[lane], view.position[lane]);
    try expectLane(50, world_matrices.transformOf(&fixture.session.world, second).position[1]);
}

// ─── Restart from the last checkpoint ────────────────────────────────────────

/// The commit HEAD names, for "nothing was written".
fn headSha(fixture: *Fixture) ![]u8 {
    const result = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "git", "--git-dir=.git", "--work-tree=.", "rev-parse", "HEAD" },
        .cwd = .{ .path = fixture.root },
    });
    defer allocator.free(result.stderr);
    return result.stdout;
}

test "restart from the last checkpoint drops unsaved world edits and plays the committed scene" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.initWith("sandbox3d", true);
    defer fixture.deinit();
    const ops = fixture.ops();
    const committed = fixture.session.stateDigest();
    const head_before = try headSha(&fixture);
    defer allocator.free(head_before);
    const disk_before = try fixture.read("scenes/main.json");
    defer allocator.free(disk_before);

    // Edits the checkpoint never saw: a spawn and a moved cube, no checkpoint.
    _ = try ops.spawn(.{ .name = "Keg", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    try ops.setComponent(.{ .entity = try fixture.entity("Cube"), .component = "Transform", .fields_json = "{\"position\":[9,9,9]}" });
    try expect(fixture.session.stateDigest() != committed);
    try ops.setPlayState(.playing);
    _ = fixture.realFrames(20);

    try ops.restartFromCheckpoint();
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    try expectEqual(@as(u64, 0), fixture.session.frame);
    try expect(fixture.session.findEntityByName("Keg") == null);
    try expectEqual(committed, fixture.session.stateDigest());
    // The trace says where the world came from.
    var loads: [4]events_mod.Record = undefined;
    const rows = fixture.session.event_log.collect(.{ .kind = .scene_load, .max = loads.len }, &loads);
    try expectEqual(@as(usize, 1), rows.len);
    try expect(std.mem.indexOf(u8, rows[0].detail(), "\"from\":\"checkpoint\"") != null);
    // …and it plays: frames advance from the committed scene.
    try expectEqual(@as(u32, 30), fixture.realFrames(30));

    // Stop comes back to the committed scene, not to the edits.
    try ops.setPlayState(.stopped);
    try expectEqual(committed, fixture.session.stateDigest());
    // Nothing written: HEAD and the file are what they were.
    const head_after = try headSha(&fixture);
    defer allocator.free(head_after);
    try expectEqualStrings(head_before, head_after);
    const disk_after = try fixture.read("scenes/main.json");
    defer allocator.free(disk_after);
    try expectEqualStrings(disk_before, disk_after);
}

test "restart plays the last checkpoint, not an older one and not a save nobody committed" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.initWith("sandbox3d", true);
    defer fixture.deinit();
    const ops = fixture.ops();

    _ = try ops.spawn(.{ .name = "Keg", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "add a keg" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expect(checkpoint.commit.len > 0);
    // Saved to disk, never committed.
    _ = try ops.spawn(.{ .name = "Barrel", .components_json = "{\"Transform\":{\"position\":[4,5,6]}}" });
    try ops.saveScene("scenes/main.json");

    try ops.restartFromCheckpoint();
    try expect(fixture.session.findEntityByName("Keg") != null);
    try expect(fixture.session.findEntityByName("Barrel") == null);
    // The uncommitted save is still on disk: the restart read git, it did
    // not write the working tree.
    const disk = try fixture.read("scenes/main.json");
    defer allocator.free(disk);
    try expect(std.mem.indexOf(u8, disk, "Barrel") != null);
}

test "restart without a git history refuses and leaves the running game alone" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(7);
    const digest = fixture.session.stateDigest();
    try expectError(error.NotSupported, ops.restartFromCheckpoint());
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    try expectEqual(@as(u64, 7), fixture.session.frame);
    try expectEqual(digest, fixture.session.stateDigest());
}
