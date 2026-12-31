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
override PROBE_LIT: bool = false;
// The surface isn't in the picture of that light: glass, water, and what cuts holes into itself.
// It has the light of the air before it (`probe_in_air`). No lit shader asks the probes itself,
// for that costs more than all else a pixel does.
override PROBE_IN_AIR: bool = false;
// They are asked for the picture of that light (light_picture.wgsl), which darkens it where
// things touch: then they needn't guess how closed in a surface is. And it has what other
// normals would get.
override PROBE_PICTURE: bool = false;
// Of that only what nearly every texel needs: the probes around a place, not those nearer to who looks at it. A graphics
// card goes through many texels in step, each with room for all that the shader may ever hold: with the rest left out
// more of them fit side by side. A texel that would ask on says so (`probe_asks_on`), and a shader with all of it asks
// for that one later.
override PROBE_PLAIN: bool = false;
// The probes stand a metre apart, as at `low`: then a place under a window's sill asks a little more (light_probes.wgsl). In shaders of its own,
// for the others were slower with it though they never came there.
override PROBE_APART: bool = false;
// Rays go out for what is far away (light_far.wgsl), and past the last probe they have all the light that nobody answers for. With a driver that runs
// them wrongly none do (`findsFar` in light_picture.zig): there the probes have the last word.
override PROBE_FAR_RAYS: bool = true;
// They are asked by a ray of a probe that is about to learn, and it has to be known which of them its light is from (`probe_teller`).
override PROBE_TOLD: bool = false;
// How many numbers there are for the lamps (`lamp_number`), with the suns'. Mirrors `LampNumbers.count` in gpu/lamp_numbers.zig.
const LAMP_NUMBERS: u32 = 12u;
// Texels along a side of the split sum's table.
const PROBE_TABLE: f32 = 32.0;

// Which number a light has (gpu/lamp_numbers.zig): it comes with whether that casts a shadow, `GpuLight.params.z`. A sun has 0.
fn lamp_number(casts: f32) -> u32 {
    return min(u32(select(-casts, casts - 1.0, casts > 0.5) + 0.5), LAMP_NUMBERS - 1u);
}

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

/// A closed sky from below, as the clouds are drawn (`clouds.wgsl`): a little
/// brighter straight up, and the dim ground under the horizon.
/// `cloud_cover.zig`'s `Under.at`.
fn env_clouds_under(direction: vec3<f32>, roughness: f32) -> vec3<f32> {
    var up = vec3<f32>(0.0, 1.0, 0.0);
    if (env.clouds_planet.w > 0.0) {
        up = normalize(scene.camera_pos - env.clouds_planet.xyz);
    }
    let rise = dot(normalize(direction), up);
    let wide = 0.02 + 0.6 * roughness;
    let gain = env.fog_params2.w * mix(max(rise, 0.0) * max(rise, 0.0), 0.5, roughness);
    return env.clouds_under.rgb * mix(0.25, 1.0 + gain, smoothstep(-wide, wide, rise));
}

/// The prefiltered sky along the reflection vector: level 0 is a mirror,
/// the last level roughness 1 (`env.rotation.w`). Scaled by `sky_intensity`
/// (`env.rotation.z`), which the CPU leaves out so dimming never rebuilds.
fn env_specular_sample(reflect_direction: vec3<f32>, roughness: f32) -> vec3<f32> {
    let uv = equirect_uv(env_panorama_direction(reflect_direction));
    let sky = textureSampleLevel(env_specular, env_sampler, uv, roughness * env.rotation.w).rgb * env.rotation.z;
    if (env.clouds_under.w <= 0.0) {
        return sky;
    }
    return mix(sky, env_clouds_under(reflect_direction, roughness), env.clouds_under.w);
}

/// The split sum's scale and bias on F0 for (N·V, roughness). The sampler
/// repeats across u (the panorama wraps), so the lookup stays half a texel
/// inside the table's edges rather than blending N·V = 1 with N·V = 0.
fn env_brdf(n_dot_v: f32, roughness: f32) -> vec2<f32> {
    if (PROBE_LIT) {
        let inside = clamp(vec2<f32>(n_dot_v, roughness) * PROBE_TABLE, vec2<f32>(0.5), vec2<f32>(PROBE_TABLE - 0.5));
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

/// From the eye to `world_pos`, metres. Before a camera without perspective every pixel has an
/// eye of its own, all as far off as they are deep: rings of fog lay round the camera else.
fn env_from_eye(world_pos: vec3<f32>) -> vec3<f32> {
    let offset = world_pos - scene.camera_pos;
    if (scene.orthographic == 1u) {
        let to_eye = scene_to_eye(world_pos);
        return to_eye * dot(offset, to_eye);
    }
    return offset;
}

/// To `point` from the place the map of what is overhead lies around: the camera's, or before one
/// without perspective what the middle of its picture shows.
fn env_from_map_place(point: vec3<f32>) -> vec3<f32> {
    return point - select(scene.camera_pos, env.rain_around.xyz, scene.orthographic == 1u);
}

/// How much of the fog colour a point at `world_pos` takes: 0 clear, 1 all
/// fog. `uniforms.zig`'s `fogFactor`, including the clamps that keep the
/// height integral finite for a camera far below the fog's base.
fn fog_factor(world_pos: vec3<f32>) -> f32 {
    let mode = env.fog_color.w;
    if (mode < 0.5) {
        return 0.0;
    }
    let offset = env_from_eye(world_pos);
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
        let start_height = select(scene.camera_pos.y, world_pos.y - offset.y, scene.orthographic == 1u) - env.fog_params2.x;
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

// ─── The air (docs/RENDERING.md → "Air that light shines through") ────────
//
// `gpu/air.zig` fills an atlas of slices of the view, each texel the light the
// fog up to that slice sends to the camera and, in alpha, the share of what is
// behind that still shows. `environment/air.zig` holds the CPU twins.

const AIR_CURVE: f32 = 3.5;

/// What stands between the camera and a point.
struct AirAt {
    light: vec3<f32>,
    through: f32,
};

/// The view depth of slice boundary `at` (0 … 1). `air.zig`'s `depthAt`.
fn air_slice_depth(at: f32) -> f32 {
    return env.air_grid.y * (exp(AIR_CURVE * at) - 1.0) / (exp(AIR_CURVE) - 1.0);
}

/// Fog per metre at height `y`. `air.zig`'s `Medium.densityAt`.
fn air_density(y: f32) -> f32 {
    return env.air_medium.x * exp(-env.air_medium.z * max(y - env.air_medium.y, 0.0));
}

/// `air.zig`'s `Medium.column`.
fn air_column(y: f32) -> f32 {
    let above = y - env.air_medium.y;
    let falloff = env.air_medium.z;
    if (above <= 0.0 || falloff < 1e-5) {
        return above;
    }
    return (1.0 - exp(-falloff * above)) / falloff;
}

/// `air.zig`'s `Medium.opticalDepth`.
fn air_optical_depth(from_height: f32, to_height: f32, ray_length: f32) -> f32 {
    let rise = to_height - from_height;
    if (abs(rise) < 0.01) {
        return air_density((from_height + to_height) * 0.5) * ray_length;
    }
    return env.air_medium.x * ray_length * (air_column(to_height) - air_column(from_height)) / rise;
}

/// `air.zig`'s `phase`.
fn air_phase(cosine: f32, anisotropy: f32) -> f32 {
    let squared = anisotropy * anisotropy;
    let base = max(1.0 + squared - 2.0 * anisotropy * cosine, 1e-3);
    return (1.0 - squared) / (4.0 * ENV_PI * base * sqrt(base));
}

/// The atlas at a slice boundary: boundary 0 is the camera, with nothing in
/// front of it. The filter stays inside the slice's own tile.
fn air_boundary(boundary: f32, uv: vec2<f32>) -> vec4<f32> {
    if (boundary < 0.5) {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    let slice = boundary - 1.0;
    let tile = env.air_tile.xy;
    let row = floor((slice + 0.5) / env.air_grid.w);
    let corner = vec2<f32>(slice - row * env.air_grid.w, row) * tile;
    let texel = corner + clamp(uv * tile, vec2<f32>(0.5), tile - 0.5);
    return textureSampleLevel(env_background, env_sampler, texel / vec2<f32>(textureDimensions(env_background)), 0.0);
}

/// The air between the camera and the point `world_pos`.
fn air_at(world_pos: vec3<f32>) -> AirAt {
    let clip = scene.view_proj * vec4<f32>(world_pos, 1.0);
    let ndc = clip.xy / max(clip.w, 1e-4);
    let uv = clamp(vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5), vec2<f32>(0.0), vec2<f32>(1.0));
    let offset = world_pos - scene.camera_pos;
    let depth = max(dot(offset, env.air_forward.xyz), 0.0);
    let reach = env.air_grid.y;
    let at = min(log(1.0 + depth / reach * (exp(AIR_CURVE) - 1.0)) / AIR_CURVE, 1.0) * env.air_grid.z;
    let before = min(floor(at), env.air_grid.z - 1.0);
    let near = mix(air_boundary(before, uv), air_boundary(before + 1.0, uv), at - before);
    if (depth <= reach) {
        return AirAt(near.rgb, near.a);
    }
    // Past the grid: the height fog alone, added up at once, lit by the sun
    // and the light from all around with nothing in their way.
    let share = reach / depth;
    var eye_height = scene.camera_pos.y;
    var ray = normalize(offset);
    if (scene.orthographic == 1u) {
        eye_height = world_pos.y - env.air_forward.y * depth;
        ray = env.air_forward.xyz;
    }
    let start = mix(eye_height, world_pos.y, share);
    let ray_length = select(length(offset), depth, scene.orthographic == 1u) * (1.0 - share);
    let passes = exp(-max(air_optical_depth(start, world_pos.y, ray_length), 0.0));
    let source = env.air_ambient.rgb + env.air_sun_color.rgb * air_phase(dot(ray, env.air_sun.xyz), env.air_forward.w);
    return AirAt(near.rgb + near.a * source * (1.0 - passes), near.a * passes);
}

// ─── The full sky (docs/RENDERING.md → "The full sky") ────────────────────
//
// `environment/sky_model.zig` in WGSL, line for line: S. Hillaire, "A Scalable
// and Production Ready Sky and Atmosphere Rendering Technique" (EGSR 2020).
// While the full sky is on, `env_background` is the atlas `gpu/air.zig` fills,
// and below the air's slices stand, from the row `env.sky_model.y`: the sky all
// around as the camera sees it (160 x 90), beside it the two tables, and under
// them the haze in front of far things (32 slices of 32 x 32).

const SKY_VIEW: vec2<f32> = vec2<f32>(160.0, 90.0);
const SKY_TRANSMITTANCE: vec2<f32> = vec2<f32>(128.0, 32.0);
const SKY_SCATTERING: vec2<f32> = vec2<f32>(32.0, 32.0);
const SKY_HAZE_SIDE: f32 = 32.0;
const SKY_GROUND_ALBEDO: f32 = 0.2;
const SKY_DISC_RADIUS: f32 = 0.004675;

fn sky_full() -> bool {
    return env.sky_model.x > 0.5;
}

/// The camera stands over the top of the air.
fn sky_from_space() -> bool {
    return length(env.atmosphere_camera.xyz) > env.atmosphere_shape.x;
}

fn sky_texel(corner: vec2<f32>, size: vec2<f32>, texel: vec2<f32>) -> vec4<f32> {
    let inside = corner + clamp(texel, vec2<f32>(0.5), size - 0.5);
    return textureSampleLevel(env_background, env_sampler, inside / vec2<f32>(textureDimensions(env_background)), 0.0);
}

/// Where the tables stand. The passes that fill the atlas cannot read it: they
/// bind the tables' own texture in its place, which begins with them.
fn sky_tables_corner() -> vec2<f32> {
    let alone = textureDimensions(env_background).x == u32(SKY_TRANSMITTANCE.x + SKY_SCATTERING.x);
    return select(vec2<f32>(SKY_VIEW.x, env.sky_model.y), vec2<f32>(0.0), alone);
}

fn sky_through(height_in: f32, cosine: f32) -> vec3<f32> {
    let ground = env.atmosphere_camera.w;
    let span = env.atmosphere_shape.x - ground;
    let height = clamp(height_in, 0.0, span);
    let radius = ground + height;
    let longest = sqrt(span * (2.0 * ground + span));
    let rho = sqrt(height * (2.0 * ground + height));
    let along = radius * cosine;
    let nearest = span - height;
    let distance = max(sqrt(max(along * along + nearest * (env.atmosphere_shape.x + radius), 0.0)) - along, 0.0);
    let at = saturate(vec2<f32>((distance - nearest) / max(rho + longest - nearest, 1e-3), rho / longest));
    return sky_texel(sky_tables_corner(), SKY_TRANSMITTANCE, at * (SKY_TRANSMITTANCE - 1.0) + 0.5).rgb;
}

fn sky_edge_cosine(height: f32) -> f32 {
    let ground = env.atmosphere_camera.w;
    let above = max(height, 0.0);
    return -sqrt(above * (2.0 * ground + above)) / (ground + above);
}

/// `Tables.disc`.
fn sky_disc_through(height: f32, cosine: f32) -> vec3<f32> {
    let at = saturate((cosine - sky_edge_cosine(height)) / (2.0 * SKY_DISC_RADIUS) + 0.5);
    return sky_through(height, cosine) * at * at * (3.0 - 2.0 * at);
}

fn sky_bounced(height: f32, sun_cosine: f32) -> vec3<f32> {
    let at = saturate(vec2<f32>(sun_cosine * 0.5 + 0.5, height / (env.atmosphere_shape.x - env.atmosphere_camera.w)));
    let corner = sky_tables_corner() + vec2<f32>(SKY_TRANSMITTANCE.x, 0.0);
    return sky_texel(corner, SKY_SCATTERING, at * (SKY_SCATTERING - 1.0) + 0.5).rgb;
}

struct SkyMedium {
    rayleigh: vec3<f32>,
    mie: f32,
    extinction: vec3<f32>,
};

fn sky_medium(height: f32) -> SkyMedium {
    let above = max(height, 0.0);
    var out: SkyMedium;
    out.rayleigh = env.atmosphere_scatter.rgb * exp(-above / env.atmosphere_shape.z);
    out.mie = env.atmosphere_scatter.w * exp(-above / env.atmosphere_shape.w);
    let ozone = max(1.0 - abs(above - env.sky_ozone.w) / (env.sky_ozone.w * 0.6), 0.0);
    out.extinction = out.rayleigh + vec3<f32>(out.mie * ATMOSPHERE_MIE_EXTINCTION) + env.sky_ozone.rgb * ozone;
    return out;
}

/// `sky_model.zig`'s `crossings`: the nearer and the farther distance, and 1
/// on a hit.
fn sky_crossings(eye: vec3<f32>, direction: vec3<f32>, radius: f32) -> vec3<f32> {
    let along = dot(eye, direction);
    let nearest = length(eye - direction * along);
    let inside = (radius - nearest) * (radius + nearest);
    if (inside < 0.0) {
        return vec3<f32>(0.0);
    }
    let half = sqrt(inside);
    return vec3<f32>(-along - half, -along + half, 1.0);
}

fn sky_phases(cosine: f32) -> vec2<f32> {
    let squared = ATMOSPHERE_MIE_G * ATMOSPHERE_MIE_G;
    let base = max(1.0 + squared - 2.0 * ATMOSPHERE_MIE_G * cosine, 1e-4);
    return vec2<f32>(
        3.0 / (16.0 * ENV_PI) * (1.0 + cosine * cosine),
        3.0 / (8.0 * ENV_PI) * ((1.0 - squared) * (1.0 + cosine * cosine)) / ((2.0 + squared) * base * sqrt(base)),
    );
}

/// What one lamp (.w its light) scatters toward the camera at a point.
fn sky_source(lamp: vec4<f32>, phases: vec2<f32>, up: vec3<f32>, height: f32, medium: SkyMedium) -> vec3<f32> {
    if (lamp.w <= 0.0) {
        return vec3<f32>(0.0);
    }
    let cosine = dot(up, lamp.xyz);
    let once = sky_disc_through(height, cosine) * (medium.rayleigh * phases.x + medium.mie * phases.y);
    return lamp.w * (once + sky_bounced(height, cosine) * (medium.rayleigh + medium.mie));
}

struct SkyWalk {
    light: vec3<f32>,
    through: vec3<f32>,
};

/// The air along a ray from `start` to `end`: what it sends and what it lets
/// by.
fn sky_walk(direction: vec3<f32>, start: f32, end: f32, samples: u32) -> SkyWalk {
    let camera = env.atmosphere_camera.xyz;
    let sun = vec4<f32>(env.sun.xyz, (env.atmosphere_shape.y * env.sky_disc.w));
    let sun_phases = sky_phases(dot(direction, sun.xyz));
    let moon_phases = sky_phases(dot(direction, env.sky_moon.xyz));
    var walk = SkyWalk(vec3<f32>(0.0), vec3<f32>(1.0));
    var before = 0.0;
    for (var index = 0u; index < samples; index = index + 1u) {
        let share_end = f32(index + 1u) / f32(samples);
        let here = (end - start) * share_end * share_end;
        let step = here - before;
        let point = camera + direction * (start + before + step * 0.5);
        before = here;
        let radius = length(point);
        let height = radius - env.atmosphere_camera.w;
        let medium = sky_medium(height);
        let up = point / radius;
        let source = sky_source(sun, sun_phases, up, height, medium) + sky_source(env.sky_moon, moon_phases, up, height, medium);
        let stays = exp(-medium.extinction * step);
        walk.light = walk.light + walk.through * source * (1.0 - stays) / max(medium.extinction, vec3<f32>(1e-12));
        walk.through = walk.through * stays;
    }
    return walk;
}

/// `Sky.radiance`: the scattered light along unit `direction`, no discs, no
/// stars.
fn sky_walk_all(direction: vec3<f32>) -> vec3<f32> {
    let camera = env.atmosphere_camera.xyz;
    let top = sky_crossings(camera, direction, env.atmosphere_shape.x);
    if (top.z < 0.5 || top.y <= 0.0) {
        return vec3<f32>(0.0);
    }
    let start = max(top.x, 0.0);
    let ground = sky_crossings(camera, direction, env.atmosphere_camera.w);
    let lands = ground.z > 0.5 && ground.x > 0.0;
    let end = select(top.y, max(ground.x, start), lands);
    let walk = sky_walk(direction, start, end, 16u);
    var out = walk.light;
    if (lands) {
        let up = (camera + direction * end) / env.atmosphere_camera.w;
        for (var index = 0u; index < 2u; index = index + 1u) {
            let lamp = select(env.sky_moon, vec4<f32>(env.sun.xyz, (env.atmosphere_shape.y * env.sky_disc.w)), index == 0u);
            let facing = dot(up, lamp.xyz);
            let arrives = sky_disc_through(0.0, facing) * max(facing, 0.0) / ENV_PI + sky_bounced(0.0, facing);
            out = out + walk.through * lamp.w * arrives * SKY_GROUND_ALBEDO;
        }
    }
    return out;
}

/// `sky_model.zig`'s `tangentOf`.
fn sky_tangent(up: vec3<f32>) -> vec3<f32> {
    let helper = select(vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(1.0, 0.0, 0.0), abs(up.x) < 0.9);
    return normalize(helper - up * dot(helper, up));
}

/// The angle from straight up at which the ground begins.
fn sky_horizon_angle() -> f32 {
    return acos(clamp(sky_edge_cosine(length(env.atmosphere_camera.xyz) - env.atmosphere_camera.w), -1.0, 1.0));
}

/// The direction a texel of the sky all around stands for. Rows crowd at the
/// horizon, where a sky changes most.
fn sky_view_direction(texel: vec2<f32>) -> vec3<f32> {
    let up = normalize(env.atmosphere_camera.xyz);
    let horizon = sky_horizon_angle();
    let half = SKY_VIEW.y * 0.5;
    var angle: f32;
    if (texel.y < half) {
        let at = 1.0 - (texel.y + 0.0) / (half - 0.5);
        angle = horizon * (1.0 - max(at, 0.0) * max(at, 0.0));
    } else {
        let at = (texel.y - half - 0.5) / (half - 1.0);
        angle = horizon + (ENV_PI - horizon) * at * at;
    }
    let around = texel.x / SKY_VIEW.x * 2.0 * ENV_PI;
    let side = sky_tangent(up);
    let other = cross(up, side);
    return up * cos(angle) + (side * cos(around) + other * sin(around)) * sin(angle);
}

/// The sky all around, read back along `direction`.
fn sky_view_at(direction: vec3<f32>) -> vec3<f32> {
    let up = normalize(env.atmosphere_camera.xyz);
    let angle = acos(clamp(dot(direction, up), -1.0, 1.0));
    let horizon = sky_horizon_angle();
    let half = SKY_VIEW.y * 0.5;
    var row: f32;
    if (angle < horizon) {
        row = (1.0 - sqrt(saturate(1.0 - angle / horizon))) * (half - 0.5);
        row = clamp(row, 0.5, half - 0.5);
    } else {
        row = half + 0.5 + sqrt(saturate((angle - horizon) / max(ENV_PI - horizon, 1e-4))) * (half - 1.0);
    }
    let side = sky_tangent(up);
    let turn = atan2(dot(direction, cross(up, side)), dot(direction, side)) / (2.0 * ENV_PI);
    let column = (turn - floor(turn)) * SKY_VIEW.x;
    // The seam: a column past the last is the first.
    let left = floor(column - 0.5);
    let across = column - 0.5 - left;
    let first = (left + SKY_VIEW.x) % SKY_VIEW.x + 0.5;
    let second = (left + 1.0 + SKY_VIEW.x) % SKY_VIEW.x + 0.5;
    let corner = vec2<f32>(0.0, env.sky_model.y);
    return mix(sky_texel(corner, SKY_VIEW, vec2<f32>(first, row)).rgb, sky_texel(corner, SKY_VIEW, vec2<f32>(second, row)).rgb, across);
}

/// A number from 0 to 1 for a cell of space.
fn sky_chance(cell: vec3<f32>, layer: f32) -> f32 {
    let at = fract(cell * vec3<f32>(0.1031, 0.1030, 0.0973) + layer * 0.1379);
    let mixed = at + dot(at, at.yzx + 33.33);
    return fract((mixed.x + mixed.y) * mixed.z);
}

/// The stars along `direction`, turning once a day about the axis the sun
/// turns about. `blur` is a pixel's width in radians.
fn sky_stars(direction: vec3<f32>, blur: f32) -> vec3<f32> {
    let lean = env.sky_stars.zw;
    let level = dot(direction, vec3<f32>(0.0, lean.x, lean.y));
    let axis = dot(direction, vec3<f32>(0.0, -lean.y, lean.x));
    let turn = env.sky_stars.xy;
    let place = vec3<f32>(direction.x * turn.x + level * turn.y, level * turn.x - direction.x * turn.y, axis) * 110.0;
    let cell = floor(place);
    let chance = sky_chance(cell, 1.0);
    // A band across the sky holds more of them.
    let band = exp(-pow(dot(normalize(place), vec3<f32>(0.36, 0.48, 0.8)) * 3.5, 2.0));
    if (chance > 0.035 + 0.09 * band) {
        return vec3<f32>(0.0);
    }
    let star = cell + 0.25 + 0.5 * vec3<f32>(sky_chance(cell, 2.0), sky_chance(cell, 3.0), sky_chance(cell, 4.0));
    let apart = length(normalize(star) * 110.0 - place);
    let width = clamp(blur * 110.0 * 0.75, 0.05, 0.16);
    let size = sky_chance(cell, 5.0);
    // Wider than its true width, it is dimmer.
    let shine = (0.05 + 3.0 * pow(size, 8.0)) * exp(-apart * apart / (width * width)) * 0.05 / width;
    let warm = sky_chance(cell, 6.0);
    return shine * mix(vec3<f32>(1.0, 0.93, 0.84), vec3<f32>(0.84, 0.92, 1.0), warm);
}

/// The full sky as the background shows it: the scattered light, and behind it
/// the discs of the sun and the moon and the stars. Before `sky_intensity`.
fn sky_whole(direction: vec3<f32>, blur: f32) -> vec3<f32> {
    let scattered = sky_scattered(direction);
    let camera = env.atmosphere_camera.xyz;
    let ground = sky_crossings(camera, direction, env.atmosphere_camera.w);
    let height = length(camera) - env.atmosphere_camera.w;
    if (height > 0.0 && ground.z > 0.5 && ground.x > 0.0) {
        return scattered + ATMOSPHERE_NIGHT;
    }
    let from_space = sky_from_space();
    // From space a ray may cross the air's edge or miss it.
    var through = vec3<f32>(1.0);
    if (from_space) {
        let top = sky_crossings(camera, direction, env.atmosphere_shape.x);
        if (top.z > 0.5 && top.x > 0.0) {
            let enters = camera + direction * top.x;
            through = sky_through(env.atmosphere_shape.x - env.atmosphere_camera.w, dot(normalize(enters), direction));
        }
    } else {
        through = sky_through(height, dot(normalize(camera), direction));
    }
    var behind = vec3<f32>(0.0);
    let radius = env.sky_disc.x;
    let edge = max(blur, radius * 0.02);
    let from_sun = length(direction - env.sun.xyz);
    let sun_shown = 1.0 - smoothstep(radius - edge, radius + edge, from_sun);
    if (sun_shown > 0.0) {
        let inner = sqrt(saturate(1.0 - (from_sun / radius) * (from_sun / radius)));
        behind = vec3<f32>((env.atmosphere_shape.y * env.sky_disc.w) * 20.0 * (0.4 + 0.6 * inner)) * sun_shown;
    }
    let moon = env.sky_moon.xyz;
    let from_moon = direction - moon;
    let moon_shown = 1.0 - smoothstep(radius - edge, radius + edge, length(from_moon));
    if (moon_shown > 0.0) {
        // A ball seen from here, lit from where the sun stands.
        let across = from_moon - moon * dot(from_moon, moon);
        let on_ball = across / radius;
        let face = on_ball - moon * sqrt(saturate(1.0 - dot(on_ball, on_ball)));
        let day = smoothstep(-0.05, 0.25, dot(face, env.sun.xyz));
        let seas = 0.75 + 0.25 * sin(on_ball.x * 5.0 + 1.3) * sin(on_ball.y * 4.0 + on_ball.z * 3.0 + 0.6);
        behind = mix(behind, vec3<f32>(1.0, 0.97, 0.9) * (day * seas * 1.4 + 0.004) * env.sky_disc.z, moon_shown * step(sun_shown, 0.5));
    } else if (sun_shown <= 0.0) {
        behind = sky_stars(direction, blur) * env.sky_disc.y;
    }
    // Eyes and cameras lose the stars long before the sky outshines them.
    let bright = dot(scattered, vec3<f32>(0.3333));
    let kept = select(1.0 / (1.0 + bright * bright * 4000.0), 1.0, sun_shown > 0.0 || moon_shown > 0.0);
    let floor_light = select(ATMOSPHERE_NIGHT, vec3<f32>(0.0), from_space);
    return scattered + floor_light + behind * through * kept;
}

/// The scattered light along unit `direction`, before `sky_intensity`.
fn sky_scattered(direction: vec3<f32>) -> vec3<f32> {
    if (sky_from_space()) {
        return sky_walk_all(direction);
    }
    return sky_view_at(direction);
}

fn sky_haze_boundary(boundary: f32, uv: vec2<f32>) -> vec4<f32> {
    if (boundary < 0.5) {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    let slice = boundary - 1.0;
    let row = floor((slice + 0.5) / 8.0);
    let corner = vec2<f32>(SKY_VIEW.x, env.sky_model.y + SKY_TRANSMITTANCE.y) + vec2<f32>(slice - row * 8.0, row) * SKY_HAZE_SIDE;
    return sky_texel(corner, vec2<f32>(SKY_HAZE_SIDE), uv * SKY_HAZE_SIDE);
}

/// The planet's own air between the camera and `world_pos`: the blue that far
/// hills fade into. `env.sky_model.z` metres is as far as it was worked out.
fn sky_haze_at(world_pos: vec3<f32>) -> AirAt {
    if (sky_from_space()) {
        let offset = world_pos - scene.camera_pos;
        let distance = length(offset);
        let strength = env.sky_model.w;
        let direction = offset / max(distance, 1e-4);
        let top = sky_crossings(env.atmosphere_camera.xyz, direction, env.atmosphere_shape.x);
        if (top.z < 0.5 || distance <= top.x) {
            return AirAt(vec3<f32>(0.0), 1.0);
        }
        let walk = sky_walk(direction, max(top.x, 0.0), min(distance, top.y), 10u);
        let kept = dot(walk.through, vec3<f32>(1.0 / 3.0));
        return AirAt(walk.light * env.rotation.z * strength, mix(1.0, kept, min(strength, 1.0)));
    }
    let clip = scene.view_proj * vec4<f32>(world_pos, 1.0);
    let ndc = clip.xy / max(clip.w, 1e-4);
    let uv = clamp(vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5), vec2<f32>(0.0), vec2<f32>(1.0));
    let at = sqrt(saturate(length(env_from_eye(world_pos)) / env.sky_model.z)) * SKY_HAZE_SIDE;
    let before = min(floor(at), SKY_HAZE_SIDE - 1.0);
    let haze = mix(sky_haze_boundary(before, uv), sky_haze_boundary(before + 1.0, uv), at - before);
    // Under a closed layer of clouds little light is there to be scattered.
    return AirAt(haze.rgb * env.rotation.z * (1.0 - env.fog_params2.y), haze.a);
}

// ─── What stands in front of a point ──────────────────────────────────────

/// The planet's own air and the fog before it, together: every shader that
/// draws into the scene lays this over what it drew.
fn air_before(world_pos: vec3<f32>) -> AirAt {
    var all = AirAt(vec3<f32>(0.0), 1.0);
    if (sky_full()) {
        all = sky_haze_at(world_pos);
    }
    if (env.air_grid.x > 0.5) {
        let fog = air_at(world_pos);
        all = AirAt(all.light * fog.through + fog.light, all.through * fog.through);
    }
    return all;
}

fn air_none() -> bool {
    return env.air_grid.x < 0.5 && !sky_full();
}

/// The share of a surface at `world_pos` that shows through the air: 1 with
/// none.
fn air_through(world_pos: vec3<f32>) -> f32 {
    if (air_none()) {
        return 1.0;
    }
    return air_before(world_pos).through;
}

/// `color` (linear radiance) as it shows through the air in front of it.
fn air_over(color: vec3<f32>, world_pos: vec3<f32>) -> vec3<f32> {
    if (air_none()) {
        return color;
    }
    let air = air_before(world_pos);
    return color * air.through + air.light;
}

/// `color`, shown as it is and never tone-mapped (an unlit surface, a sprite,
/// a particle), behind the air: the air's light joins it as it shows on a lit
/// one.
fn air_over_shown(color: vec3<f32>, world_pos: vec3<f32>) -> vec3<f32> {
    if (air_none()) {
        return color;
    }
    let air = air_before(world_pos);
    return color * air.through + aces_filmic(air.light);
}

/// `shown` (0 … 1, as it goes to the screen) with the noise that keeps bands
/// out of it, while there is air.
fn air_smooth(shown: vec3<f32>, pixel: vec4<f32>) -> vec3<f32> {
    if (air_none()) {
        return shown;
    }
    return shown + air_half_level(pixel.xy);
}

/// The sky at `direction`, or what stands before it there, behind the haze the
/// weather brings (`environment/haze.zig`): what fades the land fades it too.
/// `hides` is how much of a pixel `color` is.
fn env_haze_over(color: vec3<f32>, direction: vec3<f32>, hides: f32) -> vec3<f32> {
    if (env.fog_params2.z <= 0.0) {
        return color;
    }
    var up = vec3<f32>(0.0, 1.0, 0.0);
    if (env.clouds_planet.w > 0.0) {
        up = normalize(scene.camera_pos - env.clouds_planet.xyz);
    }
    let through = exp(-env.fog_params2.z / max(dot(direction, up), 0.004));
    return color * through + env.fog_color.rgb * (hides * (1.0 - through));
}

// ─── The clouds (docs/RENDERING.md → "Clouds") ────────────────────────────
//
// Where they stand, for whoever has to know without a picture of them: the
// pass that draws them (`clouds.wgsl`) and every surface and cell of air under
// them. `environment/clouds.zig` holds the CPU twins, line for line.

fn env_cloud_lattice(cell: vec3<i32>, cells: i32, octave: u32) -> f32 {
    let at = vec3<u32>(cell & vec3<i32>(cells - 1));
    var hash = (at.x * 1597334677u) ^ (at.y * 3812015801u) ^ (at.z * 2798796415u) ^ ((u32(env.clouds_moved.z) + octave) * 2654435769u);
    hash = (hash ^ (hash >> 15u)) * 2246822519u;
    hash = hash ^ (hash >> 13u);
    return f32(hash & 0xffffu) / 65535.0;
}

/// Noise of one size of cell; over flat ground it has no height.
fn env_cloud_octave(at: vec3<f32>, cell: f32, octave: u32) -> f32 {
    let cells = i32(32768.0 / cell);
    let scaled = at / cell;
    let base = vec3<i32>(floor(scaled));
    let part = scaled - floor(scaled);
    let s = part * part * (3.0 - 2.0 * part);
    let low = mix(
        mix(env_cloud_lattice(base, cells, octave), env_cloud_lattice(base + vec3<i32>(1, 0, 0), cells, octave), s.x),
        mix(env_cloud_lattice(base + vec3<i32>(0, 0, 1), cells, octave), env_cloud_lattice(base + vec3<i32>(1, 0, 1), cells, octave), s.x), s.z);
    if (env.clouds_planet.w <= 0.0) {
        return low;
    }
    let high = mix(
        mix(env_cloud_lattice(base + vec3<i32>(0, 1, 0), cells, octave), env_cloud_lattice(base + vec3<i32>(1, 1, 0), cells, octave), s.x),
        mix(env_cloud_lattice(base + vec3<i32>(0, 1, 1), cells, octave), env_cloud_lattice(base + vec3<i32>(1, 1, 1), cells, octave), s.x), s.z);
    return mix(low, high, s.y);
}

/// How much of a cloud stands at `at`, a place of the pattern: 0 none, 1 the
/// middle of one. Cells smaller than `blur` are told by their mean.
fn env_cloud_cover(at: vec3<f32>, blur: f32) -> f32 {
    var sum = 0.22 * env_cloud_octave(at, 8192.0, 0u);
    sum = sum + 0.38 * mix(env_cloud_octave(at, 2048.0, 1u), 0.5, saturate(blur / 1024.0 - 0.5));
    sum = sum + 0.25 * mix(env_cloud_octave(at, 1024.0, 2u), 0.5, saturate(blur / 512.0 - 0.5));
    sum = sum + 0.15 * mix(env_cloud_octave(at, 512.0, 3u), 0.5, saturate(blur / 256.0 - 0.5));
    return saturate((sum - env.clouds_cover.x) / 0.2);
}

/// The share of the layer a cloud with this much cover fills from its bottom:
/// a sheet, a round heap, or a tower.
fn env_cloud_tall(cover: f32) -> f32 {
    let kind = env.clouds_cover.y;
    let round = sqrt(cover * (2.0 - cover));
    if (kind <= 0.5) {
        return mix(0.22 * min(cover * 4.0, 1.0), round * 0.7, kind * 2.0);
    }
    return mix(round * 0.7, sqrt(round), kind * 2.0 - 1.0);
}

/// The place of the pattern over or under a point of the scene, and in .w the
/// point's height over the ground.
fn env_cloud_place(world_pos: vec3<f32>) -> vec4<f32> {
    var at = vec3<f32>(world_pos.x, 0.0, world_pos.z);
    var height = world_pos.y - env.clouds_planet.y;
    if (env.clouds_planet.w > 0.0) {
        let from_centre = world_pos - env.clouds_planet.xyz;
        let radius = max(length(from_centre), 1e-3);
        height = radius - env.clouds_planet.w;
        at = from_centre * (env.clouds_planet.w / radius);
    }
    return vec4<f32>(at / env.clouds_moved.w - vec3<f32>(env.clouds_moved.x, 0.0, env.clouds_moved.y), height);
}

/// The share of the sun's light that comes through the clouds to `world_pos`:
/// one look at the cloud its ray meets, no walk and no map. 1 with none.
fn env_cloud_shade(world_pos: vec3<f32>, toward: vec3<f32>) -> f32 {
    if (env.clouds_cover.w <= 0.0 || env.clouds_cover.z <= 0.0) {
        return 1.0;
    }
    var up = vec3<f32>(0.0, 1.0, 0.0);
    var height = world_pos.y - env.clouds_planet.y;
    if (env.clouds_planet.w > 0.0) {
        let from_centre = world_pos - env.clouds_planet.xyz;
        up = normalize(from_centre);
        height = length(from_centre) - env.clouds_planet.w;
    }
    let bottom = env.clouds_layer.x;
    let layer = env.clouds_layer.y - bottom;
    if (height >= env.clouds_layer.y) {
        return 1.0;
    }
    let rise = max(dot(up, toward), 0.08);
    let ahead = max(bottom + layer * 0.3 - height, 0.0) / rise;
    // Far away many of them share a pixel, the more the flatter it is seen.
    let way = world_pos - scene.camera_pos;
    let far = length(way);
    let blur = far * 0.004 / max(abs(dot(way, up)) / max(far, 1e-3), 0.02) / env.clouds_moved.w;
    // Its thin sides are worn away (`cloud_density` in `clouds.wgsl`).
    let cover = env_cloud_cover(env_cloud_place(world_pos + toward * ahead).xyz, blur);
    let tall = env_cloud_tall(saturate(cover * 1.35 - 0.35)) * layer;
    if (tall <= 0.0) {
        return 1.0;
    }
    // Inside the layer only what is still over the point, and thin to its rim.
    let over = tall * saturate((bottom + tall - height) / tall) * min(cover * 1.5, 1.0);
    // Most of what a cloud takes from the straight way goes on nearly as it came.
    let passes = exp(-0.125 * env.clouds_cover.w * over);
    return mix(1.0, passes, env.clouds_cover.z);
}
