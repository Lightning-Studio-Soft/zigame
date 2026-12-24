//! Links that are placed, and doors, with agents that take them.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const test_stage = @import("test_stage.zig");
const search = @import("search.zig");
const grounds_mod = @import("grounds.zig");
const walker_mod = @import("walker.zig");

const Stage = test_stage.Stage;
const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const sentTo = test_stage.sentTo;

fn arrive(stage: *Stage, entity: Entity, seconds: f32) !f32 {
    const before = stage.fixture.recorder.countAbout(.arrived, entity);
    const ticks: usize = @intFromFloat(seconds / test_stage.dt);
    for (0..ticks) |tick| {
        try stage.tick();
        if (stage.fixture.recorder.countAbout(.arrived, entity) > before) return @as(f32, @floatFromInt(tick)) * test_stage.dt;
    }
    const walker = stage.walker(entity);
    const place = stage.at(entity);
    std.debug.print("{s} ({s}) at {d:.2} {d:.2} {d:.2}\n", .{ @tagName(walker.state), @tagName(walker.holdup), place[0], place[1], place[2] });
    return error.NeverArrived;
}

fn send(stage: *Stage, entity: Entity, place: [3]f32) void {
    stage.fixture.world.getComponentMut(entity, NavAgent).?.goTo(place);
}

test "navmesh placed: a ladder is climbed both ways, by whoever climbs ladders" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    _ = try stage.box(.{ 2, 0, -3 }, .{ 8, 4, 3 });
    const ladder = try stage.box(.{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 });
    // From the foot in front of it to the roof behind it.
    try stage.fixture.world.setComponent(ladder, components.NavLink, .{
        .kind = .ladder,
        .start = math.vec3(-0.6, -2, 0),
        .end = math.vec3(0.8, 2, 0),
    });
    const climber = try stage.agent(.{ -4, 0, 2 }, sentTo(.{ 6, 4, 0 }));
    _ = try arrive(&stage, climber, 12);
    // It says what it does, for a game to show the climbing.
    const told_of = for (stage.fixture.recorder.seen.items) |*event| {
        if (event.source == climber and std.mem.eql(u8, event.topic(), components.nav_agent_mod.link_event)) break event.number;
    } else return error.NoEvent;
    try testing.expectEqual(@as(f64, @floatFromInt(@backingInt(@import("link.zig").Kind.ladder))), told_of);
    try testing.expectApproxEqAbs(@as(f32, 4), stage.at(climber)[1], 0.05);
    send(&stage, climber, .{ -4, 0, -2 });
    _ = try arrive(&stage, climber, 12);
    try testing.expectApproxEqAbs(@as(f32, 0), stage.at(climber)[1], 0.05);

    // One who does not climb goes no farther than the wall.
    stage.fixture.world.getComponentMut(climber, NavAgent).?.ladders = false;
    send(&stage, climber, .{ 6, 4, 0 });
    try stage.run(8);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(climber).state);
    try testing.expectEqual(walker_mod.Holdup.no_way, stage.walker(climber).holdup);
    try testing.expect(stage.at(climber)[1] < 0.05);
}

test "navmesh placed: a ninth size gets ground of its own once another is not needed, and the ladders are on it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    _ = try stage.box(.{ 2, 0, -3 }, .{ 8, 4, 3 });
    var ladders: [2]Entity = undefined;
    for (&ladders, [_]f32{ -1.5, 1.5 }) |*ladder, z| {
        ladder.* = try stage.box(.{ 1.8, 0, z - 0.3 }, .{ 2, 4, z + 0.3 });
        try world.setComponent(ladder.*, components.NavLink, .{
            .kind = .ladder,
            .start = math.vec3(-0.8, -2, 0),
            .end = math.vec3(1, 2, 0),
        });
    }
    var small: [8]Entity = undefined;
    for (&small, 0..) |*one, number| {
        const count: f32 = @floatFromInt(number);
        one.* = try stage.agent(.{ -8, 0, count - 4 }, .{ .radius = 0.3 + count * 0.01 });
    }
    try stage.tick();
    var told = sentTo(.{ 6, 4, 0 });
    told.radius = 0.6;
    const ninth = try stage.agent(.{ -4, 0, 2 }, told);
    try stage.tick();
    const grounds = &stage.navigation.grounds;
    // Where the biggest of the others fits, as long as they are there.
    try testing.expectApproxEqAbs(@as(f32, 0.37), grounds.at(stage.walker(ninth).ground).size.radius, 1e-4);
    for (small) |one| world.destroyEntity(one);
    const last = stage.navigation.now;
    _ = try arrive(&stage, ninth, 9);
    // One of the ladders is being moved when it gets its own.
    while (stage.navigation.now < last + grounds_mod.keep_ticks + 10) {
        if (stage.navigation.now > last + grounds_mod.keep_ticks - 10) world.getComponentMut(ladders[0], components.Transform).?.position[2] += 0.01;
        try stage.tick();
    }
    try stage.run(1);
    const own = grounds.at(stage.walker(ninth).ground);
    try testing.expectApproxEqAbs(@as(f32, 0.6), own.size.radius, 1e-4);
    try testing.expectEqual(8, grounds.list.items.len);
    var links: usize = 0;
    for (own.mesh.placed.items) |*placed| links += @intFromBool(placed.salt != 0);
    try testing.expectEqual(2, links);
    // It stood there all the while, and goes down again on the new one.
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, ninth));
    send(&stage, ninth, .{ -4, 0, -2 });
    _ = try arrive(&stage, ninth, 9);
    try testing.expectApproxEqAbs(@as(f32, 0), stage.at(ninth)[1], 0.05);
}

test "navmesh placed: what the ground costs somebody that changes twice while it climbs counts once it is up" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    _ = try stage.box(.{ 2, 0, -8 }, .{ 20, 4, 4 });
    const ladder = try stage.box(.{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 });
    try world.setComponent(ladder, components.NavLink, .{
        .kind = .ladder,
        .start = math.vec3(-0.6, -2, 0),
        .end = math.vec3(0.8, 2, 0),
    });
    // Mud on the straight way over the roof, which is as good as any ground at first.
    const mud = try world.createEntity();
    var area: components.NavArea = .{ .size = math.vec3(2, 1, 4), .cost = 1 };
    area.setName("mud");
    try world.setComponent(mud, components.Transform, .{ .position = math.vec3(10, 4, 0) });
    try world.setComponent(mud, components.NavArea, area);
    const climber = try stage.agent(.{ -4, 0, 2 }, sentTo(.{ 18, 4, 0 }));
    try stage.tick();
    while (stage.walker(climber).state != .crossing) {
        if (stage.navigation.now > 60 * 10) return error.NeverThere;
        try stage.tick();
    }
    const first = stage.walker(climber).filter;
    for ([_][]const u8{ "mud=2", "mud=2", "mud=20" }) |costs| {
        world.getComponentMut(climber, NavAgent).?.setCosts(costs);
        try stage.tick();
    }
    // Those it has now are where those were that it had when it set out.
    try testing.expectEqual(first, stage.walker(climber).filter);
    try testing.expectEqual(walker_mod.State.crossing, stage.walker(climber).state);
    while (stage.at(climber)[0] < 10) {
        if (stage.navigation.now > 60 * 20) return error.NeverThere;
        try stage.tick();
    }
    errdefer std.debug.print("past the mud at {d:.2}\n", .{stage.at(climber)[2]});
    try testing.expect(stage.at(climber)[2] < -3.8);
}

/// Two rooms and a door between them that slides up, or whatever `door` says.
fn twoRooms(stage: *Stage, door: components.Door) !Entity {
    _ = try stage.box(.{ -10, -1, -6 }, .{ 10, 0, 6 });
    _ = try stage.box(.{ -10, 0, -0.1 }, .{ -0.6, 3, 0.1 });
    _ = try stage.box(.{ 0.6, 0, -0.1 }, .{ 10, 3, 0.1 });
    const leaf = try stage.box(.{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 });
    try stage.fixture.world.setComponent(leaf, components.RigidBody, .{ .motion = .kinematic });
    try stage.fixture.world.setComponent(leaf, components.Door, door);
    return leaf;
}

test "navmesh placed: a shut door is opened and walked through, and the next one finds it open" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const leaf = try twoRooms(&stage, .{});
    const first = try stage.agent(.{ 3, 0, -4 }, sentTo(.{ -3, 0, 4 }));
    const shut = try arrive(&stage, first, 12);
    try testing.expect(stage.fixture.world.getComponent(leaf, components.Door).?.open);
    // It waited for the door, 3 m up at 2 m/s, and no longer.
    errdefer std.debug.print("through after {d:.2} s\n", .{shut});
    try testing.expect(shut > 10.0 / 3.5 + 1.2 and shut < 10.0 / 3.5 + 2.4);
    try stage.run(2);
    // Behind an open door the ground goes on, and nothing is waited for.
    const second = try stage.agent(.{ 3, 0, -4 }, sentTo(.{ -3, 0, 4 }));
    const open = try arrive(&stage, second, 12);
    try testing.expect(open < shut - 1);
}

test "navmesh placed: of two who come to a shut door from two sides the nearer opens it, and the other leaves it room" {
    for ([_]f32{ 0, 0.2 }) |farther| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        const leaf = try twoRooms(&stage, .{});
        const people = [2]Entity{
            try stage.agent(.{ -3, 0, -0.5 }, sentTo(.{ 3, 0, 4 })),
            try stage.agent(.{ 3 + farther, 0, -0.5 }, sentTo(.{ -3, 0, 4 })),
        };
        while (!stage.fixture.world.getComponent(leaf, components.Door).?.open) {
            if (stage.navigation.now > 60 * 10) return error.NeverOpened;
            try stage.tick();
        }
        const seconds = @as(f32, @floatFromInt(stage.navigation.now)) * test_stage.dt;
        errdefer std.debug.print("one of them had {d:.1} m farther to it: opened after {d:.2} s\n", .{ farther, seconds });
        try testing.expect(seconds < 1);
        var crowd: test_stage.Crowd = .{ .stage = &stage, .people = &people };
        try crowd.arrive(6);
        try testing.expect(crowd.overlap < 0.08);
    }
}

test "navmesh placed: over a link of the game's own it goes as the game takes it, at once or bit by bit, and those behind wait" {
    for ([_]bool{ false, true }) |is_lift| {
        errdefer std.debug.print("{s}\n", .{if (is_lift) "a lift" else "a portal"});
        var stage = try Stage.init(1);
        defer stage.deinit();
        const world = &stage.fixture.world;
        _ = try stage.box(.{ -10, -1, -4 }, .{ 0, 0, 4 });
        _ = try stage.box(.{ 2, 3, -4 }, .{ 12, 4, 4 });
        const link = try world.createEntity();
        try world.setComponent(link, components.Transform, .{});
        try world.setComponent(link, components.NavLink, .{ .kind = .custom, .start = math.vec3(-1, 0, 0), .end = math.vec3(3, 4, 0) });
        var people: [3]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const row = @as(f32, @floatFromInt(number)) - 1;
            person.* = try stage.agent(.{ -5, 0, row }, sentTo(.{ 9, 4, row * 2 }));
        }
        var waited: [3]f32 = @splat(0);
        while (stage.fixture.recorder.count(.arrived) < people.len) {
            if (stage.navigation.now > 60 * 45) return error.NeverArrived;
            try stage.tick();
            for (people, &waited) |person, *seconds| {
                const walker = stage.walker(person);
                errdefer std.debug.print("{t} ({t}) at {any} after {d:.1} s on it\n", .{ walker.state, walker.holdup, stage.at(person), seconds.* });
                try testing.expect(!stage.saidStuck(person));
                if (walker.crossing == null) continue;
                seconds.* += test_stage.dt;
                // It comes after seven seconds, and stops a step and a half before the end.
                if (seconds.* < 7) continue;
                const position = &world.getComponentMut(person, components.Transform).?.position;
                const goes: f32 = if (is_lift) 2 * test_stage.dt / 4.7 else 1;
                position[0] = @min(position[0] + goes * 2.5, 1.5);
                position[1] = @min(position[1] + goes * 4, 4);
            }
        }
        // Each of them got on it once.
        var taken: usize = 0;
        for (stage.fixture.recorder.seen.items) |*event| taken += @intFromBool(std.mem.eql(u8, event.topic(), components.nav_agent_mod.link_event));
        try testing.expectEqual(people.len, taken);
    }
}

test "navmesh placed: nobody walks through a gate that is still on its way up" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // Somebody else opened it as the agent set out: 3 m up in 12 s.
    const leaf = try twoRooms(&stage, .{ .speed = 0.25, .open = true });
    const walker = try stage.agent(.{ 3, 0, -4 }, sentTo(.{ -3, 0, 4 }));
    while (stage.at(walker)[2] < -0.2) {
        if (stage.navigation.now > 60 * 16) return error.NeverThrough;
        try stage.tick();
    }
    const door = stage.fixture.world.getComponent(leaf, components.Door).?;
    errdefer std.debug.print("in the doorway after {d:.2} s, the gate {d:.2} m up\n", .{ @as(f32, @floatFromInt(stage.navigation.now)) * test_stage.dt, door.progress * 3 });
    try testing.expect(door.progress > 0.95);
    try testing.expect(stage.navigation.now < 60 * 13);
    _ = try arrive(&stage, walker, 4);
}

test "navmesh placed: those behind who opens a gate go through as soon as it is all but open" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // 3 m up in 3 s. Who waited for it to stand would be there after 9.8 s.
    _ = try twoRooms(&stage, .{ .speed = 1 });
    var people: [6]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const along = 1 + @as(f32, @floatFromInt(number % 3));
        const row: f32 = @floatFromInt(number / 3);
        person.* = try stage.agent(.{ along, 0, -3 - row }, sentTo(.{ -along, 0, 3 + row }));
    }
    var crowd: test_stage.Crowd = .{ .stage = &stage, .people = &people };
    try crowd.arrive(9.3);
    try testing.expect(crowd.overlap < 0.08);
}

test "navmesh placed: a heavy gate that is still on its way up after ten seconds is waited for, by those behind as well" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // 3 m up in 12 s.
    _ = try twoRooms(&stage, .{ .speed = 0.25 });
    var people: [6]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const along = 3 + @as(f32, @floatFromInt(number));
        person.* = try stage.agent(.{ along, 0, -4 }, sentTo(.{ -along, 0, 4 }));
    }
    var crowd: test_stage.Crowd = .{ .stage = &stage, .people = &people };
    while (stage.fixture.recorder.count(.arrived) < people.len) {
        if (crowd.ticks > 60 * 25) return error.NeverArrived;
        try crowd.step();
        for (people, 0..) |person, number| {
            errdefer std.debug.print("number {d} is stuck after {d:.2} s, {t}\n", .{ number, @as(f32, @floatFromInt(crowd.ticks)) * test_stage.dt, stage.walker(person).holdup });
            try testing.expect(!stage.saidStuck(person));
        }
    }
    try testing.expect(crowd.ticks > 60 * 12);
}

test "navmesh placed: a door with a switch, one that is off and an agent that opens none keep it shut" {
    const Case = struct { door: components.Door = .{}, doors: bool = true };
    var named: components.Door = .{};
    @memcpy(named.link[0..5], "vault");
    named.link_len = 5;
    for ([_]Case{ .{ .door = named }, .{ .door = .{ .enabled = false } }, .{ .doors = false } }, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var stage = try Stage.init(1);
        defer stage.deinit();
        const leaf = try twoRooms(&stage, case.door);
        var told = sentTo(.{ -3, 0, 4 });
        told.doors = case.doors;
        const agent = try stage.agent(.{ 3, 0, -4 }, told);
        try stage.run(6);
        try testing.expect(!stage.fixture.world.getComponent(leaf, components.Door).?.open);
        try testing.expect(stage.at(agent)[2] < 0);
        try testing.expectEqual(walker_mod.State.stuck, stage.walker(agent).state);
        // Opened by somebody else it is a way for all of them.
        stage.fixture.world.getComponentMut(leaf, components.Door).?.enabled = true;
        stage.fixture.world.getComponentMut(leaf, components.Door).?.open = true;
        _ = try arrive(&stage, agent, 10);
    }
}

test "navmesh placed: on a client of a match a walker waits at the door its host moves, and walks through once it is open" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const leaf = try twoRooms(&stage, .{});
    // There is a way round the wall, and it is no reason to take it.
    _ = try stage.box(.{ 10, -1, -6 }, .{ 14, 0, 6 });
    const world = &stage.fixture.world;
    try stage.navigation.placing.remember(world);
    world.removeComponent(leaf, components.Door);
    const agent = try stage.agent(.{ 3, 0, -4 }, sentTo(.{ -3, 0, 4 }));
    try stage.run(4);
    try testing.expectEqual(walker_mod.Holdup.doorway, stage.walker(agent).holdup);
    try testing.expect(stage.at(agent)[2] < 0 and @abs(stage.at(agent)[0]) < 0.7);
    // What the host sends lifts the leaf.
    const shut = world.getComponent(leaf, components.Transform).?.position;
    for (1..91) |tick| {
        world.getComponentMut(leaf, components.Transform).?.position[1] = shut[1] + @as(f32, @floatFromInt(tick)) / 30;
        try stage.tick();
    }
    try testing.expect(try arrive(&stage, agent, 6) < 3);
}

test "navmesh placed: who can jump takes the gap, the others go round, and a third can't get there" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    // Two roofs 2 m apart, a long bridge between them, and a third roof on its own.
    _ = try stage.box(.{ 0, 0, 0 }, .{ 4, 3, 16 });
    _ = try stage.box(.{ 6, 0, 0 }, .{ 10, 3, 16 });
    _ = try stage.box(.{ 4, 2.5, 14 }, .{ 6, 3, 16 });
    _ = try stage.box(.{ 12.5, 0, 0 }, .{ 16, 3, 4 });
    const from = [3]f32{ 2, 3, 2 };
    const to = [3]f32{ 8, 3, 2 };
    const walks = try stage.agent(from, sentTo(to));
    const round = try arrive(&stage, walks, 15);
    var told = sentTo(to);
    told.jump_far = 2.2;
    const jumps = try stage.agent(from, told);
    const over = try arrive(&stage, jumps, 15);
    try testing.expect(round > 7.5 and over < 3.2);
    const place = stage.at(jumps);
    try testing.expect(search.flatDistance(place, to) < 1 and @abs(place[1] - 3) < 0.05);
    // 2.5 m is farther than it jumps.
    send(&stage, jumps, .{ 14, 3, 2 });
    try stage.run(6);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(jumps).state);
    try testing.expect(stage.at(jumps)[0] < 10);
}

test "navmesh placed: a link that ends on ground nobody has built yet is a way there and back" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // Two islands far apart, and the goal well beyond the end of the rope ladder.
    _ = try stage.box(.{ 2, -1, 3 }, .{ 6.5, 0, 5 });
    _ = try stage.box(.{ 30, 3, 3 }, .{ 60, 4, 5 });
    const rope = try stage.fixture.world.createEntity();
    try stage.fixture.world.setComponent(rope, @import("../math/transform.zig").Transform, .{ .position = math.vec3(6, 0, 4) });
    try stage.fixture.world.setComponent(rope, components.NavLink, .{ .kind = .ladder, .end = math.vec3(24.5, 4, 0) });
    const up = try stage.agent(.{ 3, 0, 4 }, sentTo(.{ 58, 4, 4 }));
    _ = try arrive(&stage, up, 40);
    const down = try stage.agent(.{ 58, 4, 4 }, sentTo(.{ 3, 0, 4 }));
    _ = try arrive(&stage, down, 40);
}

test "navmesh placed: a link that is moved, switched off or taken away goes with it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -4, 0, 0 }, .{ 0, 1, 4 });
    _ = try stage.box(.{ 6, 0, 0 }, .{ 10, 1, 4 });
    const rope = try world.createEntity();
    try world.setComponent(rope, @import("../math/transform.zig").Transform, .{ .position = math.vec3(0, 1, 2) });
    try world.setComponent(rope, components.NavLink, .{ .kind = .jump, .start = math.vec3(-0.5, 0, 0), .end = math.vec3(6.5, 0, 0) });
    var told = sentTo(.{ 8, 1, 2 });
    told.jump_far = 1;
    const agent = try stage.agent(.{ -2, 1, 2 }, told);
    _ = try arrive(&stage, agent, 12);
    // The way back is shut.
    world.getComponentMut(rope, components.NavLink).?.enabled = false;
    send(&stage, agent, .{ -2, 1, 2 });
    try stage.run(3);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(agent).state);
    world.getComponentMut(rope, components.NavLink).?.enabled = true;
    _ = try arrive(&stage, agent, 12);
    world.destroyEntity(rope);
    send(&stage, agent, .{ 8, 1, 2 });
    try stage.run(3);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(agent).state);
}
