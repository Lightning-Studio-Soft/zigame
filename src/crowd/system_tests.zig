const std = @import("std");
const system = @import("system.zig");
const flow_field = @import("flow_field.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;

const World = world_mod.World;
const Crowds = system.Crowds;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const Fixture = struct {
    world: World,
    crowds: Crowds,
    crowd: world_mod.Entity,

    fn init(given: components.Crowd) !Fixture {
        var world = World.init(allocator);
        errdefer world.deinit();
        const crowd = try world.createNamedEntity("Swarm");
        try world.setComponent(crowd, Transform, .{ .position = math.vec3(0, 0, 0) });
        try world.setComponent(crowd, components.Crowd, given);
        var crowds = Crowds.init(allocator, std.testing.io);
        crowds.threads = 2;
        return .{ .world = world, .crowds = crowds, .crowd = crowd };
    }

    fn deinit(self: *Fixture) void {
        self.crowds.deinit();
        self.world.deinit();
    }

    fn addWall(self: *Fixture, position: math.Vec, half: math.Vec) !world_mod.Entity {
        const wall = try self.world.createNamedEntity("Wall");
        try self.world.setComponent(wall, Transform, .{ .position = position });
        try self.world.setComponent(wall, components.Collider, .{ .shape = .box, .size = half });
        try self.world.setComponent(wall, components.RigidBody, .{ .motion = .static });
        return wall;
    }

    /// One more crowd, of ten.
    fn addCrowd(self: *Fixture, x: f32) !world_mod.Entity {
        const crowd = try self.world.createNamedEntity("Herd");
        try self.world.setComponent(crowd, Transform, .{ .position = math.vec3(x, 0, 0) });
        try self.world.setComponent(crowd, components.Crowd, settings(10));
        return crowd;
    }

    fn addTarget(self: *Fixture, position: math.Vec) !world_mod.Entity {
        const target = try self.world.createNamedEntity("Base");
        try self.world.setComponent(target, Transform, .{ .position = position });
        try self.world.setComponent(target, components.Tag, components.Tag.init("base"));
        return target;
    }
};

fn settings(spawn: u32) components.Crowd {
    var crowd = components.Crowd{ .capacity = 500, .spawn_at_start = spawn, .spawn_radius = 2, .region_size = 40, .cell_size = 1, .speed = 3, .radius = 0.3 };
    crowd.setTargetTag("base");
    return crowd;
}

test "sync makes an instance with its starting units and a handle; a dropped component drops it" {
    var fixture = try Fixture.init(settings(100));
    defer fixture.deinit();
    try fixture.crowds.sync(&fixture.world);
    try expectEqual(@as(usize, 1), fixture.crowds.count());
    const instance = fixture.crowds.instanceOf(fixture.crowd).?;
    try expectEqual(@as(u32, 100), instance.sim.aliveCount());
    const handle = fixture.world.getComponent(fixture.crowd, system.Handle).?;
    try expect(handle.instance == instance);
    // The region is centred on the entity.
    try expectEqual(@as(f32, -20), instance.sim.region.min_x);
    try expectEqual(@as(u32, 40), instance.sim.field.width);

    fixture.world.removeComponent(fixture.crowd, components.Crowd);
    try fixture.crowds.sync(&fixture.world);
    try expectEqual(@as(usize, 0), fixture.crowds.count());
    try expect(fixture.world.getComponent(fixture.crowd, system.Handle) == null);
}

test "a static box collider blocks cells with its top; a dynamic body, a trigger, a floor and a character do not" {
    var fixture = try Fixture.init(settings(0));
    defer fixture.deinit();
    const wall = try fixture.addWall(math.vec3(5, 1, 0), math.vec3(0.5, 1, 4));
    try fixture.crowds.sync(&fixture.world);
    const field = &fixture.crowds.instanceOf(fixture.crowd).?.sim.field;
    try expect(field.isBlocked(field.cellOf(5.2, 0).?));
    try expect(field.isBlocked(field.cellOf(5.2, 3.5).?));
    try expect(!field.isBlocked(field.cellOf(5.2, 4.5).?));
    try expect(!field.isBlocked(field.cellOf(3.5, 0).?));
    try expectEqual(@as(f32, 2), field.top[field.cellOf(5.2, 0).?]);

    // The same wall as a dynamic body: not an obstacle.
    try fixture.world.setComponent(wall, components.RigidBody, .{ .motion = .dynamic });
    try fixture.crowds.sync(&fixture.world);
    try expect(!field.isBlocked(field.cellOf(5.2, 0).?));
    // A static trigger: not an obstacle.
    try fixture.world.setComponent(wall, components.RigidBody, .{ .motion = .static, .is_trigger = true });
    try fixture.crowds.sync(&fixture.world);
    try expect(!field.isBlocked(field.cellOf(5.2, 0).?));
    // Static again, but a floor slab below the step height: not a wall.
    try fixture.world.setComponent(wall, components.RigidBody, .{ .motion = .static });
    try fixture.world.setComponent(wall, Transform, .{ .position = math.vec3(5, 0, 0) });
    try fixture.world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.1, 4) });
    try fixture.crowds.sync(&fixture.world);
    try expect(!field.isBlocked(field.cellOf(5.2, 0).?));
    // A character's collider is never a wall.
    try fixture.world.setComponent(wall, Transform, .{ .position = math.vec3(5, 1, 0) });
    try fixture.world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 4) });
    try fixture.world.setComponent(wall, components.CharacterBody, .{});
    try fixture.crowds.sync(&fixture.world);
    try expect(!field.isBlocked(field.cellOf(5.2, 0).?));
}

test "avoid_layers keeps the crowd to the named layers; a sphere and a rotated box are round and turned" {
    var walled = settings(0);
    walled.setAvoidLayers("walls");
    var fixture = try Fixture.init(walled);
    defer fixture.deinit();
    const wall = try fixture.addWall(math.vec3(5, 1, 0), math.vec3(0.5, 1, 4));
    try fixture.crowds.sync(&fixture.world);
    const field = &fixture.crowds.instanceOf(fixture.crowd).?.sim.field;
    // On the default layer: not on the list.
    try expect(!field.isBlocked(field.cellOf(5.2, 0).?));
    var collider = fixture.world.getComponent(wall, components.Collider).?.*;
    @memcpy(collider.layer[0..5], "walls");
    collider.layer_len = 5;
    try fixture.world.setComponent(wall, components.Collider, collider);
    try fixture.crowds.sync(&fixture.world);
    try expect(field.isBlocked(field.cellOf(5.2, 0).?));

    // A sphere of radius 2 at (-5, 1, -5): the corner of its bounding square is outside.
    const ball = try fixture.world.createNamedEntity("Ball");
    try fixture.world.setComponent(ball, Transform, .{ .position = math.vec3(-5, 1, -5) });
    var ball_collider = components.Collider{ .shape = .sphere, .radius = 2 };
    @memcpy(ball_collider.layer[0..5], "walls");
    ball_collider.layer_len = 5;
    try fixture.world.setComponent(ball, components.Collider, ball_collider);
    try fixture.world.setComponent(ball, components.RigidBody, .{ .motion = .static });
    try fixture.crowds.sync(&fixture.world);
    try expect(field.isBlocked(field.cellOf(-5.5, -5.5).?));
    try expect(!field.isBlocked(field.cellOf(-6.5, -6.5).?));
    try expectEqual(@as(f32, 3), field.top[field.cellOf(-5.5, -5.5).?]);

    // The wall turned 90° about Y lies along X instead of Z.
    const turned = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0);
    try fixture.world.setComponent(wall, Transform, .{ .position = math.vec3(5, 1, 0), .rotation = turned });
    try fixture.crowds.sync(&fixture.world);
    try expect(field.isBlocked(field.cellOf(8.5, 0.2).?));
    try expect(!field.isBlocked(field.cellOf(5.2, 3.5).?));
}

test "targets come from the tag, the tick moves the units toward them, and deaths are queued capped" {
    var fixture = try Fixture.init(settings(200));
    defer fixture.deinit();
    _ = try fixture.addTarget(math.vec3(15, 0, 0));
    try fixture.crowds.sync(&fixture.world);
    const instance = fixture.crowds.instanceOf(fixture.crowd).?;
    try expectEqual(@as(usize, 1), instance.sim.field.targets.items.len);
    try expect(instance.sim.field.isTarget(instance.sim.field.cellOf(15, 0).?));
    var mean_before: f32 = 0;
    for (instance.sim.units.x[0..200]) |value| mean_before += value;
    // Sixty frames at 1/60 s: thirty ticks at 30 Hz.
    for (0..60) |_| try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
    try expectEqual(@as(u64, 30), instance.ticks);
    var mean_after: f32 = 0;
    for (instance.sim.units.x[0..200]) |value| mean_after += value;
    try expect(mean_after / 200 > mean_before / 200 + 1.5);
    try expectEqual(@as(u32, 2), fixture.crowds.threadCount());

    // Kill forty; sixteen rows come out, the last saying how many more.
    for (0..40) |index| instance.sim.units.state[index] = 1;
    try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
    try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
    try expectEqual(@as(usize, system.max_death_rows), fixture.crowds.deaths.items.len);
    try expectEqual(@as(u32, 24), fixture.crowds.deaths.items[system.max_death_rows - 1].more);
    try expectEqual(@as(u32, 0), fixture.crowds.deaths.items[0].more);
    try expectEqual(fixture.crowd, fixture.crowds.deaths.items[0].entity);
    try expectEqual(@as(u32, 160), instance.sim.aliveCount());
}

test "a tagged base with a collider is a target area: every cell under it, and its whole face leads in" {
    var fixture = try Fixture.init(settings(0));
    defer fixture.deinit();
    const base = try fixture.addTarget(math.vec3(12, 1, 0));
    try fixture.world.setComponent(base, components.Collider, .{ .shape = .box, .size = math.vec3(3, 1, 3) });
    try fixture.world.setComponent(base, components.RigidBody, .{ .motion = .static });
    try fixture.crowds.sync(&fixture.world);
    const field = &fixture.crowds.instanceOf(fixture.crowd).?.sim.field;
    // A 6 x 6 m base on a 1 m grid: 36 target cells, and a wall as well.
    try expectEqual(@as(usize, 36), field.targets.items.len);
    try expect(field.isBlocked(field.cellOf(12.5, 0.5).?));
    try expect(field.isTarget(field.cellOf(9.5, 2.5).?));
    // Beside the west face at its north end a unit is led straight in, east —
    // not diagonally toward the base's middle.
    const beside = field.directionAt(field.cellOf(8.5, 2.5).?);
    try expect(beside[0] > 0.95);
    // Every open cell in the region leads somewhere.
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        if (field.isBlocked(cell)) continue;
        const direction = field.directionAt(cell);
        try expect(direction[0] != 0 or direction[1] != 0);
    }
    // A tagged entity with no collider is still the one cell it stands in.
    const flag = try fixture.world.createNamedEntity("Flag");
    try fixture.world.setComponent(flag, Transform, .{ .position = math.vec3(-12, 0, -12) });
    try fixture.world.setComponent(flag, components.Tag, components.Tag.init("base"));
    try fixture.crowds.sync(&fixture.world);
    try expectEqual(@as(usize, 37), field.targets.items.len);
}

fn tickSeconds(fixture: *Fixture, seconds: f32) !void {
    const frames: u32 = @intFromFloat(@round(seconds * 60));
    for (0..frames) |_| try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
}

test "a spawn point sends its waves on the crowd's clock: count, then count plus growth, until the last" {
    var fixture = try Fixture.init(settings(0));
    defer fixture.deinit();
    _ = try fixture.addTarget(math.vec3(15, 0, 0));
    const gate = try fixture.world.createNamedEntity("West Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(-12, 0, 4) });
    try fixture.world.setComponent(gate, components.CrowdWaves, .{ .count = 20, .growth = 10, .interval = 1, .next_in = 0.5, .radius = 2, .waves = 3 });
    try fixture.crowds.sync(&fixture.world);
    const instance = fixture.crowds.instanceOf(fixture.crowd).?;

    // A third of a second: nothing yet, the countdown running.
    try tickSeconds(&fixture, 1.0 / 3.0);
    try expectEqual(@as(u32, 0), instance.sim.aliveCount());
    var waves = fixture.world.getComponent(gate, components.CrowdWaves).?.*;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), waves.next_in, 1e-4);
    // Half a second: the first wave, round the gate.
    try tickSeconds(&fixture, 1.0 / 6.0);
    try expectEqual(@as(u32, 20), instance.sim.aliveCount());
    waves = fixture.world.getComponent(gate, components.CrowdWaves).?.*;
    try expectEqual(@as(u32, 1), waves.wave);
    try std.testing.expectApproxEqAbs(@as(f32, 1), waves.next_in, 1e-4);
    for (instance.sim.units.x[0..20], instance.sim.units.z[0..20]) |ux, uz| {
        const dx = ux + 12;
        const dz = uz - 4;
        try expect(dx * dx + dz * dz <= 2.2 * 2.2);
    }
    // Then 30 and 40 a second apart, and nothing after the third.
    try tickSeconds(&fixture, 1);
    try expectEqual(@as(u32, 50), instance.sim.aliveCount());
    try tickSeconds(&fixture, 1);
    try expectEqual(@as(u32, 90), instance.sim.aliveCount());
    try tickSeconds(&fixture, 3);
    try expectEqual(@as(u32, 90), instance.sim.aliveCount());
    try expectEqual(@as(u64, 90), instance.sim.spawned_total);
    try expectEqual(@as(u32, 3), fixture.world.getComponent(gate, components.CrowdWaves).?.wave);

    // Off holds the schedule; a game resets it by writing the counter back.
    try fixture.world.setComponent(gate, components.CrowdWaves, .{ .enabled = false, .count = 5, .interval = 1, .next_in = 0, .waves = 3 });
    try tickSeconds(&fixture, 1);
    try expectEqual(@as(u32, 90), instance.sim.aliveCount());
}

test "units in reach of a tagged Health attack it; out of reach, dead or on another tag, nothing is" {
    var armed = settings(0);
    armed.attack_damage = 1.5;
    armed.attack_range = 0.5;
    var fixture = try Fixture.init(armed);
    defer fixture.deinit();
    const base = try fixture.addTarget(math.vec3(10, 1, 0));
    try fixture.world.setComponent(base, components.Collider, .{ .shape = .box, .size = math.vec3(2, 1, 2) });
    try fixture.world.setComponent(base, components.Health, .{ .max = 100, .current = 100, .invulnerable = 0, .destroy_on_death = false });
    // A decoy with health on another tag, and one on the base's tag with no health.
    const decoy = try fixture.world.createNamedEntity("Decoy");
    try fixture.world.setComponent(decoy, Transform, .{ .position = math.vec3(-10, 1, 0) });
    try fixture.world.setComponent(decoy, components.Tag, components.Tag.init("rock"));
    try fixture.world.setComponent(decoy, components.Health, .{});
    try fixture.crowds.sync(&fixture.world);
    const instance = fixture.crowds.instanceOf(fixture.crowd).?;
    try expectEqual(@as(usize, 1), instance.sim.attackables.items.len);

    // Twelve units pressed against the base's west face (x = 8), four far off
    // and four beside the decoy.
    _ = instance.sim.spawn(12, .{ 7.7, 0, 0 }, 0);
    _ = instance.sim.spawn(4, .{ -2, 0, 12 }, 0.5);
    _ = instance.sim.spawn(4, .{ -10.5, 0, 0 }, 0.2);
    try fixture.crowds.tick(&fixture.world, 1.0 / 30.0);
    try expectEqual(@as(usize, 1), fixture.crowds.attacks.items.len);
    const attack = fixture.crowds.attacks.items[0];
    try expectEqual(base, attack.entity);
    try expectEqual(fixture.crowd, attack.crowd);
    try expectEqual(@as(u32, 12), attack.units);
    try std.testing.expectApproxEqAbs(@as(f32, 12 * 1.5 / 30.0), attack.damage, 1e-5);

    // The attackers list is the host's to drain; a dead Health is no target.
    fixture.crowds.attacks.clearRetainingCapacity();
    fixture.world.getComponentMut(base, components.Health).?.dead = true;
    try fixture.crowds.tick(&fixture.world, 1.0 / 30.0);
    try expectEqual(@as(usize, 0), fixture.crowds.attacks.items.len);

    // `attack_tags` names what else they go for.
    var live = fixture.world.getComponent(fixture.crowd, components.Crowd).?.*;
    live.setAttackTags("base, rock");
    try fixture.world.setComponent(fixture.crowd, components.Crowd, live);
    try fixture.crowds.tick(&fixture.world, 1.0 / 30.0);
    try expectEqual(@as(usize, 1), instance.sim.attackables.items.len);
    try expectEqual(decoy, fixture.crowds.attacks.items[0].entity);
    try expectEqual(@as(u32, 4), fixture.crowds.attacks.items[0].units);
}

test "the digest follows the rows, a structural change rebuilds, a live change does not" {
    var fixture = try Fixture.init(settings(50));
    defer fixture.deinit();
    _ = try fixture.addTarget(math.vec3(15, 0, 0));
    try fixture.crowds.sync(&fixture.world);
    const before = fixture.crowds.digest();
    try fixture.crowds.tick(&fixture.world, 1.0 / 30.0);
    try expect(fixture.crowds.digest() != before);
    const instance = fixture.crowds.instanceOf(fixture.crowd).?;
    const serial = instance.serial;
    // Speed is live: the same instance, the new speed.
    var live = fixture.world.getComponent(fixture.crowd, components.Crowd).?.*;
    live.speed = 7;
    try fixture.world.setComponent(fixture.crowd, components.Crowd, live);
    try fixture.crowds.sync(&fixture.world);
    try expect(fixture.crowds.instanceOf(fixture.crowd).? == instance);
    try expectEqual(@as(f32, 7), instance.sim.settings.speed);
    // Capacity is structural: a new instance with its starting units.
    live.capacity = 800;
    try fixture.world.setComponent(fixture.crowd, components.Crowd, live);
    try fixture.crowds.sync(&fixture.world);
    const rebuilt = fixture.crowds.instanceOf(fixture.crowd).?;
    try expectEqual(@as(u32, 800), rebuilt.sim.settings.capacity);
    try expectEqual(@as(u32, 50), rebuilt.sim.aliveCount());
    try expectEqual(@as(u64, 0), rebuilt.ticks);
    try expect(fixture.world.getComponent(fixture.crowd, system.Handle).?.instance == rebuilt);
    // Its units are numbered from the start again: it says that it is another crowd.
    // One whose rows are put back is the same.
    try expect(rebuilt.serial != serial);
    const saved = try fixture.crowds.serialize(allocator);
    defer allocator.free(saved);
    try fixture.crowds.restore(saved);
    try expectEqual(serial + 1, fixture.crowds.instanceOf(fixture.crowd).?.serial);
}

test "a crowd taken away and made again before the next sync, and one that a snapshot puts back, have the handle of the crowd that is there" {
    var fixture = try Fixture.init(settings(40));
    defer fixture.deinit();
    const world = &fixture.world;
    const given = settings(40);
    try fixture.crowds.sync(world);

    // The free list hands out the id it had.
    world.destroyEntity(fixture.crowd);
    const again = try world.createEntity();
    try expectEqual(fixture.crowd, again);
    try world.setComponent(again, Transform, .{});
    try world.setComponent(again, components.Crowd, given);
    try fixture.crowds.sync(world);
    try expect(try handleOf(world, again) == fixture.crowds.instanceOf(again).?);

    // Taken away, another crowd made where it was in memory, and made again: the snapshot's
    // handle is of one that is gone.
    var then = try WorldSnapshot.capture(allocator, world);
    defer then.deinit(allocator);
    world.removeComponent(again, components.Crowd);
    try fixture.crowds.sync(world);
    const other = try world.createEntity();
    try world.setComponent(other, Transform, .{});
    try world.setComponent(other, components.Crowd, given);
    try fixture.crowds.sync(world);
    try world.setComponent(again, components.Crowd, given);
    try fixture.crowds.sync(world);
    try then.restore(world);
    try fixture.crowds.sync(world);
    try expect(try handleOf(world, again) == fixture.crowds.instanceOf(again).?);
}

/// What the renderer finds the crowd on `entity` by.
fn handleOf(world: *const World, entity: world_mod.Entity) !*system.Instance {
    const handle = world.getComponent(entity, system.Handle) orelse return error.NoHandle;
    return handle.instance;
}

test "serialize and restore carry every crowd's rows and clock across a fresh table" {
    var fixture = try Fixture.init(settings(120));
    defer fixture.deinit();
    _ = try fixture.addTarget(math.vec3(15, 0, 0));
    _ = try fixture.addWall(math.vec3(5, 1, 0), math.vec3(0.5, 1, 4));
    for (0..45) |_| try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
    const saved = try fixture.crowds.serialize(allocator);
    defer allocator.free(saved);
    const digest_then = fixture.crowds.digest();
    for (0..45) |_| try fixture.crowds.tick(&fixture.world, 1.0 / 60.0);
    const digest_later = fixture.crowds.digest();

    var other = Crowds.init(allocator, std.testing.io);
    defer other.deinit();
    other.threads = 1;
    try other.sync(&fixture.world);
    // `sync` on the same world put the wall and the target in place; the
    // rows come from the bytes.
    try other.restore(saved);
    try expectEqual(digest_then, other.digest());
    for (0..45) |_| try other.tick(&fixture.world, 1.0 / 60.0);
    try expectEqual(digest_later, other.digest());

    try std.testing.expectError(error.WrongFormat, other.restore("ZGCR"));
}

test "after a trial the crowds are the ones there were, in their order, each with its units, its target and the walls it had" {
    var fixture = try Fixture.init(settings(20));
    defer fixture.deinit();
    const world = &fixture.world;
    const crowds = &fixture.crowds;
    const first = fixture.crowd;
    const second = try fixture.addCrowd(60);
    const third = try fixture.addCrowd(120);
    for (0..20) |_| try crowds.tick(world, 1.0 / 60.0);
    // No step has seen yet that one came and one went.
    const fourth = try fixture.addCrowd(180);
    world.destroyEntity(second);
    const digest = crowds.digest();
    const cost = try allocator.dupe(u8, crowds.instanceOf(third).?.sim.field.cost);
    defer allocator.free(cost);

    var before = try WorldSnapshot.capture(allocator, world);
    defer before.deinit(allocator);
    try crowds.beginTrial();
    {
        const herd = crowds.instanceOf(third).?;
        try expectEqual(@as(u32, 5), herd.sim.spawn(5, .{ 120, 0, 0 }, 1));
        herd.manual_target = .{ 110, 3 };
        _ = try fixture.addWall(math.vec3(125, 1, 0), math.vec3(0.5, 1, 4));
        world.removeComponent(first, components.Crowd);
        try crowds.sync(world);
        try expect(!std.mem.eql(u8, cost, herd.sim.field.cost));
        // Made anew, it is the last one.
        try world.setComponent(first, components.Crowd, settings(20));
        try crowds.sync(world);
        try std.testing.expectEqualSlices(world_mod.Entity, &.{ third, fourth, first }, crowds.instances.keys());
    }
    try before.restore(world);
    try expect(try crowds.undoTrial());
    try crowds.layAgain(world);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ first, second, third }, crowds.instances.keys());
    try expectEqual(digest, crowds.digest());
    try expect(world.getComponent(first, system.Handle).?.instance == crowds.instanceOf(first).?);
    try expect(crowds.instanceOf(third).?.manual_target == null);
    try std.testing.expectEqualSlices(u8, cost, crowds.instanceOf(third).?.sim.field.cost);
    // The next step sees what it would have seen.
    try crowds.tick(world, 1.0 / 60.0);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ first, third, fourth }, crowds.instances.keys());
    try expectEqual(@as(u32, 10), crowds.instanceOf(fourth).?.sim.aliveCount());

    // Kept, one that went is gone for good.
    try crowds.beginTrial();
    world.removeComponent(first, components.Crowd);
    try crowds.sync(world);
    crowds.keepTrial();
    try expect(crowds.instanceOf(first) == null);
    try crowds.tick(world, 1.0 / 60.0);
    try expectEqual(@as(usize, 2), crowds.count());
}

test "a terrain gives the field its ground and slopes" {
    var fixture = try Fixture.init(settings(0));
    defer fixture.deinit();
    const hill = try fixture.world.createNamedEntity("Hill");
    try fixture.world.setComponent(hill, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(hill, components.Terrain, .{ .size = 30, .resolution = 16, .height = 20, .frequency = 0.05, .octaves = 3, .seed = 4 });
    try fixture.crowds.sync(&fixture.world);
    const field = &fixture.crowds.instanceOf(fixture.crowd).?.sim.field;
    var lowest: f32 = std.math.inf(f32);
    var highest: f32 = -std.math.inf(f32);
    var slopes: u32 = 0;
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        lowest = @min(lowest, field.ground[cell]);
        highest = @max(highest, field.ground[cell]);
        if (field.cost[cell] > 1) slopes += 1;
    }
    try expect(highest - lowest > 2);
    try expect(slopes > 10);
    // Outside the terrain's square the ground is the crowd entity's height.
    try expectEqual(@as(f32, 0), field.ground[field.cellOf(-19.5, -19.5).?]);
}

test "before its first step a crowd is drawn where that step puts it, on the hill and on the box; the rows keep their heights" {
    var crowd = settings(200);
    crowd.spawn_radius = 14;
    crowd.separation = 0;
    crowd.max_slope = 10;
    var fixture = try Fixture.init(crowd);
    defer fixture.deinit();
    const hill = try fixture.world.createNamedEntity("Hill");
    try fixture.world.setComponent(hill, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(hill, components.Terrain, .{ .size = 40, .resolution = 16, .height = 20, .frequency = 0.05, .octaves = 3, .seed = 4 });
    _ = try fixture.addWall(math.vec3(0, 8, 0), math.vec3(4, 8, 4));
    try fixture.crowds.sync(&fixture.world);
    const sim = &fixture.crowds.instanceOf(fixture.crowd).?.sim;
    var heights: std.ArrayList(f32) = .empty;
    defer heights.deinit(allocator);

    // Spawned at the crowd's own height, as a recording made with 1.0 has them.
    const digest = sim.digest();
    const still = try sim.drawnUnits(allocator, &heights);
    try expectEqual(digest, sim.digest());
    try expectEqual(@as(u32, 200), still.count);
    var ids: [200]u32 = undefined;
    var drawn: [200]f32 = undefined;
    var moved: u32 = 0;
    for (0..still.count) |index| {
        ids[index] = still.id[index];
        drawn[index] = still.y[index];
        if (@abs(still.y[index] - sim.units.y[index]) > 0.5) moved += 1;
    }
    try expect(moved > 100);

    // The first step puts each there, and from it on the rows are drawn as they are.
    try fixture.crowds.tick(&fixture.world, 1.0 / 30.0);
    try expectEqual(@as(u64, 1), sim.tick_index);
    const played = try sim.drawnUnits(allocator, &heights);
    try expect(played.y.ptr == sim.units.y.ptr);
    for (ids, drawn) |id, height| try expectEqual(height, played.y[sim.units.indexOfId(id).?]);
}
