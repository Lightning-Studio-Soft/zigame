//! Where many come to stand when there is room for one: at a place they were all
//! sent to, or as near as they get to one that nobody gets to.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const search = @import("search.zig");
const walker_mod = @import("walker.zig");
const test_stage = @import("test_stage.zig");

const Entity = test_stage.Entity;
const Stage = test_stage.Stage;
const Crowd = test_stage.Crowd;
const NavAgent = components.NavAgent;
const sentTo = test_stage.sentTo;

/// A field with a block in it that is too high to get up on.
fn blockInField(stage: *Stage) !void {
    _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
    _ = try stage.box(.{ 3, 0, -2 }, .{ 7, 2.4, 2 });
}

/// Put people in rows of six, all told the same.
fn rows(stage: *Stage, people: []Entity, told: NavAgent) !void {
    for (people, 0..) |*person, number| {
        const row: f32 = @floatFromInt(number % 6);
        const column: f32 = @floatFromInt(number / 6);
        person.* = try stage.agent(.{ -9 + column * 1.2, 0, row * 1.2 - 3 }, told);
    }
}

/// Somebody nobody steers.
fn player(stage: *Stage, place: [3]f32) !Entity {
    const world = &stage.fixture.world;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1] + 0.9, place[2]) });
    try world.setComponent(entity, components.CharacterBody, .{});
    return entity;
}

/// All of them stand still for a while, where they were sent or as near to it as
/// they get, and know which.
fn expectRest(crowd: *Crowd, state: walker_mod.State) !void {
    const holdup: walker_mod.Holdup = if (state == .stuck) .no_way else .none;
    var before: [12][3]f32 = undefined;
    for (crowd.people, 0..) |person, number| before[number] = crowd.stage.at(person);
    for (0..60 * 3) |_| try crowd.step();
    var wrong: usize = 0;
    for (crowd.people, 0..) |person, number| {
        const own = crowd.stage.walker(person);
        const moved = search.flatDistance(crowd.stage.at(person), before[number]);
        if (own.state == state and own.holdup == holdup and moved < 0.01) continue;
        std.debug.print("{d} is {t} ({t}), moved {d:.2} m\n", .{ person, own.state, own.holdup, moved });
        wrong += 1;
    }
    try testing.expectEqual(0, wrong);
}

test "navmesh rest: who has stood there for a quarter of an hour still comes nearer when it is told to" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
    var told = sentTo(.{ 8, 0, 0 });
    told.stop_distance = 6;
    const archer = try stage.agent(.{ -6, 0, 0 }, told);
    try stage.run(4);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(archer).state);
    // More ticks than fit in what counts them.
    stage.walker(archer).alone = std.math.maxInt(u16);
    stage.fixture.world.getComponentMut(archer, NavAgent).?.stop_distance = 1;
    try stage.run(4);
    errdefer std.debug.print("at {any}\n", .{stage.at(archer)});
    try testing.expect(search.flatDistance(stage.at(archer), .{ 8, 0, 0 }) < 1.05);
}

test "navmesh rest: whoever stands writes nothing into the world" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
    const guard = try stage.agent(.{ -3, 0, 0 }, sentTo(.{ 3, 0, 0 }));
    _ = try stage.agent(.{ 5, 0, 5 }, .{});
    try stage.run(4);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(guard).state);
    const before = stage.fixture.world.write_revision;
    try stage.run(1);
    try testing.expectEqual(before, stage.fixture.world.write_revision);
}

test "navmesh rest: many who are sent where nobody gets to stand as near as they get, and say so once" {
    for ([_]f32{ 3.5, 8 }) |speed| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try blockInField(&stage);
        var told = sentTo(.{ 5, 2.4, 0 });
        told.speed = speed;
        told.acceleration = speed * 4;
        var people: [12]Entity = undefined;
        try rows(&stage, &people, told);
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        for (0..60 * 10) |_| try crowd.step();
        try expectRest(&crowd, .stuck);
        for (people) |person| try testing.expectEqual(1, stage.fixture.recorder.countAbout(.custom, person));
        try testing.expect(crowd.overlap < 0.08);
    }
}

test "navmesh rest: when the first of them goes another takes the place, and when there is a way up all of them go" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try blockInField(&stage);
    var people: [8]Entity = undefined;
    try rows(&stage, &people, sentTo(.{ 5, 2.4, 0 }));
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    for (0..60 * 8) |_| try crowd.step();
    var first = people[0];
    for (people) |person| {
        if (stage.walker(person).fromGoal() < stage.walker(first).fromGoal()) first = person;
    }
    const end = stage.walker(first).end;
    try testing.expect(search.flatDistance(stage.at(first), end) < 0.5);
    try stage.fixture.world.setComponent(first, NavAgent, sentTo(.{ -12, 0, 12 }));
    for (0..60 * 8) |_| try crowd.step();
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(first).state);
    var nearest: f32 = 100;
    for (people) |person| nearest = @min(nearest, search.flatDistance(stage.at(person), end));
    try testing.expect(nearest < 0.6);
    // Steps, on the far side of it.
    for (0..8) |number| {
        const step: f32 = @floatFromInt(number);
        _ = try stage.box(.{ 7 + step * 0.4, 0, -2 }, .{ 7.4 + step * 0.4, 2.1 - 0.3 * step, 2 });
    }
    for (0..60 * 25) |_| {
        try crowd.step();
        if (stage.fixture.recorder.count(.arrived) == people.len) break;
    } else return error.NeverArrived;
}

test "navmesh rest: who can't climb makes way at the foot of the ladder for who can" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try blockInField(&stage);
    const ladder = try stage.fixture.spawnAt("ladder", math.vec3(2.6, 0, 0));
    try stage.fixture.world.setComponent(ladder, components.NavLink, .{ .kind = .ladder, .start = math.vec3(-0.1, 0, 0), .end = math.vec3(1, 2.4, 0) });
    var told = sentTo(.{ 4, 2.4, 0 });
    told.ladders = false;
    var people: [5]Entity = undefined;
    try rows(&stage, people[0..4], told);
    for (0..60 * 8) |_| try stage.tick();
    told.ladders = true;
    people[4] = try stage.agent(.{ -10, 0, 0 }, told);
    for (0..60 * 20) |_| {
        try stage.tick();
        if (stage.fixture.recorder.countAbout(.arrived, people[4]) > 0) break;
    } else {
        for (people) |person| {
            const own = stage.walker(person);
            const place = stage.at(person);
            std.debug.print("{d} is {t} ({t}) at {d:.2} {d:.2} {d:.2}, {d:.2} m left\n", .{ person, own.state, own.holdup, place[0], place[1], place[2], own.left });
        }
        return error.NeverArrived;
    }
    // The others are where they were, or beside it.
    var crowd: Crowd = .{ .stage = &stage, .people = people[0..4] };
    for (0..60 * 4) |_| try crowd.step();
    try expectRest(&crowd, .stuck);
}

test "navmesh rest: who stands about lets by who can't get past, however much it matters, and goes back to its place" {
    for ([_]i32{ 0, 10 }) |priority| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -9, -1, -4 }, .{ 9, 0, 4 });
        // A corridor 3 m wide, and two guards in it with 0.4 m between them and as much beside each.
        _ = try stage.box(.{ -2, 0, -4 }, .{ 2, 3, -1.5 });
        _ = try stage.box(.{ -2, 0, 1.5 }, .{ 2, 3, 4 });
        var people: [3]Entity = undefined;
        for (people[0..2], [_]f32{ -0.6, 0.6 }) |*guard, along| {
            var told = sentTo(.{ 0, 0, along });
            told.priority = priority;
            told.stop_distance = 0.05;
            guard.* = try stage.agent(.{ 0, 0, along }, told);
        }
        people[2] = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
        var crowd: Crowd = .{ .stage = &stage, .people = &people };
        errdefer std.debug.print("the guards matter {d}; {d:.3} m into each other\n", .{ priority, crowd.overlap });
        // Alone it takes 3.6 s.
        try crowd.arrive(7);
        for (0..60 * 3) |_| try crowd.step();
        for (people[0..2], [_]f32{ -0.6, 0.6 }) |guard, along| {
            try testing.expect(search.flatDistance(stage.at(guard), .{ 0, 0, along }) < 0.31);
        }
        try testing.expect(crowd.overlap < 0.08);
    }
}

test "navmesh rest: they walk along below somebody up there, and stand when that one stands" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try blockInField(&stage);
    const world = &stage.fixture.world;
    const led = try stage.fixture.spawnAt("led", math.vec3(4, 2.4, 0));
    var people: [10]Entity = undefined;
    try rows(&stage, &people, .{ .target = led });
    var crowd: Crowd = .{ .stage = &stage, .people = &people };
    for (0..60 * 6) |_| try crowd.step();
    try expectRest(&crowd, .stuck);
    // To the other end of the block, in two seconds.
    for (0..120) |tick| {
        const share = @as(f32, @floatFromInt(tick + 1)) / 120;
        try world.setComponent(led, Transform, .{ .position = math.vec3(4 + 2 * share, 2.4, 0) });
        try crowd.step();
    }
    for (0..60 * 10) |_| try crowd.step();
    try expectRest(&crowd, .stuck);
    var nearest: f32 = 100;
    for (people) |person| nearest = @min(nearest, search.flatDistance(stage.at(person), .{ 7.4, 0, 0 }));
    try testing.expect(nearest < 0.35);
    // And look up at whom they follow.
    for (people) |person| {
        const place = stage.at(person);
        const to = [2]f32{ 6 - place[0], -place[2] };
        const facing = stage.walker(person).facing;
        try testing.expect((facing[0] * to[0] + facing[1] * to[1]) / @sqrt(to[0] * to[0] + to[1] * to[1]) > 0.99);
    }
    try testing.expect(crowd.overlap < 0.08);
}

test "navmesh rest: who follows somebody is there when the two bodies meet, and nobody is driven off" {
    for ([_]bool{ false, true }) |agent| for ([_]usize{ 1, 12 }) |count| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
        // With the stop distance everybody begins with, which is less than two bodies need.
        const led = if (agent) try stage.agent(.{ 6, 0, 0 }, .{}) else try player(&stage, .{ 6, 0, 0 });
        var buffer: [12]Entity = undefined;
        const people = buffer[0..count];
        try rows(&stage, people, .{ .target = led });
        var crowd: Crowd = .{ .stage = &stage, .people = people };
        for (0..60 * 10) |_| try crowd.step();
        try expectRest(&crowd, .arrived);
        try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
        try testing.expect(search.flatDistance(stage.at(led), .{ 6, 0, 0 }) < 0.01);
        var nearest: f32 = 100;
        for (people) |person| nearest = @min(nearest, search.flatDistance(stage.at(person), stage.at(led)));
        try testing.expect(nearest > 0.79 and nearest <= 1);
        try testing.expect(crowd.overlap < 0.06);
    };
}

test "navmesh rest: a patrol goes on from a point somebody stands on, and who is sent there moves up when they go" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
    const in_the_way = try player(&stage, .{ 6, 0, 0 });
    var patrol: NavAgent = .{ .point_count = 3, .loop = .loop };
    patrol.points[0].position = math.vec3(-6, 0, 0);
    patrol.points[1].position = math.vec3(6, 0, 0);
    patrol.points[2].position = math.vec3(0, 0, 8);
    const guard = try stage.agent(.{ -8, 0, 0 }, patrol);
    try stage.run(30);
    // 32 m a round at 3.5 m a second, three points in each.
    try testing.expect(stage.fixture.recorder.countAbout(.arrived, guard) >= 8);
    stage.fixture.world.destroyEntity(guard);
    stage.fixture.recorder.clear();

    const sent = try stage.agent(.{ -4, 0, 0 }, sentTo(.{ 6, 0, 0 }));
    try stage.run(8);
    try testing.expectEqual(walker_mod.State.arrived, stage.walker(sent).state);
    try testing.expect(search.flatDistance(stage.at(sent), .{ 6, 0, 0 }) > 0.79);
    const place = stage.at(sent);
    try stage.run(3);
    try testing.expect(search.flatDistance(stage.at(sent), place) < 0.01);
    stage.fixture.world.destroyEntity(in_the_way);
    try stage.run(4);
    try testing.expect(search.flatDistance(stage.at(sent), .{ 6, 0, 0 }) < 0.31);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, sent));
    try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
}
