//! Rays that meet a character's parts (`jolt_part_queries.zig`): the bone a
//! shot names, the gap between two legs, what stands in front and behind, the
//! filters, and that a character nobody shoots at costs no pose.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_cache = @import("body_cache.zig");
const fixture = @import("ragdoll_fixture.zig");
const world_mod = @import("../ecs/world.zig");
const types = @import("types.zig");

const Stage = fixture.Stage;
const Region = body_cache.Region;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn regionOf(stage: *Stage, hit: types.RaycastHit) !Region {
    if (hit.part == types.no_part) return error.NoPart;
    return stage.record().entry.regions[hit.part];
}

/// A shot at `target` from three metres in front.
fn shot(stage: *Stage, target: math.Vec) ?types.RaycastHit {
    return stage.simulation.raycastFiltered(target + math.vec3(0, 0, 3), math.vec3(0, 0, -1), 10, .{});
}

test "a shot at a character that plays its clips names the bone, the point and the face it hit" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(5);
    const chest = try stage.boneAt("Chest") + math.vec3(0, 0.08, 0);
    const hit = shot(stage, chest).?;
    try expectEqual(stage.hero, hit.entity);
    try expectEqual(stage.model, hit.owner);
    try expectEqual(Region.chest, try regionOf(stage, hit));
    try expect(hit.normal[2] > 0.99);
    try expect(@abs(hit.point[2] - 0.09) < 0.03 and @abs(hit.distance - (3 - hit.point[2])) < 1e-4);
    try expectEqual(Region.head, try regionOf(stage, shot(stage, try stage.boneAt("Head") + math.vec3(0, 0.1, 0)).?));
    const shin = (try stage.boneAt("LeftShin") + try stage.boneAt("LeftFoot")) * math.splat3(0.5);
    try expectEqual(Region.left_leg, try regionOf(stage, shot(stage, shin).?));
    // Between the shins there is nothing, inside the capsule as it is.
    const other = (try stage.boneAt("RightShin") + try stage.boneAt("RightFoot")) * math.splat3(0.5);
    try expect(shot(stage, (shin + other) * math.splat3(0.5)) == null);
    // Thick enough it touches a leg on its way.
    const swept = stage.simulation.sphereCast((shin + other) * math.splat3(0.5) + math.vec3(0, 0, 3), 0.12, math.vec3(0, 0, -1), 10, .{}).?;
    try expect(try regionOf(stage, swept) == .left_leg or try regionOf(stage, swept) == .right_leg);
    // Asked for the capsule, it is the capsule.
    stage.ragdoll().hit_shapes = false;
    stage.run(1);
    const capsule = shot(stage, (shin + other) * math.splat3(0.5)).?;
    try expectEqual(stage.hero, capsule.entity);
    try expectEqual(types.no_part, capsule.part);
}

test "what stands in front is hit first, filters hold, and a ray through everything meets a character once" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const wall = try stage.addBlock(math.vec3(0, 1, 1), math.vec3(1, 1, 0.1));
    const behind = try stage.addBlock(math.vec3(0, 1, -2), math.vec3(1, 1, 0.1));
    stage.run(5);
    const chest = try stage.boneAt("Chest") + math.vec3(0, 0.08, 0);
    const from = chest + math.vec3(0, 0, 3);
    const ahead = math.vec3(0, 0, -1);
    try expectEqual(wall, shot(stage, chest).?.entity);
    try expectEqual(stage.hero, stage.simulation.raycastFiltered(from, ahead, 10, .{ .ignore = &.{wall} }).?.entity);
    try expectEqual(behind, stage.simulation.raycastFiltered(from, ahead, 10, .{ .ignore = &.{ wall, stage.hero } }).?.entity);
    try expectEqual(behind, stage.simulation.raycastFiltered(from, ahead, 10, .{ .ignore = &.{ wall, stage.model } }).?.entity);
    try expectEqual(behind, stage.simulation.raycastFiltered(from, ahead, 10, .{ .ignore = &.{wall}, .include_characters = false }).?.entity);
    // Too short to reach it.
    try expect(stage.simulation.raycastFiltered(from, ahead, 2.5, .{ .ignore = &.{wall} }) == null);
    var hits: [8]types.RaycastHit = undefined;
    const count = stage.simulation.raycastAll(from, ahead, 10, .{}, &hits);
    try expectEqual(@as(usize, 3), count);
    try expectEqual(wall, hits[0].entity);
    try expectEqual(stage.hero, hits[1].entity);
    try expectEqual(behind, hits[2].entity);
    // Limp, it is met part by part and still once.
    stage.ragdoll().fall();
    stage.run(2);
    const limp = stage.simulation.raycastAll(from, ahead, 10, .{}, &hits);
    try expectEqual(@as(usize, 3), limp);
    try expect(hits[1].part != types.no_part and hits[1].owner == stage.model);
}

test "no pose is read for a character no ray comes near, and one tick's pose is read once" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(5);
    _ = stage.simulation.raycast(math.vec3(20, 1, 3), math.vec3(0, 0, -1), 10);
    _ = stage.simulation.raycast(math.vec3(0, 1, 30), math.vec3(0, 0, -1), 10);
    try expect(stage.record().posed == null);
    _ = shot(stage, math.vec3(0, 1.2, 0));
    const tick = stage.record().posed.?.tick;
    _ = shot(stage, math.vec3(0, 1.2, 0));
    try expectEqual(tick, stage.record().posed.?.tick);
    stage.run(1);
    _ = shot(stage, math.vec3(0, 1.2, 0));
    try expect(stage.record().posed.?.tick != tick);
}

test "a ray from outside the game between two steps changes nothing of what the game's own meets" {
    var met: [2]?types.RaycastHit = undefined;
    for (&met, [_]bool{ false, true }) |*hit, asked| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        const arm = (try stage.boneAt("LeftForearm") + try stage.boneAt("LeftHand")) * math.splat3(0.5);
        if (asked) try expect(shot(stage, arm) != null);
        // The next step, in which a script raises the arm before it shoots.
        stage.simulation.sync(&stage.world);
        stage.simulation.step(fixture.step_seconds);
        stage.simulation.writeBack(&stage.world);
        var posed = components.PosedBones{};
        try posed.set("LeftUpperArm", .{ .turn = .{ 0, 0, 80 } }, 0);
        try stage.world.setComponent(stage.model, components.PosedBones, posed);
        hit.* = shot(stage, arm);
    }
    try expect(met[0] == null);
    try expect(met[1] == null);
}

// A paused world takes no step that would forget what a pose was.
test "a script of a paused world that raises an arm and shoots misses it, the first time and once the tick is taken back" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const simulation = stage.simulation;
    try simulation.startRewinding();
    stage.run(5);
    const arm = (try stage.boneAt("LeftForearm") + try stage.boneAt("LeftHand")) * math.splat3(0.5);
    // Asked from outside the game, as an editor does.
    try expect(shot(stage, arm) != null);
    const moment = try simulation.save(&stage.world);
    defer simulation.forget(moment);
    var raised = components.PosedBones{};
    try raised.set("LeftUpperArm", .{ .turn = .{ 0, 0, 80 } }, 0);
    for ([_][]const u8{ "the first time", "taken back" }) |when| {
        errdefer std.debug.print("\n{s}\n", .{when});
        try stage.world.setComponent(stage.model, components.PosedBones, raised);
        try expect(shot(stage, arm) == null);
        stage.world.removeComponent(stage.model, components.PosedBones);
        stage.run(3);
        try expect(simulation.goBack(&moment, &stage.world));
    }
}

test "an overlap still finds the capsule, and a body on the ground once" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(5);
    var found: [16]world_mod.Entity = undefined;
    const near = types.QueryFilter{ .ignore = &.{stage.floor} };
    try expectEqual(@as(usize, 1), stage.simulation.overlapSphere(math.vec3(0.25, 1, 0), 0.05, near, &found));
    try expectEqual(stage.hero, found[0]);
    stage.ragdoll().fall();
    stage.run(120);
    try expectEqual(@as(usize, 1), stage.simulation.overlapSphere(stage.ragdoll().position, 1.5, near, &found));
    try expectEqual(stage.hero, found[0]);
}
