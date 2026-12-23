//! The last ten minutes over a real `Session` (docs/TESTING.md → "The last ten
//! minutes"), on the exact clock of `frame_report_fixture.zig`: what stood out
//! is told with its script or its level, and a frame opens by its number.
const std = @import("std");
const api = @import("api.zig");
const harness = @import("../harness/harness.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const fixture_mod = @import("frame_report_fixture.zig");

const Fixture = fixture_mod.Fixture;
const testing = std.testing;
const allocator = std.testing.allocator;

/// About twenty milliseconds of Lua in the 101st frame, next to none in the
/// others.
const once_source =
    \\local frame = 0
    \\function on_update(self, dt)
    \\  frame = frame + 1
    \\  if frame ~= 101 then return end
    \\  local best = 0
    \\  for step = 1, 200000 do best = best + step end
    \\end
    \\
;

/// A tower that is slow once, in a project whose budget that is far over.
fn spawnTower(fixture: *Fixture) !void {
    try fixture.write("scripts/tower.lua", once_source);
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    try fixture.session.ops().setPerfSettings("{\"budget_ms\":5}");
}

fn play(fixture: *Fixture, frames: u32) !void {
    fixture.card.session = fixture.session;
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(frames);
}

fn expectSays(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in: {s}\n", .{ part, text });
    return error.NotSaid;
}

test "a frame that stood out is told with the script behind it, and opens by its number" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try spawnTower(&fixture);
    try session.keepFrames();
    try play(&fixture, 140);
    {
        const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
        defer answer.deinit();
        const found = &answer.report;
        try testing.expect(found.stutters and !found.over);
        try expectSays(found.verdict, "It stuttered once in the last ");
        try testing.expectEqual(harness.frame_report.Kind.hitch, found.culprit().?.kind);
        try testing.expectEqualStrings("frame 100", found.culprit().?.name);
        try expectSays(found.culprit().?.what, "Frame 100, just now, took ");
        try expectSays(found.culprit().?.what, " is usual: scripts/tower.lua on Tower took ");
        // It was the only one, and nobody can play it again to be sure.
        try expectSays(found.culprit().?.what, " ms of it, or the computer was busy.");
        try expectSays(found.next(), "Ask for a run (`zigame perf`, `get_perf` with `frames`). If it is slow there too, spread what scripts/tower.lua did in that frame over several");
        try testing.expectEqual(1, found.hitches.list.len);
    }
    // Stop is no reason to forget it: that is when a person asks.
    try session.ops().setPlayState(.stopped);
    {
        const answer = try session.ops().perfReport(allocator, .{ .frame = 100 });
        defer answer.deinit();
        try expectSays(answer.report.verdict, "Frame 100, just now, took ");
        try expectSays(answer.report.culprit().?.what, "What happened: scripts/tower.lua on Tower took ");
        try testing.expectEqualStrings("scripts", answer.report.systems[0].name);
        try testing.expect(answer.report.systems[0].ms.? > 10);
    }
    try testing.expectError(error.NotFound, session.ops().perfReport(allocator, .{ .frame = 9000 }));
}

/// A load that takes forty milliseconds of the exact clock.
const SlowLoad = struct {
    card: *fixture_mod.Card,

    fn sink(self: *SlowLoad) harness.events.Sink {
        return .{ .ctx = self, .write = write };
    }

    fn write(ctx: *anyopaque, line: []const u8) void {
        const self: *SlowLoad = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, line, "\"scene_load\"") != null) self.card.spent_ns += 40 * std.time.ns_per_ms;
    }
};

test "a level loaded at the end of a frame is what that frame took long over" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.write("scripts/door.lua",
        \\local frame = 0
        \\function on_update(self, dt)
        \\  frame = frame + 1
        \\  if frame == 50 then zigame.scene.load("scenes/level2.json") end
        \\end
        \\
    );
    _ = try fixture.spawn("Door", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}");
    try fixture.save();
    const first = try std.fs.path.join(allocator, &.{ fixture.root, session.scene_path.? });
    defer allocator.free(first);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, first, allocator, .limited(1 << 20));
    defer allocator.free(text);
    try fixture.write("scenes/level2.json", text);
    try session.keepFrames();
    var slow: SlowLoad = .{ .card = fixture.card };
    session.event_log.sink = slow.sink();
    defer session.event_log.sink = null;
    try play(&fixture, 60);
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    const worst = &answer.report.hitches.list[0];
    try testing.expectEqual(49, worst.frame);
    try testing.expectEqualStrings("scenes/level2.json was loaded", worst.cause);
    try testing.expect(worst.ms >= 40 and worst.ms < 45);
    try expectSays(answer.report.next(), "Open scenes/level2.json behind a fade");
}

test "beside a recording is what the player saw: every stutter by its frame, and the machine" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try frame_history_ops.besideRecording(session, arena, "replays/bug.replay"));
    try spawnTower(&fixture);
    try session.keepFrames();
    session.setHostGpu("A Fast Card", "a driver");
    try play(&fixture, 140);
    const beside = (try frame_history_ops.besideRecording(session, arena, "replays/bug.replay")).?;
    try testing.expectEqualStrings("replays/bug.replay.perf.json", beside.path);
    const Saved = struct {
        why: []const u8,
        hitches: struct { count: u64, worst: []const struct { frame: u64, what: []const u8 } },
        machine: struct { gpu: []const u8, driver: []const u8 },
        slowest_ms_of_every_2_seconds: []const f64,
    };
    const saved = try std.json.parseFromSliceLeaky(Saved, arena, beside.text, .{ .ignore_unknown_fields = true });
    try expectSays(saved.why, "It stuttered once");
    try testing.expectEqual(1, saved.hitches.count);
    try testing.expectEqual(100, saved.hitches.worst[0].frame);
    try expectSays(saved.hitches.worst[0].what, "scripts/tower.lua on Tower took ");
    try testing.expectEqualStrings("A Fast Card", saved.machine.gpu);
    // A hundred and forty frames: the first two seconds had it.
    try testing.expectEqual(2, saved.slowest_ms_of_every_2_seconds.len);
    try testing.expect(saved.slowest_ms_of_every_2_seconds[0] > 10 and saved.slowest_ms_of_every_2_seconds[1] < 1);

    // And what `zigame run` says as it ends.
    var out: std.Io.Writer.Allocating = .init(arena);
    try frame_history_ops.sayStutters(session, arena, &out.writer);
    try expectSays(out.written(), "It stuttered once in the last ");
    try expectSays(out.written(), " ms of it, or the computer was busy.\nNext: Ask for a run (`zigame perf`, ");
}

test "a stutter opens by its number after Stop and another play, which has a frame of that number too" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try spawnTower(&fixture);
    try session.keepFrames();
    try play(&fixture, 140);
    try session.ops().setPlayState(.stopped);
    try fixture.write("scripts/tower.lua", "function on_update(self, dt) end\n");
    fixture.card.spent_ns += 10 * std.time.ns_per_s;
    try play(&fixture, 140);
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    try testing.expectEqual(1, answer.report.hitches.list.len);
    try testing.expectEqual(100, answer.report.hitches.list[0].frame);
    const opened = try session.ops().perfReport(allocator, .{ .frame = 100 });
    defer opened.deinit();
    try expectSays(opened.report.verdict, "Frame 100, ");
    try expectSays(opened.report.culprit().?.what, "What happened: scripts/tower.lua on Tower took ");
}

test "a run's stutter opens by its number, though a level was loaded after it and counts from zero again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try spawnTower(&fixture);
    // The level it goes to is the same one without the door.
    try fixture.save();
    const first = try std.fs.path.join(allocator, &.{ fixture.root, session.scene_path.? });
    defer allocator.free(first);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, first, allocator, .limited(1 << 20));
    defer allocator.free(text);
    try fixture.write("scripts/door.lua",
        \\local frame = 0
        \\function on_update(self, dt)
        \\  frame = frame + 1
        \\  if frame == 130 then zigame.scene.load("scenes/quiet.json") end
        \\end
        \\
    );
    _ = try fixture.spawn("Door", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}");
    try fixture.save();
    const quiet = try std.mem.replaceOwned(u8, allocator, text, "scripts/tower.lua", "scripts/still.lua");
    defer allocator.free(quiet);
    try fixture.write("scenes/quiet.json", quiet);
    try fixture.write("scripts/still.lua", "function on_update(self, dt) end\n");
    const answer = try fixture.ask(.{ .frames = 260 });
    defer answer.deinit();
    const slow = for (answer.report.hitches.list) |*hitch| {
        if (hitch.frame == 100) break hitch;
    } else return error.NotTold;
    try expectSays(slow.cause, "scripts/tower.lua on Tower took ");
    const opened = try fixture.ask(.{ .frames = 260, .frame = 100 });
    defer opened.deinit();
    try expectSays(opened.report.culprit().?.what, "What happened: scripts/tower.lua on Tower took ");
}

test "a host that keeps no frames has none, and what is no person's play is not kept" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try play(&fixture, 10);
    try testing.expectEqual(null, session.frame_history);
    try testing.expectError(error.NotFound, session.ops().perfReport(allocator, .{ .frame = 3 }));

    try session.keepFrames();
    try session.ops().step(10);
    try testing.expectEqual(10, session.frame_history.?.total);
    session.perf.enabled = false;
    try session.ops().step(10);
    try testing.expectEqual(10, session.frame_history.?.total);
}

test "a window's frame is kept once, whole, however many steps it ran" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.keepFrames();
    try play(&fixture, 0);
    session.beginHostFrame();
    try session.ops().step(2);
    session.endHostFrame(30 * std.time.ns_per_ms, 5 * std.time.ns_per_ms);
    const history = session.frame_history.?;
    try testing.expectEqual(1, history.total);
    try testing.expectEqual(30, history.latest().?.cpuMs());
    try testing.expectEqual(5, history.latest().?.systemMs(.render));
    // With the monitor off nothing is measured, and the last one is not kept again.
    session.perf.enabled = false;
    session.beginHostFrame();
    try session.ops().step(1);
    session.endHostFrame(30 * std.time.ns_per_ms, 5 * std.time.ns_per_ms);
    try testing.expectEqual(1, history.total);
}

test "a window's frame in which a script's lines were watched is not kept, nor is what came with it the next one's" {
    const ms = std.time.ns_per_ms;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.keepFrames();
    try fixture.write("scripts/coin.lua", "function on_update(self, dt) self.state.time = dt end\n");
    _ = try fixture.spawn("Coin", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/coin.lua\"}}");
    try play(&fixture, 0);
    for (0..40) |_| try windowFrame(session, 1, 2 * ms);
    const history = session.frame_history.?;
    try testing.expectEqual(.{ 40, 40 }, .{ history.total, session.perf.len });
    try session.scripts.?.lookForLines(1, null);
    // Its first step is watched, its second is not.
    session.render_stats.made.pipelines += 3;
    try windowFrame(session, 2, 80 * ms);
    try testing.expectEqual(.{ 40, 40 }, .{ history.total, session.perf.len });
    try testing.expect(session.scripts.?.foundLines() != null);
    try windowFrame(session, 1, 60 * ms);
    try testing.expectEqual(.{ 41, 41 }, .{ history.total, session.perf.len });
    // The three shaders were made in the frame before it.
    try testing.expectEqual(1, history.hitch_total);
    try testing.expectEqual(0, history.hitchBack(0).?.what().len);
}

test "of a picture that took long, what of it did is told" {
    const ms = std.time.ns_per_ms;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.keepFrames();
    try play(&fixture, 0);
    for (0..40) |_| try windowFrame(session, 1, 2 * ms);
    // The first has the waves of a lake in it, the second a bit of them, and
    // the third as many as the first.
    for ([_]u64{ 90, 20, 90 }) |waves_ms| {
        var stats: harness.perf.RenderStats = .{ .ns = 100 * ms };
        stats.work.set(.waves, waves_ms * ms);
        session.noteRender(stats);
        session.beginHostFrame();
        try session.ops().step(1);
        session.endHostFrame(103 * ms, 100 * ms);
        for (0..40) |_| {
            session.noteRender(.{ .ns = ms });
            try windowFrame(session, 1, 2 * ms);
        }
    }
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    const told = answer.report.hitches.list;
    // They took as long as each other: the newest comes first. What stood out
    // alone may have been the computer's; what came back is the game's.
    const waves = "the waves of the water took 90.0 ms of it";
    try testing.expectEqual(3, told.len);
    for ([_][]const u8{ waves, "making the picture took 100.0 ms of it", waves }, [_]bool{ false, true, false }, told) |said, unsure, hitch| {
        try testing.expectEqualStrings(said, hitch.cause);
        try testing.expectEqual(unsure, hitch.unsure);
    }
}

fn windowFrame(session: *@import("ops.zig").Session, steps: u32, frame_ns: u64) !void {
    session.beginHostFrame();
    try session.ops().step(steps);
    session.endHostFrame(frame_ns, std.time.ns_per_ms);
}

/// One frame of the editor: the picture, then the step that closes it. Other
/// programs have the processor for `held_ns` of the picture's `picture_ns`.
fn frameOf(fixture: *Fixture, picture_ns: u64, held_ns: u64) !void {
    fixture.session.pictureBegins();
    fixture.card.holdUp(held_ns);
    fixture.session.noteRender(.{ .ns = picture_ns });
    try fixture.session.ops().step(1);
}

test "a frame that other programs held up says so, and is no stutter of the game's" {
    const ms = std.time.ns_per_ms;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.keepFrames();
    try play(&fixture, 1);
    for (0..100) |_| try frameOf(&fixture, 2 * ms, 0);
    var told: std.Io.Writer.Allocating = .init(allocator);
    defer told.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try frame_history_ops.sayStutters(session, arena_state.allocator(), &told.writer);
    try testing.expectEqualStrings("", told.written());
    // Its own twelve milliseconds would have been inside the budget.
    try frameOf(&fixture, 90 * ms, 78 * ms);
    for (0..100) |_| try frameOf(&fixture, 2 * ms, 0);
    // The person saw it stop, and `zigame run` says why as it ends.
    try frame_history_ops.sayStutters(session, arena_state.allocator(), &told.writer);
    try testing.expectStringStartsWith(told.written(), "Smooth, but for what else this computer does: that held it up once in the last ");
    {
        const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
        defer answer.deinit();
        const found = &answer.report;
        try testing.expect(!found.stutters);
        try testing.expectEqual(.{ 1, 0 }, .{ found.hitches.list.len, found.hitches.own() });
        const worst = &found.hitches.list[0];
        try testing.expectEqual(101, worst.frame);
        try testing.expectEqualStrings("other programs had the processor for 78.0 ms of it", worst.cause);
        try testing.expectEqualStrings("Nothing in the game: the computer was busy with something else.", worst.next);
    }
    // They had a little of it: the picture is what took long.
    try frameOf(&fixture, 80 * ms, 10 * ms);
    // A window's frame: what they took of its steps, and of its picture.
    for (0..100) |_| try frameOf(&fixture, 2 * ms, 0);
    session.beginHostFrame();
    try session.ops().step(1);
    session.pictureBegins();
    fixture.card.holdUp(50 * ms);
    session.noteRender(.{ .ns = 58 * ms });
    session.endHostFrame(60 * ms, 58 * ms);
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    const found = &answer.report;
    // The game's own comes first, though they held it up for longer.
    try testing.expect(found.stutters);
    try testing.expectEqual(.{ 3, 1 }, .{ found.hitches.list.len, found.hitches.own() });
    for (found.hitches.list, [_]f64{ 80, 90, 60 }, [_][]const u8{
        "making the picture took 80.0 ms of it, and other programs had the processor for 10.0 ms of it",
        "other programs had the processor for 78.0 ms of it",
        "other programs had the processor for 50.0 ms of it",
    }) |*hitch, took, said| {
        try testing.expectApproxEqAbs(took, hitch.ms, 1);
        try testing.expectEqualStrings(said, hitch.cause);
    }
}

test "every stutter is counted, and pressing Play again and again hides none" {
    const ms = std.time.ns_per_ms;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.keepFrames();
    // Somebody tries it 22 times. Each time the first frame makes what every
    // later one has, and takes the longest of all.
    for (0..22) |_| {
        try session.ops().setPlayState(.stopped);
        try play(&fixture, 0);
        try frameOf(&fixture, 300 * ms, 0);
        for (0..35) |_| try frameOf(&fixture, 2 * ms, 0);
    }
    for (0..25) |_| {
        try frameOf(&fixture, 60 * ms, 0);
        for (0..35) |_| try frameOf(&fixture, 2 * ms, 0);
    }
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    const found = &answer.report;
    try expectSays(found.verdict, "It stutters: 25 times in the last ");
    try testing.expectEqual(47, found.hitches.list.len);
    for (found.hitches.list, 0..) |*hitch, index| try testing.expectEqual(index >= 25, hitch.at_start);
    // The file beside a recording has every one.
    const beside = (try frame_history_ops.besideRecording(session, arena, "replays/bug.replay")).?;
    const Saved = struct { hitches: struct { count: u64, worst: []const struct { frame: u64 } } };
    const saved = try std.json.parseFromSliceLeaky(Saved, arena, beside.text, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(.{ 47, 47 }, .{ saved.hitches.count, saved.hitches.worst.len });
}

test "a run tells what stood out in it, by the frame's number, and opens one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try spawnTower(&fixture);
    try fixture.save();
    {
        const answer = try fixture.ask(.{ .frames = 200, .width = 320, .height = 200 });
        defer answer.deinit();
        const found = &answer.report;
        try expectSays(found.verdict, "It stuttered once in these 200 frames: a frame took ");
        try expectSays(found.culprit().?.what, "Frame 100 took ");
        try expectSays(found.culprit().?.what, "scripts/tower.lua on Tower took ");
        try testing.expectEqual(1, found.hitches.list.len);
        try testing.expectEqual(200, found.hitches.of_run.?);
        try testing.expectEqual(null, found.hitches.list[0].seconds_ago);
        // It makes no second slow: the last one is looked at, as it is when
        // none is slower than another.
        try testing.expectEqual(.{ 140, 199 }, .{ found.stretch.?.first, found.stretch.?.last });
        try testing.expect(found.cpu_ms < 1);
    }
    const answer = try fixture.ask(.{ .frames = 120, .frame = 100 });
    defer answer.deinit();
    try expectSays(answer.report.verdict, "Frame 100 took ");
    try testing.expectEqual(1, answer.report.frames);
    // The picture is the frame's too: an empty scene under its sun.
    try testing.expectApproxEqAbs(1.05, answer.report.gpu_ms.?, 0.001);
    // The session the person has open keeps none of it.
    try testing.expectEqual(null, fixture.session.frame_history);
    try testing.expectError(error.NotFound, fixture.ask(.{ .frames = 20, .frame = 100 }));
}
