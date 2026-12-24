//! Agents on the move, in a level of boxes and without a physics engine.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const support = @import("../components/behaviour_test_support.zig");
const Transform = @import("../math/transform.zig").Transform;
const hierarchy = @import("../scene/hierarchy.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const test_stage = @import("test_stage.zig");
const system = @import("system.zig");
const search = @import("search.zig");
const avoid = @import("avoid.zig");
const questions = @import("questions.zig");
const walker_mod = @import("walker.zig");

const Entity = support.Entity;
const Stage = test_stage.Stage;
const Crowd = test_stage.Crowd;
const sentTo = test_stage.sentTo;
const twoRooms = test_stage.twoRooms;
const NavAgent = components.NavAgent;
const dt = support.dt;

/// Metres from a place to an upright box, seen from above.
fn besideBox(place: [3]f32, low: [2]f32, high: [2]f32) f32 {
    const x = @max(low[0] - place[0], place[0] - high[0], 0);
    const z = @max(low[1] - place[2], place[2] - high[1], 0);
    return @sqrt(x * x + z * z);
}

test "navmesh agent: it goes where it is sent, round the wall, and says that it arrived" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.box(.{ -6, 0, -0.2 }, .{ 6, 3, 0.2 });
    const entity = try stage.agent(.{ 0, 0.9, -4 }, sentTo(.{ 0, 0, 4 }));
    var before = stage.at(entity);
    var walked: f32 = 0;
    for (0..60 * 10) |_| {
        try stage.tick();
        const now = stage.at(entity);
        const step = search.distance(before, now);
        // Never through the wall, never faster than told, its height kept.
        try testing.expect(step <= 3.5 * dt + 1e-4);
        try testing.expect(besideBox(now, .{ -6, -0.2 }, .{ 6, 0.2 }) > 0.36);
        try testing.expectApproxEqAbs(@as(f32, 0.9), now[1], 0.02);
        walked += step;
        before = now;
        if (stage.fixture.recorder.count(.arrived) > 0) break;
    } else return error.NeverArrived;
    try testing.expect(search.flatDistance(before, .{ 0, 0, 4 }) <= 0.31);
    // The string a body's radius round the end of the wall is 15.43 m long.
    try testing.expect(walked > 15.0 and walked < 15.43 + 0.25);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(entity).state);
    try stage.run(1);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
    try testing.expect(search.distance(before, stage.at(entity)) < 0.2);
}

test "navmesh agent: 20 and 100 km from the origin it goes round the wall as it does there" {
    var seconds: [3]f32 = undefined;
    for (&seconds, [_]f32{ 0, 20_000, -100_000 }) |*took, far| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ far - 12, -1, far - 12 }, .{ far + 12, 0, far + 12 });
        // A wall with its open end 9 m off, and a step to walk up behind it.
        _ = try stage.box(.{ far - 0.5, 0, far - 12 }, .{ far + 0.5, 3, far + 5 });
        _ = try stage.box(.{ far + 3, 0, far - 6 }, .{ far + 9, 0.25, far + 2 });
        const goal = [3]f32{ far + 6, 0.25, far - 3 };
        const agent = try stage.agent(.{ far - 6, 0, far - 4 }, sentTo(goal));
        errdefer std.debug.print("{d:.0} m from the origin it is {t} at {any}\n", .{ far, stage.walker(agent).state, stage.at(agent) });
        while (stage.fixture.recorder.count(.arrived) == 0) {
            if (stage.navigation.now > 60 * 12) return error.NeverArrived;
            try stage.tick();
        }
        try testing.expect(search.distance(stage.at(agent), goal) < 0.35);
        took.* = @as(f32, @floatFromInt(stage.navigation.now)) * dt;
    }
    errdefer std.debug.print("it took {any} s\n", .{seconds});
    // A step of 58 mm is rounded to 8 mm at the farther place.
    for (seconds[1..]) |took| try testing.expectApproxEqAbs(seconds[0], took, 0.5);
}

test "navmesh agent: 500 km out under a floating origin it walks as fast and as evenly as at home" {
    for ([_]f32{ 0, 200_000, -500_000 }) |out| for ([_]f32{ 1, 3.5 }) |speed| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        // The level is near the origin; what is far off is where that came from.
        stage.reader.lay.origin = .{ out, 0, out };
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        var told = sentTo(.{ 12, 0, 6 });
        told.speed = speed;
        const agent = try stage.agent(.{ -12, 0, -6 }, told);
        try stage.run(1);
        const begins = stage.at(agent);
        var before = begins;
        errdefer std.debug.print("{d:.0} km out, at {d} m/s: from {any} to {any}\n", .{ out / 1000, speed, begins, before });
        for (0..60 * 4) |_| {
            try stage.tick();
            const step = search.flatDistance(before, stage.at(agent));
            before = stage.at(agent);
            try testing.expectApproxEqRel(speed * dt, step, 0.05);
        }
        try testing.expectApproxEqRel(speed * 4, search.flatDistance(begins, before), 0.01);
        try testing.expect(!stage.navigation.agents.warned_far);
        // It is told once that this is too far.
        stage.reader.lay.origin = .{ 0, 0, 550_000 };
        try stage.tick();
        try testing.expect(stage.navigation.agents.warned_far);
    };
}

test "navmesh agent: a patrol walks its points, waits at each and says when it starts over" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    var told: NavAgent = .{ .wait = 0.5, .loop = .loop };
    const points = [_][3]f32{ .{ 5, 0, 0 }, .{ 5, 0, 5 }, .{ 0, 0, 5 } };
    for (points, told.points[0..3]) |from, *point| point.position = math.vec3(from[0], from[1], from[2]);
    told.point_count = 3;
    const entity = try stage.agent(.{ 0, 0, 0 }, told);
    try stage.run(9);
    try testing.expect(stage.fixture.recorder.countAbout(.arrived, entity) >= 4);
    try testing.expect(stage.fixture.recorder.countAbout(.loop, entity) >= 1);
    // A `Mover` beside an agent with nowhere to go hands over its points.
    var mover: components.Mover = .{ .speed = 5, .loop = .once };
    mover.points[0].position = math.vec3(-8, 0, 0);
    mover.point_count = 1;
    const guard = try stage.agent(.{ -8, 0, -12 }, .{});
    _ = try stage.box(.{ -10, 0, -6.2 }, .{ -6, 2, -5.8 });
    try stage.fixture.world.setComponent(guard, components.Mover, mover);
    try stage.run(4);
    try testing.expect(search.flatDistance(stage.at(guard), .{ -8, 0, 0 }) < 0.35);
}

test "navmesh agent: a patrol begins at the point it is told, and goes on from where it was after a chase" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    var told: NavAgent = .{ .loop = .loop, .next_point = 2 };
    const points = [_][3]f32{ .{ 8, 0, 0 }, .{ 8, 0, 8 }, .{ 0, 0, 8 } };
    for (points, told.points[0..3]) |from, *point| point.position = math.vec3(from[0], from[1], from[2]);
    told.point_count = 3;
    const entity = try stage.agent(.{ 0, 0, 0 }, told);
    const world = &stage.fixture.world;
    const nextOf = struct {
        fn of(of_world: *const @TypeOf(stage.fixture.world), who: Entity) u8 {
            return of_world.getComponent(who, NavAgent).?.next_point;
        }
    }.of;
    try stage.run(2);
    try testing.expectEqual(2, nextOf(world, entity));
    try testing.expect(stage.at(entity)[2] > 5);
    try stage.run(2);
    // Past the last point it says that it goes to the first.
    try testing.expectEqual(0, nextOf(world, entity));
    // It sees somebody and is led away, and then takes up its patrol.
    const seen = try stage.fixture.spawnAt("seen", math.vec3(-10, 0, -10));
    world.getComponentMut(entity, NavAgent).?.target = seen;
    try stage.run(2);
    world.getComponentMut(entity, NavAgent).?.target = @import("../ecs/world.zig").null_entity;
    world.getComponentMut(entity, NavAgent).?.next_point = 1;
    try stage.run(0.1);
    try testing.expectEqual(1, stage.walker(entity).goal.?.number);
    world.getComponentMut(entity, NavAgent).?.target = seen;
    try stage.run(1);
    world.getComponentMut(entity, NavAgent).?.target = @import("../ecs/world.zig").null_entity;
    try stage.run(0.1);
    try testing.expectEqual(1, stage.walker(entity).goal.?.number);
    // Other points begin at the first.
    world.getComponentMut(entity, NavAgent).?.points[0].position = math.vec3(-8, 0, 0);
    try stage.run(0.1);
    try testing.expectEqual(0, stage.walker(entity).goal.?.number);
    try testing.expectEqual(0, nextOf(world, entity));
}

test "navmesh agent: told on its way that this is the last round, it goes on from where it is, and round again when it is told to" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    var told: NavAgent = .{};
    const points = [_][3]f32{ .{ 5, 0, 0 }, .{ 5, 0, 5 }, .{ 0, 0, 5 } };
    for (points, told.points[0..3]) |from, *point| point.position = math.vec3(from[0], from[1], from[2]);
    told.point_count = 3;
    const guard = try stage.agent(.{ 0, 0, 0 }, told);
    const agent = stage.fixture.world.getComponentMut(guard, NavAgent).?;
    // On its way to the second point.
    try stage.run(2);
    try testing.expectEqual(1, agent.next_point);
    agent.loop = .once;
    try stage.run(0.1);
    try testing.expectEqual(1, stage.walker(guard).goal.?.number);
    try stage.run(5);
    try testing.expectEqual(3, stage.fixture.recorder.countAbout(.arrived, guard));
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(guard).state);
    try testing.expect(search.flatDistance(stage.at(guard), points[2]) < 0.35);
    agent.loop = .ping_pong;
    try stage.run(0.1);
    try testing.expectEqual(0, stage.walker(guard).goal.?.number);
}

/// The places of somebody who is put down in the tick another one is taken
/// away: on the id that one had, or on an id of their own.
fn putInPlaceOf(own_id: bool, walked: []Transform) !void {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    var told: NavAgent = .{ .wait = 30 };
    told.points[0].position = math.vec3(5, 0, 0);
    told.points[1].position = math.vec3(5, 0, 5);
    told.point_count = 2;
    // Its middle is 0.9 m over the ground, and it waits at its first point.
    const gone = try stage.agent(.{ 0, 0.9, 0 }, told);
    try stage.run(3);
    try testing.expectEqual(walker_mod.Holdup.waiting, stage.walker(gone).holdup);
    if (!own_id) world.destroyEntity(gone);
    const next = try stage.agent(.{ -8, 0, 0 }, told);
    if (own_id) world.destroyEntity(gone);
    try testing.expectEqual(own_id, next != gone);
    for (walked) |*place| {
        try stage.tick();
        place.* = world.getComponent(next, Transform).?.*;
    }
    try testing.expect(stage.fixture.positionOf(next)[0] > 4.5);
}

test "navmesh agent: who is put down on the id of one that is gone walks as on an id of its own" {
    var walked: [2][300]Transform = undefined;
    for (&walked, [_]bool{ false, true }) |*places, own_id| try putInPlaceOf(own_id, places);
    for (&walked[0], &walked[1], 0..) |*on_its_id, *on_its_own, tick| {
        errdefer std.debug.print("tick {d}\n", .{tick});
        try testing.expectEqual(on_its_own.position, on_its_id.position);
        try testing.expectEqual(on_its_own.rotation, on_its_id.rotation);
    }
}

test "navmesh agent: who is found in the air over a link, as in a saved game, ends as high over the ground as it began" {
    const link_mod = @import("link.zig");
    for ([_]link_mod.Kind{ .ladder, .jump, .drop, .custom }) |kind| for ([_]f32{ 0, 0.9 }) |over| for ([_]f32{ 2.6, 1.7, 1, 0.4 }) |height| {
        // The game's own lift sets it down from less than a metre.
        if (kind == .custom and height < 1) continue;
        errdefer std.debug.print("on a {t}, {d} m over its feet, found {d} m up\n", .{ kind, over, height });
        var stage = try Stage.init(1);
        defer stage.deinit();
        const world = &stage.fixture.world;
        _ = try stage.box(.{ -10, -1, -6 }, .{ 2, 0, 6 });
        _ = try stage.box(.{ 2, 0, -6 }, .{ 10, 4, 6 });
        const link = try world.createEntity();
        try world.setComponent(link, Transform, .{});
        const foot = math.vec3(1.2, 0, 0);
        const top = math.vec3(2.8, 4, 0);
        try world.setComponent(link, components.NavLink, .{ .kind = kind, .start = if (kind == .ladder) foot else top, .end = if (kind == .ladder) top else foot });
        var told = sentTo(.{ -7, 0, 3 });
        if (kind == .jump or kind == .drop) told.jump_far = 2;
        if (kind == .drop) told.drop = 5;
        const agent = try stage.agent(.{ 6, 4 + over, 1 }, told);
        var found = false;
        for (0..60 * 30) |_| {
            try stage.tick();
            const walker = stage.walker(agent);
            if (walker.state == .arrived) break;
            const crossing = walker.crossing orelse continue;
            if (kind == .custom) {
                // The game lets it down, a metre and a half a second.
                const position = &world.getComponentMut(agent, Transform).?.position;
                position.* += math.vec3(-0.01, -0.025, 0);
            }
            if (found or stage.at(agent)[1] - over > height) continue;
            try testing.expectEqual(kind, crossing.kind);
            // Nothing is known of it but what its components say.
            stage.navigation.reset();
            found = true;
        }
        try testing.expect(found);
        try testing.expectEqual(walker_mod.State.arrived, stage.walker(agent).state);
        try testing.expectApproxEqAbs(over, stage.at(agent)[1], 0.05);
        try testing.expectApproxEqAbs(over, world.getComponent(agent, NavAgent).?.over_ground, 0.05);
    };
}

test "navmesh agent: who is knocked up into the air while it is switched off comes down on its feet" {
    for ([_]f32{ 0, 0.9 }) |over| for ([_]f32{ 0.3, 1.2, 2.5 }) |height| {
        errdefer std.debug.print("{d} m over its feet, {d} m up\n", .{ over, height });
        var stage = try Stage.init(1);
        defer stage.deinit();
        const world = &stage.fixture.world;
        _ = try stage.box(.{ -10, -1, -6 }, .{ 10, 0, 6 });
        const agent = try stage.agent(.{ -6, over, 0 }, sentTo(.{ 6, 0, 0 }));
        try stage.run(1);
        world.getComponentMut(agent, NavAgent).?.enabled = false;
        try stage.tick();
        world.getComponentMut(agent, Transform).?.position += math.vec3(-1, height, 0.5);
        try stage.tick();
        world.getComponentMut(agent, NavAgent).?.enabled = true;
        for (0..60) |tick| {
            errdefer std.debug.print("{d} ticks after it was switched on\n", .{tick});
            try stage.tick();
            try testing.expectApproxEqAbs(over, stage.at(agent)[1], 0.05);
        }
        // Thrown is not walked: it does not go on at that speed.
        try testing.expect(avoid.lengthOf(stage.walker(agent).velocity) < 3.6);
    };
}

test "navmesh agent: it is carried as high as it is told, also when that changes on its way" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -10, -1, -6 }, .{ 10, 0, 6 });
    var told = sentTo(.{ 8, 0, 0 });
    told.over_ground = 3;
    const drone = try stage.agent(.{ -8, 3, 0 }, told);
    var before = stage.at(drone);
    for (0..240) |tick| {
        // Up and down as it flies.
        const over = 3 + 0.5 * @sin(@as(f32, @floatFromInt(tick)) * 0.05);
        world.getComponentMut(drone, NavAgent).?.over_ground = over;
        try stage.tick();
        const place = stage.at(drone);
        if (tick < 10) {
            before = place;
            continue;
        }
        try testing.expectApproxEqAbs(over, place[1], 0.03);
        // It neither stops for it nor looks for its way again.
        if (tick > 60) try testing.expect(place[0] - before[0] > 0.05);
        before = place;
    }
    try testing.expect(stage.navigation.agents.searches < 10);
    // Nonsense is what was there before.
    for ([_]f32{ std.math.nan(f32), -7 }) |nonsense| {
        const was = stage.at(drone)[1];
        world.getComponentMut(drone, NavAgent).?.over_ground = nonsense;
        try stage.tick();
        try testing.expectApproxEqAbs(was, stage.at(drone)[1], 1e-3);
        try testing.expectApproxEqAbs(was, world.getComponent(drone, NavAgent).?.over_ground, 0.03);
    }
    // Whoever asks where it stands is told where its feet are, also while it is switched off.
    world.getComponentMut(drone, NavAgent).?.enabled = false;
    try stage.tick();
    var ask: questions.Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
    try testing.expectApproxEqAbs(@as(f32, 0), ask.placeOf(.{ .entity = drone }).?[1], 0.05);
}

test "navmesh agents: a body put down on the id of one that is gone has not run there" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.agent(.{ 5, 0, 5 }, .{});
    const bodyAt = struct {
        fn put(on: *Stage, x: f32) !Entity {
            const entity = try on.fixture.spawnAt("passer-by", math.vec3(x, 0.9, 0));
            try on.fixture.world.setComponent(entity, components.CharacterBody, .{});
            return entity;
        }
    }.put;
    const gone = try bodyAt(&stage, 0);
    try stage.tick();
    world.getComponentMut(gone, Transform).?.position[0] = 0.1;
    try stage.tick();
    try testing.expectApproxEqAbs(@as(f32, 0.1 / dt), stage.navigation.agents.bystanders.get(gone).?.velocity[0], 0.01);
    world.destroyEntity(gone);
    const next = try bodyAt(&stage, 1);
    try testing.expectEqual(gone, next);
    try stage.tick();
    try testing.expectEqual(@Vector(2, f32){ 0, 0 }, stage.navigation.agents.bystanders.get(next).?.velocity);
}

test "navmesh agent: whoever gets the id of somebody who is gone is not followed in their place" {
    // In the same tick, in the next one, and later.
    for ([_]u32{ 0, 1, 20 }) |ticks| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        const world = &stage.fixture.world;
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        const prey = try stage.fixture.spawnAt("prey", math.vec3(10, 0, 0));
        const hunter = try stage.agent(.{ 0, 0, 0 }, .{ .target = prey });
        // One has a place of its own to go back to, and one is switched off.
        var told = sentTo(.{ 0, 0, -6 });
        told.target = prey;
        const guard = try stage.agent(.{ 0, 0, -2 }, told);
        const sleeper = try stage.agent(.{ -5, 0, 0 }, .{ .enabled = false, .target = prey });
        try stage.run(1);
        world.destroyEntity(prey);
        for (0..ticks) |_| try stage.tick();
        try testing.expectEqual(prey, try stage.fixture.spawnAt("somebody else", math.vec3(-10, 0, 10)));
        const before = stage.at(hunter);
        if (ticks > 0) world.getComponentMut(sleeper, NavAgent).?.enabled = true;
        try stage.run(4);
        errdefer std.debug.print("{d} ticks later: the hunter is at {any}, the guard at {any}\n", .{ ticks, stage.at(hunter), stage.at(guard) });
        try testing.expect(search.flatDistance(before, stage.at(hunter)) < 1);
        try testing.expectEqual(walker_mod.State.idle, stage.walker(hunter).state);
        try testing.expect(search.flatDistance(stage.at(guard), .{ 0, 0, -6 }) < 0.35);
        try testing.expect(search.flatDistance(stage.at(sleeper), .{ -5, 0, 0 }) < 0.01);
        // And it can be sent after that one, as after anybody.
        world.getComponentMut(hunter, NavAgent).?.target = prey;
        try stage.run(6);
        try testing.expect(search.flatDistance(stage.at(hunter), .{ -10, 0, 10 }) < 0.6);
    }
}

test "navmesh agent: who walks looks where it goes in every tick, straight along an axis as well" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    const ways = [_][2]f32{ .{ 0, 1 }, .{ 0, -1 }, .{ 1, 0 }, .{ -1, 0 } };
    var people: [4 * ways.len]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const way = ways[number % ways.len];
        const lane: f32 = @floatFromInt(number / ways.len);
        const from = [2]f32{ way[1] * (lane + 1) - way[0] * 10, way[0] * (lane + 1) - way[1] * 10 };
        var told = sentTo(.{ from[0] + way[0] * 20, 0, from[1] + way[1] * 20 });
        // They gather speed all the way, and nobody steps aside.
        told.speed = 1.7 + lane;
        told.acceleration = 0.8;
        told.avoid = false;
        person.* = try stage.agent(.{ from[0], 0, from[1] }, told);
    }
    for (0..300) |tick| {
        try stage.tick();
        // The first have to turn right round.
        if (tick < 30) continue;
        for (people, 0..) |person, number| {
            const way = ways[number % ways.len];
            const ahead = world.getComponent(person, Transform).?.forward();
            errdefer std.debug.print("tick {d}: along {d} {d} it looks to {d:.3} {d:.3}\n", .{ tick, way[0], way[1], ahead[0], ahead[2] });
            try testing.expectApproxEqAbs(way[0], ahead[0], 1e-3);
            try testing.expectApproxEqAbs(way[1], ahead[2], 1e-3);
        }
    }
}

test "navmesh agent: turned by somebody else, it turns on from there and never walks sideways" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    const entity = try stage.agent(.{ -8, 0, 0 }, sentTo(.{ -2, 0, 0 }));
    try stage.run(3);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(entity).state);
    // It came looking along x. A script has it look out of a window meanwhile.
    world.getComponentMut(entity, Transform).?.rotation = math.qidentity;
    try stage.run(0.5);
    try testing.expect(world.getComponent(entity, Transform).?.forward()[2] < -0.999);
    // Then it goes on the way it came, and later it is turned on its way.
    world.getComponentMut(entity, NavAgent).?.goTo(.{ 14, 0, 0 });
    var before = world.getComponent(entity, Transform).?.forward();
    for (0..180) |tick| {
        const agent = world.getComponentMut(entity, NavAgent).?;
        if (tick == 90) {
            agent.facing = .none;
            world.getComponentMut(entity, Transform).?.rotation = math.vec4(0, 1, 0, 0);
            before = world.getComponent(entity, Transform).?.forward();
        }
        if (tick == 100) agent.facing = .travel;
        try stage.tick();
        const ahead = world.getComponent(entity, Transform).?.forward();
        errdefer std.debug.print("tick {d}: from {d:.3} {d:.3} to {d:.3} {d:.3}\n", .{ tick, before[0], before[2], ahead[0], ahead[2] });
        // 540 degrees a second are 9 in a tick.
        try testing.expect(before[0] * ahead[0] + before[2] * ahead[2] > 0.985);
        if (tick >= 90 and tick < 100) try testing.expect(ahead[2] > 0.999);
        if ((tick >= 20 and tick < 90) or tick >= 120) try testing.expect(ahead[0] > 0.999);
        before = ahead;
    }
}

test "navmesh agent: below a parent that stands, turns and is scaled anyhow it walks and looks as on its own" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.box(.{ -6, 0, -0.2 }, .{ 6, 3, 0.2 });
    var told = sentTo(.{ 0, 0, 4 });
    told.avoid = false;
    const alone = try stage.agent(.{ 0, 0.9, -4 }, told);
    const group = try world.createEntity();
    try world.setComponent(group, Transform, .{ .position = math.vec3(3, 1, -2), .rotation = math.quatFromAxisAngle(math.vec3_up, 2), .scale = math.splat3(2) });
    const child = try stage.agent(.{ 0, 0, 0 }, told);
    try world.setParent(child, group);
    world.getComponentMut(child, Transform).?.* = world_matrices.localOf(world, child, world.getComponent(alone, Transform).?.*);
    for (0..60 * 6) |tick| {
        try stage.tick();
        const own = world.getComponent(alone, Transform).?;
        const below = hierarchy.worldTransform(world, child);
        errdefer std.debug.print("tick {d}\n", .{tick});
        try testing.expect(math.length3(own.position - below.position)[0] < 2e-3);
        try testing.expect(math.length3(own.forward() - below.forward())[0] < 2e-3);
    }
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(child).state);
}

test "navmesh agent: it follows a target and stops at the distance it was told" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    const target = try stage.fixture.spawnAt("runner", math.vec3(6, 0, 0));
    const entity = try stage.agent(.{ 0, 0, 0 }, .{ .target = target, .stop_distance = 2, .speed = 5 });
    try stage.run(2.5);
    try testing.expectApproxEqAbs(@as(f32, 2), search.flatDistance(stage.at(entity), .{ 6, 0, 0 }), 0.35);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
    // It runs in a circle, slower than its follower.
    for (0..60 * 6) |number| {
        const angle = @as(f32, @floatFromInt(number)) * dt * 0.5;
        stage.fixture.world.getComponentMut(target, Transform).?.position = math.vec3(6 * @cos(angle), 0, 6 * @sin(angle));
        try stage.tick();
        const position = stage.fixture.positionOf(target);
        try testing.expect(search.flatDistance(stage.at(entity), .{ position[0], 0, position[2] }) < 3.6);
    }
}

test "navmesh agent: who follows somebody is there soon after they stop, wherever that is" {
    for (0..10) |number| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -4, -1, -4 }, .{ 16, 0, 4 });
        const target = try stage.fixture.spawnAt("runner", math.vec3(3, 0, 0));
        const entity = try stage.agent(.{ 0, 0, 0 }, .{ .target = target, .stop_distance = 0.8, .speed = 5 });
        for (0..60 + number) |_| {
            stage.fixture.world.getComponentMut(target, Transform).?.position[0] += 4 * dt;
            try stage.tick();
        }
        try testing.expect(stage.walker(entity).state == .walking);
        const place = stage.at(target);
        errdefer std.debug.print("after {d} ticks: {t} ({t}), {d:.2} m away\n", .{ 60 + number, stage.walker(entity).state, stage.walker(entity).holdup, search.flatDistance(stage.at(entity), place) });
        try stage.run(1);
        try testing.expectEqual(.arrived, stage.walker(entity).state);
        try testing.expect(search.flatDistance(stage.at(entity), place) <= 0.8);
    }
}

/// A thin wall with a way round its end. The cells lie so that two can stand
/// less than a metre apart with it in between.
const thin_wall = 0.066;

fn thinWall(stage: *Stage) !void {
    _ = try stage.box(.{ -8, -1, -6 }, .{ 8, 0, 8 });
    _ = try stage.box(.{ thin_wall - 0.02, 0, -6 }, .{ thin_wall + 0.02, 3, 2 });
}

/// Somebody who stands there: an agent, or a body like the player's.
fn somebody(stage: *Stage, place: [3]f32, is_agent: bool) !Entity {
    if (is_agent) return stage.agent(place, .{});
    const body = try stage.fixture.spawnAt("player", math.vec3(place[0], place[1] + 0.9, place[2]));
    try stage.fixture.world.setComponent(body, components.CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    return body;
}

test "navmesh agent: nobody is there while a wall is between them and what they were sent to" {
    // A switch on one side of the wall. One comes to it in its own room, and
    // then one who stands right behind it, nearer than its stop distance.
    for ([_]f32{ 0.3, 0.8, 2 }) |stop| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try thinWall(&stage);
        var told = sentTo(.{ thin_wall - 0.02, 1.2, -1 });
        told.stop_distance = stop;
        const first = try stage.agent(.{ -0.4, 0, -1 }, told);
        try stage.run(0.5);
        try testing.expectEqual(.arrived, stage.walker(first).state);
        const second = try stage.agent(.{ 0.55, 0, -1 }, told);
        try stage.run(6);
        for ([_]Entity{ first, second }) |one| {
            const place = stage.at(one);
            errdefer std.debug.print("told to stop at {d} m: {t} ({t}) at {d:.2} {d:.2}\n", .{ stop, stage.walker(one).state, stage.walker(one).holdup, place[0], place[2] });
            try testing.expectEqual(.arrived, stage.walker(one).state);
            try testing.expect(place[0] < thin_wall);
        }
    }
    // Nor who follows somebody that stands right behind it.
    for ([_]bool{ true, false }) |is_agent| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try thinWall(&stage);
        const target = try somebody(&stage, .{ -0.4, 0, -1 }, is_agent);
        const entity = try stage.agent(.{ 0.55, 0, -1 }, .{ .target = target });
        try stage.run(4);
        const place = stage.at(entity);
        errdefer std.debug.print("after an agent, {}: {t} ({t}) at {d:.2} {d:.2}\n", .{ is_agent, stage.walker(entity).state, stage.walker(entity).holdup, place[0], place[2] });
        try testing.expectEqual(.arrived, stage.walker(entity).state);
        try testing.expect(place[0] < thin_wall);
    }
}

test "navmesh agent: it goes round the wall whoever it follows went behind, past the last corner" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try thinWall(&stage);
    const target = try stage.fixture.spawnAt("runner", math.vec3(-0.5, 0, 1));
    const entity = try stage.agent(.{ -1.2, 0, 1 }, .{ .target = target, .stop_distance = 2 });
    try stage.run(0.5);
    try testing.expectEqual(.arrived, stage.walker(entity).state);
    // No farther off than it was told, and out of its sight.
    stage.fixture.world.getComponentMut(target, Transform).?.position[0] = 0.6;
    try stage.run(4);
    const place = stage.at(entity);
    errdefer std.debug.print("{t} ({t}) at {d:.2} {d:.2}\n", .{ stage.walker(entity).state, stage.walker(entity).holdup, place[0], place[2] });
    try testing.expectEqual(.arrived, stage.walker(entity).state);
    try testing.expect(place[0] > thin_wall and search.flatDistance(place, .{ 0.6, 0, 1 }) <= 2);
}

test "navmesh agent: somebody right round a corner is walked up to, and not into" {
    // How far off the wall they stand and how far along it, from where along it
    // somebody comes, and how fast.
    const cases = [_][4]f32{ .{ 0.55, 2, -1, 3.5 }, .{ 1.1, 1.7, -1, 3.5 }, .{ 0.42, 2.3, 1.5, 3.5 }, .{ 0.42, 2.3, 1.5, 6 }, .{ 0.8, 1.7, 2.6, 6 } };
    for ([_]bool{ true, false }) |is_agent| for ([_]f32{ 0.3, 2 }) |stop| for (cases) |case| {
        const side, const along, const from, const speed = case;
        var stage = try Stage.init(1);
        defer stage.deinit();
        try thinWall(&stage);
        const target = try somebody(&stage, .{ thin_wall + 0.02 + side, 0, along }, is_agent);
        const entity = try stage.agent(.{ thin_wall - 2.52, 0, from }, .{ .target = target, .stop_distance = stop, .speed = speed });
        var nearest: f32 = 100;
        for (0..4 * 60) |_| {
            try stage.tick();
            nearest = @min(nearest, search.flatDistance(stage.at(entity), stage.at(target)));
        }
        const place = stage.at(entity);
        errdefer std.debug.print("somebody at {d} {d}, told to stop at {d} m, at {d} m/s: {t} ({t}) at {d:.2} {d:.2}, {d:.2} m from them at the least\n", .{ side, along, stop, speed, stage.walker(entity).state, stage.walker(entity).holdup, place[0], place[2], nearest });
        try testing.expectEqual(.arrived, stage.walker(entity).state);
        try testing.expect(nearest > 0.82);
    };
}

test "navmesh agent: two who meet head on pass each other" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    const one = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
    const other = try stage.agent(.{ 6, 0, 0 }, sentTo(.{ -6, 0, 0 }));
    var nearest: f32 = 100;
    var ticks: usize = 0;
    while (stage.fixture.recorder.count(.arrived) < 2) : (ticks += 1) {
        if (ticks > 60 * 6) return error.NeverArrived;
        try stage.tick();
        nearest = @min(nearest, search.flatDistance(stage.at(one), stage.at(other)));
    }
    try testing.expect(nearest > 0.78);
    // The straight way takes 3.43 s; stepping aside costs next to nothing.
    try testing.expect(@as(f32, @floatFromInt(ticks)) * dt < 4.2);
}

test "navmesh agent: who matters more keeps to its line, and the other goes round" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    var told = sentTo(.{ 6, 0, 0 });
    told.priority = 1;
    const captain = try stage.agent(.{ -6, 0, 0 }, told);
    const sailor = try stage.agent(.{ 6, 0, 0.05 }, sentTo(.{ -6, 0, 0 }));
    var nearest: f32 = 100;
    var off: [2]f32 = .{ 0, 0 };
    while (stage.fixture.recorder.count(.arrived) < 2) {
        if (stage.navigation.now > 60 * 6) return error.NeverArrived;
        try stage.tick();
        nearest = @min(nearest, search.flatDistance(stage.at(captain), stage.at(sailor)));
        for (&off, [2]Entity{ captain, sailor }) |*most, person| most.* = @max(most.*, @abs(stage.at(person)[2]));
    }
    try testing.expect(nearest > 0.78);
    try testing.expect(off[0] < 0.05 and off[1] > 0.6);
}

test "navmesh agent: on a walkway for one, who matters less walks on ahead of who matters more" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -0.7 }, .{ 10, 0, 0.7 });
    var told = sentTo(.{ 6, 0, 0 });
    told.priority = 1;
    const captain = try stage.agent(.{ -7, 0, 0 }, told);
    const sailor = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 8, 0, 0 }));
    var nearest: f32 = 100;
    errdefer std.debug.print("{d:.3} m from each other at the least; after {d} ticks the captain at {d:.2} is {t}, the sailor at {d:.2} is {t}\n", .{ nearest, stage.navigation.now, stage.at(captain)[0], stage.walker(captain).state, stage.at(sailor)[0], stage.walker(sailor).state });
    while (stage.fixture.recorder.count(.arrived) < 2) {
        if (stage.navigation.now > 60 * 8) return error.NeverArrived;
        try stage.tick();
        nearest = @min(nearest, search.flatDistance(stage.at(captain), stage.at(sailor)));
    }
    try testing.expect(nearest > 0.75);
    // The sailor's 14 m take 4 s alone.
    try testing.expect(@as(f32, @floatFromInt(stage.navigation.now)) * dt < 4.6);
}

test "navmesh agent: it goes round somebody who is no agent, standing or on the move" {
    for ([_]f32{ 0, -1.5 }) |speed| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        const world = &stage.fixture.world;
        const player = try world.createEntity();
        try world.setComponent(player, Transform, .{ .position = math.vec3(1, 0.9, 0) });
        try world.setComponent(player, components.CharacterBody, .{});
        const agent = try stage.agent(.{ -5, 0, 0 }, sentTo(.{ 6, 0, 0 }));
        var nearest: f32 = 100;
        while (stage.fixture.recorder.count(.arrived) == 0) {
            if (stage.navigation.now > 60 * 6) return error.NeverArrived;
            world.getComponentMut(player, Transform).?.position[0] += speed * dt;
            try stage.tick();
            nearest = @min(nearest, search.flatDistance(stage.at(agent), stage.at(player)));
        }
        // The whole way round is the agent's to go, and nobody is touched.
        try testing.expect(nearest > 0.78);
        // 11 m take 3.14 s alone.
        try testing.expect(@as(f32, @floatFromInt(stage.navigation.now)) * dt < 4);
    }
}

test "navmesh agent: it walks up a ramp from beside its foot" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.box(.{ 6, 0, -7 }, .{ 12, 2.4, -2 });
    // Its foot is at z 4 and its top at z -2.
    const ramp = try stage.box(.{ 10, 1.007, -2.267 }, .{ 12, 1.207, 4.193 });
    const world = &stage.fixture.world;
    world.getComponentMut(ramp, Transform).?.rotation = math.vec4(0.189, 0, 0, 0.982);
    // The ground ends beside the ramp and again on it, in a sharp corner.
    const entity = try stage.agent(.{ 0, 0.9, 0 }, sentTo(.{ 9, 2.4, -4 }));
    for (0..60 * 10) |_| {
        try stage.tick();
        if (stage.fixture.recorder.count(.arrived) > 0) break;
    } else {
        const place = stage.at(entity);
        std.debug.print("it is at {d:.2} {d:.2} {d:.2}, {t}\n", .{ place[0], place[1], place[2], stage.walker(entity).state });
        return error.NeverArrived;
    }
    try testing.expectApproxEqAbs(@as(f32, 3.3), stage.at(entity)[1], 0.05);
}

test "navmesh agent: over a long row of roofs it leaps from one to the next, there and back" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // One roof in the middle of each tile, and the gaps are over their borders:
    // nothing on a roof says that the ground goes on.
    const side = 0.4 / 3.0 * 64.0;
    for (0..12) |number| {
        const left = @as(f32, @floatFromInt(number)) * side;
        _ = try stage.box(.{ left + 1.7, -1, 3 }, .{ left + side - 1.7, @floatFromInt(number % 2), 5 });
    }
    var told = sentTo(.{ 11.5 * side, 1, 4 });
    told.jump_far = 3.5;
    told.jump_up = 1.2;
    told.drop = 1.2;
    const entity = try stage.agent(.{ 0.5 * side, 0, 4 }, told);
    for ([_][3]f32{ .{ 11.5 * side, 1, 4 }, .{ 0.5 * side, 0, 4 } }) |goal| {
        stage.fixture.world.getComponentMut(entity, NavAgent).?.goTo(goal);
        const before = stage.fixture.recorder.count(.arrived);
        for (0..60 * 90) |_| {
            try stage.tick();
            if (stage.fixture.recorder.count(.arrived) > before) break;
        } else {
            const place = stage.at(entity);
            const walker = stage.walker(entity);
            std.debug.print("on its way to {d}: {t} ({t}) at {d:.2} {d:.2}\n", .{ goal[0], walker.state, walker.holdup, place[0], place[1] });
            return error.NeverArrived;
        }
    }
}

test "navmesh agent: put where there is no ground it says so, and walks as soon as there is some" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ 4, -1, -4 }, .{ 12, 0, 4 });
    const entity = try stage.agent(.{ -3, 0, 0 }, sentTo(.{ 8, 0, 0 }));
    try stage.run(1);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(entity).state);
    try testing.expectEqual(walker_mod.Holdup.off_ground, stage.walker(entity).holdup);
    _ = try stage.box(.{ -6, -1, -4 }, .{ 4.1, 0, 4 });
    try stage.run(0.4);
    try testing.expectEqual(walker_mod.State.walking, stage.walker(entity).state);
    try stage.run(4);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
}

test "navmesh agent: with no way there it goes as near as it gets and says that it is stuck" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 4, 0, 20 });
    _ = try stage.box(.{ 7, -1, -20 }, .{ 20, 0, 20 });
    const entity = try stage.agent(.{ -3, 0, 0 }, sentTo(.{ 10, 0, 0 }));
    try stage.run(5);
    try testing.expect(stage.fixture.recorder.sawTopic("stuck"));
    try testing.expectEqual(0, stage.fixture.recorder.count(.arrived));
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(entity).state);
    try testing.expectEqual(walker_mod.Holdup.no_way, stage.walker(entity).holdup);
    try testing.expect(stage.at(entity)[0] > 3.3);
    // A bridge appears: it goes on by itself.
    _ = try stage.box(.{ 3.9, -1, -2 }, .{ 7.1, 0, 2 });
    try stage.run(5);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
}

test "navmesh agent: told on its way that the mud costs it more, or that it may leap, it takes the better way from there" {
    for ([_]bool{ false, true }) |leaps| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        const world = &stage.fixture.world;
        if (leaps) {
            // Two floors with a bridge far off to one side, and somebody who leaps already.
            _ = try stage.box(.{ -20, -1, -8 }, .{ -1, 0, 20 });
            _ = try stage.box(.{ 1, -1, -8 }, .{ 20, 0, 20 });
            _ = try stage.box(.{ -1.2, -1, 15 }, .{ 1.2, 0, 17 });
            var other: NavAgent = .{ .jump_far = 2.5 };
            other.goTo(.{ 10, 0, -6 });
            _ = try stage.agent(.{ -10, 0, -6 }, other);
        } else {
            _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
            const mud = try world.createEntity();
            var area: components.NavArea = .{ .size = math.vec3(2, 1, 6), .cost = 1 };
            area.setName("mud");
            try world.setComponent(mud, Transform, .{ .position = math.vec3(0, 0, 0) });
            try world.setComponent(mud, components.NavArea, area);
        }
        const entity = try stage.agent(.{ -12, 0, 0 }, sentTo(.{ 12, 0, 0 }));
        try stage.run(1);
        const told = world.getComponentMut(entity, NavAgent).?;
        if (leaps) told.jump_far = 2.5 else told.setCosts("mud=20");
        while (stage.at(entity)[0] < 0) {
            try stage.tick();
            if (stage.navigation.now > 60 * 20) return error.NeverThere;
        }
        errdefer std.debug.print("leaps {}: over the middle at {d:.2}\n", .{ leaps, stage.at(entity)[2] });
        try testing.expect((@abs(stage.at(entity)[2]) < 5) == leaps);
    }
}

test "navmesh agent: it takes the road, though only the ground straight on was built when it set out" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -30, -1, -8 }, .{ 30, 0, 16 });
    try stage.patch(.{ -20, 5 }, .{ 1.2, 6 }, 0.3);
    try stage.patch(.{ 0, 10 }, .{ 21.2, 1.2 }, 0.3);
    try stage.patch(.{ 20, 5 }, .{ 1.2, 6 }, 0.3);
    const from = [3]f32{ -20, 0, 0 };
    const goal = [3]f32{ 20, 0, 0 };
    // Somebody asked whether there is a way at all.
    const reader: system.Reader = .{};
    var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &reader, &stage.pool);
    try testing.expect(try ask.reaches(&.{}, .{ .point = from }, .{ .point = goal }, 1));
    const entity = try stage.agent(from, sentTo(goal));
    var walked: f32 = 0;
    var before = from;
    while (stage.fixture.recorder.count(.arrived) == 0) {
        if (stage.navigation.now > 60 * 30) return error.NeverArrived;
        try stage.tick();
        walked += search.distance(before, stage.at(entity));
        before = stage.at(entity);
    }
    errdefer std.debug.print("{d:.2} m\n", .{walked});
    // 40 m straight on, or all of 60 m on the road.
    try testing.expect(walked > 52 and walked < 62);
}

test "navmesh agents: a script that changes what somebody can do every tick fills no table" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    const same = try stage.agent(.{ -9, 0, 4 }, sentTo(.{ 9, 0, 4 }));
    const other = try stage.agent(.{ -9, 0, -4 }, sentTo(.{ 9, 0, -4 }));
    const agents = &stage.navigation.agents;
    for (0..200) |number| {
        stage.fixture.world.getComponentMut(other, NavAgent).?.drop = 1 + @as(f32, @floatFromInt(number)) * 0.001;
        try stage.tick();
        // The way it has is one for what it can do now, and nobody else looks again.
        const walker = stage.walker(other);
        try testing.expectEqual(agents.prices.items[walker.filter].serial, walker.priced);
        try testing.expectEqual(1, stage.walker(same).priced);
    }
    try testing.expect(agents.prices.items.len <= 4);
    // And it has walked on like the one whose numbers stay as they are.
    try testing.expect(stage.at(same)[0] > 1);
    try testing.expectApproxEqAbs(stage.at(same)[0], stage.at(other)[0], 0.05);
}

test "navmesh agent: along the line between two tiles it goes straight on over ground at any price" {
    // Strips across the way: the middle, half of the size, the price. Some of
    // them only begin beside that line.
    const Strip = struct { [2]f32, [2]f32, f32 };
    const levels = [_][]const Strip{
        &.{ .{ .{ -10, 5 }, .{ 1.2, 24 }, 0.3 }, .{ .{ 12, 0 }, .{ 2, 20 }, 0.3 } },
        &.{ .{ .{ -10, 5 }, .{ 1.2, 24 }, 0.6 }, .{ .{ 12, 0 }, .{ 2, 20 }, 0.6 } },
        &.{ .{ .{ -10, 5 }, .{ 1.2, 24 }, 3 }, .{ .{ 12, 0 }, .{ 2, 20 }, 3 } },
        &.{.{ .{ -10, 4.5 }, .{ 1.2, 4.5 }, 0.3 }},
        &.{.{ .{ 0, 5 }, .{ 3, 6 }, 0.3 }},
        &.{.{ .{ 6, 12 }, .{ 3, 15 }, 0.6 }},
        &.{.{ .{ -5, 4.5 }, .{ 1.2, 4.5 }, 0.6 }},
        // These two go over from one tile into the next as well.
        &.{.{ .{ 6, 4.5 }, .{ 3, 4.5 }, 0.3 }},
        &.{.{ .{ -10, 4.5 }, .{ 3, 4.5 }, 0.6 }},
    };
    for (levels, 0..) |strips, number| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
        for (strips) |strip| try stage.patch(strip[0], strip[1], strip[2]);
        // A tile begins at 0, and the two of them walk on that line.
        const there = try stage.agent(.{ -20, 0, 0 }, sentTo(.{ 20, 0, 0 }));
        const back = try stage.agent(.{ 20, 0, 0 }, sentTo(.{ -20, 0, 0 }));
        for ([_]Entity{ there, back }) |one| stage.fixture.world.getComponentMut(one, NavAgent).?.avoid = false;
        var before = [2]f32{ -20, 20 };
        while (stage.fixture.recorder.count(.arrived) < 2) {
            errdefer std.debug.print("level {d}: at {d:.3} {d:.3} and {d:.3} {d:.3} after {d} ticks\n", .{ number, stage.at(there)[0], stage.at(there)[2], stage.at(back)[0], stage.at(back)[2], stage.navigation.now });
            if (stage.navigation.now > 60 * 13) return error.NeverArrived;
            try stage.tick();
            const now = [2]f32{ stage.at(there)[0], stage.at(back)[0] };
            try testing.expect(now[0] >= before[0] and now[1] <= before[1]);
            try testing.expect(@abs(stage.at(there)[2]) < 0.1 and @abs(stage.at(back)[2]) < 0.1);
            before = now;
        }
    }
}

test "navmesh agent: who stands in a gap a little too narrow for it goes round to the other side" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -9, -1, -9 }, .{ 9, 0, 9 });
    // Two blocks, 0.785 m from corner to corner. Between them, where four cells
    // meet, the ground of both sides ends in one and the same point.
    const cell = 0.4 / 3.0;
    const middle: f32 = 8 * cell;
    const aside: f32 = 0.785 / (2 * @sqrt(2.0));
    _ = try stage.box(.{ middle - 4, 0, middle + aside }, .{ middle - aside, 3, middle + 4 });
    _ = try stage.box(.{ middle + aside, 0, middle - 4 }, .{ middle + 4, 3, middle - aside });
    const entity = try stage.agent(.{ middle - 0.01, 0, middle - 0.01 }, sentTo(.{ middle + 2, 0, middle + 2 }));
    try stage.tick();
    const mesh = &stage.navigation.grounds.at(stage.walker(entity).ground).mesh;
    const gap = [3]f32{ middle, 0, middle };
    var sides: [2]search.Spot = undefined;
    for (&sides, [_]f32{ -0.05, 0.05 }) |*side, off| {
        side.* = mesh.nearest(.{ middle + off, 0, middle + off }, .{ 0.2, 1, 0.2 }).?;
        try testing.expect(search.distance(mesh.closestIn(side.ref, gap).?, gap) < 0.002);
    }
    try testing.expect(!sides[0].ref.eql(sides[1].ref));
    var walked: f32 = 0;
    var before = stage.at(entity);
    while (stage.fixture.recorder.count(.arrived) == 0) {
        errdefer std.debug.print("{t} ({t}) at {d:.2} {d:.2}\n", .{ stage.walker(entity).state, stage.walker(entity).holdup, stage.at(entity)[0], stage.at(entity)[2] });
        if (stage.navigation.now > 60 * 9) return error.NeverArrived;
        try stage.tick();
        walked += search.distance(before, stage.at(entity));
        before = stage.at(entity);
    }
    try testing.expect(walked > 14);
}

test "navmesh agent: while it is found out whether a cheaper way leads there, it goes on by the way it has" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // Tile by tile, as when it is sent off later in a level.
    stage.navigation.pace.at_first = 4;
    // A lane of mud with the goal at its end. Beside it, through a door, lies a
    // field where no mud is, and no way to the goal either.
    _ = try stage.box(.{ -30, -1, -3 }, .{ 90, 0, 100 });
    _ = try stage.box(.{ -30, 0, 2.8 }, .{ -28, 3, 3.2 });
    _ = try stage.box(.{ -26, 0, 2.8 }, .{ 90, 3, 3.2 });
    try stage.patch(.{ 0, 0 }, .{ 25, 3 }, 20);
    const entity = try stage.agent(.{ -27, 0, 0 }, sentTo(.{ 27, 0, 0 }));
    try stage.tick();
    const walker = stage.walker(entity);
    var knows = false;
    while (stage.fixture.recorder.count(.arrived) == 0) {
        errdefer std.debug.print("tick {d}: {t} at {d:.2} {d:.2}, {t}\n", .{ stage.navigation.now, walker.state, stage.at(entity)[0], stage.at(entity)[2], walker.outcome });
        if (stage.navigation.now > 60 * 20) return error.NeverArrived;
        try stage.tick();
        if (walker.outcome == .found) knows = true;
        try testing.expect(!knows or walker.outcome == .found);
        try testing.expect(stage.at(entity)[2] < 2.4);
    }
    // All of the field was looked at for that.
    try testing.expect(stage.navigation.grounds.built > 100);
}

test "navmesh agent: who gets smaller or bigger on the way goes on by the ways of its new size" {
    for ([_]bool{ false, true }) |grows| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        // A wall with a beam to stoop under right ahead, and a door far off to one side.
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        _ = try stage.box(.{ -20, 0, -0.2 }, .{ -1.5, 3, 0.2 });
        _ = try stage.box(.{ -1.5, 1.3, -0.2 }, .{ 1.5, 3, 0.2 });
        _ = try stage.box(.{ 1.5, 0, -0.2 }, .{ 12, 3, 0.2 });
        _ = try stage.box(.{ 14, 0, -0.2 }, .{ 20, 3, 0.2 });
        var told = sentTo(.{ 0, 0, 8 });
        if (!grows) told.height = 1.1;
        const entity = try stage.agent(.{ 0, 0, -10 }, told);
        errdefer std.debug.print("grows {}: {t} ({t}) at {d:.2} {d:.2}\n", .{ grows, stage.walker(entity).state, stage.walker(entity).holdup, stage.at(entity)[0], stage.at(entity)[2] });
        try stage.run(1);
        const agent = stage.fixture.world.getComponentMut(entity, NavAgent).?;
        agent.height = if (grows) 1.1 else 0;
        var through: f32 = 0;
        while (stage.fixture.recorder.count(.arrived) == 0) {
            if (stage.navigation.now > 60 * 20) return error.NeverArrived;
            const before = stage.at(entity);
            try stage.tick();
            try testing.expect(stage.walker(entity).state != .stuck);
            if (before[2] < 0 and stage.at(entity)[2] >= 0) through = before[0];
        }
        try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
        try testing.expect((@abs(through) < 1.5) == grows);
    }
}

test "navmesh agent: a body that crouches is as high as it is crouched, and has its height back once it stands" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // A floor under a beam to stoop under, and no other way.
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    _ = try stage.box(.{ -10, 1.3, -1 }, .{ 10, 3, 1 });
    const world = &stage.fixture.world;
    const entity = try stage.agent(.{ 0, 0.9, -5 }, sentTo(.{ 0, 0, 5 }));
    try world.setComponent(entity, components.CharacterBody, .{});
    try stage.run(6);
    try testing.expectEqual(walker_mod.Holdup.no_way, stage.walker(entity).holdup);
    try testing.expectApproxEqAbs(@as(f32, 1.8), stage.walker(entity).height, 0.001);
    const body = world.getComponentMut(entity, components.CharacterBody).?;
    body.crouch = true;
    const told_at = stage.navigation.now;
    while (stage.at(entity)[2] < -0.5) {
        if (stage.navigation.now > told_at + 60 * 3) return error.NeverUnderIt;
        try stage.tick();
    }
    try testing.expectApproxEqAbs(@as(f32, 1), stage.walker(entity).height, 0.001);
    // Told to stand up under the beam it is still down, as physics has it.
    body.crouch = false;
    body.crouch_drop = 0.8;
    try stage.run(0.1);
    try testing.expectApproxEqAbs(@as(f32, 1), stage.walker(entity).height, 0.001);
    try testing.expectEqual(walker_mod.State.walking, stage.walker(entity).state);
    while (stage.at(entity)[2] < 2) try stage.tick();
    body.crouch_drop = 0;
    try stage.run(3);
    try testing.expectApproxEqAbs(@as(f32, 1.8), stage.walker(entity).height, 0.001);
    try testing.expectEqual(1, stage.fixture.recorder.count(.arrived));
}

test "navmesh agents: nobody bends where nothing but the corner of a tile is" {
    // The tiles round (−8.53, 0) meet there, and the way to the door goes past it.
    for ([_]f32{ -1.5, -0.5, 0.2, 0.5, 1, 1.5, 2.5 }) |z| for ([_]f32{ -5, 5 }) |goal| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try twoRooms(&stage, 1);
        const agent = try stage.agent(.{ -13, 0, z }, sentTo(.{ 6, 0, goal }));
        const border = -stage_tile;
        var before = stage.at(agent);
        for (0..240) |_| {
            try stage.tick();
            const place = stage.at(agent);
            defer before = place;
            if (place[0] < border or before[0] >= border) continue;
            // On the straight line to the doorway, wherever in it that ends.
            const straight = z * (0.5 + border) / (0.5 - 13.0);
            errdefer std.debug.print("from {d} to {d}: {d:.2} at the border, straight on is {d:.2}\n", .{ z, goal, place[2], straight });
            try testing.expect(@abs(place[2] - straight) < 0.12);
        }
        try testing.expect(before[0] > border);
    };
}

/// Side of a tile for an agent of the usual size, in metres.
const stage_tile: f32 = 64.0 * 0.4 / 3.0;

/// People in rows on both sides, each sent to the place that mirrors its own.
fn changeRooms(stage: *Stage, people: []Entity) !void {
    for (people, 0..) |*person, number| {
        const side: f32 = if (number % 2 == 0) -1 else 1;
        const row: f32 = @floatFromInt(number / 2 % 8);
        const column: f32 = @floatFromInt(number / 16);
        const place = [3]f32{ side * (4 + column * 1.6), 0, row * 1.8 - 6.3 };
        var told = sentTo(.{ -place[0], 0, place[2] });
        told.radius = 0.35;
        person.* = try stage.agent(place, told);
    }
}

test "navmesh crowd: two crowds change rooms through one doorway only one of them fits through" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try twoRooms(&stage, 1);
    var people: [24]Entity = undefined;
    try changeRooms(&stage, &people);
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    try crowd.arrive(45);

    try testing.expect(crowd.overlap < 0.06);
    // Waiting for a turn is not being stuck.
    try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
}

test "navmesh crowd: two streams in a corridor keep to the right and pass" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -1.5 }, .{ 20, 0, 1.5 });
    var people: [16]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const side: f32 = if (number % 2 == 0) -1 else 1;
        const place = [3]f32{ side * (5 + @as(f32, @floatFromInt(number / 4)) * 1.2), 0, if (number / 2 % 2 == 0) -0.5 else 0.5 };
        var told = sentTo(.{ -place[0], 0, place[2] });
        told.radius = 0.35;
        person.* = try stage.agent(place, told);
    }
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    // Alone the farthest of them takes 5 s.
    try crowd.arrive(11);
    try testing.expect(crowd.overlap < 0.05);
}

test "navmesh crowd: a doorway on the edge of a tile is one doorway to everybody" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // The wall stands where two tiles meet.
    try twoRooms(&stage, 1);
    for ([_][2][3]f32{
        .{ .{ -4, 0, -5 }, .{ 12, 0, 7 } }, .{ .{ -4, 0, 5 }, .{ 12, 0, -7 } },
        .{ .{ -6, 0, 0 }, .{ 3, 0, 7 } },   .{ .{ 9, 0, 6 }, .{ -9, 0, -7 } },
    }) |trip| _ = try stage.agent(trip[0], sentTo(trip[1]));
    var most: usize = 0;
    for (0..600) |_| {
        try stage.tick();
        most = @max(most, stage.navigation.agents.doorways.list.items.len);
    }
    try testing.expectEqual(1, most);
    try testing.expectEqual(4, stage.fixture.recorder.count(.arrived));
}

test "navmesh crowd: many through one door go in one by one, and nobody gives up" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    try twoRooms(&stage, 1);
    var people: [36]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const row: f32 = @floatFromInt(number % 9);
        const column: f32 = @floatFromInt(number / 9);
        var told = sentTo(.{ 4 + column * 1.6, 0, row * 1.5 - 6 });
        told.radius = 0.35;
        person.* = try stage.agent(.{ -4 - column * 1.6, 0, row * 1.5 - 6 }, told);
    }
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    try crowd.arrive(32);
    try testing.expect(crowd.overlap < 0.08);
    try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
}

test "navmesh crowd: many sent to one place stand round it and stay there" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
    var people: [30]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const row: f32 = @floatFromInt(number % 6);
        const column: f32 = @floatFromInt(number / 6);
        person.* = try stage.agent(.{ -11 + column * 1.2, 0, row * 1.2 - 3 }, sentTo(.{ 5, 0, 0 }));
    }
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    try crowd.settle(15);
    try testing.expect(crowd.overlap < 0.06);
    var before: [people.len][3]f32 = undefined;
    for (people, &before) |person, *place| place.* = stage.at(person);
    for (0..180) |_| try crowd.step();
    var away: f32 = 0;
    var farthest: f32 = 0;
    var moved: f32 = 0;
    for (people, before) |person, place| {
        const from_goal = search.flatDistance(stage.at(person), .{ 5, 0, 0 });
        away += from_goal / people.len;
        farthest = @max(farthest, from_goal);
        moved = @max(moved, search.flatDistance(stage.at(person), place));
        try testing.expect(stage.fixture.recorder.countAbout(.arrived, person) >= 1);
    }
    // 30 discs of 0.4 m fill a round of 2.4 m at best, 1.6 m away on average.
    try testing.expect(away < 2.6 and farthest < 5.5);
    try testing.expect(moved < 0.2);
}

test "navmesh crowd: a hundred who are sent through a town look for the way once, and hardly ever again" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    // Nine houses with streets of six metres between them.
    for ([_]f32{ -10, 0, 10 }) |x| for ([_]f32{ -10, 0, 10 }) |z| {
        _ = try stage.box(.{ x - 2, 0, z - 2 }, .{ x + 2, 3, z + 2 });
    };
    const streets = [4]f32{ -15, -5, 5, 15 };
    var people: [100]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const x = streets[number % 4] + if (number / 4 % 2 == 0) @as(f32, -1.2) else 1.2;
        const z = @as(f32, @floatFromInt(number / 8)) * 2.8 - 17;
        person.* = try stage.agent(.{ x, 0, z }, sentTo(.{ -x, 0, -z }));
    }
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    try crowd.arrive(40);
    const agents = &stage.navigation.agents;
    errdefer std.debug.print("{d} ways looked for in {d} ticks, over {d} polygons\n", .{ agents.searches, crowd.ticks, agents.visits });
    try testing.expect(agents.searches <= people.len + 30);
    try testing.expect(agents.visits <= 30 * people.len);
}

test "navmesh crowd: any number of threads takes it to the same places" {
    var places: [3][24][3]f32 = undefined;
    var hashes: [3]u64 = undefined;
    var digests: [3]u64 = undefined;
    for ([_]u32{ 1, 3, 8 }, &places, &hashes, &digests) |threads, *own, *hash, *digest| {
        var stage = try Stage.init(threads);
        defer stage.deinit();
        try twoRooms(&stage, 1.4);
        var people: [24]Entity = undefined;
        try changeRooms(&stage, &people);
        try stage.run(6);
        for (people, own) |person, *place| place.* = stage.at(person);
        hash.* = stage.navigation.grounds.digest();
        digest.* = stage.navigation.digest().?;
    }
    try testing.expectEqualSlices([3]f32, &places[0], &places[1]);
    try testing.expectEqualSlices([3]f32, &places[0], &places[2]);
    try testing.expectEqual(hashes[0], hashes[1]);
    try testing.expectEqual(hashes[0], hashes[2]);
    try testing.expectEqual(digests[0], digests[1]);
    try testing.expectEqual(digests[0], digests[2]);
}

test "navmesh digest: it tells apart two levels that look alike and go on differently" {
    var digests: [2]u64 = undefined;
    for (&digests, 0..) |*digest, number| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try testing.expectEqual(null, stage.navigation.digest());
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        const entity = try stage.agent(.{ 0, 0, 0 }, sentTo(.{ 5, 0, 0 }));
        try stage.run(4);
        // It stands there now, and one of the two has only just been told to.
        if (number == 1) {
            const world = &stage.fixture.world;
            world.getComponentMut(entity, NavAgent).?.enabled = false;
            try stage.tick();
            world.getComponentMut(entity, NavAgent).?.enabled = true;
        } else try stage.tick();
        const before = stage.at(entity);
        try stage.tick();
        try testing.expectEqual(before, stage.at(entity));
        digest.* = stage.navigation.digest().?;
    }
    try testing.expect(digests[0] != digests[1]);
}
