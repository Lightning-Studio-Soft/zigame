// ─── Environment (docs/RENDERING.md → "Environment") ──────────────────────
//
// The sky, its image-based lighting and the fog, shared by every shader that
// draws into the scene: `pbr.wgsl` (lit and unlit meshes), `sky.wgsl` (the
// background), `sprites.wgsl` and `particles.wgsl` (fog). Concatenated after
// `scene_uniforms.wgsl`, which declares `env` and its maps (group 0,
// bindings 8-12).
//
// The CPU twins must not drift: `environment/sky.zig` (`Gradient.at`,
// `equirectUv`, `unrotate`) and `environment/uniforms.zig` (`fogFactor`) are
// these functions line for line, because the image-based lighting is BUILT on
// the CPU from the same sky the background pass paints here — a metal sphere's
// reflection and the sky behind it are one function.
//
// **All zero `env` means "no Environment"**: `env_active()` is false, the
// callers keep their pre-Environment code path, and nothing below is reached.

const ENV_PI: f32 = 3.14159265359;

// Light that has bounced comes from the light probes (light_probes.wgsl), and
// `env_brdf_lut` is their texture. A pipeline without them carries none of it.
override LIT_PROBES: bool = false;
// Texels along a side of the split sum's table.
const ENV_TABLE: f32 = 32.0;

/// True when the scene has an `Environment`: image-based lighting replaces the
/// flat `scene.ambient` term.
fn env_active() -> bool {
    return env.lighting.x > 0.5;
}

/// The analytic sky (a colour is a gradient with three equal colours) along a
/// direction whose vertical component is `y`. `sky.zig`'s `Gradient.at`.
fn sky_gradient(y: f32) -> vec3<f32> {
    let clamped = clamp(y, -1.0, 1.0);
    let blend = sqrt(abs(clamped));
    var far_color = env.sky_ground.rgb;
    if (clamped >= 0.0) {
        far_color = env.sky_zenith.rgb;
    }
    return env.sky_horizon.rgb + (far_color - env.sky_horizon.rgb) * blend;
}

/// A world direction in the HDRI's own frame (the panorama turned by
/// `hdri_rotation`). The identity for an analytic sky. `sky.zig`'s `unrotate`.
fn env_panorama_direction(direction: vec3<f32>) -> vec3<f32> {
    let cos_yaw = env.rotation.x;
    let sin_yaw = env.rotation.y;
    return vec3<f32>(
        cos_yaw * direction.x - sin_yaw * direction.z,
        direction.y,
        sin_yaw * direction.x + cos_yaw * direction.z,
    );
}

/// Where a direction lands on a 2:1 panorama: -Z at the centre, +Y at the
/// top. `sky.zig`'s `equirectUv`.
fn equirect_uv(direction: vec3<f32>) -> vec2<f32> {
    let unit = normalize(direction);
    let u = 0.5 + atan2(unit.x, -unit.z) / (2.0 * ENV_PI);
    let v = acos(clamp(unit.y, -1.0, 1.0)) / ENV_PI;
    return vec2<f32>(u, v);
}

// ─── The atmosphere sky (docs/RENDERING.md → "Atmosphere") ────────────────
//
// Single scattering, Rayleigh and Mie, along the view ray through a sphere of
// air around the planet: `environment/atmosphere.zig`'s `Frame.radiance` line
// for line (the image-based lighting is built from that CPU twin).

const ATMOSPHERE_VIEW_SAMPLES: u32 = 16u;
const ATMOSPHERE_LIGHT_SAMPLES: u32 = 4u;
const ATMOSPHERE_MIE_G: f32 = 0.8;
const ATMOSPHERE_MIE_EXTINCTION: f32 = 1.11;
const ATMOSPHERE_NIGHT: vec3<f32> = vec3<f32>(0.0015, 0.002, 0.005);

/// Where a ray from `origin` along unit `direction` crosses a sphere of
/// `radius` about the planet's centre: .xy the two distances, .z 1 on a hit.
fn atmosphere_intersect(origin: vec3<f32>, direction: vec3<f32>, radius: f32) -> vec3<f32> {
    let b = dot(origin, direction);
    let c = dot(origin, origin) - radius * radius;
    let discriminant = b * b - c;
    if (discriminant < 0.0) {
        return vec3<f32>(0.0, 0.0, 0.0);
    }
    let root = sqrt(discriminant);
    return vec3<f32>(-b - root, -b + root, 1.0);
}

/// Optical depths (.x Rayleigh, .y Mie) from `point` to the top of the air
/// toward the sun; .z 0 when the planet hides the sun.
fn atmosphere_light_depth(point: vec3<f32>) -> vec3<f32> {
    let sun = env.sun.xyz;
    let ground_radius = env.atmosphere_camera.w;
    let ground = atmosphere_intersect(point, sun, ground_radius);
    if (ground.z > 0.5 && ground.x > 0.0) {
        return vec3<f32>(0.0, 0.0, 0.0);
    }
    let top = atmosphere_intersect(point, sun, env.atmosphere_shape.x);
    if (top.z < 0.5) {
        return vec3<f32>(0.0, 0.0, 1.0);
    }
    let reach = max(top.y, 0.0);
    let step = reach / f32(ATMOSPHERE_LIGHT_SAMPLES);
    var depth = vec2<f32>(0.0, 0.0);
    for (var index = 0u; index < ATMOSPHERE_LIGHT_SAMPLES; index = index + 1u) {
        let t = (f32(index) + 0.5) * step;
        let height = length(point + sun * t) - ground_radius;
        depth.x = depth.x + exp(-height / env.atmosphere_shape.z) * step;
        depth.y = depth.y + exp(-height / env.atmosphere_shape.w) * step;
    }
    return vec3<f32>(depth, 1.0);
}

/// The light the air scatters toward the camera along `direction`.
fn atmosphere_radiance(direction: vec3<f32>) -> vec3<f32> {
    let view = normalize(direction);
    let camera = env.atmosphere_camera.xyz;
    let ground_radius = env.atmosphere_camera.w;
    let top = atmosphere_intersect(camera, view, env.atmosphere_shape.x);
    if (top.z < 0.5) {
        return ATMOSPHERE_NIGHT;
    }
    var start = max(top.x, 0.0);
    var end = top.y;
    if (end <= 0.0) {
        return ATMOSPHERE_NIGHT;
    }
    let ground = atmosphere_intersect(camera, view, ground_radius);
    if (ground.z > 0.5 && ground.x > 0.0) {
        end = min(end, ground.x);
    }
    if (end <= start) {
        start = end;
    }
    let step = (end - start) / f32(ATMOSPHERE_VIEW_SAMPLES);
    let rayleigh = env.atmosphere_scatter.rgb;
    let mie = env.atmosphere_scatter.w;
    var rayleigh_sum = vec3<f32>(0.0, 0.0, 0.0);
    var mie_sum = vec3<f32>(0.0, 0.0, 0.0);
    var depth_rayleigh = 0.0;
    var depth_mie = 0.0;
    let mu = dot(view, env.sun.xyz);
    for (var index = 0u; index < ATMOSPHERE_VIEW_SAMPLES; index = index + 1u) {
        let t = start + (f32(index) + 0.5) * step;
        let point = camera + view * t;
        let height = length(point) - ground_radius;
        let density_rayleigh = exp(-height / env.atmosphere_shape.z) * step;
        let density_mie = exp(-height / env.atmosphere_shape.w) * step;
        depth_rayleigh = depth_rayleigh + density_rayleigh;
        depth_mie = depth_mie + density_mie;
        let light = atmosphere_light_depth(point);
        if (light.z < 0.5) {
            continue;
        }
        let optical = rayleigh * (depth_rayleigh + light.x) + vec3<f32>(mie * ATMOSPHERE_MIE_EXTINCTION * (depth_mie + light.y));
        let attenuation = exp(-optical);
        rayleigh_sum = rayleigh_sum + density_rayleigh * attenuation;
        mie_sum = mie_sum + density_mie * attenuation;
    }
    let phase_rayleigh = 3.0 / (16.0 * ENV_PI) * (1.0 + mu * mu);
    let g2 = ATMOSPHERE_MIE_G * ATMOSPHERE_MIE_G;
    let denominator = max(1.0 + g2 - 2.0 * ATMOSPHERE_MIE_G * mu, 1e-4);
    let phase_mie = 3.0 / (8.0 * ENV_PI) * ((1.0 - g2) * (1.0 + mu * mu)) / ((2.0 + g2) * denominator * sqrt(denominator));
    let sun_intensity = env.atmosphere_shape.y;
    return sun_intensity * (rayleigh * phase_rayleigh * rayleigh_sum + mie * phase_mie * mie_sum) + ATMOSPHERE_NIGHT;
}

/// The background of an atmosphere sky: the scattered light and the sun's
/// disk (half a degree across), dimmed by the air between it and the camera
/// and hidden behind the planet.
fn atmosphere_sky(direction: vec3<f32>) -> vec3<f32> {
    var color = atmosphere_radiance(direction);
    let view = normalize(direction);
    let camera = env.atmosphere_camera.xyz;
    let cos_angle = dot(view, env.sun.xyz);
    if (cos_angle > 0.99996) {
        let ground = atmosphere_intersect(camera, view, env.atmosphere_camera.w);
        let light = atmosphere_light_depth(camera);
        if (!(ground.z > 0.5 && ground.x > 0.0) && light.z > 0.5) {
            let optical = env.atmosphere_scatter.rgb * light.x + vec3<f32>(env.atmosphere_scatter.w * ATMOSPHERE_MIE_EXTINCTION * light.y);
            let edge = smoothstep(0.99996, 0.99999, cos_angle);
            color = color + env.atmosphere_shape.y * 3.0 * exp(-optical) * edge;
        }
    }
    return color;
}

/// The sky the background shows along `direction` (linear radiance).
fn sky_radiance(direction: vec3<f32>) -> vec3<f32> {
    if (env.sky_zenith.w > 2.5) {
        return atmosphere_sky(direction) * env.rotation.z;
    }
    if (env.sky_zenith.w > 1.5) {
        let uv = equirect_uv(env_panorama_direction(direction));
        return textureSampleLevel(env_background, env_sampler, uv, 0.0).rgb * env.rotation.z;
    }
    return sky_gradient(normalize(direction).y);
}

/// Irradiance ÷ π facing `normal`: what a white Lambertian surface reflects.
/// Nine SH coefficients (`ibl.zig`'s `evalSh`, same basis, same axes).
fn sh_irradiance(normal: vec3<f32>) -> vec3<f32> {
    let n = env_panorama_direction(normal);
    let result = env.sh[0].rgb * 0.282095
        + env.sh[1].rgb * (0.488603 * n.y)
        + env.sh[2].rgb * (0.488603 * n.z)
        + env.sh[3].rgb * (0.488603 * n.x)
        + env.sh[4].rgb * (1.092548 * n.x * n.y)
        + env.sh[5].rgb * (1.092548 * n.y * n.z)
        + env.sh[6].rgb * (0.315392 * (3.0 * n.z * n.z - 1.0))
        + env.sh[7].rgb * (1.092548 * n.x * n.z)
        + env.sh[8].rgb * (0.546274 * (n.x * n.x - n.y * n.y));
    return max(result, vec3<f32>(0.0));
}

/// The prefiltered sky along the reflection vector: level 0 is a mirror,
/// the last level roughness 1 (`env.rotation.w`). Scaled by `sky_intensity`
/// (`env.rotation.z`), which the CPU leaves out so dimming never rebuilds.
fn env_specular_sample(reflect_direction: vec3<f32>, roughness: f32) -> vec3<f32> {
    let uv = equirect_uv(env_panorama_direction(reflect_direction));
    return textureSampleLevel(env_specular, env_sampler, uv, roughness * env.rotation.w).rgb * env.rotation.z;
}

/// The split sum's scale and bias on F0 for (N·V, roughness). The sampler
/// repeats across u (the panorama wraps), so the lookup stays half a texel
/// inside the table's edges rather than blending N·V = 1 with N·V = 0.
fn env_brdf(n_dot_v: f32, roughness: f32) -> vec2<f32> {
    if (LIT_PROBES) {
        let inside = clamp(vec2<f32>(n_dot_v, roughness) * ENV_TABLE, vec2<f32>(0.5), vec2<f32>(ENV_TABLE - 0.5));
        return textureSampleLevel(env_brdf_lut, env_sampler, inside * env.probe_flags.yz, 0.0).rg;
    }
    let half_texel = 0.5 / f32(textureDimensions(env_brdf_lut).x);
    let uv = vec2<f32>(
        clamp(n_dot_v, half_texel, 1.0 - half_texel),
        clamp(roughness, half_texel, 1.0 - half_texel),
    );
    return textureSampleLevel(env_brdf_lut, env_sampler, uv, 0.0).rg;
}

/// Schlick's Fresnel with the roughness-aware ceiling used for ambient light
/// (Lagarde): a rough surface does not turn into a mirror at grazing angles.
fn fresnel_schlick_roughness(cos_theta: f32, f0: vec3<f32>, roughness: f32) -> vec3<f32> {
    return f0 + (max(vec3<f32>(1.0 - roughness), f0) - f0) * pow(saturate(1.0 - cos_theta), 5.0);
}

/// How much of the fog colour a point at `world_pos` takes: 0 clear, 1 all
/// fog. `uniforms.zig`'s `fogFactor`, including the clamps that keep the
/// height integral finite for a camera far below the fog's base.
fn fog_factor(world_pos: vec3<f32>) -> f32 {
    let mode = env.fog_color.w;
    if (mode < 0.5) {
        return 0.0;
    }
    let offset = world_pos - scene.camera_pos;
    let ray_length = length(offset);
    if (mode < 1.5) {
        let start = env.fog_params.x;
        let end = env.fog_params.y;
        return clamp((ray_length - start) / max(end - start, 1e-4), 0.0, 1.0);
    }
    let density = env.fog_params.z;
    if (density <= 0.0) {
        return 0.0;
    }
    let falloff = env.fog_params.w;
    var optical = density * ray_length;
    if (falloff > 0.0) {
        let start_height = scene.camera_pos.y - env.fog_params2.x;
        let base = exp(clamp(-falloff * start_height, -30.0, 30.0));
        let spread = falloff * offset.y;
        var average = base;
        if (abs(spread) > 1e-4) {
            average = base * (1.0 - exp(clamp(-spread, -30.0, 30.0))) / spread;
        }
        optical = density * ray_length * average;
    }
    return 1.0 - exp(-optical);
}
