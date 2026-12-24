//! Who was told to stand where it is, by a speed of 0: a stun, a freeze. The
//! others go round it, and it goes on from there once it has its speed back.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const test_stage = @import("test_stage.zig");
const search = @import("search.zig");
const walker_mod = @import("walker.zig");

const Entity = test_stage.Entity;
const Stage = test_stage.Stage;
const Crowd = test_stage.Crowd;
const sentTo = test_stage.sentTo;
const dt = test_stage.dt;

fn setSpeed(stage: *Stage, person: Entity, speed: f32) void {
    stage.fixture.world.getComponentMut(person, components.NavAgent).?.speed = speed;
}

/// It stands where it was told to, knows why, and has nothing to complain of.
fn expectHalted(stage: *const Stage, person: Entity, place: [3]f32) !void {
    const at = stage.at(person);
    const walker = stage.walker(person);
    errdefer std.debug.print("{t} ({t}) at {any}, told to stand at {any}\n", .{ walker.state, walker.holdup, at, place });
    try testing.expectEqual(walker_mod.Holdup.halted, walker.holdup);
    try testing.expect(search.flatDistance(at, place) < 1e-3 and @abs(at[1] - place[1]) < 0.02);
    try testing.expect(!stage.saidStuck(person));
}

test "navmesh halted: whoever's speed is 0 is gone round, wherever it was going, and walks on from there" {
    const Case = struct { place: [3]f32 = .{ 0, 0, 0 }, goal: [3]f32, priority: i32 = 0 };
    for ([_]Case{
        // On its way to where the other goes as well, and all but there.
        .{ .goal = .{ 6, 0, 0 } },
        .{ .goal = .{ 6, 0, 0 }, .place = .{ 5.6, 0, 0 } },
        // It matters less than the other, and can't make way for all that.
        .{ .goal = .{ 6, 0, 3 }, .priority = -1 },
        .{ .goal = .{ -6, 0, 0 } },
    }) |case| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        var told = sentTo(case.goal);
        told.speed = 0;
        told.priority = case.priority;
        const halted = try stage.agent(case.place, told);
        const other = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
        var nearest: f32 = 100;
        errdefer std.debug.print("halted at {any} on its way to {any}, {d:.2} m from the other at the least, who is {t} at {any}\n", .{ case.place, case.goal, nearest, stage.walker(other).state, stage.at(other) });
        while (stage.fixture.recorder.countAbout(.arrived, other) == 0) {
            if (stage.navigation.now > 60 * 6) return error.NeverArrived;
            try stage.tick();
            nearest = @min(nearest, search.flatDistance(stage.at(halted), stage.at(other)));
        }
        try testing.expect(nearest > 0.78);
        // 12 m take 3.43 s alone.
        try testing.expect(@as(f32, @floatFromInt(stage.navigation.now)) * dt < 4.3);
        try stage.run(4);
        try expectHalted(&stage, halted, case.place);
        setSpeed(&stage, halted, 3.5);
        try stage.run(4);
        try testing.expectEqual(walker_mod.State.arrived, stage.walker(halted).state);
    }
}

test "navmesh halted: where nobody gets round it, even whoever matters more stops before it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -0.7 }, .{ 10, 0, 0.7 });
    var told = sentTo(.{ 8, 0, 0 });
    told.speed = 0;
    told.priority = -1;
    const halted = try stage.agent(.{ 0, 0, 0 }, told);
    const other = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
    var nearest: f32 = 100;
    errdefer std.debug.print("{d:.3} m from each other at the least\n", .{nearest});
    for (0..300) |_| {
        try stage.tick();
        nearest = @min(nearest, search.flatDistance(stage.at(halted), stage.at(other)));
    }
    try testing.expect(nearest > 0.78 and stage.at(other)[0] < -0.7);
    try expectHalted(&stage, halted, .{ 0, 0, 0 });
    // Let go it walks ahead, and both get there.
    setSpeed(&stage, halted, 3.5);
    nearest = 100;
    for (0..360) |_| {
        try stage.tick();
        nearest = @min(nearest, search.flatDistance(stage.at(halted), stage.at(other)));
    }
    try testing.expect(nearest > 0.72);
    try testing.expectEqual(2, stage.fixture.recorder.count(.arrived));
}

test "navmesh halted: before a doorway it has no turn, and the others go through beside it" {
    var seconds: [2]f32 = undefined;
    for (&seconds, [_]bool{ false, true }) |*took, halted| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try test_stage.twoRooms(&stage, 1);
        var people: [7]Entity = undefined;
        for (people[0..6], 0..) |*person, number| {
            const along = @as(f32, @floatFromInt(number)) * 1.2 - 3;
            person.* = try stage.agent(.{ -5, 0, along }, sentTo(.{ 6, 0, along }));
        }
        // Nearer to the doorway than any of them, and a little to one side.
        const place = [3]f32{ -1, 0, 0.95 };
        if (halted) {
            var told = sentTo(.{ 6, 0, 0 });
            told.speed = 0;
            people[6] = try stage.agent(place, told);
        }
        const count: usize = if (halted) 7 else 6;
        var crowd: Crowd = .{ .stage = &stage, .people = people[0..count] };
        errdefer std.debug.print("somebody halted there: {}, {d} of them through after {d} ticks, {d:.3} m in each other\n", .{ halted, stage.fixture.recorder.count(.arrived), crowd.ticks, crowd.overlap });
        while (stage.fixture.recorder.count(.arrived) < 6) {
            if (crowd.ticks > 60 * 20) return error.NeverArrived;
            try crowd.step();
        }
        took.* = @as(f32, @floatFromInt(crowd.ticks)) * dt;
        try testing.expect(crowd.overlap < 0.08);
        if (halted) try expectHalted(&stage, people[6], place);
    }
    errdefer std.debug.print("{d:.2} s without it, {d:.2} s with it\n", .{ seconds[0], seconds[1] });
    try testing.expect(seconds[1] < seconds[0] + 2);
}

test "navmesh halted: in a doorway it keeps those who come the other way out of it, until it goes on" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try test_stage.twoRooms(&stage, 1);
    var people: [5]Entity = undefined;
    // One goes in, two come after it, and two want to come the other way.
    for (&people, [_][2][3]f32{
        .{ .{ -2.5, 0, 0 }, .{ 6, 0, 0 } },
        .{ .{ -6, 0, -1 }, .{ 6, 0, -2 } },
        .{ .{ -6, 0, 1 }, .{ 6, 0, 2 } },
        .{ .{ 6, 0, -1 }, .{ -6, 0, -2 } },
        .{ .{ 6, 0, 1 }, .{ -6, 0, 2 } },
    }) |*person, trip| person.* = try stage.agent(trip[0], sentTo(trip[1]));
    const first = people[0];
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    while (@abs(stage.at(first)[0]) > 0.1) {
        if (crowd.ticks > 120) return error.NeverThere;
        try crowd.step();
    }
    const place = stage.at(first);
    setSpeed(&stage, first, 0);
    var nearest: f32 = 100;
    errdefer std.debug.print("they came to {d:.2} m from the wall, {d:.3} m in each other\n", .{ nearest, crowd.overlap });
    for (0..480) |_| {
        try crowd.step();
        for (people[3..]) |other| nearest = @min(nearest, stage.at(other)[0]);
    }
    try expectHalted(&stage, first, place);
    // They wait a step before it, and not face to face with it.
    try testing.expect(nearest > 1.2);
    setSpeed(&stage, first, 3.5);
    try crowd.arrive(30);
    try testing.expect(crowd.overlap < 0.08);
}

test "navmesh halted: at the edge of a gap it does not jump before it has its speed back" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -8, -1, -3 }, .{ 0, 0, 3 });
    _ = try stage.box(.{ 2, -1, -3 }, .{ 8, 0, 3 });
    var told = sentTo(.{ 6, 0, 0 });
    told.jump_far = 2.5;
    // Where somebody else takes off.
    const scout = try stage.agent(.{ -6, 0, 0 }, told);
    try stage.tick();
    var edge = stage.at(scout);
    while (stage.walker(scout).crossing == null) {
        if (stage.navigation.now > 60 * 6) return error.NeverJumped;
        edge = stage.walker(scout).corner;
        try stage.tick();
    }
    told.speed = 0;
    const halted = try stage.agent(edge, told);
    try stage.tick();
    const place = stage.at(halted);
    try testing.expect(search.flatDistance(place, edge) < 0.1);
    try stage.run(6);
    try expectHalted(&stage, halted, place);
    setSpeed(&stage, halted, 3.5);
    try stage.run(5);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(halted).state);
}

test "navmesh halted: on a ladder it holds on for as long as it is told to, and climbs on from there" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    _ = try stage.box(.{ 2, 0, -3 }, .{ 8, 4, 3 });
    const ladder = try stage.box(.{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 });
    try stage.fixture.world.setComponent(ladder, components.NavLink, .{
        .kind = .ladder,
        .start = math.vec3(-0.6, -2, 0),
        .end = math.vec3(0.8, 2, 0),
    });
    const climber = try stage.agent(.{ -4, 0, 2 }, sentTo(.{ 6, 4, 0 }));
    while (stage.at(climber)[1] < 2) {
        if (stage.navigation.now > 60 * 10) return error.NeverClimbed;
        try stage.tick();
    }
    const place = stage.at(climber);
    setSpeed(&stage, climber, 0);
    // Longer than it may take to get up there.
    try stage.run(12);
    try expectHalted(&stage, climber, place);
    setSpeed(&stage, climber, 3.5);
    while (stage.fixture.recorder.count(.arrived) == 0) {
        if (stage.navigation.now > 60 * 30) return error.NeverArrived;
        try stage.tick();
        errdefer std.debug.print("it held on at {d:.2} m, and is at {d:.2} m\n", .{ place[1], stage.at(climber)[1] });
        try testing.expect(stage.at(climber)[1] > place[1] - 0.01);
    }
    try testing.expect(!stage.saidStuck(climber));
}

test "navmesh halted: before a shut door it has all the time it is told to stand there" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -10, -1, -6 }, .{ 10, 0, 6 });
    _ = try stage.box(.{ -10, 0, -0.1 }, .{ -0.6, 3, 0.1 });
    _ = try stage.box(.{ 0.6, 0, -0.1 }, .{ 10, 3, 0.1 });
    const leaf = try stage.box(.{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 });
    try world.setComponent(leaf, components.RigidBody, .{ .motion = .kinematic });
    try world.setComponent(leaf, components.Door, .{});
    const agent = try stage.agent(.{ 3, 0, -4 }, sentTo(.{ -3, 0, 4 }));
    try stage.tick();
    while (stage.walker(agent).crossing == null) {
        if (stage.navigation.now > 60 * 6) return error.NeverThere;
        try stage.tick();
    }
    // The power fails, and it is told to wait there.
    world.getComponentMut(leaf, components.Door).?.enabled = false;
    setSpeed(&stage, agent, 0);
    const place = stage.at(agent);
    try stage.run(15);
    try expectHalted(&stage, agent, place);
    world.getComponentMut(leaf, components.Door).?.enabled = true;
    setSpeed(&stage, agent, 3.5);
    try stage.run(6);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(agent).state);
    try testing.expect(!stage.saidStuck(agent));
}

test "navmesh halted: who only creeps gets on as well, and is not stuck" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -5, -1, -5 }, .{ 5, 0, 5 });
    var told = sentTo(.{ 1, 0, 0 });
    told.speed = 0.05;
    const snail = try stage.agent(.{ 0, 0, 0 }, told);
    while (stage.fixture.recorder.count(.arrived) == 0) {
        if (stage.navigation.now > 60 * 25) return error.NeverArrived;
        try stage.tick();
    }
    try testing.expect(!stage.saidStuck(snail));
}
