// Small particles, onto the whole picture (docs/RENDERING.md -> "Render scale" ->
// "Small particles", `gpu/small_particles.zig`). After `particles.wgsl`: the same quads
// in two parts. The scene draws the large particles and leaves the small ones
// (`vs_large`), and those are drawn onto the whole picture (`vs_small`): where they are
// without the frame's jitter, as large as they are on the screen.

struct SmallUniforms {
    // .xy the scene's pixels to one of the picture's, .zw how far the frame's jitter
    // moved the scene, in its pixels.
    scene: vec4<f32>,
    // .xy the same in clip space.
    jitter: vec4<f32>,
};

@group(3) @binding(0) var<uniform> small: SmallUniforms;
// The scene's own depth, at the scene's size: what hides a small particle.
@group(3) @binding(1) var small_depth: texture_depth_2d;

// Whether it adds light, or covers what is behind it.
override ADDS: bool = false;
// Whether it goes onto what the screen shows, or onto light.
override SHOWN: bool = false;

// In pixels of the scene: a particle this high or less is small, one this high or more
// is large, and between the two a part of it is drawn with each.
const SMALL_TO: f32 = 6.0;
const LARGE_FROM: f32 = 10.0;

struct PartOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
    @location(2) world_position: vec3<f32>,
    // How much of the particle is this quad's to draw.
    @location(3) @interpolate(flat) share: f32,
};

// How small a particle is: 1 for one that only the whole picture shows.
fn smallness(position: vec3<f32>, size: f32) -> f32 {
    let across = vec3<f32>(scene.view_proj[0].y, scene.view_proj[1].y, scene.view_proj[2].y);
    let away = max((scene.view_proj * vec4<f32>(position, 1.0)).w, 0.0001);
    return 1.0 - smoothstep(SMALL_TO, LARGE_FROM, size * length(across) / away * 0.5 * scene.screen_height);
}

// A quad with its share; with none, where no triangle covers a pixel.
fn part_of(whole: VertexOut, clip: vec4<f32>, share: f32) -> PartOut {
    return PartOut(select(vec4<f32>(0.0, 0.0, -2.0, 1.0), clip, share > 0.0), whole.uv, whole.color, whole.world_position, share);
}

fn without_jitter(clip: vec4<f32>) -> vec4<f32> {
    return vec4<f32>(clip.xy - small.jitter.xy * clip.w, clip.zw);
}

@vertex
fn vs_large(in: ParticleIn) -> PartOut {
    let whole = billboard(in.vertex_index, in.position, in.size, in.color, in.rotation);
    return part_of(whole, whole.clip_position, 1.0 - smallness(in.position, in.size));
}

@vertex
fn vs_small(in: ParticleIn) -> PartOut {
    let whole = billboard(in.vertex_index, in.position, in.size, in.color, in.rotation);
    return part_of(whole, without_jitter(whole.clip_position), smallness(in.position, in.size));
}

@vertex
fn vs_large_gpu(@builtin(vertex_index) vertex_index: u32, @builtin(instance_index) instance_index: u32) -> PartOut {
    let p = gpu_particles[instance_index];
    let now = gpu_particle_now(p);
    let whole = billboard(vertex_index, now.position, now.size, now.color, p.rotation);
    return part_of(whole, whole.clip_position, select(0.0, 1.0 - smallness(now.position, now.size), gpu_particle_alive(p)));
}

@vertex
fn vs_small_gpu(@builtin(vertex_index) vertex_index: u32, @builtin(instance_index) instance_index: u32) -> PartOut {
    let p = gpu_particles[instance_index];
    let now = gpu_particle_now(p);
    let whole = billboard(vertex_index, now.position, now.size, now.color, p.rotation);
    return part_of(whole, without_jitter(whole.clip_position), select(0.0, smallness(now.position, now.size), gpu_particle_alive(p)));
}

// A quad's share of what the scene's own fragment stages give.
fn shaded(in: PartOut, sampled: vec4<f32>) -> vec4<f32> {
    let painted = in.color * sampled;
    let fog = fog_factor(in.world_position);
    var rgb = painted.rgb;
    var alpha = painted.a;
    if (ADDS) {
        alpha = alpha * (1.0 - fog) * air_through(in.world_position) * in.share;
    } else {
        // Two parts, one over the other, hide as much as the whole does.
        alpha = 1.0 - pow(max(1.0 - alpha, 1.0e-4), in.share);
        rgb = mix(rgb, select(env.fog_color.rgb, aces_filmic(env.fog_color.rgb), SHOWN), fog);
        if (SHOWN) {
            rgb = air_over_shown(rgb, in.world_position);
        } else {
            rgb = air_over(rgb, in.world_position);
        }
    }
    if (SHOWN) {
        rgb = pow(saturate(rgb), vec3<f32>(1.0 / 2.2));
    }
    return vec4<f32>(rgb, alpha);
}

@fragment
fn fs_large(in: PartOut) -> @location(0) vec4<f32> {
    return shaded(in, textureSampleBias(particle_texture, particle_sampler, in.uv, scene.mip_bias));
}

@fragment
fn fs_small(in: PartOut) -> @location(0) vec4<f32> {
    let color = shaded(in, textureSample(particle_texture, particle_sampler, in.uv));
    let at = clamp(vec2<i32>(in.clip_position.xy * small.scene.xy + small.scene.zw), vec2<i32>(0), vec2<i32>(textureDimensions(small_depth)) - 1);
    if (in.clip_position.z >= textureLoad(small_depth, at, 0)) {
        discard;
    }
    return color;
}
