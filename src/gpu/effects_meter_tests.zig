//! What a picture's effects take is measured on the graphics card, and what
//! does not fit the budget is drawn with less.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const look_at = @import("../effects/look_at.zig");
const headless = @import("headless.zig");
const budget = @import("../effects/budget.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");
const ops_mod = @import("../ops/ops.zig");
const params = @import("../effects/params.zig");
const world_effects = @import("world_effects.zig");
const Meter = @import("effects_meter.zig").Meter;

const testing = std.testing;
const allocator = testing.allocator;

/// A cloud the camera stands before: a few hundred large puffs.
const cloud =
    \\{"length": 2, "loop": true, "warm": 2,
    \\ "emitters": [{"name": "puffs", "rate": 150, "life": 2, "size": 2.5, "shape": {"kind": "box", "size": [3, 2, 1]}, "speed": 0,
    \\   "offset": [0, 1.2, 0], "color": "#80808040", "lit": 0, "sprite": "soft"}]}
;

fn drawn(studio: *const Studio) f32 {
    var sum: f32 = 0;
    for (studio.renderer.effect_draw.wishes.items) |*one| sum += one.drawn().pixels;
    return sum;
}

test "effects: a scene that asks for more than its budget is drawn with less, and in full once it asks for less" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("cloud", cloud);
    var handles: [6]u64 = undefined;
    for (&handles, 0..) |*handle, number| handle.* = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 0, -0.3 * @as(f32, @floatFromInt(number)) } } });
    studio.run(4);
    const own = &studio.renderer.effect_draw;
    // (At half the resolution all of it would cost a third, and how fast the
    // graphics card is with others at work on it is another test's.)
    own.halving = .never;
    own.meter.clock.cannot = true;
    try studio.frame(320, 200);
    const asked = drawn(&studio);
    try testing.expectEqual(@as(f32, 1), own.meter.level);
    try testing.expectEqual(@as(u32, 6), studio.system.costs.drawn);
    try testing.expectEqualStrings("cloud", studio.system.costs.rows[0].slice());
    try testing.expectEqual(@as(u32, 6), studio.system.costs.rows[0].count);
    errdefer {
        var words: std.Io.Writer.Allocating = .init(allocator);
        defer words.deinit();
        studio.system.costs.write(&words.writer) catch {};
        std.debug.print("asked {d}, drawn {d}, level {d}, {s}\n", .{ asked, drawn(&studio), own.meter.level, words.written() });
    }
    // A third of what it takes.
    studio.system.budget_ms = studio.system.costs.ms / 3;
    for (0..3) |_| {
        studio.run(1);
        try studio.frame(320, 200);
    }
    try testing.expect(own.meter.level < 0.6);
    try testing.expect(drawn(&studio) < 0.5 * asked);
    try testing.expect(studio.system.costs.ms <= studio.system.budget_ms * 1.02);
    // Who plays is the game's: nobody was stopped for it.
    for (handles) |handle| try testing.expect(studio.system.playing(handle));
    // A picture somebody looks at by itself has everything in it.
    const pixels = try studio.picture(320, 200);
    defer allocator.free(pixels);
    try testing.expect(drawn(&studio) > 0.9 * asked);
    // Fewer play: all of each comes back, little by little.
    for (handles[1..]) |handle| _ = studio.system.stop(handle, .now);
    studio.system.budget_ms *= 2;
    const before = own.meter.level;
    studio.run(1);
    try studio.frame(320, 200);
    try testing.expect(own.meter.level <= before + 0.03);
    for (0..60) |_| {
        studio.run(1);
        try studio.frame(320, 200);
    }
    try testing.expectEqual(@as(f32, 1), own.meter.level);
}

test "effects: their passes are timed in one picture out of a few" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("cloud", cloud);
    // (Three of them, all of every one: a picture that takes a fast card next
    // to nothing says nothing of it.)
    for (0..3) |number| _ = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 0, -0.3 * @as(f32, @floatFromInt(number)) } } });
    studio.renderer.effect_draw.halving = .never;
    const meter = &studio.renderer.effect_draw.meter;
    for (0..40) |_| {
        studio.run(1);
        try studio.frame(320, 200);
        studio.wait();
    }
    // (A device that cannot time a pass guesses.)
    if (meter.clock.cannot) return error.SkipZigTest;
    // Passes are no longer than their picture, whichever way a GPU lays them
    // over each other.
    const last = &meter.clock.timers.?.latest_frame;
    var sum: u64 = 0;
    for (last.slice()) |*pass| sum += pass.ns;
    if (last.span_ns) |span| try testing.expect(sum <= span + last.count);
    errdefer std.debug.print("drawing was measured {d} times, {d} of a middling card's time\n", .{ meter.rates.drawing.measured, meter.rates.drawing.now });
    try testing.expect(meter.times > 1);
    try testing.expect(meter.rates.drawing.measured > 1);
    try testing.expect(studio.system.costs.measured);
    // While it hurries every one is, and then one out of a few again.
    var times: [2]u32 = undefined;
    for (&times) |*count| {
        meter.hurry = if (count == &times[0]) budget.Pace.kept else 0;
        const before = meter.times;
        for (0..budget.Pace.kept) |_| {
            studio.run(1);
            try studio.frame(320, 200);
            studio.wait();
        }
        count.* = meter.times - before;
    }
    errdefer std.debug.print("timed {any} of {d} pictures\n", .{ times, budget.Pace.kept });
    try testing.expect(times[0] >= budget.Pace.kept - 2 and times[1] <= 3);
}

test "effects: a pass that begins while the one before it is still at work takes no longer for it" {
    const load: budget.Load = .{ .pixels = 20e6 };
    var meter: Meter = .{};
    defer meter.deinit();
    const own: u64 = @intFromFloat(meter.rates.of(&load));
    // An Apple GPU works on the corners of all that comes behind `main` while
    // it still shades that.
    const Ran = struct { name: []const u8, start: u64, end: u64 };
    const main_done = 9_000_000;
    const all = [_]Ran{
        .{ .name = "sun_shadow", .start = 1_000, .end = 500_000 },
        .{ .name = "main", .start = 20_000, .end = main_done },
        .{ .name = "effects", .start = 30_000, .end = main_done + own },
        .{ .name = "hud", .start = 40_000, .end = main_done + own + 20_000 },
    };
    var frame: gpu_timings.Frame = .{};
    var spans: [all.len]gpu_timings.Stamps = undefined;
    for (all, 0..) |ran, index| {
        spans[index] = .{ .start = ran.start, .end = ran.end };
        frame.add(.of(ran.name), gpu_timings.added(spans[0 .. index + 1]), 0);
    }
    for (0..budget.Pace.kept) |_| meter.learn(&load, &frame);
    errdefer std.debug.print("drawing is thought to take {d} times as long as it does\n", .{meter.rates.drawing.now});
    try testing.expectApproxEqRel(@as(f32, 1), meter.rates.drawing.now, 0.01);
}

test "effects: what takes much longer than was thought is timed in every picture until it is known" {
    const load: budget.Load = .{ .pixels = 20e6 };
    var meter: Meter = .{};
    defer meter.deinit();
    const own = meter.rates.of(&load);
    meter.limit = 1.5 * own;
    const Turn = struct { slow: f32, hurries: bool };
    for ([_]Turn{
        .{ .slow = 1, .hurries = false },   .{ .slow = 1.1, .hurries = false }, .{ .slow = 1, .hurries = false },
        // Longer, but there is room for it. Then there is none.
        .{ .slow = 1.4, .hurries = false }, .{ .slow = 4, .hurries = true },    .{ .slow = 0.5, .hurries = false },
    }) |turn| {
        meter.hurry = 0;
        var frame: gpu_timings.Frame = .{};
        frame.add(.of("effects"), @intFromFloat(turn.slow * own), 0);
        meter.learn(&load, &frame);
        errdefer std.debug.print("{d} times as long: {d} pictures to the next time\n", .{ turn.slow, meter.pause(&load) });
        if (meter.times >= 3) try testing.expectEqual(turn.hurries, meter.pause(&load) == 1);
    }
    // Less than it was held to take matters when something is left out for it.
    meter.hurry = 0;
    meter.level = 0.4;
    var frame: gpu_timings.Frame = .{};
    frame.add(.of("effects"), @intFromFloat(0.5 * own), 0);
    meter.learn(&load, &frame);
    try testing.expectEqual(@as(u32, 1), meter.pause(&load));
}

/// A host whose timers answer three pictures later, on a card that takes twice
/// as long as a middling one to draw and three times as long for air.
const Host = struct {
    took: [3]gpu_timings.Frame = @splat(.{}),

    const card: budget.Rates = .{ .drawing = .{ .now = 2 }, .air = .{ .now = 3 } };

    /// Picture `number`: on a fast screen air moves in every second one, and
    /// boxes of it take turns. `times`: the host times this one.
    fn picture(self: *Host, meter: *Meter, number: usize, times: bool) !void {
        const cells: usize = ([_]usize{ 0, 300_000, 0, 700_000 })[number % 4];
        const pixels: f32 = if (number % 8 < 4) 10e6 else 30e6;
        const slot = &self.took[number % self.took.len];
        meter.start(allocator, null, null, &.{ .pixels = pixels, .cells = 500_000 }, if (times) .{ .number = number, .newest = slot } else null);
        meter.stepped(cells, 400_000);
        meter.stop();
        const drawing = &meter.rates.drawing;
        const air = &meter.rates.air;
        errdefer std.debug.print("picture {d}: drawing {d} after {d} times, air {d} after {d}\n", .{ number, drawing.now, drawing.measured, air.now, air.measured });
        if (drawing.measured > 2) try testing.expectApproxEqRel(@as(f32, 2), drawing.now, 0.01);
        if (air.measured > 2) try testing.expectApproxEqRel(@as(f32, 3), air.now, 0.01);
        if (!times) return;
        slot.* = .{ .number = number };
        slot.add(.of("effects"), @intFromFloat(card.of(&.{ .pixels = pixels })), 0);
        slot.add(.of("effects fluid"), @intFromFloat(card.of(&.{ .cells = @floatFromInt(cells) })), 0);
        slot.add(.of("effects air light"), @intFromFloat(card.of(&.{ .lit = 400_000 })), 0);
    }
};

test "effects: what a host's timers say pictures later is laid to the picture it is of, once" {
    var meter: Meter = .{};
    defer meter.deinit();
    var host: Host = .{};
    for (1..40) |number| try host.picture(&meter, number, true);
    try testing.expectEqual(@as(u32, 36), meter.times);
    try testing.expectEqual(@as(u32, 36), meter.rates.air.measured);
    // No other answer comes: the last one says nothing new.
    for (40..60) |number| {
        meter.start(allocator, null, null, &.{ .pixels = 20e6 }, .{ .number = number, .newest = &host.took[0] });
        meter.stop();
    }
    try testing.expectEqual(@as(u32, 37), meter.times);
}

test "effects: a host whose timers leave out a picture now and then goes on being heard, until it times none" {
    var meter: Meter = .{};
    defer meter.deinit();
    // (Its own timers are for later: this device has none.)
    meter.clock.cannot = true;
    var host: Host = .{};
    // All four of a host's answers are on their way when the card is far
    // behind: one picture in five is not timed.
    for (1..41) |number| try host.picture(&meter, number, number % 5 != 0);
    try testing.expectEqual(@as(u32, 29), meter.times);
    // Once it is gone the meter times pictures by itself again.
    try testing.expect(meter.hosted);
    for (41..60) |number| try host.picture(&meter, number, false);
    try testing.expect(!meter.hosted);
    try testing.expectEqual(@as(u32, 29), meter.times);
}

/// Smoke that rises before the wall, and a fire beside it.
const smoke =
    \\{"length": 4, "loop": true, "warm": 4,
    \\ "emitters": [{"name": "puffs", "rate": 40, "life": 3.5, "size": [1, 1.4], "size_over_life": [0.5, 1, 1.6], "shape": {"kind": "disc", "radius": 0.4}, "speed": 0.7, "spread": 12,
    \\   "color": ["#30302c00", "#30302ca0", "#403c3800"], "lit": 1, "sprite": "smoke", "soft": 0.3}]}
;

test "effects: drawn with a third or a tenth of its particles, smoke still is as large and about as thick" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    const width = 480;
    const height = 300;
    const bare = try studio.picture(width, height);
    defer allocator.free(bare);
    try studio.put("smoke", smoke);
    _ = try studio.play(&.{ .name = "smoke" });
    studio.run(30);
    const own = &studio.renderer.effect_draw;
    own.halving = .never;
    own.meter.clock.cannot = true;
    const whole = try studio.seen(width, height);
    defer allocator.free(whole);
    look_at.save(allocator, "thinned-1", whole, width, height);
    const base = own.meter.rates.of(&own.base) / 1e6;
    const cost = studio.system.costs.ms - base;
    const there = apart(bare, whole);
    for ([_]f32{ 0.36, 0.12 }) |share| {
        // (Each is larger, so what it takes goes down less than their number.)
        studio.system.budget_ms = base + cost * std.math.pow(f32, share, 0.75) * 1.05;
        const thin = try studio.seen(width, height);
        defer allocator.free(thin);
        errdefer std.debug.print("share {d}: level {d}, there {d}, off {d}, thin {d}\n", .{ share, own.meter.level, there, apart(whole, thin), apart(bare, thin) });
        look_at.save(allocator, if (share > 0.2) "thinned-2" else "thinned-3", thin, width, height);
        try testing.expect(own.meter.level < 1.4 * share);
        // As much of the wall is hidden, to a fifth of it.
        try testing.expectApproxEqRel(there, apart(bare, thin), 0.2);
    }
}

/// How many pixels `text` is thought to take, once it goes on evenly.
fn thoughtOf(text: []const u8) !f32 {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    try studio.put("it", text);
    _ = try studio.play(&.{ .name = "it" });
    studio.run(240);
    try studio.frame(320, 180);
    return studio.renderer.effect_draw.wishes.items[0].load.pixels;
}

test "effects: what other particles start counts by how many of it live, not by the room that is kept for it" {
    const alone = try thoughtOf(
        \\{"length": 2, "loop": true, "emitters": [
        \\  {"name": "puffs", "rate": 100, "life": 0.5, "shape": {"kind": "box", "size": [3, 2, 1]}, "offset": [0, 1.2, 0], "size": 0.6, "sprite": "soft"}]}
    );
    // The same puffs, each from the end of a speck nobody sees.
    const started = try thoughtOf(
        \\{"length": 2, "loop": true, "emitters": [
        \\  {"name": "specks", "rate": 100, "life": 2, "shape": {"kind": "box", "size": [3, 2, 1]}, "offset": [0, 1.2, 0], "size": 0.001, "sprite": "soft"},
        \\  {"name": "puffs", "parent": {"emitter": "specks", "on": "death", "count": 1}, "life": 0.5, "size": 0.6, "sprite": "soft"}]}
    );
    errdefer std.debug.print("alone {d} pixels, started {d}\n", .{ alone, started });
    try testing.expect(alone > 1000);
    try testing.expect(started > 0.6 * alone and started < 1.6 * alone);
}

test "effects: the places the card goes through count, whether something lives in them or not, and so does each emitter" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    try studio.put("sparks",
        \\{"length": 2, "loop": true, "emitters": [
        \\  {"name": "sparks", "burst": 300, "burst_every": 1, "life": [0.1, 0.8], "size": 0.05},
        \\  {"name": "glow", "rate": 20, "life": 1, "size": 0.5}]}
    );
    _ = try studio.play(&.{ .name = "sparks" });
    studio.run(90);
    try studio.frame(320, 180);
    studio.run(1);
    try studio.frame(320, 180);
    const own = &studio.renderer.effect_draw;
    const work = &studio.system.costs.work;
    const went: f32 = @floatFromInt(own.simulation.counts.places_run);
    errdefer std.debug.print("the card went through {d} places, {d} counted for {d} particles of {d} emitters\n", .{ went, work.places, work.particles, work.emitters });
    try testing.expectApproxEqAbs(went, work.places, 2 * params.block_size);
    try testing.expect(work.particles > 0 and work.particles < 0.8 * work.places);
    try testing.expectEqual(@as(f32, 2), work.emitters);
    // And what the passes take with none at all.
    try testing.expectEqual(@as(f32, world_effects.no_emitters), own.base.emitters);
}

test "effects: a bench names the effects it drew and what they took, and nothing when there are none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, testing.io, root);
    defer session.deinit();
    var renderer = try headless.SessionRenderer.initOn(allocator, try headless.sharedDevice(), root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());
    const ops = session.ops();
    {
        const none = try ops.bench(allocator, .{ .frames = 2, .render_width = 160, .render_height = 90 });
        defer ops_mod.Session.freeBenchResult(allocator, none);
        try testing.expect(!none.effects.any());
    }
    for ([_][]const u8{ "One", "Two" }) |name| _ = try ops.spawn(.{ .name = name, .components_json = "{\"Transform\":{},\"Effect\":{\"effect\":\"smoke\"}}" });
    const result = try ops.bench(allocator, .{ .frames = 12, .render_width = 160, .render_height = 90 });
    defer ops_mod.Session.freeBenchResult(allocator, result);
    try testing.expectEqual(@as(usize, 1), result.effects.slice().len);
    const row = &result.effects.slice()[0];
    try testing.expectEqualStrings("smoke", row.slice());
    try testing.expectEqual(@as(u32, 2), row.count);
    try testing.expect(row.ms > 0 and row.ms <= result.effects.ms);
    try testing.expectApproxEqAbs(@as(f32, 4.15), result.effects.budget_ms, 1e-3);
}

fn apart(left: []const u8, right: []const u8) f64 {
    var sum: u64 = 0;
    for (left, right) |one, other| sum += @abs(@as(i32, one) - @as(i32, other));
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(left.len));
}
