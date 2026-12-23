// Scene uniforms + light storage buffer + cluster data + shadow data
struct SceneUniforms {
    view_proj: mat4x4<f32>,
    camera_pos: vec3<f32>,
    time: f32,
    screen_width: f32,
    screen_height: f32,
    ambient: f32,
    light_count: u32,
    shadow_map_size: f32,
    cluster_z_near: f32,
    cluster_z_far: f32,
    cluster_log_ratio: f32,
    cluster_x: u32,
    cluster_y: u32,
    cluster_z: u32,
    orthographic: u32, // 1 = the camera's depth is even, not a perspective's
};

struct GpuLight {
    direction_kind: vec4<f32>,  // xyz=dir, w=kind (0=dir, 1=point, 2=spot)
    color_intensity: vec4<f32>, // xyz=color, w=intensity
    position_range: vec4<f32>,  // xyz=pos, w=range
    params: vec4<f32>,          // x=inner_cone, y=outer_cone, z=cast_shadows
};

struct ClusterOffset {
    offset: u32,
    count: u32,
};

// Shadow data — the sun's cascade, which lights own a cubemap, and the spot
// maps. Mirrors `GpuShadowData` in gpu/shadow_system.zig byte for byte.
const MAX_SHADOW_LIGHTS: u32 = 8u;
const MAX_SPOT_SHADOWS: u32 = 8u;
// Near plane of a point light's cubemap faces; matches constants.POINT_SHADOW_NEAR.
const POINT_SHADOW_NEAR: f32 = 0.1;

struct ShadowData {
    sun_view_proj: mat4x4<f32>,
    // Side of one shadow texel in world metres (the normal-offset unit).
    sun_texel_world: f32,
    // far - near of the sun's orthographic box, in metres: turns a world-space bias
    // into the NDC depth units the comparison sampler works in.
    sun_depth_range: f32,
    // 1 when the sun's map holds this frame's depth.
    sun_enabled: u32,
    local_shadow_count: u32,
    // 8 u32 each, packed as vec4s: uniform arrays need a 16-byte stride.
    light_indices: array<vec4<u32>, 2>,  // which light index casts shadow i
    // Spot lights with a map this frame (docs/RENDERING.md -> "Spot lights").
    spot_count: u32,
    // How many layers of sun_shadow_map hold a cascade (docs/RENDERING.md -> "Cascades").
    cascade_count: u32,
    // The blend band, as a fraction of each cascade.
    cascade_blend: f32,
    // The sun's penumbra per metre past a caster (0 = the fixed filter).
    sun_penumbra: f32,
    spot_indices: array<vec4<u32>, 2>,   // which light index owns spot map i
    spot_view_proj: array<mat4x4<f32>, 8>,
    // .x the light's radius (0 = hard), .y near, .z far, .w tan(half the field of view).
    spot_params: array<vec4<f32>, 8>,
    // Where each cascade ends, metres ahead of the camera.
    cascade_splits: vec4<f32>,
    // .xyz the camera's forward axis: view depth = dot(p - camera, forward).
    // .w how many taps a soft shadow's filter takes (`pcss_filter_taps`).
    camera_forward: vec4<f32>,
    cascade_view_proj: array<mat4x4<f32>, 4>,
    // .x texel_world, .y depth_range, .z window_world (the map's side in metres).
    cascade_params: array<vec4<f32>, 4>,
};

@group(0) @binding(0) var<uniform> scene: SceneUniforms;
@group(0) @binding(1) var<storage, read> lights: array<GpuLight>;
@group(0) @binding(2) var<storage, read> cluster_light_indices: array<u32>;
@group(0) @binding(3) var<storage, read> cluster_offsets: array<ClusterOffset>;
@group(0) @binding(4) var<uniform> shadow_data: ShadowData;
@group(0) @binding(5) var sun_shadow_map: texture_depth_2d_array;
@group(0) @binding(6) var point_shadow_maps: texture_depth_cube_array;
@group(0) @binding(7) var shadow_sampler: sampler_comparison;

// The scene's Environment (docs/RENDERING.md → "Environment"): the sky, the
// light it throws and the fog. Mirrors `environment/uniforms.zig`'s
// `EnvUniforms` byte for byte (400 bytes). ALL ZERO means the scene has no
// Environment, and every shader keeps the path it had before one existed.
struct EnvUniforms {
    inv_view_proj: mat4x4<f32>,
    // .rgb radiance x sky_intensity; .w the sky kind: 0 none, 1 analytic, 2 HDRI.
    sky_zenith: vec4<f32>,
    sky_horizon: vec4<f32>,
    sky_ground: vec4<f32>,
    // .xy cos/sin of the HDRI yaw, .z sky_intensity, .w the specular chain's last mip.
    rotation: vec4<f32>,
    // .x 1 = image-based lighting, .y ambient scale, .z reflection scale,
    // .w sun shadow filter (0 the 3x3 tent, 1 one tap).
    lighting: vec4<f32>,
    // .rgb fog radiance, .w mode: 0 none, 1 linear, 2 exponential.
    fog_color: vec4<f32>,
    // .x start, .y end, .z density, .w height falloff.
    fog_params: vec4<f32>,
    // .x the fog's reference height.
    fog_params2: vec4<f32>,
    // Irradiance / pi as nine SH coefficients, x sky_intensity.
    sh: array<vec4<f32>, 9>,
    // The atmosphere sky (sky kind 3, environment/atmosphere.zig): .xyz the
    // camera relative to the planet's centre, .w the ground radius.
    atmosphere_camera: vec4<f32>,
    // .x the top of the air's radius, .y the sun's intensity, .z the Rayleigh
    // and .w the Mie scale height.
    atmosphere_shape: vec4<f32>,
    // .rgb Rayleigh scattering per metre at the ground, .w Mie.
    atmosphere_scatter: vec4<f32>,
    // .xyz the unit vector toward the sun.
    sun: vec4<f32>,
    // The light probes (light_probes.wgsl), read by nothing while they are off.
    // A level each: .xyz the grid's number of its lowest probe, .w metres
    // between two.
    probe_levels: array<vec4<f32>, 5>,
    // .xyz probes along a level's sides, .w how many levels.
    probe_size: vec4<f32>,
    // .x 1 = env_specular is a picture of this very place (a reflection
    // probe's), .yz one texel of the probes' texture.
    probe_flags: vec4<f32>,
    // The part of each level surfaces ask: .xyz its middle, .w how far it has
    // drawn in from the level's edges, 0 to 1.
    probe_bands: array<vec4<f32>, 5>,
    // .xyz where the levels' grids begin: not at the world's zero once its
    // origin has moved.
    probe_origin: vec4<f32>,
};

@group(0) @binding(8) var<uniform> env: EnvUniforms;
// The prefiltered sky, equirectangular, roughness 0..1 across its mips.
@group(0) @binding(9) var env_specular: texture_2d<f32>;
// An HDRI sky as the background shows it (1x1 black for an analytic sky).
@group(0) @binding(10) var env_background: texture_2d<f32>;
// The split sum's scale/bias table, u = N.V, v = roughness. With the light
// probes on it is their texture, and the table its corner (light_probes.wgsl).
@group(0) @binding(11) var env_brdf_lut: texture_2d<f32>;
// Repeat around, clamp top and bottom, trilinear.
@group(0) @binding(12) var env_sampler: sampler;
// One layer per budgeted spot light (a 1x1 placeholder until a spot casts).
@group(0) @binding(13) var spot_shadow_maps: texture_depth_2d_array;

// The frame's style buffer (docs/RENDERING.md -> "Toon shading", "Anime face
// shading"): one entry per toon or face-shaded surface, read by `pbr.wgsl`
// through the instance's `flags.w`. Entry 0 is PBR and never read. Mirrors
// `gpu/gpu_types.zig`'s `StyleParams` byte for byte (128 bytes).
struct StyleParams {
    // .x band count (1-4), .y 1 = toon, .z 1 = face shading, .w 1 = a ramp is bound.
    kind: vec4<f32>,
    // Where each band begins on the half-Lambert scale.
    thresholds: vec4<f32>,
    // Each band's edge softness.
    softness: vec4<f32>,
    // .rgb the shadow side's tint, .w the rim width.
    shadow_tint: vec4<f32>,
    // .rgb the rim colour, .w the specular dot's size.
    rim: vec4<f32>,
    // .x the specular dot's sharpness, .y the face shadow's softness.
    specular: vec4<f32>,
    // .xyz the head's forward axis (+Z of the head, the way a glTF model faces).
    face_forward: vec4<f32>,
    // .xyz the head's +X axis, along which the face-shadow map's u runs.
    face_side: vec4<f32>,
};
@group(0) @binding(14) var<storage, read> styles: array<StyleParams>;

// The instance's `flags.x` packs two things (gpu/occluder_fade.zig's
// `packFlag`): bit 0 whether it receives shadows, bits 1-8 the share of its
// pixels the occluder fade removes (docs/RENDERING.md -> "Fading what is in
// the way"), and bit 13 that they are the OTHER pixels of the screen door: a
// detail level coming in (docs/ASSETS.md -> "Detail levels"), a fade below 0.
// Whole numbers in a float: an instance nothing fades carries the
// 0 or 1 it always did, and these return exactly that and 0.
fn flags_receive_shadows(packed: f32) -> f32 {
    let bits = u32(max(packed, 0.0) + 0.5);
    return f32(bits & 1u);
}

fn flags_fade(packed: f32) -> f32 {
    let bits = u32(max(packed, 0.0) + 0.5);
    let share = f32((bits >> 1u) & 255u) / 255.0;
    return select(share, -share, (bits & 8192u) != 0u);
}

// A normal map's texel as a direction. One kept as x and y alone (BC5) reads
// blue as 0, and its z follows from them.
fn texel_normal(texel: vec3<f32>) -> vec3<f32> {
    let normal = texel * 2.0 - 1.0;
    if (texel.z > 0.0) {
        return normal;
    }
    return vec3<f32>(normal.xy, sqrt(max(1.0 - dot(normal.xy, normal.xy), 0.0)));
}

// The material maps the second UV layout lays out (`UV1_*` in pbr.wgsl).
fn flags_second_uv(packed: f32) -> f32 {
    let bits = u32(max(packed, 0.0) + 0.5);
    return f32((bits >> 9u) & 15u);
}

// The screen door the occluder fade draws through: a 4x4 ordered (Bayer)
// threshold per pixel, (0.5 .. 15.5) / 16. A fragment whose fade is above
// its pixel's threshold is discarded, so a fade of 0.75 removes 12 pixels in
// 16 — no blending, no sorting, the depth and the shadow of what is left
// exactly as before.
fn occluder_dither_threshold(pixel: vec2<f32>) -> f32 {
    var bayer = array<u32, 16>(0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u);
    let x = u32(max(pixel.x, 0.0)) & 3u;
    let y = u32(max(pixel.y, 0.0)) & 3u;
    return (f32(bayer[y * 4u + x]) + 0.5) / 16.0;
}

// Whether this pixel is one a fade removes. Two meshes at `s` and `s - 1`
// share the pixels between them, every one drawn by exactly one.
fn faded_out(fade: f32, pixel: vec2<f32>) -> bool {
    if (fade == 0.0) {
        return false;
    }
    let threshold = occluder_dither_threshold(pixel);
    if (fade > 0.0) {
        return threshold < fade;
    }
    return threshold >= 1.0 + fade;
}
