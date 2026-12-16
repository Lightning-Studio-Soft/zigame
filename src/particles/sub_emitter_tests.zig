//! Sub-emitters (docs/RENDERING.md → "Particles" → "Sub-emitters"): a
//! particle's death, or its hit, fires another entity's `ParticleEmitter` at
//! that spot, with the target's own settings.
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

/// A still emitter at `position` whose `burst` particles live `lifetime`
/// seconds and never move.
fn stillEmitter(burst: u32, lifetime: f32) ParticleEmitter {
    return .{
        .rate = 0,
        .burst = burst,
        .lifetime = lifetime,
        .lifetime_jitter = 0,
        .speed = 0,
        .speed_jitter = 0,
        .gravity = math.vec3(0, 0, 0),
        .max_particles = 64,
    };
}

/// A target that only ever fires when a sub-emission asks: no burst, no
/// rate, and `playing = false` — sub-emission must not care.
fn armedTarget() ParticleEmitter {
    var target = stillEmitter(0, 10);
    target.playing = false;
    target.max_particles = 256;
    return target;
}

fn spawn(world: *World, position: math.Vec, emitter: ParticleEmitter) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{ .position = position });
    try world.setComponent(entity, ParticleEmitter, emitter);
    return entity;
}

fn livePositions(world: *const World, entity: Entity, out: []math.Vec) usize {
    const pool = world.getComponent(entity, Pool) orelse return 0;
    var count: usize = 0;
    for (pool.slots) |particle| {
        if (!particle.isAlive()) continue;
        if (count < out.len) out[count] = particle.position;
        count += 1;
    }
    return count;
}

test "a death sub-emitter fires sub_emit_count particles where each particle died" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const target = try spawn(&world, math.vec3(0, 0, 0), armedTarget());
    var parent = stillEmitter(3, 0.5);
    parent.sub_emitter = target;
    parent.sub_emit_count = 2;
    const source = try spawn(&world, math.vec3(2, 1, 0), parent);

    system.tick(&world, 0);
    try expectEqual(@as(u32, 3), system.aliveCount(&world, source));
    try expectEqual(@as(u32, 0), system.aliveCount(&world, target));
    for (0..40) |_| system.tick(&world, 1.0 / 60.0);

    // Every parent particle died at 0.5 s; each fired two.
    try expectEqual(@as(u32, 0), system.aliveCount(&world, source));
    var positions: [16]math.Vec = undefined;
    const count = livePositions(&world, target, &positions);
    try expectEqual(@as(usize, 6), count);
    for (positions[0..count]) |position| {
        try expectApproxEqAbs(@as(f32, 2), position[0], 1e-5);
        try expectApproxEqAbs(@as(f32, 1), position[1], 1e-5);
    }
}

test "a collision sub-emitter fires at the hit point, not where the particle ends the tick" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const target = try spawn(&world, math.vec3(0, 0, 0), armedTarget());
    var parent = stillEmitter(1, 10);
    parent.gravity = math.vec3(0, -10, 0);
    parent.collision = .ground;
    parent.ground_height = 0;
    parent.bounce = 0.5;
    parent.sub_emitter = target;
    parent.sub_emit_on = .collision;
    parent.sub_emit_count = 1;
    _ = try spawn(&world, math.vec3(3, 1, 0), parent);

    system.tick(&world, 0);
    // A drop from 1 m under 10 m/s² lands at ~0.45 s.
    for (0..30) |_| system.tick(&world, 1.0 / 60.0);
    var positions: [4]math.Vec = undefined;
    const count = livePositions(&world, target, &positions);
    try expectEqual(@as(usize, 1), count);
    try expectApproxEqAbs(@as(f32, 3), positions[0][0], 1e-5);
    try expectApproxEqAbs(@as(f32, 0), positions[0][1], 1e-4);
}

test "sub-emitted particles take the target's own lifetime and speed" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var target_settings = armedTarget();
    target_settings.lifetime = 0.25;
    target_settings.speed = 4;
    target_settings.direction = math.vec3(1, 0, 0);
    target_settings.spread_deg = 0;
    const target = try spawn(&world, math.vec3(0, 0, 0), target_settings);
    var parent = stillEmitter(1, 0.1);
    parent.sub_emitter = target;
    parent.sub_emit_count = 1;
    _ = try spawn(&world, math.vec3(0, 5, 0), parent);

    system.tick(&world, 0);
    for (0..7) |_| system.tick(&world, 1.0 / 60.0); // the parent dies at 0.1 s
    const pool = world.getComponent(target, Pool).?;
    var found = false;
    for (pool.slots) |particle| {
        if (!particle.isAlive()) continue;
        found = true;
        try expectApproxEqAbs(@as(f32, 0.25), particle.lifetime, 1e-6);
        try expectApproxEqAbs(@as(f32, 4), particle.velocity[0], 1e-5);
    }
    try expect(found);
    // …and they die on the target's schedule.
    for (0..20) |_| system.tick(&world, 1.0 / 60.0);
    try expectEqual(@as(u32, 0), system.aliveCount(&world, target));
}

test "a sub-emitter naming no entity, or one with no ParticleEmitter, fires nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const plain = try world.createEntity();
    var parent = stillEmitter(2, 0.1);
    parent.sub_emitter = plain;
    const source = try spawn(&world, math.vec3(0, 0, 0), parent);
    var orphan = stillEmitter(2, 0.1);
    orphan.sub_emitter = 9999;
    _ = try spawn(&world, math.vec3(0, 0, 0), orphan);

    system.tick(&world, 0);
    for (0..20) |_| system.tick(&world, 1.0 / 60.0);
    try expectEqual(@as(u32, 0), system.aliveCount(&world, source));
    try expect(world.getComponent(plain, Pool) == null);
}

test "sub-emission into a local-space target is stored in the target's frame" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var target_settings = armedTarget();
    target_settings.local_space = true;
    const target = try spawn(&world, math.vec3(10, 0, 0), target_settings);
    var parent = stillEmitter(1, 0.1);
    parent.sub_emitter = target;
    parent.sub_emit_count = 1;
    _ = try spawn(&world, math.vec3(12, 3, 0), parent);

    system.tick(&world, 0);
    for (0..10) |_| system.tick(&world, 1.0 / 60.0);
    const pool = world.getComponent(target, Pool).?;
    for (pool.slots) |particle| {
        if (!particle.isAlive()) continue;
        // Local (2, 3, 0) under a target at (10, 0, 0) draws at (12, 3, 0).
        try expectApproxEqAbs(@as(f32, 2), particle.position[0], 1e-5);
        const drawn = system.worldPosition(particle, world.getComponent(target, components.Transform).?.*, true);
        try expectApproxEqAbs(@as(f32, 12), drawn[0], 1e-5);
        try expectApproxEqAbs(@as(f32, 3), drawn[1], 1e-5);
        return;
    }
    return error.NoSubParticle;
}

test "sub-emission is deterministic: two worlds ticked alike agree particle for particle" {
    var worlds: [2]World = .{ World.init(std.testing.allocator), World.init(std.testing.allocator) };
    defer for (&worlds) |*world| world.deinit();
    var targets: [2]Entity = undefined;
    for (&worlds, &targets) |*world, *target| {
        var target_settings = armedTarget();
        target_settings.speed = 2;
        target_settings.speed_jitter = 1;
        target_settings.spread_deg = 180;
        target_settings.seed = 11;
        target.* = try spawn(world, math.vec3(0, 0, 0), target_settings);
        var parent = stillEmitter(0, 0.3);
        parent.rate = 30;
        parent.lifetime_jitter = 0.1;
        parent.speed = 1;
        parent.spread_deg = 90;
        parent.seed = 3;
        parent.sub_emitter = target.*;
        parent.sub_emit_count = 3;
        _ = try spawn(world, math.vec3(0, 0, 0), parent);
        for (0..90) |_| system.tick(world, 1.0 / 60.0);
    }
    const left = worlds[0].getComponent(targets[0], Pool).?;
    const right = worlds[1].getComponent(targets[1], Pool).?;
    try expect(system.aliveCount(&worlds[0], targets[0]) > 0);
    try expectEqual(left.next_slot, right.next_slot);
    for (left.slots[0..256], right.slots[0..256]) |one, two| {
        const one_position: [4]f32 = one.position;
        const two_position: [4]f32 = two.position;
        try expectEqual(one_position, two_position);
        try expectEqual(one.lifetime, two.lifetime);
    }
}

test "a particle come to rest on the ground stops firing its collision sub-emitter" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var target_settings = armedTarget();
    target_settings.lifetime = 100;
    const target = try spawn(&world, math.vec3(0, 0, 0), target_settings);
    var parent = stillEmitter(1, 100);
    parent.gravity = math.vec3(0, -10, 0);
    parent.collision = .ground;
    parent.bounce = 0.5;
    parent.sub_emitter = target;
    parent.sub_emit_on = .collision;
    parent.sub_emit_count = 1;
    _ = try spawn(&world, math.vec3(0, 1, 0), parent);

    system.tick(&world, 0);
    // Three seconds: a few real bounces, then two and a half seconds of
    // lying on the ground, pushed into it by gravity every tick.
    for (0..180) |_| system.tick(&world, 1.0 / 60.0);
    const fired = system.aliveCount(&world, target);
    try expect(fired >= 2);
    try expect(fired <= 6);
}
