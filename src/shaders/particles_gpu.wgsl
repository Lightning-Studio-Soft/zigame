// The GPU particle simulation (docs/RENDERING.md → "Particles" → "GPU
// simulation"): one invocation per slot of one emitter. A live particle ages,
// falls and drags exactly as `particles/system.zig` integrates a CPU one;
// the slots the CPU side picked for this frame's emission are (re)spawned
// from a hash of the emitter's seed and the particle's spawn number, so the
// same emitter replays the same way — but not the CPU's random stream: GPU
// particles live outside the world and never reach a state digest.
// `particles_gpu_common.wgsl` is prepended.

@group(0) @binding(0) var<storage, read_write> particles: array<GpuParticle>;
@group(0) @binding(1) var<uniform> params: GpuParams;

// PCG hash: one well-mixed u32 from another.
fn pcg(value: u32) -> u32 {
    let state = value * 747796405u + 2891336453u;
    let word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

// A random stream for one spawn: `next01` advances it.
struct Stream {
    state: u32,
};

fn next01(stream: ptr<function, Stream>) -> f32 {
    (*stream).state = pcg((*stream).state);
    // Top 24 bits, exactly representable.
    return f32((*stream).state >> 8u) / 16777216.0;
}

fn rotate_by(q: vec4<f32>, v: vec3<f32>) -> vec3<f32> {
    let t = 2.0 * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

fn spawn(number: u32) -> GpuParticle {
    var stream = Stream(pcg(params.counts.w ^ pcg(number + 0x9E3779B9u)));
    var offset = vec3<f32>(0.0);
    let shape = u32(params.shape_size.w + 0.5);
    if (shape == 1u) {
        let theta = next01(&stream) * 6.2831853;
        let cos_phi = 1.0 - 2.0 * next01(&stream);
        let sin_phi = sqrt(max(0.0, 1.0 - cos_phi * cos_phi));
        let radius = max(params.shape_size.x, 0.0) * pow(next01(&stream), 1.0 / 3.0);
        offset = radius * vec3<f32>(sin_phi * cos(theta), sin_phi * sin(theta), cos_phi);
    } else if (shape == 2u) {
        offset = (vec3<f32>(next01(&stream), next01(&stream), next01(&stream)) - 0.5) * params.shape_size.xyz;
    }

    var axis = params.direction.xyz;
    if (length(axis) < 0.0001) {
        axis = vec3<f32>(0.0, 1.0, 0.0);
    }
    axis = normalize(axis);
    var direction = axis;
    let spread = params.direction.w;
    if (spread > 0.0) {
        let cos_max = cos(min(spread, 3.14159265));
        let cos_theta = 1.0 - next01(&stream) * (1.0 - cos_max);
        let sin_theta = sqrt(max(0.0, 1.0 - cos_theta * cos_theta));
        let phi = next01(&stream) * 6.2831853;
        var helper = vec3<f32>(0.0, 1.0, 0.0);
        if (abs(axis.y) >= 0.999) {
            helper = vec3<f32>(1.0, 0.0, 0.0);
        }
        let tangent = normalize(cross(helper, axis));
        let bitangent = cross(axis, tangent);
        direction = normalize(tangent * (sin_theta * cos(phi)) + bitangent * (sin_theta * sin(phi)) + axis * cos_theta);
    }

    let speed_low = max(0.0, params.motion.x - params.motion.y);
    let speed = mix(speed_low, params.motion.x + params.motion.y, next01(&stream));
    let life_low = max(0.001, params.motion.z - params.motion.w);
    let life_high = max(life_low, params.motion.z + params.motion.w);
    let lifetime = mix(life_low, life_high, next01(&stream));

    var p: GpuParticle;
    if (params.more.z != 0u) {
        p.position = offset;
        p.velocity = direction * speed;
    } else {
        p.position = params.origin.xyz + rotate_by(params.orientation, offset);
        p.velocity = rotate_by(params.orientation, direction) * speed;
    }
    p.age = 0.0;
    p.lifetime = lifetime;
    p.rotation = params.spin.x + (next01(&stream) * 2.0 - 1.0) * params.spin.y;
    p.spin = params.spin.z + (next01(&stream) * 2.0 - 1.0) * params.spin.w;
    p.pad0 = 0.0;
    p.pad1 = 0.0;
    return p;
}

@compute @workgroup_size(64)
fn cs_main(@builtin(global_invocation_id) id: vec3<u32>) {
    let capacity = params.counts.x;
    let index = id.x;
    if (index >= capacity) {
        return;
    }
    var p = particles[index];
    if (params.more.y != 0u) {
        p.lifetime = 0.0;
        p.age = 0.0;
    }
    let dt = params.sizes.z;
    if (gpu_particle_alive(p) && dt > 0.0) {
        p.age = p.age + dt;
        if (p.age >= p.lifetime) {
            p.lifetime = 0.0;
        } else {
            let drag = max(0.0, 1.0 - params.gravity.w * dt);
            p.velocity = (p.velocity + params.gravity.xyz * dt) * drag + params.wind.xyz * (1.0 - drag);
            p.position = p.position + p.velocity * dt;
            p.rotation = p.rotation + p.spin * dt;
        }
    }
    // This frame's emission: `counts.z` slots from `counts.y`, round the ring.
    let first = params.counts.y % capacity;
    let from_first = (index + capacity - first) % capacity;
    if (from_first < params.counts.z) {
        p = spawn(params.more.x + from_first);
    }
    particles[index] = p;
}
