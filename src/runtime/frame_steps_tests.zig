//! **A game window's frame on a slow game** (`frame_steps.zig`, docs/RENDERING.md
//! -> "Smooth motion", docs/TESTING.md -> "The perf monitor"). Every session here
//! is timed on a virtual clock that advances with the Lua it has run (fifty
//! nanoseconds an instruction, as in `ops/perf_ops_tests.zig`), so a step's cost
//! is exact on any machine.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const harness = @import("../harness/harness.zig");
const frame_steps = @import("frame_steps.zig");
const input_map = @import("input_map.zig");
const api = @import("../ops/api.zig");
const player_ops = @import("../ops/player_ops.zig");
const behaviour = @import("../project/behaviour.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const perf = harness.perf;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const ns_per_instruction: i96 = 50;

/// About 25 ms of Lua a step on that clock: more than a step's 16.7 ms.
const heavy_source =
    \\function on_update(self, dt)
    \\  local total = 0
    \\  for i = 1, 250000 do total = total + i end
    \\end
;

/// About 5 ms a step: four of them make a 20 ms frame.
const medium_source =
    \\function on_update(self, dt)
    \\  local total = 0
    \\  for i = 1, 50000 do total = total + i end
    \\end
;

/// A handful of instructions a step.
const light_source =
    \\function on_update(self, dt)
    \\  self.state.t = (self.state.t or 0) + dt
    \\end
;

const LuaClock = struct {
    session: *const Session,

    fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        const scripts = self.session.scripts orelse return 0;
        return @as(i96, @intCast(scripts.instructions_total)) * ns_per_instruction;
    }
};

/// An empty project with one scripted entity, playing, timed on the Lua clock.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    clock: *LuaClock,

    fn init(source: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "steps", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const clock = try allocator.create(LuaClock);
        clock.* = .{ .session = session };
        session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = LuaClock.read } });
        const fixture = Fixture{ .tmp = tmp, .root = root, .session = session, .clock = clock };
        const path = try std.fs.path.join(allocator, &.{ root, "scripts", "game.lua" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        _ = try session.ops().spawn(.{ .name = "Game", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/game.lua\"}}" });
        try session.ops().setPlayState(.playing);
        // The first step loads the script; the frames below are the steady game.
        session.tick(Session.fixed_dt);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.session.setPerfClock(null);
        self.session.deinit();
        allocator.destroy(self.clock);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn now(self: *const Fixture) i96 {
        return self.session.perfClock().now();
    }
};

test "a frame whose steps cost more than a step's time runs one of them, not fourteen" {
    // The 100,000-sprite bunnymark: each step took ~26 ms, so a frame owed the
    // whole 0.25 s the accumulator keeps after a stall — fourteen steps, 0.36 s
    // of work that made the next frame owe as much again, frame after frame.
    var fixture = try Fixture.init(heavy_source);
    defer fixture.deinit();
    var accumulator: f64 = 0;
    var simulated: f64 = 0;
    const started = fixture.now();
    const stepped = frame_steps.run(fixture.session, 0.25, &accumulator, &simulated, null);
    const spent_ms = @as(f64, @floatFromInt(fixture.now() - started)) / std.time.ns_per_ms;
    if (stepped.steps != 1) {
        std.debug.print("the frame ran {d} steps ({d:.0} ms of work for 250 ms owed)\n", .{ stepped.steps, spent_ms });
        return error.TestUnexpectedResult;
    }
    // What it could not run is dropped: the game slows down instead of
    // owing the next frame the same again. Less than a step is kept, which is
    // where between two steps the frame draws.
    try expect(accumulator >= 0 and accumulator < Session.fixed_dt);
    try expectEqual(Session.fixed_dt, @as(f32, @floatCast(simulated)));
}

test "a frame of cheap steps still catches up on a stall whole" {
    var fixture = try Fixture.init(light_source);
    defer fixture.deinit();
    var accumulator: f64 = 0;
    var simulated: f64 = 0;
    const stepped = frame_steps.run(fixture.session, 0.25, &accumulator, &simulated, null);
    // 0.25 s is just short of fifteen f32 steps.
    try expectEqual(@as(u32, 14), stepped.steps);
    try expect(accumulator < Session.fixed_dt);
}

test "the window plays at the player's own speed and a script's, as the editor and the browser do" {
    var fixture = try Fixture.init(light_source);
    defer fixture.deinit();
    const session = fixture.session;
    const rows = [_]struct { player: f32 = 1, script: f32 = 1, menu: bool = false, steps: f64 }{
        .{ .steps = 60 },
        .{ .player = 0.5, .steps = 30 },
        .{ .script = 0.25, .steps = 15 },
        .{ .player = 0.75, .script = 2, .steps = 90 },
        // A menu answers at the person's speed.
        .{ .player = 0.5, .script = 0.25, .menu = true, .steps = 60 },
    };
    for (rows) |row| {
        player_ops.setOption(session, 1, .game_speed, row.player);
        session.time_scale = row.script;
        if (row.menu) try session.showScreenNamed("accessibility", false);
        var accumulator: f64 = 0;
        var simulated: f64 = 0;
        var window: u32 = 0;
        var others: u32 = 0;
        for (0..120) |_| window += frame_steps.run(session, 1.0 / 60.0, &accumulator, &simulated, null).steps;
        for (0..120) |_| others += session.advance(1.0 / 60.0);
        errdefer std.debug.print("speed {d}, scale {d}: {d} steps in two seconds in the window, {d} elsewhere\n", .{ row.player, row.script, window, others });
        // Two seconds, a step more or less for what the row before left over.
        try std.testing.expectApproxEqAbs(row.steps * 2, @as(f64, @floatFromInt(window)), 1);
        try std.testing.expectApproxEqAbs(row.steps * 2, @as(f64, @floatFromInt(others)), 1);
    }
}

test "behaviour slow_motion_in_window: a game of 1.0.0 goes at one speed in its own window whatever a script asks, as it did, and slower once that is on" {
    var fixture = try Fixture.init(light_source);
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.stopped);
    try session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
    for ([_]?[]const u8{ null, "{\"slow_motion_in_window\":true}" }, [_]f64{ 120, 30 }) |block, in_window| {
        if (block) |said| try session.project.setManifestKey(allocator, behaviour.key, said);
        try session.ops().setPlayState(.playing);
        session.time_scale = 0.25;
        // Two seconds; what the player asks for counts in any game.
        for ([_]f32{ 1, 0.5 }) |player| {
            player_ops.setOption(session, 1, .game_speed, player);
            var accumulator: f64 = 0;
            var simulated: f64 = 0;
            var window: u32 = 0;
            var others: u32 = 0;
            for (0..120) |_| window += frame_steps.run(session, 1.0 / 60.0, &accumulator, &simulated, null).steps;
            for (0..120) |_| others += session.advance(1.0 / 60.0);
            errdefer std.debug.print("{s}, the player's {d}: {d} steps in two seconds in the window, {d} elsewhere\n", .{ block orelse "no block", player, window, others });
            try std.testing.expectApproxEqAbs(in_window * player, @as(f64, @floatFromInt(window)), 1);
            try std.testing.expectApproxEqAbs(30 * player, @as(f64, @floatFromInt(others)), 1);
        }
        player_ops.setOption(session, 1, .game_speed, 1);
        try session.ops().setPlayState(.stopped);
    }
}

test "behaviour even_mouse_look: in its own window a game of 1.0.0 turns the view less the faster the screen, as it did, and as far on every one once that is on" {
    // Half a second of a hand that moves 600 pixels a second is 15 full deflections.
    const Case = struct { engine: ?[]const u8 = null, block: ?[]const u8 = null, at: [3]f32 };
    for ([_]Case{
        .{ .at = .{ 15, 15, 15 } },
        .{ .engine = "\"1.0.0\"", .at = .{ 30, 15, 6.25 } },
        .{ .engine = "\"1.0.0\"", .block = "{\"even_mouse_look\":true}", .at = .{ 15, 15, 15 } },
    }) |case| {
        var fixture = try Fixture.init(light_source);
        defer fixture.deinit();
        const session = fixture.session;
        try session.ops().setPlayState(.stopped);
        if (case.engine) |version| try session.project.setManifestKey(allocator, "engine", version);
        if (case.block) |said| try session.project.setManifestKey(allocator, behaviour.key, said);
        try session.ops().setPlayState(.playing);
        for ([_]u32{ 30, 60, 144 }, case.at) |rate, wanted| {
            const turned = turnedAt(session, rate);
            std.testing.expectApproxEqAbs(wanted, turned, 1.05) catch |err| {
                std.debug.print("engine {s}, {s}, at {d} pictures a second: {d:.2} deflections\n", .{ case.engine orelse "this one", case.block orelse "no block", rate, turned });
                return err;
            };
        }
    }
}

test "the same movement of the mouse turns the view as far on a computer too slow for the game" {
    // A step costs more than the time it simulates, so a picture that owes two steps runs one of them.
    var fixture = try Fixture.init(heavy_source);
    defer fixture.deinit();
    // As on a fast one: 15 full deflections, less what the last picture still holds back.
    try std.testing.expectApproxEqAbs(@as(f32, 15), turnedAt(fixture.session, 30), 1.5);
}

/// How far half a second of a hand that moves 600 pixels a second turns the view, on a screen of
/// `rate` pictures a second: each picture as `standalone.zig` plays it, without its window.
fn turnedAt(session: *Session, rate: u32) f32 {
    var look: input_map.Look = .{};
    var accumulator: f64 = 0;
    var simulated: f64 = 0;
    var turned: f32 = 0;
    const interval = 1.0 / @as(f64, @floatFromInt(rate));
    for (0..rate / 2) |_| {
        var held: input_map.HostInput = .{};
        look.into(&held, .{ 600.0 / @as(f32, @floatFromInt(rate)), 0 }, frame_steps.due(session, accumulator, interval), session.even_look);
        const steps = frame_steps.run(session, interval, &accumulator, &simulated, null).steps;
        look.stepped(steps);
        turned += held.axis("mousedx") * @as(f32, @floatFromInt(steps));
    }
    return turned;
}

/// A second of frames that each owe `steps` steps, measured as a window host
/// measures them, and the warnings they raised.
fn playFrames(fixture: *Fixture, frames: usize, steps: u32) !api.PerfResult {
    var simulated: f64 = 0;
    for (0..frames) |_| {
        fixture.session.beginHostFrame();
        const started = fixture.now();
        var accumulator: f64 = 0;
        _ = frame_steps.run(fixture.session, @as(f64, @floatFromInt(steps)) * Session.fixed_dt + 0.001, &accumulator, &simulated, null);
        fixture.session.endHostFrame(@intCast(fixture.now() - started), 0);
    }
    return fixture.session.ops().getPerf(allocator);
}

test "a frame of four 5 ms steps is one 20 ms frame to the perf monitor, and it warns" {
    // Each step alone is under the 16.6 ms budget; the picture still comes
    // every 20 ms. The monitor used to judge steps, so it never warned.
    var fixture = try Fixture.init(medium_source);
    defer fixture.deinit();
    const result = try playFrames(&fixture, perf.window_frames, 4);
    defer Session.freePerfResult(allocator, result);
    if (result.warnings.len != 1) {
        std.debug.print("{d} warnings over {d} frames of four 5 ms steps (the newest frame: {d:.1} ms)\n", .{
            result.warnings.len,
            perf.window_frames,
            if (fixture.session.perf.latest()) |newest| newest.costMs() else 0,
        });
        return error.TestUnexpectedResult;
    }
    const warning = result.warnings[0];
    try expect(warning.frame_ms > 19 and warning.frame_ms < 21);
    try expect(std.mem.indexOf(u8, warning.summary, "scripts went over the 16.6 ms budget") != null);
    try expectEqual(@as(u32, 4), fixture.session.perf.latest().?.steps);
}

test "three 5 ms steps a frame stay under the budget" {
    var fixture = try Fixture.init(medium_source);
    defer fixture.deinit();
    const result = try playFrames(&fixture, perf.window_frames * 2, 3);
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(usize, 0), result.warnings.len);
    try expectEqual(@as(u32, 0), result.over_budget_frames);
}

/// A clock that charges a millisecond for each of the motion record's two
/// copies of the world (`smooth_motion.Motion.beginStep`, `endStep`), and
/// nothing else: what a step measures is then how many of them it timed.
const MotionClock = struct {
    session: *const Session,

    fn read(ctx: *anyopaque) i96 {
        const self: *MotionClock = @ptrCast(@alignCast(ctx));
        const motion = &self.session.motion;
        const copies: i96 = @as(i96, motion.stamp) * 2 - @intFromBool(motion.phase == .begun);
        return copies * std.time.ns_per_ms;
    }
};

test "a step's time counts the whole step: the motion record's copies, before and after it" {
    // A window host draws between steps, so every step copies where the
    // world stands before and after it — 100,000 sprites twice, outside the
    // span the step timed (2026-12-08).
    var fixture = try Fixture.init(light_source);
    defer fixture.deinit();
    var clock = MotionClock{ .session = fixture.session };
    fixture.session.setPerfClock(.{ .virtual = .{ .ctx = &clock, .read = MotionClock.read } });
    defer fixture.session.setPerfClock(.{ .virtual = .{ .ctx = fixture.clock, .read = LuaClock.read } });
    fixture.session.present_smoothly = true;
    fixture.session.tick(Session.fixed_dt);
    fixture.session.tick(Session.fixed_dt);
    const newest = fixture.session.perf.latest().?;
    if (newest.tick_ns != 2 * std.time.ns_per_ms) {
        std.debug.print("the step timed {d} ms of its 2 ms\n", .{newest.tick_ns / std.time.ns_per_ms});
        return error.TestUnexpectedResult;
    }
}
