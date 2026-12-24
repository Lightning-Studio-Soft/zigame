//! Tests for `system.zig`'s `tick`/`burst`: the rate accumulator, lifetime
//! kill, burst count, the `max_particles` cap, and determinism per seed.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const system = @import("system.zig");
const pool_mod = @import("pool.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const ParticleEmitter = components.ParticleEmitter;
const Pool = pool_mod.Pool;

test "the start burst fires once, on the first tick, while playing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 5, .max_particles = 10, .lifetime = 100 });

    system.tick(&world, 0.0);
    try std.testing.expectEqual(@as(u32, 5), system.aliveCount(&world, entity));

    // It does not refire on later ticks.
    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 5), system.aliveCount(&world, entity));
}

test "burst() fires on demand regardless of playing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 3, .max_particles = 10, .lifetime = 100, .playing = false });

    system.burst(&world, entity);
    try std.testing.expectEqual(@as(u32, 3), system.aliveCount(&world, entity));
}

test "playing = false never emits, and the start burst survives until it is played" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 20, .burst = 5, .max_particles = 100, .lifetime = 100, .playing = false });

    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 0), system.aliveCount(&world, entity));

    // The burst is ARMED, not spent: an emitter authored `playing = false` and
    // started later by a script must still fire it. The first tick used to set
    // `started` whether or not anything was emitted, which lost it forever.
    world.getComponentMut(entity, ParticleEmitter).?.playing = true;
    system.tick(&world, 0.0);
    try std.testing.expectEqual(@as(u32, 5), system.aliveCount(&world, entity));

    // And it is still one-shot: playing on does not re-fire it.
    system.tick(&world, 0.1);
    try std.testing.expectEqual(@as(u32, 5 + 2), system.aliveCount(&world, entity)); // 20/s * 0.1s = 2
}

test "a pool is built in place, so zero bytes must be its defaults (except the rng)" {
    // `system.poolFor` lets `ErasedStore.ensure` zero-fill the new component
    // rather than building a 160 KB `Pool` on the frame's stack and copying it
    // in. That is only correct while every default in `Pool` is all-zero bits
    // — except `rng`, which `poolFor` overwrites with `Rng.init(seed)`.
    const zeroed = std.mem.zeroes(Pool);
    const fresh = Pool{};
    try std.testing.expectEqual(fresh.next_slot, zeroed.next_slot);
    try std.testing.expectEqual(fresh.emit_accumulator, zeroed.emit_accumulator);
    try std.testing.expectEqual(fresh.started, zeroed.started);
    for ([_]usize{ 0, pool_mod.max_capacity / 2, pool_mod.max_capacity - 1 }) |slot| {
        try std.testing.expect(!zeroed.slots[slot].isAlive());
        try std.testing.expectEqual(fresh.slots[slot].lifetime, zeroed.slots[slot].lifetime);
        try std.testing.expectEqual(fresh.slots[slot].age, zeroed.slots[slot].age);
    }

    // And the seeding really happens through that path: two entities with
    // different seeds draw different particles.
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const one = try world.createEntity();
    const two = try world.createEntity();
    try world.setComponent(one, ParticleEmitter, .{ .seed = 1, .rate = 0, .burst = 4, .max_particles = 10, .lifetime = 100, .spread_deg = 90 });
    try world.setComponent(two, ParticleEmitter, .{ .seed = 2, .rate = 0, .burst = 4, .max_particles = 10, .lifetime = 100, .spread_deg = 90 });
    system.tick(&world, 0.0);
    const first = world.getComponent(one, Pool).?.slots[0].velocity;
    const second = world.getComponent(two, Pool).?.slots[0].velocity;
    try std.testing.expect(first[0] != second[0] or first[2] != second[2]);
}

test "the rate accumulator carries its fractional remainder between ticks" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    // 5/s, no start burst: 0.5s ticks add 2.5 particles' worth each time.
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 5.0, .burst = 0, .max_particles = 100, .lifetime = 100 });

    system.tick(&world, 0.5);
    try std.testing.expectEqual(@as(u32, 2), system.aliveCount(&world, entity));

    system.tick(&world, 0.5);
    // 2.5 + 2.5 = 5.0 total emitted over the two ticks.
    try std.testing.expectEqual(@as(u32, 5), system.aliveCount(&world, entity));
}

test "looping = false disables the rate accumulator, keeping only bursts" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 50.0, .burst = 2, .looping = false, .max_particles = 100, .lifetime = 100 });

    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 2), system.aliveCount(&world, entity));

    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 2), system.aliveCount(&world, entity));
}

test "a particle is removed once its age reaches its lifetime" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 1, .lifetime = 1.0, .lifetime_jitter = 0 });

    system.tick(&world, 0.0); // start burst
    try std.testing.expectEqual(@as(u32, 1), system.aliveCount(&world, entity));

    system.tick(&world, 0.5);
    try std.testing.expectEqual(@as(u32, 1), system.aliveCount(&world, entity));

    system.tick(&world, 0.6); // age 1.1 >= lifetime 1.0
    try std.testing.expectEqual(@as(u32, 0), system.aliveCount(&world, entity));
}

test "max_particles caps the pool: extra emissions recycle the oldest slot" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 10, .max_particles = 3, .lifetime = 100 });

    system.tick(&world, 0.0);
    try std.testing.expectEqual(@as(u32, 3), system.aliveCount(&world, entity));
}

test "max_particles = 0 emits nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 100, .burst = 10, .max_particles = 0 });

    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 0), system.aliveCount(&world, entity));
}

fn jitteryEmitter(seed: u32) ParticleEmitter {
    return .{
        .rate = 20.0,
        .burst = 3,
        .max_particles = 64,
        .lifetime = 100,
        .lifetime_jitter = 0.4,
        .speed = 3.0,
        .speed_jitter = 2.0,
        .spread_deg = 45.0,
        .shape = .sphere,
        .shape_size = .{ 1.0, 1.0, 1.0, 0 },
        .seed = seed,
    };
}

fn runTicks(world: *World, ticks: u32, dt: f32) void {
    for (0..ticks) |_| system.tick(world, dt);
}

test "simulation is deterministic per seed" {
    var world_a = World.init(std.testing.allocator);
    defer world_a.deinit();
    var world_b = World.init(std.testing.allocator);
    defer world_b.deinit();

    const entity_a = try world_a.createEntity();
    const entity_b = try world_b.createEntity();
    try world_a.setComponent(entity_a, ParticleEmitter, jitteryEmitter(99));
    try world_b.setComponent(entity_b, ParticleEmitter, jitteryEmitter(99));

    runTicks(&world_a, 30, 1.0 / 60.0);
    runTicks(&world_b, 30, 1.0 / 60.0);

    const pool_a = world_a.getComponent(entity_a, Pool).?;
    const pool_b = world_b.getComponent(entity_b, Pool).?;
    try std.testing.expectEqual(pool_a.next_slot, pool_b.next_slot);
    for (0..64) |i| {
        const pa = pool_a.slots[i];
        const pb = pool_b.slots[i];
        try std.testing.expectEqual(pa.age, pb.age);
        try std.testing.expectEqual(pa.lifetime, pb.lifetime);
        const va: [4]f32 = pa.velocity;
        const vb: [4]f32 = pb.velocity;
        try std.testing.expectEqual(va, vb);
        const posa: [4]f32 = pa.position;
        const posb: [4]f32 = pb.position;
        try std.testing.expectEqual(posa, posb);
    }
}

test "different seeds diverge" {
    var world_a = World.init(std.testing.allocator);
    defer world_a.deinit();
    var world_b = World.init(std.testing.allocator);
    defer world_b.deinit();

    const entity_a = try world_a.createEntity();
    const entity_b = try world_b.createEntity();
    try world_a.setComponent(entity_a, ParticleEmitter, jitteryEmitter(1));
    try world_b.setComponent(entity_b, ParticleEmitter, jitteryEmitter(2));

    runTicks(&world_a, 10, 1.0 / 60.0);
    runTicks(&world_b, 10, 1.0 / 60.0);

    const pool_a = world_a.getComponent(entity_a, Pool).?;
    const pool_b = world_b.getComponent(entity_b, Pool).?;
    var identical = true;
    for (0..64) |i| {
        const posa: [4]f32 = pool_a.slots[i].position;
        const posb: [4]f32 = pool_b.slots[i].position;
        if (!std.meta.eql(posa, posb)) identical = false;
    }
    try std.testing.expect(!identical);
}

test "no ParticleEmitter: tick touches nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{});

    system.tick(&world, 1.0);
    try std.testing.expectEqual(@as(u32, 0), system.aliveCount(&world, entity));
}

test "local_space particles follow the entity's later Transform" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{ .position = .{ 5, 0, 0, 0 } });
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 1, .local_space = true, .lifetime = 100, .direction = .{ 0, 0, 0, 0 }, .spread_deg = 0 });

    system.tick(&world, 0.0);
    const pool = world.getComponent(entity, Pool).?;
    // Stored in local space: born at the shape's origin regardless of the
    // entity's world position.
    const stored: [4]f32 = pool.slots[0].position;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), stored[0], 1e-5);

    // The entity moves; the SAME particle now draws at the new world position.
    world.getComponentMut(entity, components.Transform).?.position = .{ 8, 0, 0, 0 };
    const drawn = system.worldPosition(pool.slots[0], world.getComponent(entity, components.Transform).?.*, true);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), drawn[0], 1e-5);
}

test "world_space particles keep their spawn position after the entity moves" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{ .position = .{ 5, 0, 0, 0 } });
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 1, .local_space = false, .lifetime = 100, .direction = .{ 0, 0, 0, 0 }, .spread_deg = 0 });

    system.tick(&world, 0.0);
    world.getComponentMut(entity, components.Transform).?.position = .{ 8, 0, 0, 0 };

    const pool = world.getComponent(entity, Pool).?;
    const drawn = system.worldPosition(pool.slots[0], world.getComponent(entity, components.Transform).?.*, false);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), drawn[0], 1e-5);
}

test "spin turns each particle by spin_deg per second from rotation_deg" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .rate = 0, .burst = 2, .max_particles = 4, .lifetime = 100, .rotation_deg = 30, .spin_deg = 90 });

    system.tick(&world, 0.0);
    const pool = world.getComponent(entity, Pool).?;
    try std.testing.expectApproxEqAbs(std.math.degreesToRadians(@as(f32, 30)), pool.slots[0].rotation, 1e-6);
    try std.testing.expectApproxEqAbs(std.math.degreesToRadians(@as(f32, 90)), pool.slots[0].spin, 1e-6);

    for (0..60) |_| system.tick(&world, 1.0 / 60.0);
    // 30° + 90°/s × 1 s = 120°, for both particles alike (no jitter).
    for (pool.slots[0..2]) |particle| {
        try std.testing.expectApproxEqAbs(std.math.degreesToRadians(@as(f32, 120)), particle.rotation, 1e-4);
    }
}

test "rotation and spin jitter vary per particle, deterministically per seed" {
    var world_a = World.init(std.testing.allocator);
    defer world_a.deinit();
    var world_b = World.init(std.testing.allocator);
    defer world_b.deinit();
    const emitter = ParticleEmitter{ .rate = 0, .burst = 8, .max_particles = 8, .lifetime = 100, .rotation_jitter_deg = 180, .spin_jitter_deg = 45, .seed = 7 };
    const entity_a = try world_a.createEntity();
    const entity_b = try world_b.createEntity();
    try world_a.setComponent(entity_a, ParticleEmitter, emitter);
    try world_b.setComponent(entity_b, ParticleEmitter, emitter);
    system.tick(&world_a, 0.0);
    system.tick(&world_b, 0.0);

    const pool_a = world_a.getComponent(entity_a, Pool).?;
    const pool_b = world_b.getComponent(entity_b, Pool).?;
    var distinct = false;
    for (pool_a.slots[0..8], pool_b.slots[0..8]) |left, right| {
        try std.testing.expectEqual(left.rotation, right.rotation);
        try std.testing.expectEqual(left.spin, right.spin);
        try std.testing.expect(@abs(left.rotation) <= std.math.pi + 1e-5);
        try std.testing.expect(@abs(left.spin) <= std.math.degreesToRadians(@as(f32, 45)) + 1e-5);
        if (left.rotation != pool_a.slots[0].rotation) distinct = true;
    }
    try std.testing.expect(distinct);
}

test "spin without jitter draws no random number: positions match an emitter without spin" {
    var plain = World.init(std.testing.allocator);
    defer plain.deinit();
    var spinning = World.init(std.testing.allocator);
    defer spinning.deinit();
    const plain_entity = try plain.createEntity();
    const spinning_entity = try spinning.createEntity();
    var with_spin = jitteryEmitter(5);
    with_spin.rotation_deg = 45;
    with_spin.spin_deg = 200;
    try plain.setComponent(plain_entity, ParticleEmitter, jitteryEmitter(5));
    try spinning.setComponent(spinning_entity, ParticleEmitter, with_spin);
    runTicks(&plain, 20, 1.0 / 60.0);
    runTicks(&spinning, 20, 1.0 / 60.0);

    const pool_plain = plain.getComponent(plain_entity, Pool).?;
    const pool_spinning = spinning.getComponent(spinning_entity, Pool).?;
    for (pool_plain.slots[0..64], pool_spinning.slots[0..64]) |left, right| {
        const left_position: [4]f32 = left.position;
        const right_position: [4]f32 = right.position;
        try std.testing.expectEqual(left_position, right_position);
        try std.testing.expectEqual(left.lifetime, right.lifetime);
    }
}

test "a GPU emitter is never simulated in the world: no pool, no burst" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, ParticleEmitter, .{ .simulation = .gpu, .rate = 50, .burst = 5, .max_particles = 64 });
    for (0..30) |_| system.tick(&world, 1.0 / 60.0);
    system.burst(&world, entity);
    try std.testing.expect(world.getComponent(entity, Pool) == null);
    try std.testing.expectEqual(@as(u32, 0), system.aliveCount(&world, entity));
}

/// How far one particle with `drag` is carried in a second of a hard wind
/// along X, by an emitter turned a quarter about Y.
fn blown(described: ParticleEmitter, weather: ?components.Weather) ![4]f32 {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    var emitter = described;
    emitter.rate = 0;
    emitter.burst = 1;
    emitter.speed = 0;
    emitter.speed_jitter = 0;
    emitter.lifetime = 100;
    emitter.gravity = .{ 0, 0, 0, 0 };
    try world.setComponent(entity, ParticleEmitter, emitter);
    try world.setComponent(entity, components.Transform, .{ .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0) });
    if (weather) |one| try world.setComponent(try world.createEntity(), components.Weather, one);
    runTicks(&world, 60, 1.0 / 60.0);
    return world.getComponent(entity, Pool).?.slots[0].position;
}

test "the weather's wind carries what has drag, along the world's axes, and nothing else" {
    const windy = components.Weather{ .kind = .overcast, .wind = 12 };
    const smoke = try blown(.{ .drag = 2 }, windy);
    try std.testing.expect(smoke[0] > 1 and smoke[0] < 12);
    // Its numbers are along its own axes: the world's X is its Z.
    const kept = try blown(.{ .drag = 2, .local_space = true }, windy);
    try std.testing.expectApproxEqAbs(smoke[0], @abs(kept[2]), 1e-3);
    try std.testing.expectApproxEqAbs(@abs(smoke[2]), @abs(kept[0]), 1e-3);
    for ([_][4]f32{
        try blown(.{ .drag = 0 }, windy),
        try blown(.{ .drag = 2, .weather_wind = 0 }, windy),
        try blown(.{ .drag = 2 }, null),
    }) |still| for (still[0..3]) |lane| try std.testing.expectEqual(@as(f32, 0), lane);
}
