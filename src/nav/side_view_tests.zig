//! A level seen from the side, as a 2D project's is: everything stands on one
//! plane, whatever its z.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const test_stage = @import("test_stage.zig");
const questions = @import("questions.zig");
const search = @import("search.zig");
const walker_mod = @import("walker.zig");

const Stage = test_stage.Stage;
const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const sentTo = test_stage.sentTo;

fn sideStage(threads: u32) !Stage {
    var stage = try Stage.init(threads);
    stage.reader = .{ .lay = .{ .flat = true } };
    return stage;
}

/// A platform from its left end to its right one, with its top at `top`. How
/// far to the front it is and how deep are what a picture needs.
fn platform(stage: *Stage, left: f32, right: f32, top: f32) !Entity {
    return stage.box(.{ left, top - 0.4, -3.1 }, .{ right, top, -3 });
}

fn collider(stage: *Stage, place: [3]f32, own: components.Collider) !Entity {
    const world = &stage.fixture.world;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1], place[2]) });
    try world.setComponent(entity, components.Collider, own);
    try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
    return entity;
}

fn arrive(stage: *Stage, entity: Entity, seconds: f32) !f32 {
    const before = stage.fixture.recorder.countAbout(.arrived, entity);
    const ticks: usize = @intFromFloat(seconds / test_stage.dt);
    for (0..ticks) |tick| {
        try stage.tick();
        if (stage.fixture.recorder.countAbout(.arrived, entity) > before) return @as(f32, @floatFromInt(tick)) * test_stage.dt;
    }
    const walker = stage.walker(entity);
    const place = stage.at(entity);
    std.debug.print("{t} ({t}) at {d:.2} {d:.2} {d:.2}\n", .{ walker.state, walker.holdup, place[0], place[1], place[2] });
    return error.NeverArrived;
}

fn send(stage: *Stage, entity: Entity, place: [3]f32) void {
    stage.fixture.world.getComponentMut(entity, NavAgent).?.goTo(place);
}

test "navmesh side view: it walks along thin platforms and up steps, and stays as far to the front as it was" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 0, 0);
    for (0..8) |step| {
        const left = @as(f32, @floatFromInt(step)) * 0.4;
        _ = try platform(&stage, left, left + 0.4, @as(f32, @floatFromInt(step + 1)) * 0.25);
    }
    _ = try platform(&stage, 3.2, 12, 2);
    // A target of another depth is on the same plane.
    const entity = try stage.agent(.{ -8, 0.9, 1.5 }, sentTo(.{ 9, 2, -40 }));
    const seconds = try arrive(&stage, entity, 8);
    // 17 m at 3.5 m a second, and nothing on the way that slows it.
    try testing.expect(seconds > 4.6 and seconds < 5.4);
    const place = stage.at(entity);
    try testing.expect(@abs(place[0] - 9) <= 0.31);
    try testing.expectApproxEqAbs(@as(f32, 2.9), place[1], 0.02);
    try testing.expectEqual(@as(f32, 1.5), place[2]);
    // The way it looks is the game's to show.
    const turn = stage.fixture.world.getComponent(entity, Transform).?.rotation;
    try testing.expectEqual(math.vec4(0, 0, 0, 1), turn);
}

test "navmesh side view: it jumps a gap, gets up on a platform over its head and drops off again" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 0, 0);
    _ = try platform(&stage, 2, 12, 0);
    _ = try platform(&stage, 5, 9, 1.4);
    // Far below there is nothing to land on.
    var told = sentTo(.{ 7, 1.4, 0 });
    told.jump_far = 2.5;
    told.jump_up = 1.6;
    told.drop = 2;
    const entity = try stage.agent(.{ -6, 0, 0 }, told);
    _ = try arrive(&stage, entity, 12);
    try testing.expectApproxEqAbs(@as(f32, 1.4), stage.at(entity)[1], 0.02);
    send(&stage, entity, .{ 11, 0, 0 });
    _ = try arrive(&stage, entity, 8);
    try testing.expectApproxEqAbs(@as(f32, 0), stage.at(entity)[1], 0.02);
    send(&stage, entity, .{ -6, 0, 0 });
    _ = try arrive(&stage, entity, 12);

    // Whoever does not jump stands at the edge and says so.
    const walks = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 7, 1.4, 0 }));
    try stage.run(6);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(walks).state);
    try testing.expectEqual(walker_mod.Holdup.no_way, stage.walker(walks).holdup);
    try testing.expect(stage.at(walks)[0] < 0);
}

test "navmesh side view: under a low ceiling only the small one gets by" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 10, 0);
    _ = try platform(&stage, -2, 2, 1.6);
    const small = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
    stage.fixture.world.getComponentMut(small, NavAgent).?.height = 1;
    _ = try arrive(&stage, small, 6);
    const tall = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 6, 0, 0 }));
    try stage.run(5);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(tall).state);
    try testing.expect(stage.at(tall)[0] < -2);
}

test "navmesh side view: two who meet go through each other, and nobody waits" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 10, 0);
    const left = try stage.agent(.{ -7, 0, 0 }, sentTo(.{ 7, 0, 0 }));
    const right = try stage.agent(.{ 7, 0, 0 }, sentTo(.{ -7, 0, 0 }));
    var ticks: u32 = 0;
    while (stage.fixture.recorder.count(.arrived) < 2) : (ticks += 1) {
        try testing.expect(ticks < 60 * 5);
        try stage.tick();
    }
    try testing.expect(stage.at(left)[0] > 6.6 and stage.at(right)[0] < -6.6);
}

test "navmesh side view: a door is opened and a ladder is climbed" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 10, 0);
    _ = try platform(&stage, 4, 10, 4);
    // A wall with a door in it, right across the way.
    _ = try stage.box(.{ -0.1, 2.2, 0 }, .{ 0.1, 6, 0.1 });
    const leaf = try stage.box(.{ -0.1, 0, 0 }, .{ 0.1, 2.2, 0.1 });
    try stage.fixture.world.setComponent(leaf, components.RigidBody, .{ .motion = .kinematic });
    try stage.fixture.world.setComponent(leaf, components.Door, .{});
    const ladder = try stage.fixture.world.createEntity();
    try stage.fixture.world.setComponent(ladder, Transform, .{ .position = math.vec3(4, 0, 0.5) });
    try stage.fixture.world.setComponent(ladder, components.NavLink, .{ .kind = .ladder, .start = math.vec3(-0.6, 0, 0), .end = math.vec3(0.6, 4, 0) });
    const entity = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 8, 4, 0 }));
    _ = try arrive(&stage, entity, 15);
    try testing.expect(stage.fixture.world.getComponent(leaf, components.Door).?.open);
    try testing.expectApproxEqAbs(@as(f32, 4), stage.at(entity)[1], 0.03);
    send(&stage, entity, .{ -6, 0, 0 });
    _ = try arrive(&stage, entity, 15);
}

test "navmesh side view: tilted, round and scaled colliders are the ground 2D physics makes of them" {
    var stage = try sideStage(1);
    defer stage.deinit();
    // A slope of one in two: 26.57 degrees about z, and what turns it about another axis is not seen.
    const slope = try collider(&stage, .{ 0, 0, 7 }, .{ .size = math.vec3(4, 0.25, 0.1) });
    stage.fixture.world.getComponentMut(slope, Transform).?.rotation = math.vec4(0, 0, 0.22975292, 0.97324899);
    // A ball of 2 m by its scale, and a capsule on its feet.
    const ball = try collider(&stage, .{ 20, 0, -9 }, .{ .shape = .sphere, .radius = 0.5, .scaled = true });
    stage.fixture.world.getComponentMut(ball, Transform).?.scale = math.vec4(4, 2, 1, 0);
    _ = try collider(&stage, .{ 30, 1, 0 }, .{ .shape = .capsule, .radius = 1, .height = 6 });
    _ = try collider(&stage, .{ 60, -2, 0 }, .{ .shape = .plane });
    var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
    const Case = struct { over: [2]f32, height: f32 };
    const top = 0.25 / 0.89442719;
    for ([_]Case{
        .{ .over = .{ 0, 1 }, .height = top },
        .{ .over = .{ 2, 2 }, .height = 1 + top },
        .{ .over = .{ -2, 0 }, .height = -1 + top },
        .{ .over = .{ 20, 3 }, .height = 2 },
        .{ .over = .{ 30, 5 }, .height = 4 },
        .{ .over = .{ 45, -1 }, .height = -2 },
    }) |case| {
        errdefer std.debug.print("over {d} {d}\n", .{ case.over[0], case.over[1] });
        const found = (try ask.nearest(&.{ .radius = 0.3 }, .{ .point = .{ case.over[0], case.over[1], 3 } }, 1.5)) orelse return error.NoGround;
        try testing.expectApproxEqAbs(case.over[0], found[0], 0.02);
        try testing.expectApproxEqAbs(case.height, found[1], 0.03);
        try testing.expectEqual(@as(f32, 0), found[2]);
    }
}

test "navmesh side view: the ways, the places and the spots it answers with lie on its plane" {
    var stage = try sideStage(2);
    defer stage.deinit();
    _ = try platform(&stage, -10, 10, 0);
    _ = try platform(&stage, -10, 10, 5);
    var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
    var turns: [16]questions.Turn = undefined;
    const way = try ask.route(&.{}, .{ .point = .{ -8, 0, 2 } }, .{ .point = .{ 8, 0, -2 } }, 1, &turns);
    try testing.expectEqual(questions.Outcome.found, way.outcome);
    try testing.expectApproxEqAbs(@as(f32, 16), way.metres, 0.01);
    try testing.expectEqual([3]f32{ 8, 0, 0 }, way.end);
    for (way.turns) |*turn| try testing.expectEqual(@as(f32, 0), turn.point[2]);
    for (0..20) |number| {
        const share = @as(f32, @floatFromInt(number)) / 20;
        const found = (try ask.random(&.{}, .{ .point = .{ 0, 5, 0 } }, 6, .{ share, 1 - share, 0.5 })).?;
        try testing.expect(@abs(found.place[0]) <= 6.01 and @abs(found.place[1] - 5) < 0.02);
        try testing.expectEqual(@as(f32, 0), found.place[2]);
    }
}

test "navmesh side view: a thing is as big as it is wide and high, however deep it is drawn" {
    var stage = try sideStage(1);
    defer stage.deinit();
    _ = try platform(&stage, -10, 12, 0);
    const tower = try stage.box(.{ 4, 0, -9 }, .{ 10, 9, 9 });
    // Past the end of the ground, 3.5 m off.
    const lamp = try stage.box(.{ 15, 1, -9 }, .{ 15.2, 1.2, 9 });
    var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
    const beside = (try ask.nearest(&.{}, .{ .entity = tower }, 1)) orelse return error.NoGround;
    try testing.expectApproxEqAbs(@as(f32, 3.4), @abs(beside[0] - 7), 0.08);
    try testing.expectApproxEqAbs(@as(f32, 0), beside[1], 0.02);
    try testing.expectEqual(null, try ask.nearest(&.{}, .{ .entity = lamp }, 1));
}

test "navmesh side view: any number of threads finds the same ground, and off it the plane is all there is" {
    var digests: [2]u64 = undefined;
    for (&digests, [_]u32{ 1, 3 }) |*digest, threads| {
        var stage = try sideStage(threads);
        defer stage.deinit();
        for (0..40) |number| {
            const left = @as(f32, @floatFromInt(number)) * 5;
            _ = try platform(&stage, left, left + 3.5, @floatFromInt(number % 3));
        }
        var told = sentTo(.{ 190, 1, 0 });
        told.jump_far = 2.5;
        told.jump_up = 2.5;
        told.drop = 3;
        const entity = try stage.agent(.{ 1, 0, 0 }, told);
        _ = try arrive(&stage, entity, 120);
        const grounds = &stage.navigation.grounds;
        digest.* = grounds.digest();
        // One row of tiles, and not a square of them.
        try testing.expect(grounds.at(stage.walker(entity).ground).mesh.count() < 40);
    }
    try testing.expectEqual(digests[0], digests[1]);
}
