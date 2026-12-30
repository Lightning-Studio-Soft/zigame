// Camera-facing particle billboards (docs/RENDERING.md → "Particles").
//
// Fully procedural quad geometry: there is no mesh vertex buffer at all, only
// the per-instance `ParticleIn` (position/size/colour/rotation, one entry per
// particle) — the four corners come from `@builtin(vertex_index)` against a
// 4-vertex triangle strip. Group 0 is the SAME `scene_uniforms.wgsl` bind
// group the forward pipeline already uploads every frame (only `view_proj`
// and `camera_pos` are read); group 1 reuses the forward pipeline's material
// layout (`gpu/forward_pipeline.zig`'s `material_bind_group_layout`) so a
// particle's texture goes through the same `AssetCache.materialGroup`
// memoization as any `MeshRenderer` — only binding 0 (the texture) and
// binding 1 (the shared sampler) are ever read here, the rest of that
// layout's slots are simply unused. The "no texture" default is not a
// missing-texture fallback: `gpu/particle_pipeline.zig` bakes a real, small
// radial-gradient texture once at init and binds THAT, so every particle
// draw samples an actual texture and the fragment shader never branches.

struct ParticleIn {
    @builtin(vertex_index) vertex_index: u32,
    @location(0) position: vec3<f32>,
    @location(1) size: f32,
    @location(2) color: vec4<f32>,
    @location(3) rotation: f32,
};

struct VertexOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
    // Where the billboard corner is, for the fog (`environment.wgsl`).
    @location(2) world_position: vec3<f32>,
};

// Quad corners in [-1, 1] local space, one per triangle-strip vertex.
const CORNERS = array<vec2<f32>, 4>(
    vec2<f32>(-1.0, -1.0),
    vec2<f32>(1.0, -1.0),
    vec2<f32>(-1.0, 1.0),
    vec2<f32>(1.0, 1.0),
);

@vertex
fn vs_main(in: ParticleIn) -> VertexOut {
    return billboard(in.vertex_index, in.position, in.size, in.color, in.rotation);
}


// One corner of a camera-facing quad — the billboard every particle vertex
// stage draws (`vs_main` for the CPU's instances, `vs_gpu` for the GPU's).
fn billboard(vertex_index: u32, position: vec3<f32>, size: f32, color: vec4<f32>, rotation: f32) -> VertexOut {
    let corner = CORNERS[vertex_index];

    // In-plane rotation around the view axis, before billboarding.
    let cos_r = cos(rotation);
    let sin_r = sin(rotation);
    let rotated = vec2<f32>(
        corner.x * cos_r - corner.y * sin_r,
        corner.x * sin_r + corner.y * cos_r,
    );

    // A camera-facing basis from the view direction and a world-up
    // reference; falls back to world-right when the view is nearly parallel
    // to up (the one pole a single reference vector cannot avoid).
    let to_camera_full = scene.camera_pos - position;
    let dist = max(length(to_camera_full), 0.0001);
    let to_camera = select(to_camera_full / dist, scene_to_eye(position), scene.orthographic == 1u);
    var reference = vec3<f32>(0.0, 1.0, 0.0);
    if (abs(dot(to_camera, reference)) > 0.999) {
        reference = vec3<f32>(1.0, 0.0, 0.0);
    }
    let right = normalize(cross(reference, to_camera));
    let up = cross(to_camera, right);

    let half_size = size * 0.5;
    let world_position = position + (rotated.x * half_size) * right + (rotated.y * half_size) * up;

    var out: VertexOut;
    out.clip_position = scene.view_proj * vec4<f32>(world_position, 1.0);
    out.uv = corner * 0.5 + vec2<f32>(0.5, 0.5);
    out.color = color;
    out.world_position = world_position;
    return out;
}

// Ribbons and trails (docs/RENDERING.md → "Particles" → "Ribbons and
// trails"): the strip is built on the CPU already facing the camera
// (`particles/ribbon.zig`), so the vertex stage only projects it. The
// fragment stages are the billboards' own — `VertexOut` is the same.
struct RibbonIn {
    @location(0) position: vec3<f32>,
    @location(1) u: f32,
    @location(2) color: vec4<f32>,
    @location(3) v: f32,
};

@vertex
fn vs_ribbon(in: RibbonIn) -> VertexOut {
    var out: VertexOut;
    out.clip_position = scene.view_proj * vec4<f32>(in.position, 1.0);
    out.uv = vec2<f32>(in.u, in.v);
    out.color = in.color;
    out.world_position = in.position;
    return out;
}

// GPU-simulated particles (docs/RENDERING.md → "Particles" → "GPU
// simulation"): one instance per SLOT of the emitter's storage buffer, read
// here by instance index; an empty slot collapses to a point no triangle
// covers. Size and colour follow the same curves the CPU collector applies.
// The structs are `particles_gpu_common.wgsl`, prepended.
@group(2) @binding(0) var<storage, read> gpu_particles: array<GpuParticle>;
@group(2) @binding(1) var<uniform> gpu_params: GpuParams;

@vertex
fn vs_gpu(@builtin(vertex_index) vertex_index: u32, @builtin(instance_index) instance_index: u32) -> VertexOut {
    let p = gpu_particles[instance_index];
    var out: VertexOut;
    if (!gpu_particle_alive(p)) {
        out.clip_position = vec4<f32>(0.0, 0.0, -2.0, 1.0);
        out.uv = vec2<f32>(0.0, 0.0);
        out.color = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        out.world_position = vec3<f32>(0.0, 0.0, 0.0);
        return out;
    }
    let now = gpu_particle_now(p);
    return billboard(vertex_index, now.position, now.size, now.color, p.rotation);
}

// Where a living particle is, how large, and what colour.
struct GpuParticleNow {
    position: vec3<f32>,
    size: f32,
    color: vec4<f32>,
};

fn gpu_particle_now(p: GpuParticle) -> GpuParticleNow {
    let life = clamp(p.age / p.lifetime, 0.0, 1.0);
    var now: GpuParticleNow;
    now.size = mix(gpu_params.sizes.x, gpu_params.sizes.y, life);
    now.color = mix(gpu_params.color_start, gpu_params.color_end, life);
    now.position = p.position;
    if (gpu_params.more.z != 0u) {
        let t = 2.0 * cross(gpu_params.orientation.xyz, p.position);
        now.position = gpu_params.origin.xyz + p.position + gpu_params.orientation.w * t + cross(gpu_params.orientation.xyz, t);
    }
    return now;
}

@group(1) @binding(0) var particle_texture: texture_2d<f32>;
@group(1) @binding(1) var particle_sampler: sampler;

@fragment
fn fs_main(in: VertexOut) -> @location(0) vec4<f32> {
    // Both the procedural dot and a custom PNG are uploaded sRGB (same
    // colour-space convention as every other base-colour texture in this
    // renderer), so the sample is already linear here; `in.color` is the
    // component's own 0..1 factor, multiplied in the same way `pbr.wgsl`
    // multiplies a material's factor into its sampled texture. There is no
    // lighting or tone mapping to run (particles are unlit by construction),
    // only the same final gamma encode `pbr.wgsl`'s `unlit` path applies, so
    // a particle pass composites correctly against the already gamma-encoded
    // pixels the main pass left behind.
    let sampled = textureSampleBias(particle_texture, particle_sampler, in.uv, scene.mip_bias);
    let rgba = in.color * sampled;
    // Fog (docs/RENDERING.md → "Environment"): 0 without an Environment, so
    // this is the picture as it always was. A particle is not tone-mapped, so
    // it fades toward the fog colour AS a lit surface in full fog shows it.
    var rgb = rgba.rgb;
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        rgb = mix(rgb, aces_filmic(env.fog_color.rgb), fog);
    }
    rgb = air_over_shown(rgb, in.world_position);
    return vec4<f32>(pow(saturate(rgb), vec3<f32>(1.0 / 2.2)), rgba.a);
}

/// The additive pair: light ADDED over the scene fades out in fog instead of
/// turning into it (adding the fog colour would brighten a foggy frame).
@fragment
fn fs_additive(in: VertexOut) -> @location(0) vec4<f32> {
    let sampled = textureSampleBias(particle_texture, particle_sampler, in.uv, scene.mip_bias);
    let rgba = in.color * sampled;
    let fade = (1.0 - fog_factor(in.world_position)) * air_through(in.world_position);
    return vec4<f32>(pow(saturate(rgba.rgb), vec3<f32>(1.0 / 2.2)), rgba.a * fade);
}

@fragment
fn fs_additive_hdr(in: VertexOut) -> @location(0) vec4<f32> {
    let sampled = textureSampleBias(particle_texture, particle_sampler, in.uv, scene.mip_bias);
    let rgba = in.color * sampled;
    let fade = (1.0 - fog_factor(in.world_position)) * air_through(in.world_position);
    return vec4<f32>(rgba.rgb, rgba.a * fade);
}

/// HDR variant: identical sampling, but skips the gamma encode. Selected by
/// `ParticlePipeline`'s HDR pipeline variants when a camera's `PostProcess`
/// is active (docs/RENDERING.md → "Post-processing") — the world's main pass
/// then also writes linear HDR, and the post-processing composite pass gamma
/// encodes the whole graded image once, not once per pass.
@fragment
fn fs_main_hdr(in: VertexOut) -> @location(0) vec4<f32> {
    let sampled = textureSampleBias(particle_texture, particle_sampler, in.uv, scene.mip_bias);
    let rgba = in.color * sampled;
    let fog = fog_factor(in.world_position);
    var rgb = rgba.rgb;
    if (fog > 0.0) {
        rgb = mix(rgb, env.fog_color.rgb, fog);
    }
    return vec4<f32>(air_over(rgb, in.world_position), rgba.a);
}
