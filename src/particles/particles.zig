//! Particles (docs/RENDERING.md → "Particles"): a deterministic, fixed-step
//! CPU simulation for `components.ParticleEmitter` (`pool.zig` — the runtime
//! pool and its RNG) plus the per-tick system that advances it (`system.zig`
//! — `tick`, and the `burst` entry point `zigame.particles.burst` reaches).
//! Pure Zig, no C or GPU dependency, so it lives in the core layer and `zig
//! build test` covers it with no device; the GPU billboard path is
//! `gpu/particle_pipeline.zig` + `gpu/world_renderer.zig`.
const std = @import("std");

pub const pool = @import("pool.zig");
pub const system = @import("system.zig");
/// Ribbons and trails as camera-facing strips of triangles.
pub const ribbon = @import("ribbon.zig");

pub const Pool = pool.Pool;
pub const Particle = pool.Particle;
pub const Rng = pool.Rng;
pub const max_capacity = pool.max_capacity;

/// Advances every `components.ParticleEmitter` by `dt`.
pub const tick = system.tick;
/// `tick` with the engine's hooks (a raycast for `collision: physics`).
pub const tickWith = system.tickWith;
pub const Hooks = system.Hooks;
pub const Raycast = system.Raycast;
pub const Hit = system.Hit;
/// Fires `ParticleEmitter.burst` particles immediately — `zigame.particles.burst(id)`.
pub const burst = system.burst;
pub const burstAt = system.burstAt;
pub const clear = system.clear;
pub const worldPosition = system.worldPosition;
pub const worldPositionIn = system.worldPositionIn;
pub const aliveCount = system.aliveCount;
/// The axis a mesh particle spins about (`ParticleEmitter.spin_axis`, or one
/// of the slot's own).
pub const meshSpinAxis = system.meshSpinAxis;

test {
    std.testing.refAllDecls(@This());
}
