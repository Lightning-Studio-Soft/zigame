//! The runtime state one `ParticleEmitter` needs between ticks: the live
//! particles and the emitter's own deterministic random stream.
//!
//! `Pool` is a **hidden ECS component**: `system.zig` rides it on the same
//! `World` through the comptime `setComponent`/`getComponentMut` API every
//! other unregistered ECS type uses (`World.Name`, `Parent`, `Children`) —
//! never through the `ComponentRegistry`, so the schema, the inspector, the
//! JSON serializer and Lua never see it (docs/RENDERING.md → "Particles").
//! That side-table placement is also how "reset on Stop and on scene load"
//! comes for free: `Session.adoptWorld`/the Stop snapshot restore replace
//! `World` wholesale, and `World.deinit()` tears down every store it holds —
//! this one included — with no extra code in `ops.zig`.
//!
//! Every field here is a plain, fixed-size value (`slots` is a fixed array,
//! never a heap allocation): the ECS's raw-bytes store copies and drops
//! components without calling any per-type destructor, so a type stored this
//! way must own nothing that needs freeing.
const math = @import("../math/vec.zig");

const Vec = math.Vec;

/// The most particles a single emitter can have alive at once — the physical
/// size of `Pool.slots`. `ParticleEmitter.max_particles` (validated ≤ this)
/// is how many of those slots one entity actually uses; `system.zig` only
/// ever touches the first `max_particles` of them.
pub const max_capacity: u32 = 4096;

/// One simulated particle. Size, colour and rotation are not stored here:
/// they are derived from `age / lifetime` against the *emitter's*
/// `size_start/size_end`/`color_start/color_end` wherever a particle is
/// drawn, since those curves are shared by every particle of one emitter.
pub const Particle = struct {
    /// Local space or world space, matching the emitter's `local_space`
    /// (`system.spawnFrame` picks which at spawn time).
    position: Vec = math.vec3_zero,
    velocity: Vec = math.vec3_zero,
    /// Seconds since this particle was born.
    age: f32 = 0,
    /// Total lifespan in seconds; 0 marks the slot as never emitted, or dead.
    lifetime: f32 = 0,
    /// In-plane rotation, radians (`ParticleEmitter.rotation_deg` at birth,
    /// turned by `spin` every tick). Fits in `Particle`'s existing padding:
    /// the struct is 48 bytes with or without these two fields.
    rotation: f32 = 0,
    /// Radians per second.
    spin: f32 = 0,

    pub fn isAlive(self: Particle) bool {
        return self.lifetime > 0 and self.age < self.lifetime;
    }
};

/// A small, self-contained SplitMix64-style generator (not `std.Random`, so
/// the sequence is guaranteed stable across Zig versions): deterministic
/// per `seed`, advanced once per random draw, never reseeded except when a
/// fresh `Pool` is created.
pub const Rng = struct {
    state: u64,

    pub fn init(seed: u32) Rng {
        // A zero seed must not produce a degenerate (all-zero) stream; the
        // constant is a fixed odd mixing value, not a secret.
        return .{ .state = @as(u64, seed) *% 0x9E3779B97F4A7C15 +% 1 };
    }

    /// Advance the stream; returns a value uniform in `[0, 1)`.
    pub fn next01(self: *Rng) f32 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        z = z ^ (z >> 31);
        // Top 24 bits: plenty of precision for particle jitter, keeps the
        // float conversion exact.
        const top24 = z >> 40;
        return @as(f32, @floatFromInt(top24)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
    }

    /// Uniform in `[low, high]` (returns `low` when `high <= low`).
    pub fn range(self: *Rng, low: f32, high: f32) f32 {
        if (high <= low) return low;
        return low + (high - low) * self.next01();
    }
};

/// One emitter's runtime state: a fixed ring buffer of particles plus the
/// bookkeeping `system.zig` needs to emit deterministically over time.
pub const Pool = struct {
    slots: [max_capacity]Particle = @splat(Particle{}),
    /// Ring cursor into `slots` (modulo the emitter's own `max_particles`,
    /// not `max_capacity` — see `system.emit`), monotonically increasing.
    next_slot: u32 = 0,
    /// Fractional particles owed to `rate * dt` accumulation, carried
    /// between ticks so a slow rate still emits at the right long-run pace.
    emit_accumulator: f32 = 0,
    /// Whether the one-time start burst has already fired for this pool.
    started: bool = false,
    rng: Rng = Rng.init(0),
};

test {
    _ = @import("pool_tests.zig");
}
