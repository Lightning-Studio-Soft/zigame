//! Doorways: everybody knows which end of one they go to, somebody is always
//! let in, and a crowd from both sides gets through.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const test_stage = @import("test_stage.zig");

const Walker = @import("walker.zig").Walker;
const Share = @import("avoid.zig").Share;
const Entity = test_stage.Entity;
const Stage = test_stage.Stage;
const Crowd = test_stage.Crowd;
const sentTo = test_stage.sentTo;
const twoRooms = test_stage.twoRooms;
const dt = test_stage.dt;

test "navmesh doorway: who comes along the wall goes the same way through as who comes straight" {
    // Along the wall a way only turns round the edge of the opening.
    for ([_]f32{ -1, 1 }) |side| for ([_]f32{ 0.7, 4 }) |from_wall| for ([_]f32{ -5, -3, 0, 3, 5 }) |along| for ([_]f32{ -6, -2.25, 2.25, 6 }) |goal| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1.2);
        const agent = try stage.agent(.{ side * from_wall, 0, along }, sentTo(.{ -side * 7, 0, goal }));
        var turns: u32 = 0;
        for (0..240) |_| {
            try stage.tick();
            const doorways = stage.navigation.agents.doorways.list.items;
            const turnstile = &stage.walker(agent).turnstile;
            if (turnstile.state == .none) continue;
            turns += 1;
            errdefer std.debug.print("from {d} {d} to {d} {d}, now at {d:.2} {d:.2}: {d} doorways, goes to end {d} of {any}\n", .{ side * from_wall, along, -side * 7, goal, stage.at(agent)[0], stage.at(agent)[2], doorways.len, turnstile.toward, doorways[turnstile.gate].mouths });
            try testing.expectEqual(1, doorways.len);
            const mouths = &doorways[turnstile.gate].mouths;
            const out = mouths[turnstile.toward].place[0] - mouths[turnstile.toward ^ 1].place[0];
            try testing.expect(out * side < 0);
            // It was measured at both ends, to a step of 11.25 degrees, and not
            // guessed from a way that slants.
            for (mouths) |*mouth| try testing.expect(@abs(mouth.into[0]) > 0.98);
        }
        try testing.expect(turns > 20);
    };
}

test "navmesh doorway: a wide one is one doorway to everybody, at whatever slant they go through it" {
    // Two entries for one doorway let people in for themselves, and those from
    // either side meet in the middle.
    for ([_][2]f32{ .{ 2, 0.5 }, .{ 2.2, 0.5 }, .{ 2.6, 0.4 } }) |size| for ([_]f32{ -5, -2.5, 2.5 }) |along| for ([_]f32{ 0.8, 1.5 }) |from_wall| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, size[0]);
        for ([_][2][3]f32{
            .{ .{ -5, 0, 0 }, .{ 6, 0, 0 } },
            .{ .{ -from_wall, 0, along }, .{ from_wall, 0, -along } },
            .{ .{ from_wall, 0, along }, .{ -from_wall, 0, -along } },
        }) |trip| {
            var told = sentTo(trip[1]);
            told.radius = size[1];
            _ = try stage.agent(trip[0], told);
        }
        var used: u32 = 0;
        for (0..200) |_| {
            try stage.tick();
            const doorways = stage.navigation.agents.doorways.list.items;
            errdefer for (doorways) |*doorway| std.debug.print("{d} m wide, for a radius of {d}, from {d} {d}: from {any} to {any}\n", .{ size[0], size[1], from_wall, along, doorway.mouths[0].place, doorway.mouths[1].place });
            try testing.expect(doorways.len <= 1);
            used += @intCast(doorways.len);
        }
        try testing.expect(used > 60);
    };
}

test "navmesh doorway: whoever waits nearest is let in, however far that is" {
    // One goes through while one waits on either side; then it is their turn.
    var bad: usize = 0;
    for ([_]f32{ 0.35, 0.4 }) |radius| for ([_]f32{ -5, -2, 2, 5 }) |along| for ([_]f32{ -6, -3, 3, 6 }) |goal| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1.2);
        var people: [3]Entity = undefined;
        for (&people, [_][2][3]f32{
            .{ .{ -3, 0, 0 }, .{ 7, 0, 0 } },
            .{ .{ -3, 0, along }, .{ 5, 0, goal } },
            .{ .{ 3, 0, -along }, .{ -5, 0, -goal } },
        }) |*person, trip| {
            var told = sentTo(trip[1]);
            told.radius = radius;
            person.* = try stage.agent(trip[0], told);
        }
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        crowd.arrive(12) catch {
            bad += 1;
            std.debug.print("not all three got through: radius {d}, from {d}, to {d}\n", .{ radius, along, goal });
        };
    };
    try testing.expectEqual(0, bad);
}

test "navmesh doorway: when somebody stands in it for good, those who wait for it say that they are stuck" {
    for ([_]bool{ true, false }) |both_ways| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1);
        const world = &stage.fixture.world;
        const plug = try world.createEntity();
        try world.setComponent(plug, components.Transform, .{ .position = math.vec3(0, 0.9, 0) });
        try world.setComponent(plug, components.CharacterBody, .{});
        var people: [6]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const side: f32 = if (both_ways and number % 2 == 1) 1 else -1;
            const along = @as(f32, @floatFromInt(number)) * 1.2 - 3;
            person.* = try stage.agent(.{ side * 5, 0, along }, sentTo(.{ -side * 6, 0, along }));
        }
        try stage.run(5);
        // At first they only wait.
        try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
        try stage.run(12);
        for (people) |person| {
            errdefer std.debug.print("{d} is {t} ({t}), both ways: {}\n", .{ person, stage.walker(person).state, stage.walker(person).holdup, both_ways });
            const said = for (stage.fixture.recorder.seen.items) |*event| {
                if (event.source == person and std.mem.eql(u8, event.topic(), "stuck")) break true;
            } else false;
            try testing.expect(said);
        }
        // They go on when it is free.
        world.destroyEntity(plug);
        try stage.run(20);
        try testing.expectEqual(people.len, stage.fixture.recorder.count(.arrived));
    }
}

test "navmesh doorway: when more are in use than have numbers, the next one is open ground" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try twoRooms(&stage, 1.2);
    const agent = try stage.agent(.{ -3, 0, 0 }, sentTo(.{ 5, 0, 0 }));
    const doorways = &stage.navigation.agents.doorways;
    while (doorways.list.items.len == 0) try stage.tick();
    // Every number belongs to a doorway somewhere else.
    var other = doorways.list.items[0];
    for (&other.mouths) |*mouth| mouth.place[0] += 500;
    doorways.list.clearRetainingCapacity();
    try doorways.list.appendNTimes(testing.allocator, other, std.math.maxInt(u16) + 1);
    stage.walker(agent).turnstile = .{};
    try stage.tick();
    try testing.expectEqual(std.math.maxInt(u16) + 1, doorways.list.items.len);
    try testing.expectEqual(.none, stage.walker(agent).turnstile.state);
    // It goes through all the same.
    try stage.run(4);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
}

test "navmesh crowd: at the edge of an opening nobody turns away from it for who comes the other way" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try twoRooms(&stage, 2);
    // Where the wall ends, for who comes along it.
    const first = try stage.agent(.{ 0.56, 0, -4 }, sentTo(.{ -5, 0, 0 }));
    try stage.tick();
    const edge = stage.walker(first).corner;
    try testing.expect(@abs(edge[0]) < 0.7 and @abs(edge[2]) < 1);
    stage.fixture.world.destroyEntity(first);
    // Two who stand right before it, one on either side, with the wall to their right.
    for (0..10) |millimetres| {
        const off = @abs(edge[2]) + @as(f32, @floatFromInt(millimetres)) * 0.001;
        var people: [2]Entity = undefined;
        for (&people, [_]f32{ 1, -1 }) |*person, side| {
            person.* = try stage.agent(.{ side * edge[0], 0, -side * off }, sentTo(.{ -side * 5, 0, side * 2 }));
        }
        for (0..12) |_| {
            try stage.tick();
            for (people, [_]f32{ 1, -1 }) |person, side| {
                errdefer std.debug.print("{d} mm before the edge: {d:.4} m farther off now\n", .{ millimetres, -side * stage.at(person)[2] - off });
                try testing.expect(-side * stage.at(person)[2] < off + 1e-4);
            }
        }
        for (people) |person| stage.fixture.world.destroyEntity(person);
        try stage.tick();
    }
}

test "navmesh crowd: of two who go opposite ways in the two lanes of a wide door neither steps aside" {
    for ([_][2]f32{ .{ 7, 4 }, .{ 4, 7 }, .{ 5, 5 } }) |far| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 2.4);
        var people: [2]Entity = undefined;
        for (&people, [_]f32{ 1, -1 }, far) |*person, side, to| {
            var told = sentTo(.{ -side * to, 0, -side * 0.36 });
            told.radius = 0.35;
            person.* = try stage.agent(.{ side * 0.5, 0, -side * 0.36 }, told);
        }
        try stage.run(0.5);
        for (people, [_]f32{ 1, -1 }) |person, side| {
            const on = 0.5 - side * stage.at(person)[0];
            errdefer std.debug.print("sent {d} and {d} m off: one got on by {d:.2} m\n", .{ far[0], far[1], on });
            try testing.expect(on > 0.95);
        }
    }
}

test "navmesh crowd: whoever goes first at a doorway, once two touch there both make room" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try twoRooms(&stage, 1.2);
    // One goes in, and two come after it.
    var people: [3]Entity = undefined;
    for (&people, [_]f32{ -1.2, -3, -4.5 }) |*person, from| person.* = try stage.agent(.{ from, 0, 0 }, sentTo(.{ 7, 0, 0 }));
    try stage.tick();
    const goes = stage.walker(people[0]);
    const next = stage.walker(people[1]);
    const last = stage.walker(people[2]);
    while (goes.turnstile.state != .goes or next.turnstile.state != .waits or last.turnstile.state != .waits) {
        if (stage.navigation.now > 60) return error.NobodyWaits;
        try stage.tick();
    }
    // Apart, whoever is nearer to it leaves nearly all of the room to be made to
    // the other. Once they touch it does half, and the other no less than before.
    for ([_][2]*const Walker{ .{ goes, next }, .{ next, last } }) |pair| {
        try testing.expectEqual(Share.yielding(0.1), pair[0].shareWith(pair[1], false));
        try testing.expectEqual(0.5, pair[0].shareWith(pair[1], true).push);
        for ([_]bool{ false, true }) |touches| try testing.expectEqual(Share.yielding(0.9), pair[1].shareWith(pair[0], touches));
    }
    // Away from a doorway the one who goes behind makes the room.
    next.turnstile.state = .none;
    last.turnstile.state = .none;
    try testing.expectEqual(Share.yielding(0.1), next.shareWith(last, true));
    try testing.expectEqual(Share.yielding(0.9), last.shareWith(next, true));
}

test "navmesh crowd: who waits at a doorway lets by who goes through, however much it matters" {
    var waits: Walker = .{ .entity = 1, .state = .walking, .orders = .{ .priority = 10 }, .turnstile = .{ .state = .waits, .gate = 3 } };
    const goes: Walker = .{ .entity = 2, .state = .walking, .turnstile = .{ .state = .goes, .gate = 3, .toward = 1 } };
    try testing.expectEqual(Share.yielding(0.9), waits.shareWith(&goes, false));
    try testing.expectEqual(Share.yielding(0.1), goes.shareWith(&waits, false));
    // At another doorway its rank counts, and where the two touch both make room.
    waits.turnstile.gate = 4;
    try testing.expectEqual(Share.none, waits.shareWith(&goes, false));
    try testing.expectEqual(Share{ .push = 0.5, .room = 1 }, waits.shareWith(&goes, true));
    try testing.expectEqual(Share.all, goes.shareWith(&waits, true));
}

test "navmesh crowd: that some matter more than others does not hold up a doorway for one" {
    var seconds: [2]f32 = undefined;
    for (&seconds, [_]usize{ 1, 4 }) |*took, ranks| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1.1);
        var people: [16]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const side: f32 = if (number % 2 == 0) -1 else 1;
            const along = @as(f32, @floatFromInt(number / 2)) * 1.5 - 5.25;
            var told = sentTo(.{ -side * 5, 0, along });
            told.priority = @intCast(number * 7 / 3 % ranks);
            person.* = try stage.agent(.{ side * 5, 0, along }, told);
        }
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        try crowd.arrive(60);
        took.* = @as(f32, @floatFromInt(crowd.ticks)) * dt;
        errdefer std.debug.print("{d} ranks: {d:.3} m into each other\n", .{ ranks, crowd.overlap });
        try testing.expect(crowd.overlap < 0.12);
    }
    errdefer std.debug.print("all alike they took {d:.1} s, and {d:.1} s with four ranks\n", .{ seconds[0], seconds[1] });
    try testing.expect(seconds[1] < seconds[0] * 1.2 + 1);
}

test "navmesh crowd: people of two sizes get through one doorway from either side" {
    // The bigger ones fit through the first one at a time, and the smaller two abreast.
    for ([_]f32{ 1.3, 1.8 }) |door| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, door);
        var people: [20]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const side: f32 = if (number % 2 == 0) -1 else 1;
            const from = 4 + @as(f32, @floatFromInt(number / 10)) * 1.6;
            const along = (@as(f32, @floatFromInt(number / 2 % 5)) - 2) * 1.6;
            var told = sentTo(.{ -side * from, 0, -along });
            told.radius = if (number / 2 % 2 == 0) 0.3 else 0.5;
            person.* = try stage.agent(.{ side * from, 0, along }, told);
        }
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        errdefer std.debug.print("{d} m wide; {d:.3} m into each other at most\n", .{ door, crowd.overlap });
        try crowd.arrive(45);
        try testing.expect(crowd.overlap < 0.1);
    }
}

test "navmesh crowd: whoever came first and goes far or near, all of both crowds get through" {
    for ([_]f32{ 0.35, 0.4 }) |radius| for ([_]bool{ false, true }) |first_goes_far| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1.2);
        var people: [36]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const side: f32 = if (number % 2 == 0) -1 else 1;
            const row = number / 2 / 6;
            const along = (@as(f32, @floatFromInt(number / 2 % 6)) - 2.5) * 1.5;
            const to = if (first_goes_far) people.len / 12 - 1 - row else row;
            var told = sentTo(.{ -side * (3.5 + @as(f32, @floatFromInt(to)) * 1.5), 0, -along });
            told.radius = radius;
            person.* = try stage.agent(.{ side * (3.5 + @as(f32, @floatFromInt(row)) * 1.5), 0, along }, told);
        }
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        errdefer std.debug.print("radius {d}, the first goes far: {}; {d:.3} m into each other at most\n", .{ radius, first_goes_far, crowd.overlap });
        while (stage.fixture.recorder.count(.arrived) < people.len) {
            if (crowd.ticks > 45 * 60) return error.NeverArrived;
            try crowd.step();
            // Somebody's place may be where the others wait; at the doorway nobody is stuck.
            for (people) |person| {
                const own = stage.walker(person);
                try testing.expect(own.state != .stuck or own.turnstile.state == .none);
            }
        }
        try testing.expect(crowd.overlap < 0.08);
    };
}
