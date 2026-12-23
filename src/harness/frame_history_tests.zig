//! Tests for `frame_history.zig`: what stands out, what it says happened, and
//! what ten minutes of it take.
const std = @import("std");
const perf = @import("perf.zig");
const events = @import("events.zig");
const frame_history = @import("frame_history.zig");
const gpu_timings = @import("gpu_timings.zig");

const testing = std.testing;
const History = frame_history.History;
const Kind = frame_history.Kind;

fn ns(ms: f64) u64 {
    return @intFromFloat(ms * std.time.ns_per_ms);
}

/// A game being played, a frame at a time, sixty a second.
const Play = struct {
    history: *History,
    log: events.EventLog,
    frame: u64 = 0,
    at_ns: i96 = 5 * std.time.ns_per_s,
    made: frame_history.Made = .{},
    lua_bytes: u64 = 40 << 20,
    /// What the last frame gave back.
    hitch: ?*frame_history.Hitch = null,

    fn init() !Play {
        const history = try History.create(testing.allocator);
        errdefer history.destroy(testing.allocator);
        return .{ .history = history, .log = try .init(testing.allocator, 64) };
    }

    fn deinit(self: *Play) void {
        self.log.deinit(testing.allocator);
        self.history.destroy(testing.allocator);
    }

    /// A frame in which `system` took `ms`.
    fn step(self: *Play, system: perf.System, ms: f64) void {
        var sample: perf.Sample = .{ .frame = self.frame, .tick_ns = if (system == .render) 0 else ns(ms) };
        sample.systems[@backingInt(system)] = ns(ms);
        self.end(&.{ .sample = &sample });
    }

    /// A frame of `ms`, `others_ms` of it other programs'.
    fn shared(self: *Play, ms: f64, others_ms: f64) void {
        var sample: perf.Sample = .{ .frame = self.frame, .tick_ns = ns(ms), .others_ns = ns(others_ms) };
        sample.systems[@backingInt(perf.System.scripts)] = ns(ms);
        self.end(&.{ .sample = &sample });
    }

    fn end(self: *Play, seen: *const frame_history.Note) void {
        var whole = seen.*;
        whole.at_ns = self.at_ns;
        whole.made = &self.made;
        whole.lua_bytes = self.lua_bytes;
        whole.log = &self.log;
        self.hitch = self.history.note(&whole);
        self.frame += 1;
        self.log.nextFrame();
        self.at_ns += std.time.ns_per_s / 60;
    }

    /// Stop, then Play: the trace is cleared and its frames start again.
    fn again(self: *Play) void {
        self.log.reset();
        self.frame = 0;
        self.log.record(.play_state, null, "", "{\"state\":\"playing\"}");
    }

    fn steps(self: *Play, count: usize, ms: f64) void {
        for (0..count) |_| self.step(.scripts, ms);
    }
};

test "a frame much longer than the ones before is a hitch, with what happened in it" {
    var play = try Play.init();
    defer play.deinit();
    play.steps(200, 7);
    try testing.expectEqual(0, play.history.hitch_total);

    play.log.recordFmt(.scene_load, null, "", "{{\"path\":\"{s}\",\"entities\":12}}", .{"scenes/level2.json"});
    for (0..32) |_| play.log.record(.spawn, 9, "Crate", "");
    play.made = .{ .pipelines = 14, .assets = 5, .asset = .of("assets/boss.glb") };
    play.lua_bytes -= 3 << 20;
    play.step(.render, 84);
    play.steps(200, 7);

    try testing.expectEqual(1, play.history.hitch_total);
    const hitch = play.history.hitchBack(0).?;
    try testing.expectEqual(200, hitch.number);
    try testing.expectApproxEqAbs(84, hitch.ms, 0.01);
    try testing.expectApproxEqAbs(7, hitch.usual_ms, 0.3);
    try testing.expectEqual(1, hitch.frames);
    try testing.expectEqual(perf.System.render, hitch.system);
    const what = hitch.what();
    try testing.expectEqual(5, what.len);
    for (what, [_]Kind{ .scene, .shader, .asset, .spawn, .garbage }) |*happened, kind| try testing.expectEqual(kind, happened.kind);
    try testing.expectEqualStrings("scenes/level2.json", what[0].name.slice());
    try testing.expectEqual(14, what[1].count);
    try testing.expectEqual(5, what[2].count);
    try testing.expectEqualStrings("assets/boss.glb", what[2].name.slice());
    try testing.expectEqual(32, what[3].count);
    try testing.expectEqualStrings("Crate", what[3].name.slice());
    try testing.expectEqual(3 << 20, what[4].count);
    // The next slow frame has none of that: it is not counted twice.
    play.step(.physics, 60);
    const next = play.history.hitchBack(0).?;
    try testing.expectEqual(0, next.what().len);
    try testing.expectEqual(perf.System.physics, next.system);
    try testing.expectApproxEqAbs(60, next.system_ms, 0.01);
}

test "slow frames close together are one hitch, and a game that stays slow has no more" {
    var play = try Play.init();
    defer play.deinit();
    play.steps(120, 6);
    play.step(.scripts, 40);
    try testing.expectEqual(play.history.hitchBack(0), play.hitch);
    play.step(.scripts, 30);
    try testing.expectEqual(null, play.hitch);
    play.steps(2, 6);
    play.made.pipelines = 2;
    play.step(.render, 90);
    play.steps(120, 6);
    try testing.expectEqual(1, play.history.hitch_total);
    const hitch = play.history.hitchBack(0).?;
    try testing.expectEqual(3, hitch.frames);
    try testing.expectApproxEqAbs(90, hitch.ms, 0.01);
    try testing.expectEqual(124, hitch.number);
    try testing.expectEqual(Kind.shader, hitch.what()[0].kind);

    // From here on it takes 40: slow, which the report's own words say.
    play.steps(2000, 40);
    try testing.expectEqual(2, play.history.hitch_total);
    try testing.expectApproxEqAbs(40, play.history.usualMs(false), 0.1);
}

test "a frame inside the budget is never a hitch, and nor is a small step over it" {
    var play = try Play.init();
    defer play.deinit();
    play.steps(100, 2);
    play.step(.scripts, 15);
    play.steps(100, 15);
    play.step(.scripts, 18);
    play.steps(10, 15);
    try testing.expectEqual(0, play.history.hitch_total);
}

test "a long run draws one frame in so many: a picture is held against pictures, and a step alone against steps" {
    var play = try Play.init();
    defer play.deinit();
    play.history.by_hand = true;
    // Each picture takes 20 ms, which is what the game is like.
    const Tenth = struct {
        fn played(game: *Play, count: usize) void {
            for (0..count) |_| {
                for (0..9) |_| game.step(.scripts, 2);
                game.step(.render, 20);
            }
        }
    };
    Tenth.played(&play, 60);
    try testing.expectEqual(0, play.history.hitch_total);

    play.step(.render, 60);
    Tenth.played(&play, 12);
    play.step(.scripts, 30);
    try testing.expectEqual(2, play.history.hitch_total);
    try testing.expectApproxEqAbs(20, play.history.hitchBack(1).?.usual_ms, 0.1);
    try testing.expectApproxEqAbs(2, play.history.hitchBack(0).?.usual_ms, 0.1);
}

test "the first frame after Play is kept and said to be that" {
    var play = try Play.init();
    defer play.deinit();
    play.again();
    play.step(.render, 300);
    play.steps(40, 7);
    play.step(.scripts, 60);
    play.steps(5, 7);
    // Stopped and played again half a second after a hitch: not one with it.
    play.again();
    play.step(.render, 120);
    try testing.expectEqual(3, play.history.hitch_total);
    try testing.expect(play.history.hitchBack(0).?.atStart());
    try testing.expect(!play.history.hitchBack(1).?.atStart());
    try testing.expect(play.history.hitchBack(2).?.atStart());
    // Paused and resumed is no start.
    play.steps(40, 7);
    play.log.record(.play_state, null, "", "{\"state\":\"playing\"}");
    play.step(.render, 120);
    try testing.expectEqual(4, play.history.hitch_total);
    try testing.expectEqual(0, play.history.hitchBack(0).?.what().len);
}

test "a level loaded after a frame's own time is part of that frame, once" {
    var play = try Play.init();
    defer play.deinit();
    play.steps(60, 5);
    var sample: perf.Sample = .{ .frame = 60, .tick_ns = ns(5) };
    play.end(&.{ .sample = &sample, .after_ns = ns(70) });
    try testing.expectApproxEqAbs(75, play.history.latest().?.cpuMs(), 0.01);
    play.steps(60, 5);
    // A window measures its whole frame, the load with it.
    sample.frame_ns = ns(80);
    play.end(&.{ .sample = &sample, .after_ns = ns(70) });
    try testing.expectApproxEqAbs(80, play.history.latest().?.cpuMs(), 0.01);
}

test "a picture the graphics card took long over is a hitch of its side" {
    var play = try Play.init();
    defer play.deinit();
    const sample: perf.Sample = .{ .tick_ns = ns(4) };
    for (0..60) |_| play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(6) } });
    try testing.expectEqual(@as(?f64, 6), play.history.latest().?.gpuMs());
    play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(55) } });
    const hitch = play.history.hitchBack(0).?;
    try testing.expect(hitch.on_gpu);
    try testing.expectApproxEqAbs(55, hitch.ms, 0.01);
    play.end(&.{ .sample = &sample });
    try testing.expectEqual(null, play.history.latest().?.gpuMs());
}

test "a frame is held up when what the game took of it would not have stood out" {
    var play = try Play.init();
    defer play.deinit();
    const history = play.history;
    const newest = frame_history.kept_columns - 1;
    play.steps(60, 6);
    play.shared(90, 80);
    const held = history.hitchBack(0).?;
    try testing.expect(held.held_up);
    try testing.expectApproxEqAbs(80, held.others_ms, 0.01);
    // The graph marks what the game did, and that is not it.
    try testing.expectApproxEqAbs(90, history.columnAt(newest).?.worstMs(), 0.01);
    try testing.expect(!history.columnAt(newest).?.hitch);
    // One of its own right after it is another, however much longer they had it.
    play.shared(90, 20);
    const own = history.hitchBack(0).?;
    try testing.expect(!own.held_up);
    try testing.expectEqual(2, history.hitch_total);
    try testing.expect(history.columnAt(newest).?.hitch);
    // Each goes on in its own, and a frame opens as the one it is the slowest of.
    play.shared(95, 80);
    play.shared(100, 20);
    try testing.expectEqual(2, history.hitch_total);
    try testing.expectEqual(.{ 62, 63 }, .{ held.place, own.place });
    try testing.expectEqual(held, history.hitchAt(held.place).?);
    try testing.expectEqual(own, history.hitchAt(own.place).?);

    // On a busy computer every frame is long, and the game's own part is held
    // against what it usually takes, not against what a frame does.
    for (0..2000) |_| play.shared(26, 20);
    play.shared(60, 20);
    try testing.expect(!history.hitchBack(0).?.held_up);
    for (0..60) |_| play.shared(26, 20);
    play.shared(60, 54);
    try testing.expect(history.hitchBack(0).?.held_up);
}

test "the graphics card does not wait for the processor: who has that holds up no picture" {
    var play = try Play.init();
    defer play.deinit();
    const sample: perf.Sample = .{ .tick_ns = ns(20), .others_ns = ns(19) };
    for (0..60) |_| play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(6) } });
    play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(55) } });
    const hitch = play.history.hitchBack(0).?;
    try testing.expect(hitch.on_gpu and !hitch.held_up);
    try testing.expectEqual(0, hitch.others_ms);
}

test "a picture that took long is not the game's doing when one with as much in it is quick" {
    var play = try Play.init();
    defer play.deinit();
    const history = play.history;
    const sample: perf.Sample = .{ .tick_ns = ns(3) };
    const usual: gpu_timings.Newest = .{ .ns = ns(6), .expected_ns = 6e6 };
    for (0..60) |_| play.end(&.{ .sample = &sample, .picture = usual });
    // Another program had the graphics card: the same picture, ten times as long.
    play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(60), .expected_ns = 6e6, .grew = .of("main"), .grew_ns = 54e6 } });
    const same = history.hitchBack(0).?;
    try testing.expect(same.held_up and same.on_gpu);
    try testing.expectApproxEqAbs(6, same.usual_picture_ms.?, 1e-9);
    try testing.expect(!history.columnAt(frame_history.kept_columns - 1).?.hitch);
    for (0..60) |_| play.end(&.{ .sample = &sample, .picture = usual });
    // Nine times as much in it: that is what such a picture takes.
    play.end(&.{ .sample = &sample, .picture = .{ .ns = ns(60), .expected_ns = 54e6, .grew = .of("point_shadow"), .grew_ns = 54e6 } });
    const fuller = history.hitchBack(0).?;
    try testing.expect(fuller.on_gpu and !fuller.held_up);
    try testing.expectEqualStrings("point_shadow", fuller.pass.slice());
    try testing.expectApproxEqAbs(54, fuller.pass_grew_ms, 1e-9);
    try testing.expect(history.columnAt(frame_history.kept_columns - 1).?.hitch);
    for (0..60) |_| play.end(&.{ .sample = &sample, .picture = usual });
    // The game itself took long in a frame the other program was there in: the
    // game's part is what is told.
    const long: perf.Sample = .{ .tick_ns = ns(50) };
    play.end(&.{ .sample = &long, .picture = .{ .ns = ns(60), .expected_ns = 6e6 } });
    const own = history.hitchBack(0).?;
    try testing.expect(!own.held_up and !own.on_gpu);
    try testing.expectApproxEqAbs(60, own.ms, 1e-9);
}

/// A frame of a run that takes 5 ms in all the others, and what it takes when
/// the run is played again.
const Twice = struct {
    frame: u64,
    once: f64,
    twice: f64,
    /// A shader was made in it: the second time that is there.
    made: bool = false,
};

fn playTwice(once: *Play, twice: *Play, slow: []const Twice) void {
    for (0..200) |frame| {
        const other = for (slow) |*one| {
            if (one.frame == frame) break one;
        } else null;
        if (other) |one| once.made.pipelines += @intFromBool(one.made);
        once.step(.physics, if (other) |one| one.once else 5);
        twice.step(.scripts, if (other) |one| one.twice else 5);
    }
}

test "a frame that stands out again when it is played again is the game's, and a quick one was held up" {
    const cases = [_]struct { slow: []const Twice, frame: u64, ms: f64, again_ms: ?f64 = null, system: perf.System = .physics }{
        .{ .slow = &.{.{ .frame = 100, .once = 70, .twice = 6 }}, .frame = 100, .ms = 70, .again_ms = 6 },
        // It took what the quicker of the two did, and that one says on what.
        .{ .slow = &.{.{ .frame = 100, .once = 70, .twice = 64 }}, .frame = 100, .ms = 64, .system = .scripts },
        .{ .slow = &.{.{ .frame = 100, .once = 60, .twice = 64 }}, .frame = 100, .ms = 60 },
        // Two close together are one stutter, and only the longer was held up.
        .{ .slow = &.{ .{ .frame = 100, .once = 40, .twice = 38 }, .{ .frame = 110, .once = 90, .twice = 5 } }, .frame = 100, .ms = 38, .system = .scripts },
        .{ .slow = &.{ .{ .frame = 100, .once = 40, .twice = 5 }, .{ .frame = 110, .once = 90, .twice = 5 } }, .frame = 110, .ms = 90, .again_ms = 5 },
        // What was made once is not made again.
        .{ .slow = &.{ .{ .frame = 100, .once = 40, .twice = 5, .made = true }, .{ .frame = 110, .once = 90, .twice = 5 } }, .frame = 100, .ms = 40 },
    };
    for (&cases, 0..) |*case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var once: Play = try .init();
        defer once.deinit();
        var twice: Play = try .init();
        defer twice.deinit();
        playTwice(&once, &twice, case.slow);
        try testing.expectEqual(1, once.history.hitch_total);
        const hitch = once.history.nextDoubt(0, null) orelse return error.NoDoubt;
        try testing.expectEqual(100, hitch.first_place);
        once.history.settle(hitch, twice.history, perf.default_budget_ms);
        try testing.expectEqual(case.again_ms != null, hitch.held_up);
        try testing.expectEqual(case.again_ms, hitch.again_ms);
        try testing.expectEqual(case.frame, hitch.number);
        try testing.expectEqual(case.frame, hitch.place);
        try testing.expectApproxEqAbs(case.ms, hitch.ms, 0.01);
        try testing.expectEqual(case.system, hitch.system);
        try testing.expectApproxEqAbs(5, hitch.usual_ms, 0.01);
        try testing.expectEqual(case.again_ms != null, once.history.heldUpIn(100, 1));
        try testing.expect(!once.history.heldUpIn(0, 100));
    }
}

test "a frame that was slow twice is held against the quicker of the two when it is played a third time" {
    for ([_]struct { twice: f64, third: f64, ms: f64, again_ms: ?f64 = null }{
        .{ .twice = 90, .third = 6, .ms = 70, .again_ms = 6 },
        .{ .twice = 64, .third = 6, .ms = 64, .again_ms = 6 },
        .{ .twice = 64, .third = 80, .ms = 64 },
        .{ .twice = 90, .third = 60, .ms = 60 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var once: Play = try .init();
        defer once.deinit();
        for ([_]f64{ case.twice, case.third }) |ms| {
            var again: Play = try .init();
            defer again.deinit();
            var first: Play = try .init();
            defer first.deinit();
            const slow = [_]Twice{.{ .frame = 100, .once = 70, .twice = ms }};
            playTwice(if (once.history.total == 0) &once else &first, &again, &slow);
            once.history.settle(once.history.nextDoubt(0, null) orelse return error.NoDoubt, again.history, perf.default_budget_ms);
        }
        const hitch = once.history.hitchBack(0).?;
        try testing.expectEqual(case.again_ms, hitch.again_ms);
        try testing.expectEqual(case.again_ms != null, hitch.held_up);
        try testing.expectApproxEqAbs(case.ms, hitch.ms, 0.01);
        // Who opens it reads the numbers of the same time.
        try testing.expectApproxEqAbs(case.ms, once.history.at(100).?.ms(), 0.01);
    }
}

test "only a stutter that nothing explains is in doubt, and one that was not played again stays as it was" {
    var once: Play = try .init();
    defer once.deinit();
    var twice: Play = try .init();
    defer twice.deinit();
    playTwice(&once, &twice, &.{ .{ .frame = 50, .once = 40, .twice = 5, .made = true }, .{ .frame = 100, .once = 70, .twice = 6 }, .{ .frame = 150, .once = 70, .twice = 6 } });
    const history = once.history;
    try testing.expectEqual(3, history.hitch_total);
    const second = history.nextDoubt(0, null).?;
    try testing.expectEqual(100, second.place);
    try testing.expectEqual(150, history.nextDoubt(101, null).?.place);
    try testing.expectEqual(null, history.nextDoubt(151, null));
    // One frame is asked for: the others are left alone.
    try testing.expectEqual(150, history.nextDoubt(0, 150).?.place);
    try testing.expectEqual(null, history.nextDoubt(0, 50));
    try testing.expectEqual(null, history.nextDoubt(0, 75));

    var short: Play = try .init();
    defer short.deinit();
    short.steps(60, 5);
    history.settle(second, short.history, perf.default_budget_ms);
    try testing.expect(!second.held_up);
    try testing.expectApproxEqAbs(70, second.ms, 0.01);
}

test "a game with more hitches than are kept is known to have more" {
    var play = try Play.init();
    defer play.deinit();
    const history = play.history;
    play.steps(60, 6);
    for (0..frame_history.kept_hitches) |_| {
        try testing.expect(!history.moreHitches(0));
        play.step(.scripts, 60);
        play.steps(40, 6);
    }
    try testing.expect(!history.moreHitches(0));
    play.step(.scripts, 60);
    try testing.expect(history.moreHitches(0));
    // Ten minutes later the last two are all there is of them, and what was
    // before the kept ones does not count any more.
    play.steps(frame_history.kept_frames - 60, 6);
    try testing.expect(history.hitchBack(1) != null and history.hitchBack(2) == null);
    try testing.expect(!history.moreHitches(0));
}

test "a stutter opens by its number, whatever was played after it" {
    var play = try Play.init();
    defer play.deinit();
    const history = play.history;
    play.steps(120, 6);
    play.step(.scripts, 60);
    play.steps(40, 6);
    try testing.expectEqual(120, history.placeOf(120));
    // Stop, Play, and past that number once more: nothing was slow in it.
    play.again();
    play.steps(200, 6);
    try testing.expectEqual(120, history.placeOf(120));
    try testing.expect(history.hitchAt(history.placeOf(120).?) != null);
    // A number that no stutter has is the newest frame's.
    try testing.expectEqual(161 + 121, history.placeOf(121));
    // The one told last is the one meant.
    play.again();
    play.steps(120, 6);
    play.step(.physics, 70);
    try testing.expectEqual(361 + 120, history.placeOf(120));
    try testing.expectEqual(null, history.placeOf(500));
}

test "what is told from a frame on leaves out what was before it" {
    var play = try Play.init();
    defer play.deinit();
    const history = play.history;
    play.steps(200, 6);
    play.step(.scripts, 60);
    play.steps(199, 6);
    try testing.expectApproxEqAbs(400.0 / 60.0, history.secondsSince(0), 0.05);
    try testing.expectApproxEqAbs(150.0 / 60.0, history.secondsSince(250), 0.05);
    const whole = try history.slowestSince(testing.allocator, 0);
    defer testing.allocator.free(whole);
    try testing.expectEqual(4, whole.len);
    for (whole, [_]f64{ 6, 60, 6, 6 }) |slowest, expected| try testing.expectApproxEqAbs(expected, slowest, 0.01);
    // From the frame after it: two seconds, and what is left of a third.
    const later = try history.slowestSince(testing.allocator, 201);
    defer testing.allocator.free(later);
    try testing.expectEqual(2, later.len);
    for (later) |slowest| try testing.expectApproxEqAbs(6, slowest, 0.01);
    try testing.expectEqual(0, (try history.slowestSince(testing.allocator, history.total)).len);
    for (0..frame_history.kept_hitches) |_| {
        play.step(.scripts, 60);
        play.steps(40, 6);
    }
    try testing.expect(history.moreHitches(0));
    // Every one since then is kept.
    try testing.expect(!history.moreHitches(401));
}

test "ten minutes are kept in little room, and a frame of them opens by its place" {
    try testing.expect(@sizeOf(History) + frame_history.kept_frames * @sizeOf(frame_history.Frame) <= 1340 << 10);
    var play = try Play.init();
    defer play.deinit();
    play.steps(1000, 7);
    play.step(.physics, 50);
    const slow = play.history.hitchBack(0).?.place;
    try testing.expectEqual(1000, slow);
    try testing.expectApproxEqAbs(50, play.history.at(slow).?.systemMs(.physics), 0.01);
    try testing.expectEqual(slow, play.history.hitchAt(slow).?.place);
    try testing.expectEqual(null, play.history.hitchAt(slow - 200));
    // The newest column has it, the one before it does not.
    const newest = frame_history.kept_columns - 1;
    try testing.expect(play.history.columnAt(newest).?.hitch);
    try testing.expectEqual(slow, play.history.columnAt(newest).?.place);
    try testing.expectApproxEqAbs(7, play.history.columnAt(newest - 1).?.worstMs(), 0.01);
    try testing.expectEqual(null, play.history.columnAt(0));

    play.steps(frame_history.kept_frames - 1, 7);
    try testing.expectEqual(slow, play.history.first());
    try testing.expectApproxEqAbs(600, play.history.secondsAgo(slow), 0.2);
    play.steps(1, 7);
    try testing.expectEqual(null, play.history.at(slow));
    try testing.expectEqual(null, play.history.hitchBack(0));
    try testing.expectApproxEqAbs(600, play.history.secondsSince(0), 0.2);
}

test "a name that is too long is cut where nobody misses it, and says so" {
    const Name = frame_history.Name;
    // A file: the folders it is in, from one of them on.
    const path = "assets/characters/the_guard_of_the_northern_gate/behaviour_when_somebody_comes_near/and_then_leaves/textures/scratched/base_color.png";
    const end = "/behaviour_when_somebody_comes_near/and_then_leaves/textures/scratched/base_color.png";
    try testing.expectEqualStrings("…/the_guard_of_the_northern_gate" ++ end, Name.ofFile(path).slice());
    try testing.expectEqualStrings(path[7..], Name.ofFile(path[7..]).slice());
    // As much of a file's own name as there is room for.
    const long: [80][2]u8 = @splat("ж".*);
    const letters = std.mem.asBytes(&long);
    const file = Name.ofFile("assets/" ++ letters ++ ".png");
    try testing.expectEqualStrings("…" ++ letters[0..120] ++ ".png", file.slice());
    // Anything else by how it begins, whole letters only.
    try testing.expectEqualStrings(letters[0..124] ++ "…", Name.of(letters).slice());
    try testing.expectEqualStrings("x" ++ letters[0..124] ++ "…", Name.of("x" ++ letters).slice());
    try testing.expectEqualStrings(letters[0..Name.most], Name.of(letters[0..Name.most]).slice());
    for ([_][]const u8{ "", "Door", "Дверь" }) |name| {
        try testing.expectEqualStrings(name, Name.of(name).slice());
        try testing.expectEqualStrings(name, Name.ofFile(name).slice());
    }
}

test "who was made in a long frame is told with whole letters" {
    var play = try Play.init();
    defer play.deinit();
    const long: [40][2]u8 = @splat("ж".*);
    const letters = std.mem.asBytes(&long);
    play.steps(100, 5);
    for (0..32) |_| play.log.record(.spawn, 9, "x" ++ letters, "");
    play.step(.behaviours, 60);
    const what = play.history.hitchBack(0).?.what();
    try testing.expectEqual(1, what.len);
    try testing.expectEqualStrings("x" ++ letters[0..46] ++ "…", what[0].name.slice());
}
