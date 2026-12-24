//! What a level's `NavMesh` says, as its agents and its ground follow it.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const test_stage = @import("test_stage.zig");
const grounds_mod = @import("grounds.zig");
const search = @import("search.zig");
const walker_mod = @import("walker.zig");

const Stage = test_stage.Stage;
const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const NavMesh = components.NavMesh;
const sentTo = test_stage.sentTo;

fn say(stage: *Stage, place: [3]f32, rules: NavMesh) !Entity {
    const world = &stage.fixture.world;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1], place[2]) });
    try world.setComponent(entity, NavMesh, rules);
    return entity;
}

test "navmesh rules: ground that is built ahead waits for whoever comes, and stays" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    _ = try stage.box(.{ -60, -1, -60 }, .{ 60, 0, 60 });
    const world = &stage.fixture.world;
    const ruling = try say(&stage, .{ 20, 0, 20 }, .{});
    // A NavMesh by itself builds nothing.
    try stage.run(0.5);
    try testing.expectEqual(0, stage.navigation.grounds.stats().tiles);

    world.getComponentMut(ruling, NavMesh).?.ahead = 12;
    try stage.run(1);
    const grounds = &stage.navigation.grounds;
    const ahead = grounds.stats();
    // 24 m each way are three or four tiles of 8.53 m.
    try testing.expect(ahead.tiles >= 9 and ahead.tiles <= 16 and ahead.waiting == 0);
    const side = grounds.at(0).mesh.settings.tileSize();
    for (grounds.at(0).mesh.places.keys()) |place| {
        for (place) |number| {
            const low = @as(f32, @floatFromInt(number)) * side;
            try testing.expect(low < 32 and low + side > 8);
        }
    }
    // Longer than a tile nobody asks for is kept, and nothing is built twice.
    for (0..grounds_mod.keep_ticks + 60) |_| try stage.tick();
    try testing.expectEqual(ahead.tiles, grounds.stats().tiles);
    try testing.expectEqual(ahead.built, grounds.stats().built);

    // Somebody who sets out there needs no other ground.
    const agent = try stage.agent(.{ 14, 0, 14 }, sentTo(.{ 26, 0, 26 }));
    try stage.run(6);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, agent));
    try testing.expectEqual(ahead.built, grounds.stats().built);
}

test "navmesh rules: cells of another size are another ground, and who was on its way goes on" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.box(.{ -0.5, 0, -20 }, .{ 0.5, 3, 15 });
    const ruling = try say(&stage, .{ 0, 0, 0 }, .{ .cell = 0.2 });
    const agent = try stage.agent(.{ -6, 0, 10 }, sentTo(.{ 6, 0, 10 }));
    try stage.run(1.5);
    const grounds = &stage.navigation.grounds;
    try testing.expectEqual(0.2, grounds.at(0).mesh.settings.cell);
    const before = stage.at(agent);
    try testing.expect(search.flatDistance(before, .{ -6, 0, 10 }) > 2);

    stage.fixture.world.getComponentMut(ruling, NavMesh).?.cell = 0.1;
    try stage.tick();
    try testing.expectEqual(0.1, grounds.at(0).mesh.settings.cell);
    try testing.expect(search.flatDistance(before, stage.at(agent)) < 0.1);
    try stage.run(6);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, agent));
    try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
}

test "navmesh rules: with links off nobody leaps, whatever it can" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ 0, 0, 0 }, .{ 4, 3, 6 });
    _ = try stage.box(.{ 6, 0, 0 }, .{ 10, 3, 6 });
    const ruling = try say(&stage, .{ 0, 0, 0 }, .{ .links = false });
    var told = sentTo(.{ 8, 3, 3 });
    told.jump_far = 2.5;
    const agent = try stage.agent(.{ 1, 3, 3 }, told);
    try stage.run(4);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(agent).state);
    try testing.expect(stage.at(agent)[0] < 4);
    var links = stage.navigation.grounds.at(0).mesh.links();
    try testing.expectEqual(null, links.next());

    // Switched on while the level plays, it is found and taken without another word.
    stage.fixture.world.getComponentMut(ruling, NavMesh).?.links = true;
    try stage.run(4);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, agent));
    try testing.expect(@abs(stage.at(agent)[1] - 3) < 0.05 and stage.at(agent)[0] > 7);
}

test "navmesh rules: one ground serves who leaps and who does not, and grows with who leaps farther" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    // Three roofs, 2 m and then 4 m apart.
    _ = try stage.box(.{ 0, 0, 0 }, .{ 4, 3, 6 });
    _ = try stage.box(.{ 6, 0, 0 }, .{ 10, 3, 6 });
    _ = try stage.box(.{ 14, 0, 0 }, .{ 18, 3, 6 });
    const walks = try stage.agent(.{ 1, 3, 1 }, sentTo(.{ 8, 3, 1 }));
    try stage.run(3);
    const grounds = &stage.navigation.grounds;
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(walks).state);

    var told = sentTo(.{ 8, 3, 3 });
    told.jump_far = 2.2;
    const near = try stage.agent(.{ 1, 3, 3 }, told);
    try stage.run(5);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, near));

    told = sentTo(.{ 16, 3, 5 });
    told.jump_far = 4.2;
    const far = try stage.agent(.{ 1, 3, 5 }, told);
    try stage.run(7);
    try testing.expectEqual(1, stage.fixture.recorder.countAbout(.arrived, far));

    // One ground for the three of them, and each goes only where it can.
    try testing.expectEqual(1, grounds.list.items.len);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(walks).state);
    try testing.expect(stage.at(walks)[0] < 4);
    stage.fixture.world.getComponentMut(near, NavAgent).?.goTo(.{ 16, 3, 3 });
    try stage.run(4);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(near).state);
    try testing.expect(stage.at(near)[0] < 10);
}
