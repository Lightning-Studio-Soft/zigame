//! The record of a playing effect: which places can be alive, and several
//! steps read as one.
const std = @import("std");
const system_mod = @import("system.zig");
const instance_mod = @import("instance.zig");
const sim = @import("sim.zig");
const format = @import("format.zig");
const params = @import("params.zig");
const WholeRun = @import("whole_run.zig").WholeRun;

const testing = std.testing;
const tick_seconds: f32 = 1.0 / 60.0;

fn put(system: *system_mod.System, name: []const u8, text: []const u8) !void {
    var why: format.Diag = .{};
    _ = system.library.put(name, text, &why) catch |err| {
        std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
        return err;
    };
}

fn inStretch(stretch: anytype, places: u32, place: u32) bool {
    return (place + places - stretch.first) % places < stretch.count;
}

test "effects: the blocks of a stretch hold every one of its places, and none is named twice" {
    const size = params.block_size;
    const places = 3 * size + 20;
    for ([_]u32{ 0, 1, size - 1, size, 2 * size + 5, 3 * size, places - 1 }) |first| {
        for ([_]u32{ 1, 2, size, size + 1, 2 * size, places - size, places }) |count| {
            const stretch: instance_mod.Stretch = .{ .first = first, .count = count };
            var named: [4]u32 = @splat(0);
            for (stretch.blocks(places)) |run| {
                for (run[0]..run[1]) |block| named[block] += 1;
            }
            errdefer std.debug.print("{d} places from {d} of {d}: blocks named {any} times\n", .{ count, first, places, named });
            for (0..count) |number| try testing.expectEqual(@as(u32, 1), named[(first + number) % places / size]);
            var all: u32 = 0;
            for (named) |times| {
                try testing.expect(times <= 1);
                all += times;
            }
            try testing.expectEqual(all, stretch.blockCount(places));
        }
    }
}

const rockets =
    \\{"length": 1.2, "emitters": [
    \\  {"name": "rocket", "rate": 30, "lasts": 0.8, "life": [0.2, 0.4], "speed": 6},
    \\  {"name": "smoke", "parent": {"emitter": "rocket", "on": "alive", "rate": 40}, "life": [0.3, 0.5]},
    \\  {"name": "burst", "parent": {"emitter": "rocket", "on": "death", "count": 9}, "life": [0.2, 0.7], "speed": 3},
    \\  {"name": "ember", "parent": {"emitter": "burst", "on": "death", "count": 2}, "life": 0.3},
    \\  {"name": "floor", "burst": 70, "burst_every": 0.3, "life": 0.25, "speed": 2}
    \\]}
;

test "effects: nothing alive, and nothing that happened a step ago, is outside the stretch of places that is looked at" {
    var system = system_mod.System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "rockets", rockets);
    system.enter(1, false);
    _ = system.play(&.{ .name = "rockets", .seed = 5 }).?;
    const instance = system.instances.items[0];
    var whole = try WholeRun.init(testing.allocator, instance);
    defer whole.deinit();
    var looked: usize = 0;
    var places_in_all: usize = 0;
    var most_alive: u32 = 0;
    var frame: u64 = 1;
    while (true) : (frame += 1) {
        system.enter(frame, false);
        const from = instance.steps;
        // Now and then nobody looked for a few steps.
        for (0..if (frame % 9 == 0) @as(usize, 5) else 1) |_| system.tick(&.{}, tick_seconds);
        if (instance.over) break;
        // What a step reads: the flags the one before it left.
        for (instance.variant.compiled.emitters, 0..) |_, index| {
            const stretch = instance.stretchOf(index, from, instance.steps);
            const places = instance.emitters[index].places;
            for (whole.particles[index], 0..) |*particle, place| {
                if (particle.life > 0 or particle.flags & params.events_mask != 0) {
                    try testing.expect(inStretch(stretch, places, @intCast(place)));
                }
            }
        }
        whole.catchUp(instance);
        for (instance.variant.compiled.emitters, 0..) |_, index| {
            const stretch = instance.stretchOf(index, from, instance.steps);
            const places = instance.emitters[index].places;
            var alive: u32 = 0;
            for (whole.particles[index], 0..) |*particle, place| {
                if (particle.life > 0 or particle.flags & params.events_mask != 0) {
                    try testing.expect(inStretch(stretch, places, @intCast(place)));
                }
                alive += @intFromBool(particle.life > 0);
            }
            if (index == 0) most_alive = @max(most_alive, alive);
            looked += stretch.count;
            places_in_all += places;
        }
    }
    try testing.expect(most_alive >= 6);
    // And it is worth it: less than three places in four are ever looked at.
    try testing.expect(looked * 4 < places_in_all * 3);
}

test "effects: several steps read as one make the same particles, a little less exactly" {
    var system = system_mod.System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "drift",
        \\{"length": 2, "emitters": [{"name": "drift", "rate": 60, "life": 3, "speed": [1, 2], "spread": 40, "drag": 0.5, "gravity": 0.1}]}
    );
    system.enter(1, false);
    _ = system.play(&.{ .name = "drift", .seed = 9 }).?;
    const instance = system.instances.items[0];
    for (0..90) |_| system.tick(&.{}, tick_seconds);
    var exact = try WholeRun.init(testing.allocator, instance);
    defer exact.deinit();
    exact.catchUp(instance);
    var rough = try WholeRun.init(testing.allocator, instance);
    defer rough.deinit();
    var step: u32 = 0;
    while (step < instance.steps) : (step += 6) rough.one(instance, 0, &instance.stepsOf(0, step, @min(6, instance.steps - step)));
    var alive: u32 = 0;
    for (exact.particles[0], rough.particles[0]) |*left, *right| {
        try testing.expectEqual(left.life, right.life);
        if (left.life == 0) continue;
        alive += 1;
        try testing.expectEqual(left.serial, right.serial);
        try testing.expectApproxEqAbs(left.age, right.age, 0.06);
        for (left.position, right.position) |mine, theirs| try testing.expectApproxEqAbs(mine, theirs, 0.12);
    }
    try testing.expectEqual(@as(u32, 90), alive);
}

test "effects: how many live is about known without a look, also of those that others start" {
    var system = system_mod.System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "all",
        \\{"length": 3, "emitters": [
        \\  {"name": "rocket", "burst": 3, "life": [0.9, 1.1], "speed": 6},
        \\  {"name": "burst", "parent": {"emitter": "rocket", "on": "death", "count": 40}, "life": [0.8, 1.6], "speed": 2, "spread": 180},
        \\  {"name": "tails", "parent": {"emitter": "rocket", "on": "alive", "rate": 60}, "life": 0.5},
        \\  {"name": "flares", "parent": {"emitter": "rocket", "on": "birth", "count": 30}, "life": 0.4},
        \\  {"name": "ends", "parent": {"emitter": "burst", "on": "death", "count": 1}, "life": 0.3},
        \\  {"name": "rain", "rate": 300, "life": 0.45, "offset": [0, 2, 0], "direction": [0, -1, 0], "speed": 5, "collide": "ground", "on_hit": "die"},
        \\  {"name": "splashes", "parent": {"emitter": "rain", "on": "hit", "count": 4}, "life": 0.2}]}
    );
    system.enter(1, false);
    _ = system.play(&.{ .name = "all", .seed = 5 }).?;
    const instance = system.instances.items[0];
    var whole = try WholeRun.init(testing.allocator, instance);
    defer whole.deinit();
    var guesses: [7][60]f32 = @splat(@splat(0));
    var counts: [7][60]f32 = @splat(@splat(0));
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        for (0..6) |_| {
            system.enter(2 + rounds * 6, false);
            system.tick(&.{}, tick_seconds);
        }
        if (instance.over) break;
        whole.catchUp(instance);
        for (&guesses, &counts, 0..) |*guess, *real, index| {
            for (whole.particles[index]) |*particle| real[rounds] += @floatFromInt(@intFromBool(particle.isAlive()));
            guess[rounds] = @floatFromInt(instance.expected(index));
        }
    }
    try testing.expect(rounds > 25);
    for (&guesses, &counts, [_]f32{ 3, 100, 60, 90, 20, 90, 150 }, 0..) |*guess, *real, wanted, index| {
        errdefer std.debug.print("emitter {d}: live {any}\nguessed {any}\n", .{ index, real[0..rounds], guess[0..rounds] });
        try testing.expect(std.mem.max(f32, real) >= wanted);
        var guessed: f32 = 0;
        var counted: f32 = 0;
        for (guess[0..rounds], real[0..rounds], 0..) |one, other, round| {
            guessed += one;
            counted += other;
            // Right within a fifth of a second: when exactly something dies is
            // its own dice, and what it runs into nobody knows beforehand.
            if (index == 6) continue;
            const near = real[round -| 2..@min(round + 3, rounds)];
            try testing.expect(one >= 0.6 * std.mem.min(f32, near) - 14 and one <= 1.4 * std.mem.max(f32, near) + 14);
        }
        try testing.expect(guessed > 0.7 * counted and guessed < 1.4 * counted);
    }
}

test "effects: turned right round a thing stands as upright as before, however it was tilted" {
    // Forwards to backwards, as a script's `facing` asks for: still on its feet.
    const back = instance_mod.turnTo(.{ 0, 0, -1 }, .{ 0, 0, 3 });
    const head = sim.rotate(back, .{ 0, 1, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), head[1], 1e-5);
    // From any way at all to the very opposite, and to nearly that.
    for ([_][3]f32{ .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, -1 }, .{ 0.6, 0.8, 0 }, .{ 0.48, 0.6, 0.64 }, .{ 0, -0.28, 0.96 } }) |from| {
        for ([_]f32{ 0, 0.002 }) |aside| {
            const towards: [3]f32 = .{ -from[0] + aside, -from[1], -from[2] + aside };
            const turned: [4]f32 = sim.rotate(instance_mod.turnTo(from, towards), .{ from[0], from[1], from[2], 0 });
            for (towards, 0..) |wanted, axis| try testing.expectApproxEqAbs(wanted, turned[axis], 0.004);
        }
    }
}

test "effects: what keeps its place leans with the wind, further the harder it blows, and never as far as it is high" {
    var system = system_mod.System.init(testing.allocator, "");
    defer system.deinit();
    const one = system.find(system.play(&.{ .name = "fire" }).?).?;
    try testing.expectEqual([3]f32{ 0, 0, 0 }, one.leanIn(1));
    var last: f32 = 0;
    for ([_]f32{ 1, 5, 14, 40, 400 }) |speed| {
        one.wind = .{ 0.6 * speed, 2, -0.8 * speed };
        const lean = one.leanIn(1);
        const far = @sqrt(lean[0] * lean[0] + lean[2] * lean[2]);
        try testing.expect(far > last and far < 1.0001);
        // Along the ground, the way it blows.
        try testing.expectEqual(@as(f32, 0), lean[1]);
        try testing.expectApproxEqAbs(-0.75, lean[0] / lean[2], 1e-4);
        try testing.expectEqual([3]f32{ 0, 0, 0 }, one.leanIn(0));
        last = far;
    }
    // Out of sight is only what leans out of it as well.
    const blown = one.reachAt(1);
    one.wind = .{ 0, 0, 0 };
    try testing.expect(blown > one.reachAt(1) + 0.5);
}

test "effects: one is looked for where it has been as long as what it left there lives, and no longer" {
    var system = system_mod.System.init(testing.allocator, "");
    defer system.deinit();
    var why: format.Diag = .{};
    _ = try system.library.put("train", "{\"length\": 30, \"emitters\": [{\"name\": \"steam\", \"rate\": 20, \"life\": 1, \"speed\": 0, \"size\": 0.5}]}", &why);
    _ = try system.library.put("lamp", "{\"length\": 30, \"emitters\": [{\"name\": \"glow\", \"rate\": 20, \"life\": 1, \"speed\": 0, \"size\": 0.5, \"space\": \"effect\"}]}", &why);
    for ([_]struct { name: []const u8, behind: f32 }{ .{ .name = "train", .behind = 6 }, .{ .name = "lamp", .behind = 0 } }) |row| {
        const handle = system.play(&.{ .name = row.name }).?;
        // Six metres a second, for four seconds.
        for (0..240) |tick| {
            _ = system.move(handle, .{ .position = .{ 0.1 * @as(f32, @floatFromInt(tick)), 0, 0 } });
            system.tick(&.{}, 1.0 / 60.0);
        }
        const one = system.find(handle).?;
        const here = one.place.position;
        const ball = one.ballAt(here, 1);
        const least = ball.middle[0] - ball.radius;
        errdefer std.debug.print("{s} at {d:.2} is in {d:.2} m round {d:.2}\n", .{ row.name, here[0], ball.radius, ball.middle[0] });
        try testing.expect(here[0] > 23 and ball.middle[0] + ball.radius >= here[0] + one.reachAt(1) - 0.01);
        try testing.expect(least < here[0] - row.behind and least > here[0] - row.behind - 2);
    }
}

test "effects: the ball round two balls holds both, and is no larger than it must be" {
    const Ball = instance_mod.Ball;
    const left: Ball = .{ .middle = .{ -4, 1, 0 }, .radius = 1 };
    const right: Ball = .{ .middle = .{ 6, 1, 0 }, .radius = 3 };
    const both = left.with(right);
    try testing.expectApproxEqAbs(@as(f32, 7), both.radius, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), both.middle[0], 1e-5);
    const within: Ball = .{ .middle = .{ 6, 2, 0 }, .radius = 1 };
    try testing.expectEqual(right, right.with(within));
    try testing.expectEqual(right, within.with(right));
    try testing.expectEqual(left, left.with(left));
}
