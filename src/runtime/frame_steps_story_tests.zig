//! **Every host plays the rest of a skipped film at once** (`Session.playSkipped`,
//! docs/STORY.md → "Skipping"): the picture is black meanwhile, so a host that
//! forgets is black for as long as the film would have lasted. The editor's and
//! the browser's frame is `Session.advance` (`ops/story_ops_tests.zig`); here are
//! a game's window, a game without one, and a recording that is watched.
const std = @import("std");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const frame_steps = @import("frame_steps.zig");
const film_ops = @import("../ops/film_ops.zig");
const engine_screens = @import("../ops/engine_screens.zig");
const folder_walk = @import("../util/folder_walk.zig");
const ops_mod = @import("../ops/ops.zig");
const replay_watch = @import("../ops/replay_watch.zig");
const skip_tests = @import("../ops/story_ops_skip_tests.zig");
const standalone = @import("standalone.zig");
const Stage = @import("../ops/story_ops_tests.zig").Stage;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const long_film =
    \\{ "length": 30,
    \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 29, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] } ] }
;

test "in a game's window the rest of a skipped film is over in a few frames" {
    var stage = try Stage.init(long_film);
    defer stage.deinit();
    skip_tests.standStill(stage.session);
    try stage.play();
    try stage.step(30);
    try stage.hold("ui_back", 45);
    var accumulator: f64 = 0;
    var seconds: f64 = 0;
    var steps: u64 = 0;
    // The hold counts after 36 steps, and 1,734 are left of the film.
    for (0..40) |_| {
        steps += frame_steps.run(stage.session, Session.fixed_dt, &accumulator, &seconds, null).steps;
    }
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    try expect(steps > 1700);
    // What nobody saw is not a second of the run.
    try std.testing.expectApproxEqAbs(@as(f64, 40.0 / 60.0), seconds, 1e-6);
}

test "in a game without a window the rest of a skipped film is over in a few frames" {
    var stage = try Stage.init(long_film);
    defer stage.deinit();
    skip_tests.standStill(stage.session);
    try skip_tests.giveScript(stage.session, "scripts/skipper.lua",
        \\function on_update(self, dt)
        \\  if zigame.timeline.time("intro") > 0.1 then zigame.timeline.skip("intro") end
        \\  if zigame.timeline.state("intro") == "done" then zigame.app.quit() end
        \\end
        \\
    );
    const summary = try standalone.runSession(stage.session, .{
        .allocator = allocator,
        .io = std.testing.io,
        .project_dir = stage.root,
        .headless = true,
        .seconds = 1.5,
    });
    errdefer std.debug.print("{d} steps in {d:.2} s, asked to quit {}, the film {s} at {d:.2} s\n", .{
        summary.steps,                    summary.simulated_seconds, summary.quit_requested,
        @tagName(stage.timeline().state), stage.timeline().time,
    });
    try expect(summary.quit_requested);
    try expect(summary.steps > 1700);
}

test "a recording that is watched plays the rest of a skipped film in a few frames, and stays the run it is" {
    var stage = try Stage.init(long_film);
    defer stage.deinit();
    const session = stage.session;
    skip_tests.standStill(session);
    const game = engine_screens.find(&session.world, "Game").?;
    _ = session.world.getComponentMut(game, components.Variables).?.declare("presses").?;
    try skip_tests.giveScript(session, "scripts/presses.lua",
        \\function on_update(self, dt)
        \\  if zigame.input.pressed("ui_accept") then zigame.vars.add("presses", 1) end
        \\end
        \\
    );
    try session.ops().saveScene(session.scene_path.?);
    var recording = try harness.Replay.init(allocator, .{ .scene = session.scene_path.?, .step = Session.fixed_dt });
    defer recording.deinit();
    // The hold counts at frame 66; one press falls into what nobody sees, and
    // one comes after the film.
    try recording.addInput(30, .{ .kind = .action, .name = "ui_back", .phase = .press, .frames = 45 });
    try recording.addInput(900, .{ .kind = .action, .name = "ui_accept", .phase = .press, .frames = 3 });
    try recording.addInput(1850, .{ .kind = .action, .name = "ui_accept", .phase = .press, .frames = 3 });
    try recording.addInput(1860, .{ .kind = .action, .name = "ui_accept", .phase = .release });
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/skip.replay", text);
    const result = try session.ops().replay(allocator, .{ .path = "replays/skip.replay" });
    defer Session.freeReplayResult(allocator, result);

    try standalone.startWatching(session, &recording);
    var watching: frame_steps.Watching = .{ .recording = &recording };
    var accumulator: f64 = 0;
    var seconds: f64 = 0;
    var frames: usize = 0;
    while (!watching.over and frames < 400) : (frames += 1) {
        _ = try frame_steps.watch(session, &watching, Session.fixed_dt, &accumulator, &seconds);
    }
    try expect(watching.over);
    try expect(frames < 200);
    try expectEqual(@as(?f64, 2), components.variables_mod.getNumber(&session.world, "presses"));
    try expectEqual(result.frames, session.frame);
    try expectEqual(result.final_digest, session.stateDigest());
}

test "a recording that ends in the unseen rest of a film stands there, and is seen" {
    var stage = try Stage.init(long_film);
    defer stage.deinit();
    const session = stage.session;
    skip_tests.standStill(session);
    try session.ops().saveScene(session.scene_path.?);
    var recording = try harness.Replay.init(allocator, .{ .scene = session.scene_path.?, .step = Session.fixed_dt });
    defer recording.deinit();
    try recording.addInput(30, .{ .kind = .action, .name = "ui_back", .phase = .press, .frames = 45 });
    try recording.addInput(400, .{ .kind = .action, .name = "ui_accept", .phase = .release });
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/skip.replay", text);
    // As the editor's Watch plays it.
    try replay_watch.start(session, "replays/skip.replay");
    for (0..80) |_| _ = session.advance(Session.fixed_dt);
    try expect(session.watching.?.over);
    try expectEqual(@as(u64, 401), session.frame);
    try expectEqual(@as(u32, 1), session.advance(Session.fixed_dt));
    try expectEqual(@as(f32, 0), film_ops.curtain(session).alpha);
}

/// The first line of `source` that steps a game by itself, counted from 1.
fn ownStep(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const code = if (std.mem.indexOf(u8, line, "//")) |comment| line[0..comment] else line;
        if (std.mem.indexOf(u8, code, "session.tick(") != null or std.mem.indexOf(u8, code, ".tick(Session.fixed_dt") != null) return number;
    }
    return null;
}

test "no other place steps a game: one that did would leave a skipped film black" {
    try expectEqual(@as(?usize, 2), ownStep("const a = 1;\n    session.tick(Session.fixed_dt);\n"));
    try expectEqual(@as(?usize, null), ownStep("// session.tick(dt)\n    sound.tick(dt);\n    steps += session.advance(dt);\n"));
    // A test binary runs at the build root.
    for ([_][]const u8{ "src", "game" }) |folder| {
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, folder, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var walker = try dir.walk(allocator);
        defer folder_walk.end(&walker, std.testing.io);
        var scanned: usize = 0;
        while (try walker.next(std.testing.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            // Tests step exactly what they count, and so do their helpers.
            const for_tests = for ([_][]const u8{ "_tests.zig", "fixture.zig", "_test_support.zig" }) |end| {
                if (std.mem.endsWith(u8, entry.basename, end)) break true;
            } else false;
            if (for_tests) continue;
            const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
            defer allocator.free(source);
            scanned += 1;
            const line = ownStep(source) orelse continue;
            if (std.mem.indexOf(u8, source, "playSkipped") != null) continue;
            std.debug.print("{s}/{s}:{d}: steps a game itself; use Session.advance, or call Session.playSkipped after the steps\n", .{ folder, entry.path, line });
            return error.TestUnexpectedResult;
        }
        // A green run that read nothing is not a green run.
        try expect(scanned > 0);
    }
}
