//! Particle collision (docs/RENDERING.md → "Particles" → "Collision"):
//! against a flat ground with no physics at all, or along each particle's
//! step through the raycast hook a session with physics provides.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const system = @import("system.zig");
const pool_mod = @import("pool.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const ParticleEmitter = components.ParticleEmitter;
const Pool = pool_mod.Pool;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const dt: f32 = 1.0 / 120.0;

/// One particle, born at the entity at rest, falling under 10 m/s².
fn dropper(collision: components.ParticleCollision) ParticleEmitter {
    return .{
        .rate = 0,
        .burst = 1,
        .lifetime = 100,
        .lifetime_jitter = 0,
        .speed = 0,
        .speed_jitter = 0,
        .gravity = math.vec3(0, -10, 0),
        .max_particles = 4,
        .collision = collision,
        .ground_height = 0,
        .bounce = 0.5,
        .friction = 0,
    };
}

fn spawn(world: *World, position: math.Vec, emitter: ParticleEmitter) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{ .position = position });
    try world.setComponent(entity, ParticleEmitter, emitter);
    return entity;
}

fn first(world: *const World, entity: Entity) pool_mod.Particle {
    return world.getComponent(entity, Pool).?.slots[0];
}

test "ground collision: a dropped particle never goes below the ground and bounces to bounce² of its height" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try spawn(&world, math.vec3(0, 1, 0), dropper(.ground));

    system.tick(&world, 0);
    var lowest: f32 = 1;
    var highest_after_bounce: f32 = 0;
    var bounced = false;
    for (0..120) |_| {
        system.tick(&world, dt);
        const particle = first(&world, entity);
        lowest = @min(lowest, particle.position[1]);
        if (particle.velocity[1] > 0) bounced = true;
        if (bounced) highest_after_bounce = @max(highest_after_bounce, particle.position[1]);
    }
    try expect(bounced);
    try expect(lowest >= 0);
    // Speed into the ground × 0.5 → height × 0.25 (to the step's accuracy).
    try expectApproxEqAbs(@as(f32, 0.25), highest_after_bounce, 0.03);
}

test "no collision: the same particle falls straight through the ground" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try spawn(&world, math.vec3(0, 1, 0), dropper(.none));
    system.tick(&world, 0);
    for (0..120) |_| system.tick(&world, dt);
    try expect(first(&world, entity).position[1] < -2);
}

test "friction takes a share of the speed along the surface at each hit" {
    var worlds: [2]World = .{ World.init(std.testing.allocator), World.init(std.testing.allocator) };
    defer for (&worlds) |*world| world.deinit();
    var entities: [2]Entity = undefined;
    for (&worlds, &entities, [_]f32{ 0, 0.5 }) |*world, *entity, friction| {
        var emitter = dropper(.ground);
        emitter.speed = 2;
        emitter.direction = math.vec3(1, 0, 0);
        emitter.spread_deg = 0;
        emitter.friction = friction;
        entity.* = try spawn(world, math.vec3(0, 1, 0), emitter);
        system.tick(world, 0);
        for (0..60) |_| system.tick(world, dt);
    }
    const slick = first(&worlds[0], entities[0]).velocity[0];
    const rough = first(&worlds[1], entities[1]).velocity[0];
    try expectApproxEqAbs(@as(f32, 2), slick, 1e-4);
    // One hit in the half second: half the sideways speed gone.
    try expectApproxEqAbs(@as(f32, 1), rough, 1e-4);
}

test "die_on_collision kills the particle at the ground" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var emitter = dropper(.ground);
    emitter.die_on_collision = true;
    const entity = try spawn(&world, math.vec3(0, 1, 0), emitter);
    system.tick(&world, 0);
    for (0..40) |_| system.tick(&world, dt);
    try expectEqual(@as(u32, 1), system.aliveCount(&world, entity));
    for (0..40) |_| system.tick(&world, dt);
    try expectEqual(@as(u32, 0), system.aliveCount(&world, entity));
}

test "a local-space emitter collides with the WORLD ground under its moved entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var emitter = dropper(.ground);
    emitter.local_space = true;
    emitter.ground_height = 0.5;
    const entity = try spawn(&world, math.vec3(0, 2, 0), emitter);
    system.tick(&world, 0);
    for (0..240) |_| system.tick(&world, dt);
    const drawn = system.worldPosition(first(&world, entity), world.getComponent(entity, components.Transform).?.*, true);
    try expect(drawn[1] >= 0.5 - 1e-4);
    try expect(drawn[1] < 0.6);
}

/// A stand-in physics world: one horizontal plane at `height`, reported the
/// way `PhysicsWorld.raycast` reports a hit.
const FakePlane = struct {
    height: f32,
    casts: u32 = 0,

    fn cast(ctx: *anyopaque, origin: math.Vec, direction: math.Vec, max_distance: f32) ?system.Hit {
        const self: *FakePlane = @ptrCast(@alignCast(ctx));
        self.casts += 1;
        if (direction[1] >= 0 or origin[1] < self.height) return null;
        const distance = (origin[1] - self.height) / -direction[1];
        if (distance > max_distance) return null;
        return .{ .point = origin + direction * math.splat3(distance), .normal = math.vec3(0, 1, 0) };
    }

    fn hooks(self: *FakePlane) system.Hooks {
        return .{ .raycast = .{ .ctx = self, .cast = cast } };
    }
};

test "physics collision bounces off whatever the raycast hook reports along the particle's step" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var plane = FakePlane{ .height = 0.3 };
    const entity = try spawn(&world, math.vec3(0, 1, 0), dropper(.physics));
    system.tickWith(&world, plane.hooks(), 0);
    var lowest: f32 = 1;
    var bounced = false;
    for (0..120) |_| {
        system.tickWith(&world, plane.hooks(), dt);
        const particle = first(&world, entity);
        lowest = @min(lowest, particle.position[1]);
        if (particle.velocity[1] > 0) bounced = true;
    }
    try expect(bounced);
    try expect(lowest >= 0.3);
    try expect(plane.casts >= 100);
}

test "physics collision with no hook (a session without physics) is inert" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try spawn(&world, math.vec3(0, 1, 0), dropper(.physics));
    system.tick(&world, 0);
    for (0..120) |_| system.tick(&world, dt);
    try expect(first(&world, entity).position[1] < -2);
}

test "ground collision draws no random number: a colliding emitter spawns the particles a plain one does" {
    var worlds: [2]World = .{ World.init(std.testing.allocator), World.init(std.testing.allocator) };
    defer for (&worlds) |*world| world.deinit();
    var entities: [2]Entity = undefined;
    for (&worlds, &entities, [_]components.ParticleCollision{ .none, .ground }) |*world, *entity, collision| {
        entity.* = try spawn(world, math.vec3(0, 50, 0), .{ .rate = 30, .speed = 3, .speed_jitter = 1, .spread_deg = 40, .lifetime = 5, .seed = 9, .collision = collision, .ground_height = -1000 });
        for (0..30) |_| system.tick(world, 1.0 / 60.0);
    }
    const left = worlds[0].getComponent(entities[0], Pool).?;
    const right = worlds[1].getComponent(entities[1], Pool).?;
    for (left.slots[0..64], right.slots[0..64]) |one, two| {
        const one_position: [4]f32 = one.position;
        const two_position: [4]f32 = two.position;
        try expectEqual(one_position, two_position);
    }
}
