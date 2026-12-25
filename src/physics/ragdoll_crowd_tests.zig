//! **Many who lie in one place** (docs/PHYSICS.md → "A character that falls",
//! "Queries"): a body is sixteen things where a capsule was one, so what finds
//! everything within a blast finds whoever came later too, and a heap of people
//! has room for the contacts in it, or at least for those with the ground.
const std = @import("std");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const PhysicsWorld = @import("world.zig").PhysicsWorld;
const log = @import("../util/log.zig");
const Stage = @import("ragdoll_fixture.zig").Stage;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = world_mod.Entity;
const Transform = components.Transform;
const Vec = math.Vec;

fn addCrate(world: *world_mod.World, at: Vec, half: f32) !Entity {
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = at });
    try world.setComponent(crate, components.RigidBody, .{ .mass = 10 });
    try world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.splat3(half) });
    return crate;
}

test "a blast among twenty who lie finds who and what came after they fell" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    var models: [20]Entity = undefined;
    for (&models, 0..) |*model, index| {
        const turn = @as(f32, @floatFromInt(index)) / models.len * std.math.tau;
        const hero = try stage.world.createNamedEntity("One of them");
        model.* = try stage.addCharacter(hero, math.vec3(@cos(turn) * 4, 0, @sin(turn) * 4));
    }
    stage.run(3);
    for (models) |model| stage.world.getComponentMut(model, components.Ragdoll).?.fall();
    stage.run(120);
    const later = try stage.world.createNamedEntity("Of the next wave");
    _ = try stage.addCharacter(later, math.vec3(-1, 0, 0));
    const crate = try addCrate(&stage.world, math.vec3(0, 0.2, 1), 0.2);
    stage.run(3);
    var found: [128]Entity = undefined;
    for ([_]usize{
        stage.simulation.overlapSphere(math.vec3(0, 0.5, 0), 8, .{}, &found),
        stage.simulation.overlapBox(math.vec3(0, 0.5, 0), math.vec3(8, 2, 8), math.qidentity, .{}, &found),
    }) |count| {
        // The twenty, the first of the stage, the two that came and the floor.
        try expectEqual(@as(usize, 24), count);
        try expect(std.mem.indexOfScalar(Entity, found[0..count], later) != null);
        try expect(std.mem.indexOfScalar(Entity, found[0..count], crate) != null);
    }
}

test "who comes when there is no room for one more body goes on standing, and the log says why once" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    var models: [3]Entity = undefined;
    for (&models, 1..) |*model, index| {
        const hero = try stage.world.createNamedEntity("One more");
        model.* = try stage.addCharacter(hero, math.vec3(@as(f32, @floatFromInt(index)) * 2, 0, 0));
    }
    stage.run(3);
    const table = &stage.jolt().skeletons;
    const parts = stage.record().entry.plan.count;
    // Room for the first two of them.
    const taken = @TypeOf(stage.jolt().*).max_bodies - 2 * @as(usize, parts) - 10;
    table.body_count += taken;
    defer table.body_count -= taken;
    var buffer: [1024]u8 = undefined;
    _ = log.last.take(&buffer);
    for ([_]usize{ 0, 1 }) |round| {
        for (models) |model| stage.world.getComponentMut(model, components.Ragdoll).?.fall();
        stage.run(60);
        for (models, 0..) |model, index| {
            const state = stage.world.getComponent(model, components.Ragdoll).?.state;
            try expectEqual(if (index < 2) components.ragdoll_mod.State.limp else .animated, state);
        }
        const hero = stage.world.getParent(models[2]).?;
        try expect(stage.world.getComponent(hero, Transform).?.position[1] > 0.85);
        const said = log.last.take(&buffer);
        errdefer std.debug.print("\n[round {d}] {s}\n", .{ round, said });
        try expectEqual(round == 0, std.mem.indexOf(u8, said, "it can't fall and stands as it stood: the simulation is full. It has room for 4096 bodies") != null);
    }
}

/// How often the simulation said that something is not as it should be.
const Asserts = struct {
    var seen: u32 = 0;

    fn count(_: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: u32) callconv(.c) bool {
        seen += 1;
        return false;
    }
};

/// `count` crates in one place: each touches every other.
fn heap(count: usize, steps: usize) !struct { asserts: u32, left_out: u32 } {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    for (0..count) |index| _ = try addCrate(&world, math.vec3(@as(f32, @floatFromInt(index)) * 0.001, 5, 0), 0.5);
    Asserts.seen = 0;
    zphy.registerAssertFailed(&Asserts.count);
    defer zphy.registerAssertFailed(null);
    for (0..steps) |_| {
        simulation.sync(&world);
        simulation.step(1.0 / 60.0);
        simulation.writeBack(&world);
    }
    return .{ .asserts = Asserts.seen, .left_out = simulation.backend.three_d.left_out };
}

test "a heap may have more contacts than the simulation has bodies" {
    // 9,730 pairs: more than two for each body it may hold.
    const went = try heap(140, 1);
    try expectEqual(@as(u32, 0), went.asserts);
    try expectEqual(@as(u32, 0), went.left_out);
}

test "a heap with more contacts than there is room for goes on, and is told of without an error" {
    // 12,720 pairs, and fewer once they have pushed each other apart.
    const went = try heap(160, 2);
    try expectEqual(@as(u32, 0), went.asserts);
    try expectEqual(@as(u32, 1), went.left_out);
}

test "where more people fall in one place than there is room for, the ground holds every one of them" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    var models: [60]Entity = undefined;
    for (&models, 0..) |*model, index| {
        const hero = try stage.world.createNamedEntity("One of a crowd");
        const across: f32 = @floatFromInt(index % 8);
        const along: f32 = @floatFromInt(index / 8);
        model.* = try stage.addCharacter(hero, math.vec3(4 + across * 0.02, 0, along * 0.02));
    }
    for (models) |model| stage.world.getComponentMut(model, components.Ragdoll).?.fall();
    var lowest: f32 = 1;
    for (0..60) |_| {
        stage.run(1);
        for (models) |model| lowest = @min(lowest, stage.world.getComponent(model, components.Ragdoll).?.position[1]);
    }
    const left_out = stage.jolt().left_out;
    errdefer std.debug.print("\n[a crowd] the lowest pelvis at {d:.2} m, {d} steps with too many\n", .{ lowest, left_out });
    try expect(left_out > 0);
    try expect(lowest > -0.1);
}

test "in a heap of crates with more contacts than there is room for, every crate touches the ground" {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, components.RigidBody, .{ .motion = .static });
    try world.setComponent(floor, components.Collider, .{ .shape = .box, .size = math.vec3(100, 0.5, 100) });
    // 19,900 pairs, all of which touch.
    var crates: [200]Entity = undefined;
    for (&crates, 0..) |*crate, index| crate.* = try addCrate(&world, math.vec3(@as(f32, @floatFromInt(index)) * 0.001, 0.45, 0), 0.5);
    zphy.registerAssertFailed(&Asserts.count);
    defer zphy.registerAssertFailed(null);
    Asserts.seen = 0;
    simulation.sync(&world);
    simulation.step(1.0 / 60.0);
    try expectEqual(@as(u32, 1), simulation.backend.three_d.left_out);
    var in_the_air: usize = 0;
    for (crates) |crate| in_the_air += @intFromBool(!simulation.overlaps(crate, floor));
    try expectEqual(@as(usize, 0), in_the_air);
    try expectEqual(@as(u32, 0), Asserts.seen);
}
