//! The particle "system" — the same shape as `animation/system.zig`'s
//! `tick(world, dt)`: advances every entity's `ParticleEmitter` by `dt`,
//! reading and writing nothing but the hidden `Pool` component
//! (`pool.zig`'s file comment explains why that placement gives Stop/scene
//! -load reset for free). `burst` is the one entry point a script reaches
//! through `zigame.particles.burst(id)` (`scripting/bindings.zig`).
//!
//! Emission is deterministic per `ParticleEmitter.seed`: a fresh `Pool`
//! seeds its `Rng` once at creation and every draw after that advances the
//! same stream, so the same seed and the same sequence of `tick`/`burst`
//! calls always produce the same particles (`system_tests.zig`).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");
const weather_rules = @import("../environment/weather.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const sparse_set = @import("../ecs/sparse_set.zig");
const pool_mod = @import("pool.zig");

pub const World = world_mod.World;
pub const Entity = world_mod.Entity;
pub const ParticleEmitter = components.ParticleEmitter;
pub const Pool = pool_mod.Pool;
pub const Particle = pool_mod.Particle;
pub const Rng = pool_mod.Rng;

const Vec = math.Vec;
const log = @import("../util/log.zig").scoped(.particles);

/// The frame new particles are spawned into: local space (identity — the
/// entity's own transform is applied only at render time, so simulation
/// numbers stay in the entity's rest frame) or world space (the entity's
/// transform baked in once, at spawn).
const Frame = struct {
    origin: Vec = math.vec3_zero,
    rotation: math.Quat = math.qidentity,
};

fn spawnFrame(world: *const World, entity: Entity, local_space: bool) Frame {
    if (local_space) return .{};
    // World space, so the emitter's WORLD transform: a sparks emitter bolted
    // to a moving ship spawns where the ship is, not where its local offset
    // says (`scene/world_matrices.zig`). The stateless door, because an
    // emitter is one entity and this runs once per spawn burst.
    if (world.getComponent(entity, Transform) == null and world.getParent(entity) == null) return .{};
    const transform = world_matrices.transformOf(world, entity);
    return .{ .origin = transform.position, .rotation = transform.rotation };
}

/// The pool for `entity`, created (and seeded from `seed`) on first use.
/// Null only on allocation failure, logged once per occurrence — the caller
/// simply skips the entity for this tick.
///
/// Built **in place** in the store: a `Pool` is 160 KB of `slots`, so
/// `setComponent(entity, Pool, Pool{})` would put the whole thing on this
/// frame's stack first and memcpy it in. `ErasedStore.ensure` zero-fills the
/// new component instead, and zeros are already `Pool{}` for every field but
/// `rng` (whose default is `Rng.init(0)`) — which is overwritten here anyway.
/// `particles_pool_defaults_are_zero` in `pool_tests.zig` holds that.
fn poolFor(world: *World, entity: Entity, seed: u32) ?*Pool {
    if (world.getComponentMut(entity, Pool)) |existing| return existing;
    if (!world.isAlive(entity)) return null;
    const store = world.ensureStore(component_meta.typeId(Pool), @sizeOf(Pool), @alignOf(Pool)) catch |err| {
        log.warn("particle pool not created for entity {d} ({s})", .{ entity, @errorName(err) });
        return null;
    };
    const bytes = store.ensure(entity, null) catch |err| {
        log.warn("particle pool not created for entity {d} ({s})", .{ entity, @errorName(err) });
        return null;
    };
    const pool: *Pool = @ptrCast(@alignCast(bytes));
    pool.rng = Rng.init(seed);
    return pool;
}

/// Advance every entity's `ParticleEmitter` by `dt`: integrate live
/// particles, run the rate accumulator, and fire the one-time start burst.
/// A `dt` of 0 still lets a not-yet-started emitter fire its start burst
/// (a `step(0)`-style call should not silently skip it), but ages nothing.
///
/// The start burst fires on the first tick where the emitter is **playing**,
/// not on the first tick at all: an emitter authored with `playing = false`
/// (armed, waiting for a script to start it) used to have `started` set on the
/// very first tick with nothing emitted, so its burst was lost forever.
///
/// No hooks: `collision: physics` is inert (see `tickWith`).
pub fn tick(world: *World, dt: f32) void {
    tickWith(world, .{}, dt);
}

/// Advance every emitter like `tick`, with the engine's hooks — the session
/// passes a raycast when it has physics (`collision: physics`).
///
/// **Sub-emissions wait for the end of the tick.** A particle that dies (or
/// hits something) queues an event; every emitter integrates first, then the
/// queue is fired in order. So a sub-emitted particle is born at age 0 at the
/// end of this tick whichever emitter was walked first — the order of
/// `entitiesWith` cannot change what a frame looks like.
pub fn tickWith(world: *World, hooks: Hooks, dt: f32) void {
    var queue: SubQueue = .{};
    const windy = weather_rules.windOf(world) != null;
    for (world.entitiesWith(ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, ParticleEmitter) orelse continue;
        // A GPU emitter's particles are the renderer's, never the world's.
        if (emitter.simulation == .gpu) continue;
        const pool = poolFor(world, entity, emitter.seed) orelse continue;
        const frame = spawnFrame(world, entity, emitter.local_space);
        const context: StepContext = .{
            .hooks = hooks,
            .queue = &queue,
            .space = spaceOf(world, entity, emitter, windy),
            .wind = if (windy and emitter.drag > 0) windOn(world, entity, emitter) else math.vec3_zero,
        };
        tickOne(pool, emitter, frame, dt, context);
    }
    fireSubEmissions(world, &queue);
}

/// Where a particle's stored numbers live, for the two things that need them
/// in WORLD space: collision and sub-emission. The identity for a world-space
/// emitter; the entity's current world matrix (and its inverse) for a
/// local-space one, computed once per emitter per tick and only when needed.
const Space = struct {
    local: bool = false,
    to_world: math.Mat = math.identity(),
    to_local: math.Mat = math.identity(),

    fn pointToWorld(self: Space, point: Vec) Vec {
        if (!self.local) return point;
        return withW(math.mul(math.vec4(point[0], point[1], point[2], 1), self.to_world), 0);
    }

    fn pointToLocal(self: Space, point: Vec) Vec {
        if (!self.local) return point;
        return withW(math.mul(math.vec4(point[0], point[1], point[2], 1), self.to_local), 0);
    }

    fn directionToWorld(self: Space, direction: Vec) Vec {
        if (!self.local) return direction;
        return math.mul(withW(direction, 0), self.to_world);
    }

    fn directionToLocal(self: Space, direction: Vec) Vec {
        if (!self.local) return direction;
        return math.mul(withW(direction, 0), self.to_local);
    }
};

fn withW(value: Vec, w: f32) Vec {
    return .{ value[0], value[1], value[2], w };
}

/// The weather's wind at an emitter, in the scene's own axes: one for all of
/// its particles, which stay near it.
fn windOn(world: *const World, entity: Entity, emitter: *const ParticleEmitter) Vec {
    const place = world_matrices.worldOf(world, entity)[3];
    const wind = weather_rules.windOn(world, .{ place[0], place[1], place[2] }, emitter.weather_wind);
    return math.vec3(wind[0], wind[1], wind[2]);
}

fn spaceOf(world: *const World, entity: Entity, emitter: *const ParticleEmitter, windy: bool) Space {
    if (!emitter.local_space) return .{};
    const needs_world = emitter.collision != .none or world.isAlive(emitter.sub_emitter) or (windy and emitter.drag > 0);
    if (!needs_world) return .{};
    const to_world = world_matrices.worldOf(world, entity);
    return .{ .local = true, .to_world = to_world, .to_local = zm.inverse(to_world) };
}

/// What one emitter's step needs beyond its own pool and settings.
const StepContext = struct {
    hooks: Hooks,
    queue: *SubQueue,
    space: Space,
    /// Metres a second, in the scene's own axes.
    wind: Vec,
};

/// One sub-emission waiting for the end of the tick: fire `count` particles
/// of `target`'s emitter at `position` (world space).
const SubEvent = struct {
    target: Entity,
    position: Vec,
    count: u32,
};

/// Most sub-emissions one tick fires. A fixed buffer so a tick allocates
/// nothing; past it the rest are dropped and counted, with one warning a tick.
pub const max_sub_emissions_per_tick: usize = 1024;

const SubQueue = struct {
    events: [max_sub_emissions_per_tick]SubEvent = undefined,
    count: usize = 0,
    dropped: usize = 0,

    fn push(self: *SubQueue, event: SubEvent) void {
        if (self.count >= self.events.len) {
            self.dropped += 1;
            return;
        }
        self.events[self.count] = event;
        self.count += 1;
    }
};

fn fireSubEmissions(world: *World, queue: *const SubQueue) void {
    if (queue.dropped > 0) {
        log.warn("{d} particle sub-emissions dropped this tick (at most {d} fire per tick)", .{ queue.dropped, max_sub_emissions_per_tick });
    }
    for (queue.events[0..queue.count]) |event| {
        const target = world.getComponent(event.target, ParticleEmitter) orelse continue;
        const cap = capacityOf(target);
        if (cap == 0 or event.count == 0) continue;
        const pool = poolFor(world, event.target, target.seed) orelse continue;
        var frame = spawnFrame(world, event.target, target.local_space);
        if (target.local_space) {
            const to_local = zm.inverse(world_matrices.worldOf(world, event.target));
            frame.origin = withW(math.mul(math.vec4(event.position[0], event.position[1], event.position[2], 1), to_local), 0);
        } else {
            frame.origin = event.position;
        }
        emit(pool, target, frame, cap, event.count);
    }
}

fn tickOne(pool: *Pool, emitter: *const ParticleEmitter, frame: Frame, dt: f32, context: StepContext) void {
    const cap = capacityOf(emitter);
    if (cap == 0) return;

    if (!pool.started and emitter.playing) {
        pool.started = true;
        if (emitter.burst > 0) emit(pool, emitter, frame, cap, emitter.burst);
    }

    if (dt <= 0) return;
    integrate(pool, cap, emitter, dt, context);

    if (emitter.playing and emitter.looping and emitter.rate > 0) {
        pool.emit_accumulator += emitter.rate * dt;
        const whole = @floor(pool.emit_accumulator);
        if (whole >= 1.0) {
            pool.emit_accumulator -= whole;
            emit(pool, emitter, frame, cap, @intFromFloat(whole));
        }
    }
}

fn capacityOf(emitter: *const ParticleEmitter) u32 {
    return @min(emitter.max_particles, pool_mod.max_capacity);
}

fn integrate(pool: *Pool, cap: u32, emitter: *const ParticleEmitter, dt: f32, context: StepContext) void {
    const gravity_step = emitter.gravity * math.splat3(dt);
    const drag_factor = @max(0.0, 1.0 - emitter.drag * dt);
    const drag = math.splat3(drag_factor);
    // What slows a particle down is the air, and the air moves with the wind.
    const windy = @reduce(.Or, context.wind != math.vec3_zero);
    const push = context.space.directionToLocal(context.wind) * math.splat3(1.0 - drag_factor);
    const dt_v = math.splat3(dt);
    const sub = SubTarget.of(emitter);
    for (pool.slots[0..cap]) |*particle| {
        if (!particle.isAlive()) continue;
        particle.age += dt;
        if (particle.age >= particle.lifetime) {
            // Dead: `isAlive` skips it (and the renderer) until a future
            // emission overwrites the slot.
            particle.lifetime = 0;
            if (sub.on_death) context.queue.push(sub.event(context.space.pointToWorld(particle.position)));
            continue;
        }
        const before = particle.position;
        particle.velocity = (particle.velocity + gravity_step) * drag;
        if (windy) particle.velocity += push;
        particle.position = particle.position + particle.velocity * dt_v;
        particle.rotation += particle.spin * dt;
        if (emitter.collision == .none) continue;
        const hit = collide(particle, before, emitter, context) orelse continue;
        if (sub.on_collision and hit.impact_speed >= min_impact_speed) context.queue.push(sub.event(hit.point));
        if (emitter.die_on_collision) {
            particle.lifetime = 0;
            if (sub.on_death) context.queue.push(sub.event(hit.point));
        }
    }
}

/// An emitter's sub-emitter, resolved once per step.
const SubTarget = struct {
    target: Entity = sparse_set.null_entity,
    count: u32 = 0,
    on_death: bool = false,
    on_collision: bool = false,

    fn of(emitter: *const ParticleEmitter) SubTarget {
        if (emitter.sub_emitter == sparse_set.null_entity or emitter.sub_emit_count == 0) return .{};
        return .{
            .target = emitter.sub_emitter,
            .count = emitter.sub_emit_count,
            .on_death = emitter.sub_emit_on == .death,
            .on_collision = emitter.sub_emit_on == .collision,
        };
    }

    fn event(self: SubTarget, position: Vec) SubEvent {
        return .{ .target = self.target, .position = position, .count = self.count };
    }
};

/// Slowest hit, in metres per second into the surface, that fires a
/// `collision` sub-emitter. A particle lying on the ground is pushed into it
/// by gravity every tick (about 0.16 m/s at 60 Hz) and still bounces and
/// slides, but that is resting, not an impact — without this floor it would
/// fire its sub-emitter every tick forever.
pub const min_impact_speed: f32 = 0.5;

/// A collision: where (world space), and how fast the particle was going
/// into the surface.
const Collision = struct {
    point: Vec,
    impact_speed: f32,
};

/// Collide one particle's step (`before` → its new position), in world
/// space. On a hit the particle is put on the surface, its velocity is
/// reflected (the part into the surface scaled by `bounce`, the part along
/// it by `1 - friction`), and the hit is returned.
fn collide(particle: *Particle, before_stored: Vec, emitter: *const ParticleEmitter, context: StepContext) ?Collision {
    const before = context.space.pointToWorld(before_stored);
    const after = context.space.pointToWorld(particle.position);
    const surface: Surface = switch (emitter.collision) {
        .none => return null,
        .ground => groundHit(before, after, emitter.ground_height) orelse return null,
        .physics => physicsHit(before, after, context.hooks) orelse return null,
    };
    const velocity = context.space.directionToWorld(particle.velocity);
    const normal = surface.normal;
    const into = math.dot3(velocity, normal)[0];
    const normal_part = normal * math.splat3(into);
    const along = velocity - normal_part;
    const kept_normal = if (into < 0) normal * math.splat3(-into * std.math.clamp(emitter.bounce, 0, 1)) else normal_part;
    const reflected = kept_normal + along * math.splat3(1 - std.math.clamp(emitter.friction, 0, 1));
    particle.velocity = context.space.directionToLocal(reflected);
    particle.position = context.space.pointToLocal(surface.point + normal * math.splat3(surface.lift));
    return .{ .point = surface.point, .impact_speed = @max(0, -into) };
}

const Surface = struct {
    point: Vec,
    normal: Vec,
    /// How far off the surface the particle is put back, so the next step's
    /// ray does not start inside the collider it just hit (0 for the ground,
    /// which is a plane and needs none).
    lift: f32 = 0,
};

fn groundHit(before: Vec, after: Vec, height: f32) ?Surface {
    if (after[1] >= height) return null;
    const up = math.vec3(0, 1, 0);
    if (before[1] <= height) {
        // Already on (or under) the ground: stand it back on the plane where
        // it is now.
        return .{ .point = math.vec3(after[0], height, after[2]), .normal = up };
    }
    const fraction = (before[1] - height) / (before[1] - after[1]);
    const point = before + (after - before) * math.splat3(fraction);
    return .{ .point = math.vec3(point[0], height, point[2]), .normal = up };
}

fn physicsHit(before: Vec, after: Vec, hooks: Hooks) ?Surface {
    const raycast = hooks.raycast orelse return null;
    const step = after - before;
    const distance = math.length3(step)[0];
    if (!(distance > 1e-6)) return null;
    const direction = step * math.splat3(1.0 / distance);
    const hit = raycast.cast(raycast.ctx, withW(before, 0), withW(direction, 0), distance) orelse return null;
    return .{ .point = withW(hit.point, 0), .normal = withW(hit.normal, 0), .lift = 1e-3 };
}

/// Emit `count` particles into the ring buffer, oldest slot first: once
/// `next_slot` wraps past `cap`, a still-alive particle is silently
/// recycled — the documented behaviour of the `max_particles` cap.
fn emit(pool: *Pool, emitter: *const ParticleEmitter, frame: Frame, cap: u32, count: u32) void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        const slot = pool.next_slot % cap;
        pool.next_slot +%= 1;
        pool.slots[slot] = spawnOne(&pool.rng, emitter, frame);
    }
}

fn spawnOne(rng: *Rng, emitter: *const ParticleEmitter, frame: Frame) Particle {
    const local_offset = shapeOffset(rng, emitter.shape, emitter.shape_size);
    const local_dir = coneDirection(rng, emitter.direction, emitter.spread_deg);
    const speed = rng.range(@max(0.0, emitter.speed - emitter.speed_jitter), emitter.speed + emitter.speed_jitter);
    const min_life = @max(0.001, emitter.lifetime - emitter.lifetime_jitter);
    const max_life = @max(min_life, emitter.lifetime + emitter.lifetime_jitter);
    const lifetime = rng.range(min_life, max_life);
    // Drawn AFTER every draw above, and only when asked for: an emitter with
    // no jitter consumes exactly the random stream it did before rotation
    // existed, so its particles land where they always landed.
    const rotation = emitter.rotation_deg + jitter(rng, emitter.rotation_jitter_deg);
    const spin = emitter.spin_deg + jitter(rng, emitter.spin_jitter_deg);

    return .{
        .position = frame.origin + math.rotate(frame.rotation, local_offset),
        .velocity = math.rotate(frame.rotation, local_dir) * math.splat3(speed),
        .age = 0,
        .lifetime = lifetime,
        .rotation = math.toRadians(rotation),
        .spin = math.toRadians(spin),
    };
}

/// Uniform in `[-amount, amount]`, or exactly 0 — with no random draw — when
/// `amount` is not positive.
fn jitter(rng: *Rng, amount: f32) f32 {
    if (!(amount > 0)) return 0;
    return rng.range(-amount, amount);
}

fn shapeOffset(rng: *Rng, shape: components.ParticleShape, size: Vec) Vec {
    return switch (shape) {
        .point => math.vec3_zero,
        .sphere => randomInSphere(rng, @max(size[0], 0.0)),
        .box => math.vec3(
            (rng.next01() - 0.5) * size[0],
            (rng.next01() - 0.5) * size[1],
            (rng.next01() - 0.5) * size[2],
        ),
    };
}

fn randomInSphere(rng: *Rng, radius: f32) Vec {
    if (radius <= 0) return math.vec3_zero;
    const theta = rng.next01() * std.math.tau;
    const cos_phi = 1.0 - 2.0 * rng.next01();
    const sin_phi = @sqrt(@max(0.0, 1.0 - cos_phi * cos_phi));
    const r = radius * std.math.cbrt(rng.next01());
    return math.vec3(r * sin_phi * @cos(theta), r * sin_phi * @sin(theta), r * cos_phi);
}

/// A random direction inside the cone of half-angle `spread_deg` around
/// `direction` (falls back to +Y when `direction` is ~zero).
fn coneDirection(rng: *Rng, direction: Vec, spread_deg: f32) Vec {
    const base = normalizedOrUp(direction);
    if (spread_deg <= 0) return base;
    const max_angle = math.toRadians(std.math.clamp(spread_deg, 0.0, 180.0));
    const cos_max = @cos(max_angle);
    const cos_theta = 1.0 - rng.next01() * (1.0 - cos_max);
    const sin_theta = @sqrt(@max(0.0, 1.0 - cos_theta * cos_theta));
    const phi = rng.next01() * std.math.tau;

    const helper = if (@abs(base[1]) < 0.999) math.vec3_up else math.vec3_right;
    const tangent = math.normalize3(math.cross3(helper, base));
    const bitangent = math.cross3(base, tangent);
    const spread = tangent * math.splat3(sin_theta * @cos(phi)) +
        bitangent * math.splat3(sin_theta * @sin(phi)) +
        base * math.splat3(cos_theta);
    return math.normalize3(spread);
}

fn normalizedOrUp(direction: Vec) Vec {
    const len = math.length3(direction)[0];
    if (len < 0.0001) return math.vec3_up;
    return direction * math.splat3(1.0 / len);
}

/// Fire `emitter.burst` particles right now, regardless of `playing` or
/// whether the start burst already ran — `zigame.particles.burst(id)`.
pub fn burst(world: *World, entity: Entity) void {
    const emitter = world.getComponentMut(entity, ParticleEmitter) orelse return;
    if (emitter.burst == 0) return;
    if (emitter.simulation == .gpu) {
        emitter.gpu_burst_count +|= emitter.burst;
        emitter.gpu_burst_seq +%= 1;
        return;
    }
    const cap = capacityOf(emitter);
    if (cap == 0) return;
    const pool = poolFor(world, entity, emitter.seed) orelse return;
    const frame = spawnFrame(world, entity, emitter.local_space);
    emit(pool, emitter, frame, cap, emitter.burst);
}

/// Fire `count` particles at world-space `position` (falling back to `emitter.burst`
/// when `count == 0`).
pub fn burstAt(world: *World, entity: Entity, position: Vec, count: u32) void {
    const emitter = world.getComponentMut(entity, ParticleEmitter) orelse return;
    const n = if (count > 0) count else emitter.burst;
    if (n == 0) return;
    if (emitter.simulation == .gpu) {
        emitter.gpu_burst_count +|= n;
        emitter.gpu_burst_seq +%= 1;
        return;
    }
    const cap = capacityOf(emitter);
    if (cap == 0) return;
    const pool = poolFor(world, entity, emitter.seed) orelse return;
    var frame = spawnFrame(world, entity, emitter.local_space);
    if (emitter.local_space) {
        const to_local = zm.inverse(world_matrices.worldOf(world, entity));
        frame.origin = withW(math.mul(math.vec4(position[0], position[1], position[2], 1), to_local), 0);
    } else {
        frame.origin = position;
    }
    emit(pool, emitter, frame, cap, n);
}

/// Clear all live particles from `entity` (works on both CPU and GPU emitters).
pub fn clear(world: *World, entity: Entity) void {
    const emitter = world.getComponentMut(entity, ParticleEmitter) orelse return;
    if (emitter.simulation == .gpu) {
        emitter.gpu_burst_count = 0;
        emitter.gpu_clear_seq +%= 1;
        return;
    }
    const pool = world.getComponentMut(entity, Pool) orelse return;
    for (&pool.slots) |*slot| slot.lifetime = 0;
    pool.emit_accumulator = 0;
}

/// The particle's position for drawing: already world-space when the
/// emitter is not `local_space`, otherwise transformed by the entity's
/// *current* `Transform` (so it follows the entity every frame even though
/// the particle's own stored position never changes frame to frame).
///
/// The `Transform` this takes must be the emitter's **world** transform, not
/// the local one the component holds — an emitter parented to a moving ship
/// draws where the ship is. The renderer has the world matrix already and
/// calls `worldPositionIn`; this overload is for callers holding a transform.
pub fn worldPosition(particle: Particle, transform: Transform, local_space: bool) Vec {
    return worldPositionIn(particle, transform.toMat4(), local_space);
}

/// `worldPosition` given the emitter's local→world matrix directly — what
/// `gpu/world_renderer.zig` passes, because `scene/world_matrices.zig`'s
/// frame pass already produced it and re-deriving it from a decomposed
/// `Transform` would both cost more and lose the shear a scaled parent
/// implies.
pub fn worldPositionIn(particle: Particle, model: math.Mat, local_space: bool) Vec {
    if (!local_space) return particle.position;
    const point = math.vec4(particle.position[0], particle.position[1], particle.position[2], 1.0);
    return math.mul(point, model);
}

/// The axis a mesh particle in `slot` spins about: `spin_axis` normalised,
/// or — when it is zero — an axis of the slot's own, the same every frame
/// (a hash of the emitter's seed and the slot, never a random draw, so it
/// changes nothing about which particles are spawned).
pub fn meshSpinAxis(spin_axis: Vec, seed: u32, slot: u32) Vec {
    const length = math.length3(spin_axis)[0];
    if (length > 1e-6) return spin_axis * math.splat3(1 / length);
    var hash = Rng.init(seed ^ (slot *% 0x9E3779B9));
    const cos_theta = 1.0 - 2.0 * hash.next01();
    const sin_theta = @sqrt(@max(0.0, 1.0 - cos_theta * cos_theta));
    const phi = hash.next01() * std.math.tau;
    return math.vec3(sin_theta * @cos(phi), sin_theta * @sin(phi), cos_theta);
}

/// Live particles this entity currently has (0 with no pool at all) — a
/// debug/test accessor; the renderer walks `Pool.slots` directly instead
/// (`gpu/world_renderer.zig`).
pub fn aliveCount(world: *const World, entity: Entity) u32 {
    const pool = world.getComponent(entity, Pool) orelse return 0;
    var count: u32 = 0;
    for (pool.slots) |particle| {
        if (particle.isAlive()) count += 1;
    }
    return count;
}

/// What the particle system may ask of the rest of the engine. Hooks, not
/// imports: the physics layer is not this tier's to depend on (the same rule
/// `components/reactions.zig` keeps for behaviours). Every field is optional,
/// and a missing one makes the feature that needs it inert.
pub const Hooks = struct {
    /// Casts for `collision: physics`.
    raycast: ?Raycast = null,
};

/// "What does this ray hit first?" — `PhysicsWorld.raycast`, behind a pointer.
pub const Raycast = struct {
    ctx: *anyopaque,
    /// `direction` is unit length; null when nothing is hit within
    /// `max_distance`.
    cast: *const fn (ctx: *anyopaque, origin: Vec, direction: Vec, max_distance: f32) ?Hit,
};

/// Where a ray hit, and the surface's normal there (world space).
pub const Hit = struct {
    point: Vec,
    normal: Vec,
};

test {
    _ = @import("system_tests.zig");
    _ = @import("sub_emitter_tests.zig");
    _ = @import("collision_tests.zig");
}
