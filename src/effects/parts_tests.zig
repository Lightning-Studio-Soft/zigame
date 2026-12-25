//! Lights, marks, beams, trails, shakes and the whole picture, at moments
//! picked by hand: nothing here needs a graphics card.
const std = @import("std");
const system_mod = @import("system.zig");
const parts = @import("parts.zig");
const params = @import("params.zig");
const format = @import("format.zig");

const testing = std.testing;
const System = system_mod.System;
const Instance = system_mod.Instance;
const Moment = parts.Moment;
const tick_seconds: f32 = 1.0 / 60.0;

/// A system with one effect in it that plays at the middle of the world.
const Stage = struct {
    system: System,

    fn init(text: []const u8) !Stage {
        var out: Stage = .{ .system = System.init(testing.allocator, "") };
        errdefer out.system.deinit();
        var why: format.Diag = .{};
        _ = out.system.library.put("it", text, &why) catch |err| {
            std.debug.print("refused: {s}\n", .{why.message()});
            return err;
        };
        _ = out.system.play(&.{ .name = "it", .seed = 5 }).?;
        return out;
    }

    fn deinit(self: *Stage) void {
        self.system.deinit();
    }

    fn one(self: *Stage) *Instance {
        return self.system.instances.items[0];
    }

    fn run(self: *Stage, ticks: usize) void {
        for (0..ticks) |_| self.system.tick(&.{}, tick_seconds);
    }

    /// `ticks` ticks along the path `where` gives, by the tick's number.
    fn follow(self: *Stage, first: usize, ticks: usize, where: *const fn (seconds: f32) [3]f32) void {
        for (first..first + ticks) |tick| {
            _ = self.system.move(self.one().handle, .{ .position = where(@as(f32, @floatFromInt(tick + 1)) * tick_seconds) });
            self.system.tick(&.{}, tick_seconds);
        }
    }
};

fn lightNow(moment: *const Moment, index: usize) ?parts.LitPlace {
    return lightFor(moment, index, 1);
}

/// The same for eyes that take `flash` of what flashes.
fn lightFor(moment: *const Moment, index: usize, flash: f32) ?parts.LitPlace {
    const part = &moment.instance.definition().lights[index];
    var turns = moment.turns(part.at, part.lasts);
    return parts.light(moment, index, turns.next() orelse return null, flash);
}

fn apart(left: [3]f32, right: [3]f32) f32 {
    return std.math.hypot(std.math.hypot(left[0] - right[0], left[1] - right[1]), left[2] - right[2]);
}

test "effects: a flash is brightest when it comes on, and out when its time is over" {
    var stage = try Stage.init(
        \\{"length": 1, "lights": [{"name": "flash", "at": 0.1, "lasts": 0.2, "strength": 10, "strength_over_time": [1, 0], "offset": [0, 2, 0], "color": "#ff0000"}]}
    );
    defer stage.deinit();
    stage.run(3);
    try testing.expectEqual(null, lightNow(&Moment.of(stage.one(), 0), 0));
    stage.run(3);
    const bright = lightNow(&Moment.of(stage.one(), 0), 0).?;
    try testing.expectApproxEqAbs(@as(f32, 10), bright.intensity, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 2), bright.position[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), bright.color[1], 1e-5);
    stage.run(6);
    try testing.expectApproxEqAbs(@as(f32, 5), lightNow(&Moment.of(stage.one(), 0), 0).?.intensity, 0.1);
    stage.run(7);
    try testing.expectEqual(null, lightNow(&Moment.of(stage.one(), 0), 0));
}

test "effects: for eyes that take no flash a blast's light is a weak swell, a shot's is gone and a flame's holds still" {
    var stage = try Stage.init(
        \\{"length": 1, "loop": true, "lights": [{"name": "flame", "strength": 4, "flicker": 0.5}, {"name": "blast", "strength": 60, "lasts": 0.9},
        \\  {"name": "shot", "strength": 14, "lasts": 0.08}],
        \\ "emitters": [{"name": "stars", "burst": 1, "life": 0.9, "speed": 0, "light": {"strength": 60, "range": 3}}]}
    );
    defer stage.deinit();
    var least: f32 = 100;
    var most: f32 = 0;
    var blast: [3]f32 = @splat(0);
    var shot: f32 = 0;
    var before: f32 = 0;
    for (0..58) |tick| {
        stage.run(1);
        const moment = Moment.of(stage.one(), 0);
        const flame = lightFor(&moment, 0, 0).?.intensity;
        least = @min(least, flame);
        most = @max(most, flame);
        if (lightFor(&moment, 2, 0)) |lit| shot = @max(shot, lit.intensity);
        for (&blast, [_]f32{ 0, 0.5, 1 }) |*brightest, flash| {
            if (lightFor(&moment, 1, flash)) |lit| brightest.* = @max(brightest.*, lit.intensity);
        }
        // From one picture to the next it is never far from what it was.
        const now = if (lightFor(&moment, 1, 0)) |lit| lit.intensity else 0;
        try testing.expect(tick == 0 or @abs(now - before) < 2);
        before = now;
        // What a particle carries is no different.
        stage.system.catchUp(stage.one(), &.{});
        var carried: [parts.most_particle_lights]parts.LitPlace = undefined;
        for (carried[0..parts.particleLights(&moment, 0, &carried, 0)]) |*lit| try testing.expect(lit.intensity < 12);
    }
    errdefer std.debug.print("flame {d} to {d}, blast {any}, shot {d}\n", .{ least, most, blast, shot });
    try testing.expectApproxEqAbs(@as(f32, 3), least, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 3), most, 1e-3);
    try testing.expect(blast[0] > 2 and blast[0] < 0.2 * blast[2] and blast[0] < 0.6 * blast[1] and blast[1] < blast[2]);
    try testing.expect(shot < 0.25);
}

test "effects: the light of a loop never goes out where the loop starts again, until it is stopped" {
    var stage = try Stage.init(
        \\{"length": 0.25, "loop": true, "lights": [{"name": "glow", "strength": 4, "flicker": 0.5}]}
    );
    defer stage.deinit();
    var least: f32 = 100;
    var most: f32 = 0;
    for (0..120) |_| {
        stage.run(1);
        const now = lightNow(&Moment.of(stage.one(), 0.004), 0).?.intensity;
        least = @min(least, now);
        most = @max(most, now);
    }
    // It flickers, between half its strength and all of it.
    try testing.expect(least >= 2 and most <= 4 and most - least > 0.8);
    _ = stage.system.stop(stage.one().handle, .let_go);
    stage.run(12);
    try testing.expect(lightNow(&Moment.of(stage.one(), 0), 0).?.intensity < 2.3);
    stage.run(12);
    try testing.expect(stage.one().over or lightNow(&Moment.of(stage.one(), 0), 0) == null);
}

fn alongX(seconds: f32) [3]f32 {
    return .{ seconds * 3, 0, 0 };
}

test "effects: a mark stays where it was left while the effect goes on" {
    var stage = try Stage.init(
        \\{"length": 2, "decals": [{"name": "burn", "at": 0.1, "stays": 1, "fade_in": 0, "fade_out": 0.5, "size": 2, "depth": 0.4}]}
    );
    defer stage.deinit();
    stage.follow(0, 5, &alongX);
    try testing.expectEqual(null, parts.mark(&Moment.of(stage.one(), 0), 0));
    stage.follow(5, 5, &alongX);
    const first = parts.mark(&Moment.of(stage.one(), 0), 0).?;
    try testing.expectApproxEqAbs(@as(f32, 0.35), first.place.position[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 2), first.size[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.8), first.size[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), first.color[3], 1e-5);
    try testing.expectEqualStrings("scorch", first.sprite);
    stage.follow(10, 41, &alongX);
    const later = parts.mark(&Moment.of(stage.one(), 0), 0).?;
    try testing.expectEqual(first.place, later.place);
    try testing.expectApproxEqAbs(@as(f32, 0.5), later.color[3], 0.02);
    stage.follow(51, 20, &alongX);
    try testing.expectEqual(null, parts.mark(&Moment.of(stage.one(), 0), 0));
}

test "effects: what is drawn between two steps stands between them" {
    var stage = try Stage.init(
        \\{"length": 2, "lights": [{"name": "glow"}]}
    );
    defer stage.deinit();
    stage.follow(0, 10, &alongX);
    const after = Moment.of(stage.one(), 0);
    const between = Moment.of(stage.one(), 0.25 * tick_seconds);
    try testing.expectApproxEqAbs(@as(f32, 0.5), after.place.position[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.4875), between.place.position[0], 1e-4);
    try testing.expectApproxEqAbs(after.time - 0.25 * tick_seconds, between.time, 1e-5);
    try testing.expectApproxEqAbs(0.25 * tick_seconds, between.back, 1e-6);
}

test "effects: slowed down, it is drawn ahead of its last step instead of standing still" {
    var stage = try Stage.init(
        \\{"length": 2, "lights": [{"name": "glow"}]}
    );
    defer stage.deinit();
    stage.one().speed = 0.4;
    var last: f32 = 0;
    for (0..20) |tick| {
        stage.follow(tick, 1, &alongX);
        const now = Moment.of(stage.one(), 0);
        if (tick > 0) try testing.expectApproxEqAbs(0.4 * tick_seconds, now.time - last, 1e-4);
        try testing.expectApproxEqAbs(alongX(@as(f32, @floatFromInt(tick + 1)) * tick_seconds)[0], now.place.position[0], 1e-3);
        last = now.time;
    }
}

test "effects: lightning runs from end to end, by another way at each strike" {
    var stage = try Stage.init(
        \\{"length": 1, "target": [0, 0, 8], "beams": [{"name": "bolt", "jagged": 0.12, "strikes": 10, "kinks": 32, "branches": 2, "width": 0.2, "glow": 5}]}
    );
    defer stage.deinit();
    stage.run(2);
    var first: [parts.most_line_points]parts.LinePoint = undefined;
    var second: [parts.most_line_points]parts.LinePoint = undefined;
    const now = Moment.of(stage.one(), 0);
    var turns = now.turns(0, 0);
    const count = parts.beam(&now, 0, turns.next().?, 0, 0, &first);
    try testing.expectEqual(@as(usize, 33), count);
    try testing.expect(apart(first[0].place, .{ 0, 0, 0 }) < 1e-4);
    try testing.expect(apart(first[32].place, .{ 0, 0, 8 }) < 1e-4);
    var furthest: f32 = 0;
    for (first[0..count]) |*point| furthest = @max(furthest, std.math.hypot(point.place[0], point.place[1]));
    // About an eighth of its length at most, and not a straight line.
    try testing.expect(furthest > 0.2 and furthest < 2);
    // The same moment gives the same bolt.
    var again = now.turns(0, 0);
    _ = parts.beam(&now, 0, again.next().?, 0, 0, &second);
    try testing.expectEqual(first[16].place, second[16].place);
    // A side branch starts on the bolt and thins out.
    var side = now.turns(0, 0);
    const branch = parts.beam(&now, 0, side.next().?, 0, 1, &second);
    var nearest: f32 = 100;
    for (first[0 .. count - 1], first[1..count]) |*from, *to| for (0..20) |step| {
        const share = @as(f32, @floatFromInt(step)) / 20;
        var place: [3]f32 = undefined;
        for (&place, from.place, to.place) |*lane, low, high| lane.* = low + (high - low) * share;
        nearest = @min(nearest, apart(place, second[0].place));
    };
    try testing.expect(nearest < 0.05);
    try testing.expect(second[branch - 1].color[3] < 0.01);
    // A tenth of a second on it has taken another way.
    stage.run(8);
    const later = Moment.of(stage.one(), 0);
    var next = later.turns(0, 0);
    _ = parts.beam(&later, 0, next.next().?, 0, 0, &second);
    try testing.expect(apart(first[16].place, second[16].place) > 0.02);
}

/// A blade's tip on a circle a metre wide, two turns a second.
fn round(seconds: f32) [3]f32 {
    const angle = seconds * 2 * std.math.tau;
    return .{ @cos(angle), @sin(angle), 0 };
}

test "effects: a ribbon is round where the blade went round, and goes when it stops" {
    var stage = try Stage.init(
        \\{"length": 3, "ribbons": [{"name": "arc", "seconds": 0.2, "from": [0, 0, 0], "to": [0, 0, 0.5], "smooth": 4, "width_over_age": [1, 0.5]}]}
    );
    defer stage.deinit();
    stage.follow(0, 30, &round);
    var band: [parts.most_band_points]parts.BandPoint = undefined;
    const now = Moment.of(stage.one(), 0.4 * tick_seconds);
    var turns = parts.ribbonTurns(&now, 0);
    const count = parts.ribbon(&now, 0, turns.next().?, &band);
    try testing.expectEqual(@as(usize, 49), count);
    for (band[0..count]) |*point| {
        // The chord between two steps passes a centimetre inside the circle.
        try testing.expectApproxEqAbs(@as(f32, 1), std.math.hypot(point.to[0], point.to[1]), 0.0015);
        try testing.expectApproxEqAbs(@as(f32, 0.5), point.to[2], 1e-4);
    }
    try testing.expectApproxEqAbs(@as(f32, 0), band[0].from[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.25), band[count - 1].from[2], 1e-3);
    const newest = round(now.time);
    try testing.expect(apart(.{ newest[0], newest[1], 0.5 }, band[0].to) < 0.02);
    // Told to stop, the end that is there grows shorter, and nothing new comes.
    _ = stage.system.stop(stage.one().handle, .let_go);
    stage.follow(30, 6, &round);
    const later = Moment.of(stage.one(), 0);
    var left = parts.ribbonTurns(&later, 0);
    const fewer = parts.ribbon(&later, 0, left.next().?, &band);
    try testing.expect(fewer > 2 and fewer < count);
    try testing.expect(band[0].age > 0.45);
}

test "effects: a shake dies down with time and with distance, and is the same each time" {
    var stage = try Stage.init(
        \\{"length": 1, "shakes": [{"name": "thud", "strength": 0.2, "lasts": 0.5, "reach": 10}]}
    );
    defer stage.deinit();
    var near_most: f32 = 0;
    var far_most: f32 = 0;
    var late_most: f32 = 0;
    for (0..36) |tick| {
        stage.run(1);
        const now = Moment.of(stage.one(), 0);
        var near: parts.Shaken = .{};
        var far: parts.Shaken = .{};
        var again: parts.Shaken = .{};
        parts.shake(&now, .{ 0, 0, 1 }, &near);
        parts.shake(&now, .{ 0, 0, 1 }, &again);
        parts.shake(&now, .{ 0, 0, 8 }, &far);
        try testing.expectEqual(near, again);
        near_most = @max(near_most, @abs(near.right));
        far_most = @max(far_most, @abs(far.right));
        if (tick >= 20) late_most = @max(late_most, @abs(near.right));
        if (tick >= 30) try testing.expect(near.still());
    }
    try testing.expect(near_most > 0.03 and near_most < 0.2);
    try testing.expect(far_most < near_most * 0.1);
    try testing.expect(late_most < near_most * 0.3);
}

test "effects: a flash of the whole picture is weaker from afar and not there past its reach" {
    var stage = try Stage.init(
        \\{"length": 1, "screens": [{"name": "white", "flash": 0.8, "lasts": 0.5, "reach": 10}]}
    );
    defer stage.deinit();
    stage.run(1);
    const now = Moment.of(stage.one(), 0);
    var turns = now.turns(0, 0.5);
    const turn = turns.next().?;
    const near = parts.veil(&now, 0, turn, .{ 0, 0, 1 }).?;
    const far = parts.veil(&now, 0, turn, .{ 0, 0, 7 }).?;
    try testing.expect(near.flash > 0.7 and near.flash <= 0.8);
    try testing.expect(far.flash < 0.7 * near.flash);
    try testing.expectEqual(null, parts.veil(&now, 0, turn, .{ 0, 0, 11 }));
}

fn aliveOf(instance: *const Instance, index: usize) usize {
    for (instance.emitters[index].particles, 0..) |*particle, number| if (particle.isAlive()) return number;
    return std.math.maxInt(usize);
}

test "effects: a trail lies on the way its particle came, and is as long as the file says" {
    var stage = try Stage.init(
        \\{"length": 2, "emitters": [{"name": "comet", "draw": "trail", "trail": 0.3, "burst": 1, "life": 2, "speed": 10, "direction": [1, 0, 0], "size": 0.4}]}
    );
    defer stage.deinit();
    stage.run(60);
    const instance = stage.one();
    stage.system.catchUp(instance, &.{});
    const number = aliveOf(instance, 0);
    const head = instance.emitters[0].particles[number].position;
    const moment = Moment.of(instance, 0);
    var points: [parts.most_trail_points]parts.LinePoint = undefined;
    const count = parts.trail(&moment, 0, number, &points);
    try testing.expect(count > 6);
    try testing.expectApproxEqAbs(@as(f32, 0), apart(head, points[0].place), 1e-4);
    // Ten metres a second for 0.3 seconds, straight behind it.
    try testing.expectApproxEqAbs(@as(f32, 3), head[0] - points[count - 1].place[0], 0.02);
    for (points[0..count], 0..) |*point, nth| {
        try testing.expectApproxEqAbs(@as(f32, 0), point.place[1], 1e-4);
        if (nth == 0) continue;
        try testing.expect(point.place[0] < points[nth - 1].place[0]);
        try testing.expect(point.half < points[nth - 1].half and point.color[3] < points[nth - 1].color[3]);
    }
    try testing.expectApproxEqAbs(@as(f32, 0.2), points[0].half, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), points[count - 1].color[3], 1e-5);
}

test "effects: a trail grows from nothing, and half a step back it is half a step shorter" {
    var stage = try Stage.init(
        \\{"length": 2, "emitters": [{"name": "comet", "draw": "trail", "trail": 0.5, "burst": 1, "life": 2, "speed": 6, "direction": [0, 1, 0]}]}
    );
    defer stage.deinit();
    var points: [parts.most_trail_points]parts.LinePoint = undefined;
    var before: f32 = 0;
    for (0..12) |tick| {
        stage.run(1);
        const instance = stage.one();
        stage.system.catchUp(instance, &.{});
        const moment = Moment.of(instance, 0);
        const number = aliveOf(instance, 0);
        const count = parts.trail(&moment, 0, number, &points);
        const long = if (count == 0) 0 else points[0].place[1] - points[count - 1].place[1];
        // Never longer than the way it has come, never shorter than it was.
        try testing.expect(long <= instance.emitters[0].particles[number].travelled + 1e-3);
        if (tick > 4) try testing.expect(long > before);
        before = long;
    }
    const instance = stage.one();
    const late = Moment.of(instance, 0.5 / 60.0);
    const count = parts.trail(&late, 0, aliveOf(instance, 0), &points);
    try testing.expectApproxEqAbs(before - 6 * 0.5 / 60.0, points[0].place[1] - points[count - 1].place[1], 1e-3);
}

test "effects: a trail whose particle has stopped has one point where that lies, and is gone into it in time" {
    var stage = try Stage.init(
        \\{"length": 3, "emitters": [{"name": "bolt", "draw": "trail", "trail": 0.3, "burst": 1, "life": 3, "speed": 6, "direction": [1, -1, 0], "offset": [0, 1, 0], "collide": "ground", "on_hit": "stick", "size": 0.4}]}
    );
    defer stage.deinit();
    var points: [parts.most_trail_points]parts.LinePoint = undefined;
    var before: f32 = 1e6;
    var stopped: usize = 0;
    for (0..60) |tick| {
        stage.run(1);
        const instance = stage.one();
        stage.system.catchUp(instance, &.{});
        const number = aliveOf(instance, 0);
        // It is down after a quarter of a second.
        if (tick < 20) continue;
        const count = parts.trail(&Moment.of(instance, 0), 0, number, &points);
        try testing.expect(count >= 2);
        try testing.expectApproxEqAbs(@as(f32, 0), apart(instance.emitters[0].particles[number].position, points[0].place), 1e-4);
        try testing.expectApproxEqAbs(@as(f32, 0.2), points[0].half, 1e-4);
        const long = apart(points[0].place, points[count - 1].place);
        try testing.expect(long <= before + 1e-4);
        before = long;
        if (long < 1e-3) {
            try testing.expectEqual(@as(usize, 2), count);
            stopped += 1;
            continue;
        }
        for (points[1..count], points[0 .. count - 1]) |*point, *newer| try testing.expect(apart(point.place, newer.place) > 1e-4);
    }
    try testing.expect(stopped > 20 and stopped < 30);
}

test "effects: a trail shown late in the middle is the one that was there all the time" {
    const text =
        \\{"length": 3, "emitters": [{"name": "comet", "draw": "trail", "trail": 0.4, "rate": 6, "life": 1, "speed": [2, 5], "spread": 60, "gravity": 1}]}
    ;
    var watched = try Stage.init(text);
    defer watched.deinit();
    var late = try Stage.init(text);
    defer late.deinit();
    for (0..90) |_| {
        watched.run(1);
        watched.system.catchUp(watched.one(), &.{});
    }
    late.run(90);
    late.system.catchUp(late.one(), &.{});
    var seen: usize = 0;
    for (0..watched.one().emitters[0].particles.len) |number| {
        var first: [parts.most_trail_points]parts.LinePoint = undefined;
        var second: [parts.most_trail_points]parts.LinePoint = undefined;
        const count = parts.trail(&Moment.of(watched.one(), 0), 0, number, &first);
        try testing.expectEqual(count, parts.trail(&Moment.of(late.one(), 0), 0, number, &second));
        for (first[0..count], second[0..count]) |*one, *other| {
            errdefer std.debug.print("{any} and {any}\n", .{ one.place, other.place });
            try testing.expect(apart(one.place, other.place) < 1e-3);
        }
        seen += @intFromBool(count > 0);
    }
    errdefer std.debug.print("{d} trails\n", .{seen});
    try testing.expect(seen >= 5);
}

test "effects: a piece of debris tumbles about an axis of its own and shines when it glows" {
    var stage = try Stage.init(
        \\{"length": 2, "emitters": [{"name": "stones", "draw": "mesh", "burst": 12, "life": 2, "speed": 3, "spread": 180, "size": [0.1, 0.3], "spin": [90, 360], "color": "#804020", "glow": 3}, {"name": "still", "draw": "mesh", "burst": 1, "life": 2, "color": "#ffffff"}]}
    );
    defer stage.deinit();
    stage.run(30);
    const instance = stage.one();
    stage.system.catchUp(instance, &.{});
    const moment = Moment.of(instance, 0);
    var turned_some: usize = 0;
    var first_axis: ?[3]f32 = null;
    for (0..instance.emitters[0].particles.len) |number| {
        const piece = parts.piece(&moment, 0, number) orelse continue;
        const turned = piece.place.turned;
        try testing.expectApproxEqAbs(@as(f32, 1), turned[0] * turned[0] + turned[1] * turned[1] + turned[2] * turned[2] + turned[3] * turned[3], 1e-4);
        try testing.expect(piece.size >= 0.1 and piece.size <= 0.3);
        try testing.expect(piece.light[0] > 0 and piece.light[0] > piece.light[2]);
        const axis: [3]f32 = .{ turned[0], turned[1], turned[2] };
        if (first_axis) |known| {
            if (apart(known, axis) > 0.05) turned_some += 1;
        } else first_axis = axis;
    }
    try testing.expect(turned_some > 6);
    const still = parts.piece(&moment, 1, aliveOf(instance, 1)).?;
    try testing.expectEqual([4]f32{ 0, 0, 0, 1 }, still.place.turned);
    try testing.expectEqual([3]f32{ 0, 0, 0 }, still.light);
}

test "effects: what is fast looks so, whatever the size the effect plays at" {
    const text =
        \\{"length": 2, "emitters": [
        \\  {"name": "stones", "draw": "mesh", "burst": 6, "life": 2, "speed": 5, "spread": 180, "size": 0.2, "color": "#ffffff",
        \\   "by_speed": {"speed": [4, 6], "size": [0, 2], "color": ["#000000", "#ffffff"]}},
        \\  {"name": "lamps", "burst": 1, "life": 2, "speed": 1, "size": 0.2, "light": {"strength": 8, "range": 3},
        \\   "by_speed": {"speed": [0, 2], "glow": [0, 1], "color": ["#000000", "#ffffff"]}}]}
    ;
    for ([_]f32{ 1, 3 }) |size| {
        var stage = try Stage.init(text);
        defer stage.deinit();
        const handle = stage.system.play(&.{ .name = "it", .seed = 5, .size = size }).?;
        stage.run(20);
        const instance = stage.system.find(handle).?;
        stage.system.catchUp(instance, &.{});
        const moment = Moment.of(instance, 0);
        // Half way between slow and fast: as large as the file says, half as bright.
        const piece = parts.piece(&moment, 0, aliveOf(instance, 0)).?;
        try testing.expectApproxEqAbs(0.2 * size, piece.size, 2e-3 * size);
        try testing.expectApproxEqAbs(@as(f32, 0.5), piece.color[0], 0.01);
        var lit: [parts.most_particle_lights]parts.LitPlace = undefined;
        try testing.expectEqual(@as(usize, 1), parts.particleLights(&moment, 1, &lit, 1));
        try testing.expectApproxEqAbs(@as(f32, 4), lit[0].intensity, 0.05);
        try testing.expectApproxEqAbs(@as(f32, 0.5), lit[0].color[0], 0.01);
    }
}

test "effects: what stands on the target is where the target is, and goes with it" {
    var stage = try Stage.init(
        \\{"length": 9, "target": [0, 0, 4],
        \\ "emitters": [{"name": "sparks", "rate": 120, "life": 0.4, "where": "target", "offset": [0, 0.5, 0], "draw": "mesh", "mesh": "cube", "size": 0.1},
        \\              {"name": "ring", "rate": 120, "life": 0.4, "where": "target", "space": "effect", "draw": "mesh", "mesh": "cube", "size": 0.1},
        \\              {"name": "own", "rate": 120, "life": 0.4, "draw": "mesh", "mesh": "cube", "size": 0.1}],
        \\ "lights": [{"name": "glow", "where": "target", "strength": 4}],
        \\ "decals": [{"name": "burn", "at": 0.1, "where": "target"}, {"name": "root", "at": 0.1}]}
    );
    defer stage.deinit();
    // Its own target first: four metres before it.
    stage.run(12);
    const instance = stage.one();
    try testing.expect(apart(.{ 0, 0, 4 }, lightNow(&Moment.of(instance, 0), 0).?.position) < 1e-4);
    // Then the one a game gives it.
    _ = stage.system.aimAt(instance.handle, .{ .place = .{ 3, 1, -2 } }, 0);
    stage.run(60);
    stage.system.catchUp(instance, &.{});
    const moment = Moment.of(instance, 0);
    try testing.expect(apart(.{ 3, 1, -2 }, lightNow(&moment, 0).?.position) < 1e-4);
    const middles = [_][3]f32{ .{ 3, 1.5, -2 }, .{ 3, 1, -2 }, .{ 0, 0, 0 } };
    for (middles, 0..) |middle, index| {
        var seen: usize = 0;
        for (0..instance.emitters[index].particles.len) |number| {
            const piece = parts.piece(&moment, index, number) orelse continue;
            seen += 1;
            // Made at the middle of a shape that is a point.
            try testing.expect(apart(middle, piece.place.position) < 1e-3);
        }
        try testing.expect(seen > 20);
    }
    // A mark stays where the target was when it was left.
    try testing.expectEqual(@as(u32, 2), instance.marked);
    try testing.expect(apart(.{ 0, 0, 4 }, parts.mark(&moment, 0).?.place.position) < 1e-4);
    try testing.expect(apart(.{ 0, 0, 0 }, parts.mark(&moment, 1).?.place.position) < 1e-4);
}
