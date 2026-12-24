//! ParticleEmitter — a CPU particle fountain/burst sitting on any entity.
//!
//! The component is only the authored settings (rate, lifetime, shape, ...):
//! **the live particles themselves are never stored here.** Each entity's
//! runtime pool (position/velocity/age per particle) lives in a hidden,
//! unregistered side-table type (`particles.Pool`, `src/particles/pool.zig`)
//! that rides the same `World` through its comptime `setComponent`/
//! `getComponentMut` API every other "invisible" ECS type uses (`World.Name`,
//! `Parent`, `Children`) — it is a real component-shaped store, just never
//! registered with the `ComponentRegistry`, so the schema, the inspector's
//! generic panel, serialization and Lua never see it and it costs nothing to
//! add here. `src/particles/system.zig`'s `tick`/`burst` own it; see
//! `docs/RENDERING.md` → "Particles" for the simulation model and the GPU path.
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const math = @import("../math/vec.zig");

pub const Entity = sparse_set.Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Where new particles are placed relative to the entity, before `direction`/
/// `spread_deg` picks their velocity.
pub const ParticleShape = enum(u8) {
    /// Every particle starts exactly at the entity (or its local origin).
    point = 0,
    /// Uniformly inside a ball of radius `shape_size.x`.
    sphere = 1,
    /// Uniformly inside a box of full extents `shape_size`.
    box = 2,
};

/// How a particle's colour combines with what is already on screen.
pub const ParticleBlend = enum(u8) {
    /// Standard translucency (`src.a * src + (1 - src.a) * dst`); the emitter's
    /// own particles are sorted back-to-front so overlapping ones read correctly.
    alpha = 0,
    /// `src.a * src + dst` — light adds instead of occluding (embers, magic);
    /// order does not matter, so these are never sorted.
    additive = 1,
};

/// When an emitter's `sub_emitter` fires.
pub const SubEmitTrigger = enum(u8) {
    /// Where a particle stops being alive: its lifetime ran out, or a
    /// collision killed it (`die_on_collision`).
    death = 0,
    /// Where a particle hits something (`collision` is not `none`).
    collision = 1,
};

/// What an emitter's particles bounce off.
pub const ParticleCollision = enum(u8) {
    /// Nothing: particles pass through everything.
    none = 0,
    /// A flat, endless ground at world height `ground_height` — no physics
    /// needed, the cheap one.
    ground = 1,
    /// The physics world's colliders, one ray per moving particle per tick
    /// (inert in a session with no physics).
    physics = 2,
};

/// What each particle is drawn as.
pub const ParticleRender = enum(u8) {
    /// A camera-facing textured quad (the soft dot, or `texture`).
    billboard = 0,
    /// A copy of `mesh` — a primitive or a glTF file — lit and shadowed like
    /// any `MeshRenderer`, `size` metres across, turned by the spin fields.
    mesh = 1,
    /// One camera-facing strip through every live particle, youngest first:
    /// a moving emitter leaves a continuous ribbon behind it.
    ribbon = 2,
    /// Every particle drags a streak `trail_seconds` long along its path,
    /// tapering to nothing at the tail.
    trail = 3,
};

/// Where an emitter's particles are simulated.
pub const ParticleSimulation = enum(u8) {
    /// On the CPU, in the world: deterministic, replayable, the default —
    /// and the only one collision, sub-emitters, mesh particles, ribbons and
    /// trails work with.
    cpu = 0,
    /// On the GPU, outside the world: a compute pass steps the particles in
    /// a buffer the renderer keeps, on the clock the host renders with.
    /// Billboards only; never part of a replay or a state digest.
    gpu = 1,
};

pub const ParticleEmitter = struct {
    /// Particles emitted per second while `playing`, `looping` and this is
    /// above 0. 0 means "burst only" — no continuous emission at all.
    rate: f32 = 8.0,
    /// Particles emitted once, the first tick this emitter is `playing`, and
    /// again on demand from a script (`zigame.particles.burst(id)`).
    burst: u32 = 0,
    /// Seconds a particle lives before it is removed.
    lifetime: f32 = 1.5,
    /// ± seconds randomised per particle around `lifetime`.
    lifetime_jitter: f32 = 0.0,
    /// Initial speed in metres per second.
    speed: f32 = 2.0,
    /// ± metres per second randomised per particle around `speed`.
    speed_jitter: f32 = 0.5,
    /// Emission axis. Rotated by the entity's orientation the same way in
    /// either space: local-space particles are simulated in that rotated
    /// frame, world-space particles have it baked in once at spawn.
    direction: math.Vec = .{ 0, 1, 0, 0 },
    /// Half-angle in degrees of the cone particles spawn into around
    /// `direction`. 0 is a perfectly straight jet, 180 is every direction.
    spread_deg: f32 = 15.0,
    /// Acceleration applied to every live particle every second, in the same
    /// space as `local_space` (world metres per second² by default).
    gravity: math.Vec = .{ 0, -9.81, 0, 0 },
    /// Velocity damping per second: 0 is none, higher slows particles faster
    /// (`velocity *= max(0, 1 - drag * dt)` each tick).
    drag: f32 = 0.0,
    /// Size in metres at birth.
    size_start: f32 = 0.15,
    /// Size in metres at death (particles lerp `size_start` → `size_end` over
    /// their life; 0 shrinks to nothing).
    size_end: f32 = 0.0,
    /// Colour at birth, RGBA 0..1.
    color_start: math.Vec = .{ 1, 1, 1, 1 },
    /// Colour at death (particles lerp `color_start` → `color_end`; alpha 0
    /// is the usual "fade out").
    color_end: math.Vec = .{ 1, 1, 1, 0 },
    /// Where new particles start: a point, inside a sphere or inside a box.
    shape: ParticleShape = .point,
    /// Sphere: radius is `shape_size.x`. Box: full extents. Point: ignored.
    shape_size: math.Vec = .{ 0.3, 0.3, 0.3, 0 },
    /// Off (default): particles are born in world space and stay where they
    /// were spawned, unaffected by the entity moving afterwards (footstep
    /// dust). On: particles are simulated in the entity's local frame and
    /// are redrawn there every frame, so they follow the entity (sparks
    /// stuck to a moving torch).
    local_space: bool = false,
    /// Whether `rate`-based continuous emission ever runs. Off restricts the
    /// emitter to its one-time `burst` (and manual `zigame.particles.burst`
    /// calls) — already-live particles still age out normally either way.
    looping: bool = true,
    /// Whether the emitter is active: gates both the start burst and
    /// continuous emission (existing particles keep aging out while off).
    playing: bool = true,
    /// Most particles this emitter can have alive at once (0..4096); beyond
    /// it the oldest particle is overwritten to make room for a new one.
    max_particles: u32 = 256,
    /// How a particle's colour combines with the pixels behind it.
    blend: ParticleBlend = .alpha,
    /// A PNG under `assets/` sampled per particle (multiplied by its current
    /// colour); empty draws a procedurally generated soft round dot instead
    /// of any file.
    texture: [128]u8 = @splat(0),
    texture_len: u8 = 0,
    /// Seeds the emitter's own deterministic random stream (direction/speed/
    /// lifetime jitter, spawn position within the shape): the same seed and
    /// the same sequence of ticks always produce the same particles.
    seed: u32 = 0,
    /// In-plane rotation of each particle at birth, in degrees (a billboard
    /// turns about the view axis).
    rotation_deg: f32 = 0,
    /// ± degrees randomised per particle around `rotation_deg`. 0 draws no
    /// random number, so an emitter that leaves it at 0 spawns exactly the
    /// particles it spawned before the field existed.
    rotation_jitter_deg: f32 = 0,
    /// How fast each particle turns, in degrees per second (negative turns
    /// the other way).
    spin_deg: f32 = 0,
    /// ± degrees per second randomised per particle around `spin_deg`; 0
    /// draws no random number (see `rotation_jitter_deg`).
    spin_jitter_deg: f32 = 0,
    /// Another entity whose `ParticleEmitter` fires where a particle of this
    /// one dies or hits something (`sub_emit_on`) — an impact's sparks, a
    /// firework's second burst. It fires with ITS settings (lifetime, speed,
    /// colour, shape) whatever its own `playing` says. No entity: nothing.
    sub_emitter: Entity = sparse_set.null_entity,
    /// When `sub_emitter` fires: at a particle's `death` or at each `collision`.
    sub_emit_on: SubEmitTrigger = .death,
    /// Particles `sub_emitter` fires each time.
    sub_emit_count: u32 = 4,
    /// What the particles bounce off: nothing, a flat ground at
    /// `ground_height`, or the physics world's colliders.
    collision: ParticleCollision = .none,
    /// World height of the ground `collision: ground` bounces particles off.
    ground_height: f32 = 0,
    /// Fraction of its speed INTO the surface a particle keeps, reflected, at
    /// a hit: 0 stops it on the surface, 1 bounces it back as fast.
    bounce: f32 = 0.4,
    /// Fraction of its speed ALONG the surface a particle loses at a hit.
    friction: f32 = 0.1,
    /// A particle that hits something dies there (and fires a `death`
    /// sub-emitter at the hit).
    die_on_collision: bool = false,
    /// What each particle is drawn as: a billboard, or a copy of `mesh`.
    render: ParticleRender = .billboard,
    /// The mesh `render: mesh` draws per particle: a primitive (`cube`,
    /// `sphere`, …) or a glTF file (`assets/rock.glb`). Empty is a cube.
    mesh: [64]u8 = @splat(0),
    mesh_len: u8 = 0,
    /// The axis a mesh particle spins about (`spin_deg`), in world space.
    /// Zero: every particle tumbles about an axis of its own.
    spin_axis: math.Vec = .{ 0, 0, 0, 0 },
    /// How far back along its path each particle's streak reaches, in
    /// seconds (`render: trail`).
    trail_seconds: f32 = 0.25,
    /// Where the particles are simulated: `cpu` (in the world, the default)
    /// or `gpu` (a compute pass, outside the world — billboards only).
    simulation: ParticleSimulation = .cpu,
    /// The share of the scene's `Weather` wind that carries particles with
    /// `drag`; 0 where a roof is.
    weather_wind: f32 = 1,
    /// Runtime-only: monotonic sequences consumed by `GpuParticles.update` so
    /// `zigame.particles.burst` / `burst_at` / `clear` work on GPU emitters too.
    gpu_burst_seq: u32 = 0,
    gpu_burst_count: u32 = 0,
    gpu_clear_seq: u32 = 0,

    /// Set the texture path (truncated at 127 bytes, NUL-terminated).
    pub fn setTexture(self: *ParticleEmitter, path: []const u8) void {
        const copy_len = @min(path.len, self.texture.len - 1);
        @memcpy(self.texture[0..copy_len], path[0..copy_len]);
        self.texture[copy_len] = 0;
        self.texture_len = @intCast(copy_len);
    }

    /// The texture path, without the NUL.
    pub fn getTexture(self: *const ParticleEmitter) []const u8 {
        return self.texture[0..self.texture_len];
    }

    /// Set the mesh name (truncated at 63 bytes, NUL-terminated).
    pub fn setMesh(self: *ParticleEmitter, name: []const u8) void {
        const copy_len = @min(name.len, self.mesh.len - 1);
        @memcpy(self.mesh[0..copy_len], name[0..copy_len]);
        self.mesh[copy_len] = 0;
        self.mesh_len = @intCast(copy_len);
    }

    /// The mesh name, without the NUL ("" draws a cube).
    pub fn getMesh(self: *const ParticleEmitter) []const u8 {
        return self.mesh[0..self.mesh_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "rate", .display_name = "Rate", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 1.0, .tooltip = "Particles emitted per second while Playing and Looping. 0 = burst only." },
    .{ .name = "burst", .display_name = "Burst", .field_type = .int, .min = 0.0, .max = 4096.0, .tooltip = "Particles emitted once on start (or manually via zigame.particles.burst)." },
    .{ .name = "lifetime", .display_name = "Lifetime", .field_type = .float, .min = 0.01, .max = 3600.0, .speed = 0.1, .tooltip = "Seconds a particle lives before it is removed." },
    .{ .name = "lifetime_jitter", .display_name = "Lifetime Jitter", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.1, .tooltip = "± seconds randomised per particle around Lifetime." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "Initial speed in metres per second." },
    .{ .name = "speed_jitter", .display_name = "Speed Jitter", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "± metres per second randomised per particle around Speed." },
    .{ .name = "direction", .display_name = "Direction", .field_type = .vec3, .speed = 0.01, .tooltip = "Emission axis, rotated by the entity's orientation." },
    .{ .name = "spread_deg", .display_name = "Spread", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1.0, .tooltip = "Half-angle in degrees of the cone particles spawn into around Direction." },
    .{ .name = "gravity", .display_name = "Gravity", .field_type = .vec3, .speed = 0.1, .tooltip = "Acceleration applied to every live particle every second." },
    .{ .name = "drag", .display_name = "Drag", .field_type = .float, .min = 0.0, .max = 20.0, .speed = 0.01, .tooltip = "Velocity damping per second: 0 none, higher slows particles faster." },
    .{ .name = "size_start", .display_name = "Size Start", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "Size in metres at birth." },
    .{ .name = "size_end", .display_name = "Size End", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "Size in metres at death." },
    .{ .name = "color_start", .display_name = "Color Start", .field_type = .color, .tooltip = "Colour at birth, RGBA 0..1." },
    .{ .name = "color_end", .display_name = "Color End", .field_type = .color, .tooltip = "Colour at death, RGBA 0..1 (alpha 0 is the usual fade out)." },
    .{ .name = "shape", .display_name = "Shape", .field_type = .enum_field, .tooltip = "Where new particles start: point, sphere or box." },
    .{ .name = "shape_size", .display_name = "Shape Size", .field_type = .vec3, .speed = 0.01, .tooltip = "Sphere: radius is shape_size.x. Box: full extents. Point: ignored." },
    .{ .name = "local_space", .display_name = "Local Space", .field_type = .bool, .tooltip = "On: particles follow the entity. Off: particles stay where they spawned." },
    .{ .name = "looping", .display_name = "Looping", .field_type = .bool, .tooltip = "Off restricts emission to the one-time Burst; already-live particles still age out." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .tooltip = "Whether the emitter is active." },
    .{ .name = "max_particles", .display_name = "Max Particles", .field_type = .int, .min = 0.0, .max = 4096.0, .tooltip = "Most particles alive at once; the oldest is recycled beyond it." },
    .{ .name = "blend", .display_name = "Blend", .field_type = .enum_field, .tooltip = "alpha (sorted translucency) or additive (glow, unsorted)." },
    .{ .name = "texture", .display_name = "Texture", .field_type = .string, .len_field = "texture_len", .tooltip = "A PNG or JPEG under assets/; empty draws a procedural soft round dot." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Seeds the emitter's own deterministic random stream." },
    .{ .name = "rotation_deg", .display_name = "Rotation", .field_type = .float, .min = -360.0, .max = 360.0, .speed = 1.0, .tooltip = "Each particle's in-plane rotation at birth, in degrees." },
    .{ .name = "rotation_jitter_deg", .display_name = "Rotation Jitter", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1.0, .tooltip = "± degrees randomised per particle around Rotation." },
    .{ .name = "spin_deg", .display_name = "Spin", .field_type = .float, .min = -3600.0, .max = 3600.0, .speed = 1.0, .tooltip = "How fast each particle turns, in degrees per second." },
    .{ .name = "spin_jitter_deg", .display_name = "Spin Jitter", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 1.0, .tooltip = "± degrees per second randomised per particle around Spin." },
    .{ .name = "sub_emitter", .display_name = "Sub-emitter", .field_type = .entity, .tooltip = "Another entity's ParticleEmitter, fired where a particle of this one dies or hits something (with its own settings)." },
    .{ .name = "sub_emit_on", .display_name = "Sub-emit On", .field_type = .enum_field, .tooltip = "When the sub-emitter fires: at a particle's death, or at each collision." },
    .{ .name = "sub_emit_count", .display_name = "Sub-emit Count", .field_type = .int, .min = 0.0, .max = 256.0, .tooltip = "Particles the sub-emitter fires each time." },
    .{ .name = "collision", .display_name = "Collision", .field_type = .enum_field, .tooltip = "What particles bounce off: none, a flat ground at Ground Height, or the physics colliders." },
    .{ .name = "ground_height", .display_name = "Ground Height", .field_type = .float, .min = -100000.0, .max = 100000.0, .speed = 0.05, .tooltip = "World height of the ground a 'ground' collision bounces particles off." },
    .{ .name = "bounce", .display_name = "Bounce", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Fraction of its speed into the surface a particle keeps at a hit: 0 stops, 1 bounces back as fast." },
    .{ .name = "friction", .display_name = "Friction", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Fraction of its speed along the surface a particle loses at a hit." },
    .{ .name = "die_on_collision", .display_name = "Die On Collision", .field_type = .bool, .tooltip = "A particle that hits something dies there (and fires a death sub-emitter)." },
    .{ .name = "render", .display_name = "Render", .field_type = .enum_field, .tooltip = "What each particle is drawn as: a billboard, a copy of Mesh, one ribbon through them all, or a trail each." },
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "Render mesh: a primitive (cube, sphere, ...) or assets/<file>.glb. Empty is a cube." },
    .{ .name = "spin_axis", .display_name = "Spin Axis", .field_type = .vec3, .speed = 0.01, .tooltip = "The axis a mesh particle spins about (world space). Zero: each particle tumbles about its own." },
    .{ .name = "trail_seconds", .display_name = "Trail Seconds", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Render trail: how far back along its path each particle's streak reaches, in seconds." },
    .{ .name = "simulation", .display_name = "Simulation", .field_type = .enum_field, .tooltip = "cpu: in the world, deterministic (the default). gpu: a compute pass outside the world, billboards only, never in a replay." },
    .{ .name = "weather_wind", .display_name = "Weather Wind", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .tooltip = "How much of the scene's Weather wind carries particles that have Drag. 0 is indoors." },
};

pub const meta = component_meta.describe(ParticleEmitter, .{
    .name = "ParticleEmitter",
    .category = "Effects",
    .description = "A CPU particle fountain or burst. Runtime particles are not saved with the scene.",
    .also = "fire smoke sparks explosion rain snow dust",
}, &fields);
