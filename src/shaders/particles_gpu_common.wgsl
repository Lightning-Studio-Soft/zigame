// GPU-simulated particles (docs/RENDERING.md → "Particles" → "GPU
// simulation"): the particle and the per-emitter parameters, shared by the
// compute pass that simulates them (`particles_gpu.wgsl`) and the vertex
// stage that draws them (`particles.wgsl`'s `vs_gpu`). Mirrors
// `gpu/gpu_particles.zig`'s `GpuParticle` and `Params` byte for byte.

struct GpuParticle {
    position: vec3<f32>,
    age: f32,
    velocity: vec3<f32>,
    // 0: the slot is empty (never spawned, or dead).
    lifetime: f32,
    rotation: f32,
    spin: f32,
    pad0: f32,
    pad1: f32,
};

struct GpuParams {
    // The emitter's world position (xyz).
    origin: vec4<f32>,
    // The emitter's world rotation (a quaternion).
    orientation: vec4<f32>,
    // Emission axis (xyz); w: the cone's half-angle in radians.
    direction: vec4<f32>,
    // Gravity (xyz); w: drag.
    gravity: vec4<f32>,
    // Shape extents (xyz); w: 0 point, 1 sphere, 2 box.
    shape_size: vec4<f32>,
    color_start: vec4<f32>,
    color_end: vec4<f32>,
    // speed, speed_jitter, lifetime, lifetime_jitter.
    motion: vec4<f32>,
    // size_start, size_end, dt, unused.
    sizes: vec4<f32>,
    // rotation, rotation_jitter, spin, spin_jitter (radians).
    spin: vec4<f32>,
    // capacity, first slot to spawn into, how many to spawn, seed.
    counts: vec4<u32>,
    // the spawn number of the first new particle, reset (1 empties every
    // slot first), unused, unused.
    more: vec4<u32>,
    // The weather's wind there (xyz), along the axes the particles are kept in.
    wind: vec4<f32>,
};

fn gpu_particle_alive(p: GpuParticle) -> bool {
    return p.lifetime > 0.0 && p.age < p.lifetime;
}
