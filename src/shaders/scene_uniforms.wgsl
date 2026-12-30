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
    // How many levels sharper a texture is read (docs/RENDERING.md -> "Render
    // scale"): 0, or less when the scene is drawn smaller than it is shown.
    mip_bias: f32,
    // The same for a read with gradients of its own, which it multiplies: 1, or less.
    gradient_scale: f32,
    pad0: f32,
    pad1: f32,
};

struct GpuLight {
    direction_kind: vec4<f32>,  // xyz=dir, w=kind (0=dir, 1=point, 2=spot)
    color_intensity: vec4<f32>, // xyz=color, w=intensity
    position_range: vec4<f32>,  // xyz=pos, w=range
    params: vec4<f32>,          // x=inner_cone, y=outer_cone, z=cast_shadows (1 + its number, or less than 1: `lamp_number`)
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
    // Half of the sun's penumbra per metre past a caster (0 = the fixed filter).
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
    // .x texel_world, .y depth_range, .z window_world (the map's side in metres), .w where in
    // `cluster_offsets` the blocks of the map begin (gpu/sun_blocks.zig), 0 = nobody made them.
    cascade_params: array<vec4<f32>, 4>,
    // .xy where in its layer a cascade's first corner is, as a part of the layer: a kept map
    // goes round at its edges (docs/RENDERING.md -> "Kept shadow maps"). .z of the first: 1 in a
    // project whose shadows meet what throws them (`shadows_meet`), .w where the sun's does (`sun_shadow_meets`).
    cascade_offsets: array<vec4<f32>, 4>,
    // Last layer of the spot array. Zero unless the sun has a clipped map.
    under_view_proj: array<mat4x4<f32>, 4>,
    under_fade: array<vec4<f32>, 4>,
};

@group(0) @binding(0) var<uniform> scene: SceneUniforms;

/// The unit vector from `at` to the eye: a camera without perspective looks the same way
/// everywhere. Whatever turns to the eye or shines asks here, and not `camera_pos`.
fn scene_to_eye(at: vec3<f32>) -> vec3<f32> {
    if (scene.orthographic == 1u) {
        return -normalize(vec3<f32>(scene.view_proj[0].z, scene.view_proj[1].z, scene.view_proj[2].z));
    }
    return normalize(scene.camera_pos - at);
}
@group(0) @binding(1) var<storage, read> lights: array<GpuLight>;
@group(0) @binding(2) var<storage, read> cluster_light_indices: array<u32>;
// Behind the clusters lie the blocks of a soft sun's map, two floats each (`sun_around` in pbr.wgsl).
@group(0) @binding(3) var<storage, read> cluster_offsets: array<ClusterOffset>;
@group(0) @binding(4) var<uniform> shadow_data: ShadowData;

/// The numbers of a cascade of the sun's map: a texel's width in metres, how deep the map is, how wide, and where its blocks begin
/// (gpu/sun_blocks.zig; 0: none). ⚠ What reads `sun_shadow_map` itself takes them from here: for hair that map is another
/// (`gpu/fur_pipeline.zig`).
fn cascade_params(index: u32) -> vec4<f32> {
    return shadow_data.cascade_params[index];
}
@group(0) @binding(5) var sun_shadow_map: texture_depth_2d_array;
@group(0) @binding(6) var point_shadow_maps: texture_depth_cube_array;
@group(0) @binding(7) var shadow_sampler: sampler_comparison;
// The same, going round at the edges: the sun's map.
@group(0) @binding(15) var shadow_wrap_sampler: sampler_comparison;

// Whether shadows meet what throws them (`shadows_meet_casters` in project/behaviour.zig): the sun's map is
// asked beside the surface (sun_meets.wgsl), a lamp's with a bias in metres.
fn shadows_meet() -> bool {
    return shadow_data.cascade_offsets[0].z > 0.0;
}

// The sun's own: in coarse maps a wide sun's is found with 1.0's bias (`SunSettings.sunMeets`).
fn sun_shadow_meets() -> bool {
    return shadow_data.cascade_offsets[0].w > 0.0;
}

// How much nearer to a lamp a point `distance` from it counts in the depth of the lamp's map: by `metres`,
// or by 1.0's `old`. That is a step of the map's own depth, which is no line: 18 cm three metres from a
// lamp and 2.9 m at twelve, and through so thick a wall it shone.
fn lamp_shadow_bias(old: f32, metres: f32, near: f32, far: f32, distance: f32) -> f32 {
    return select(old, metres * near * far / (distance * distance * (far - near)), shadows_meet());
}

// Where the maps of up to 64 lamps and spots lie in `spot_shadow_maps`, when a
// scene asks for more than eight of each (docs/RENDERING.md -> "More lights with
// shadows"). Mirrors `GpuAtlas` in gpu/shadow_atlas.zig byte for byte.
struct ShadowAtlasLight {
    // A spot's own.
    view_proj: mat4x4<f32>,
    // Near, far, the tangent of half its angle, its radius.
    lens: vec4<f32>,
    // xyz=where it was when its maps were drawn, w=how far from the maps before to those of now
    position_blend: vec4<f32>,
    // A map a face, one for a spot: x and y in cells of 64 texels, page, side.
    // x=towards +, y=towards - of the X, the Y or the Z axis; z, w=those before.
    maps: array<vec4<u32>, 3>,
};
struct ShadowAtlas {
    head: vec4<u32>,  // x=1 when there is one
    // By a light's number its entry and one, a byte each.
    owners: array<vec4<u32>, 64>,
    lights: array<ShadowAtlasLight, 64>,
};
@group(0) @binding(16) var<uniform> shadow_atlas: ShadowAtlas;

/// The atlas's entry for a light, or -1 when it has none.
fn shadow_atlas_entry(light_idx: u32) -> i32 {
    if (shadow_atlas.head.x == 0u || light_idx >= 1024u) {
        return -1;
    }
    let four = shadow_atlas.owners[light_idx >> 4u][(light_idx >> 2u) & 3u];
    return i32((four >> ((light_idx & 3u) * 8u)) & 255u) - 1;
}

/// Where a point is in one of a light's maps.
struct ShadowAtlasAt {
    uv: vec2<f32>,  // in the map, 0 to 1
    // Along the map's own axis, in metres; 0 where the map says nothing.
    distance: f32,
    page: i32,
    // The map's corner and its side, as parts of the page.
    place: vec3<f32>,
};

/// Where `position` is in the maps of `entry`, those of now or those before. A
/// lamp's face is looked up as a spot of 90 degrees. What is put off keeps the
/// place its maps were drawn from.
///
/// The face and the way across it are chosen, not branched to, and no lane is
/// picked by a running number: Direct3D 12's FXC takes long over either
/// (docs/RENDERING.md -> "What a lit pixel costs").
fn shadow_atlas_at(entry: i32, latest: bool, spot: bool, position: vec3<f32>) -> ShadowAtlasAt {
    let lens = shadow_atlas.lights[entry].lens;
    var across: vec2<f32>;
    var distance: f32;
    var axis = 0u;
    var behind = false;
    if (spot) {
        let clip = shadow_atlas.lights[entry].view_proj * vec4<f32>(position, 1.0);
        across = vec2<f32>(clip.x, -clip.y);
        distance = clip.w;
    } else {
        // The cube face it goes through.
        let to = position - shadow_atlas.lights[entry].position_blend.xyz;
        let size = abs(to);
        let by_x = size.x >= size.y && size.x >= size.z;
        let by_y = !by_x && size.y >= size.z;
        let along = select(select(to.z, to.y, by_y), to.x, by_x);
        let turn = select(-1.0, 1.0, along > 0.0);
        across = select(select(vec2<f32>(to.x * turn, -to.y), vec2<f32>(to.x, to.z * turn), by_y), vec2<f32>(-to.z * turn, -to.y), by_x);
        distance = abs(along);
        axis = select(select(2u, 1u, by_y), 0u, by_x);
        behind = along <= 0.0;
    }
    let row = shadow_atlas.lights[entry].maps[axis];
    let pair = select(row.zw, row.xy, latest);
    let packed = select(pair.x, pair.y, behind);
    var at: ShadowAtlasAt;
    at.uv = across / max(distance, lens.x) * 0.5 + 0.5;
    at.page = i32((packed >> 16u) & 255u);
    at.place = vec3<f32>(vec3<u32>(packed, packed >> 8u, packed >> 24u) & vec3<u32>(255u)) * 64.0 / f32(textureDimensions(spot_shadow_maps).x);
    let inside = (packed >> 24u) != 0u && distance > lens.x && distance < lens.y && all(abs(at.uv - 0.5) <= vec2<f32>(0.5));
    at.distance = select(0.0, distance, inside);
    return at;
}

/// One hardware-filtered comparison in the map at `place`; past its edge the
/// edge goes on, or a neighbour's shadow would come in.
fn shadow_atlas_tap(at: vec2<f32>, place: vec3<f32>, page: i32, compare_depth: f32) -> f32 {
    let half_texel = 0.5 / (place.z * f32(textureDimensions(spot_shadow_maps).x));
    let inside = clamp(at, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel));
    return textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, place.xy + inside * place.z, page, compare_depth);
}

// The scene's Environment (docs/RENDERING.md → "Environment"): the sky, the
// light it throws and the fog. Mirrors `environment/uniforms.zig`'s
// `EnvUniforms` byte for byte (768 bytes). ALL ZERO means the scene has no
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
    // .x the fog's reference height, .y the share of the full sky's haze that a
    // closed layer of clouds leaves without light, .z the weather's haze between
    // the ground and the sky straight up, .w `clouds_under`'s.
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
    // The air (environment/air.zig's `Lookup`): .x 1 = there is air, .y the
    // grid's reach, .z its slices, .w the atlas's columns.
    air_grid: vec4<f32>,
    // .xy a slice's size in the atlas, in texels.
    air_tile: vec4<f32>,
    // .xyz the camera's forward axis, .w the anisotropy.
    air_forward: vec4<f32>,
    // .x density, .y height, .z falloff, .w how far a ray to the sky goes.
    air_medium: vec4<f32>,
    // .rgb the ambient light the air shows past the grid.
    air_ambient: vec4<f32>,
    // .xyz toward the sun; .rgb its light in the air.
    air_sun: vec4<f32>,
    air_sun_color: vec4<f32>,
    // The full sky (environment/sky_model.zig's `Lookup`): .x 1 = on, .y its
    // first row in the atlas, .z how far its haze reaches, .w how strong it is.
    sky_model: vec4<f32>,
    // .rgb ozone's absorption, .w the height it is thickest at.
    sky_ozone: vec4<f32>,
    // .xyz toward the moon, .w its light.
    sky_moon: vec4<f32>,
    // .x half the discs' width, .y the stars', .z the moon's face's brightness,
    // .w how much brighter the sun is made once it has set.
    sky_disc: vec4<f32>,
    // .xy cos/sin of the stars' turn, .zw of their axis's lean.
    sky_stars: vec4<f32>,
    // The clouds (environment/clouds.zig's `Lookup`): .x how high the pattern
    // has to be for one to stand there, .y their kind, .z how dark their shadow
    // is, .w how much a metre of one takes away; 0 = there are none.
    clouds_cover: vec4<f32>,
    // .x bottom and .y top over the ground, .z the high thin ones, .w detail.
    clouds_layer: vec4<f32>,
    // .xy how far the pattern has moved, .z its seed, .w metres of the scene
    // that one of the pattern's stands for.
    clouds_moved: vec4<f32>,
    // .xyz the planet's centre, .w its radius; 0 = flat ground, .y high.
    clouds_planet: vec4<f32>,
    // What the weather leaves on every surface (docs/RENDERING.md -> "Wet and
    // snowed-on ground"): .x how wet, .y how much of the ground snow hides, .z
    // how much rain draws rings, .w their clock in seconds. All 0 is no weather.
    wet_state: vec4<f32>,
    // The map from above: metres along its u, its v and over its middle, each
    // `dot(axis.xyz, point) + axis.w`.
    wet_map_u: vec4<f32>,
    wet_map_v: vec4<f32>,
    wet_map_up: vec4<f32>,
    // .x metres along a side, .y how high over its middle it begins, .z how
    // many metres down it sees, .w texels along a side (0: no map).
    wet_map: vec4<f32>,
    // Lightning (docs/RENDERING.md -> "Lightning"): .xyz where in the clouds,
    // .w how much light it sends; 0 = the sky is dark.
    lightning: vec4<f32>,
    // A closed sky from below: .rgb the clouds' own light, .w how much of the
    // sky it takes the place of; 0 = nothing. `fog_params2.w` is how much
    // brighter it is straight up.
    clouds_under: vec4<f32>,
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
    // drawn in from the level's edges, 0 to 1. For who stands the finest has `probe_rest`.
    probe_bands: array<vec4<f32>, 5>,
    // .xyz where the levels' grids begin: not at the world's zero once its
    // origin has moved. .w how much of their light isn't here yet (`probe_lacks`).
    probe_origin: vec4<f32>,
    // The picture of the light that has bounced (light_picture.wgsl), in the probes' texture:
    // .x the row it begins at, .yz the whole picture's sides, .w how many of its pixels a texel
    // is wide and high; 0 = there is none.
    probe_picture: vec4<f32>,
    // The light in the air before that picture (`probe_in_air`), in the same texture: .x the row
    // it begins at, .y how many metres away its first cells are, .z how often that doubles from
    // one step to the next, or with .w = 1, where all rays go one way, how many metres more it
    // is; 0 = there is none.
    probe_air: vec4<f32>,
    // .xyz the place the map from above lies around, before a camera without perspective.
    rain_around: vec4<f32>,
    // What toon surfaces ask the probes, as a picture below the light in the air, `probe_air` (gpu/light_picture.zig): .x the
    // row it begins at, 0 = there is none, .y how many pixels a texel of it is wide and high. And for whoever asks
    // the probes himself as well: .z the brightest that one may say it is around, .w how many times four numbers
    // the scene's lamps have (`lamp_number`).
    probe_toon: vec4<f32>,
    // The part of the finest level surfaces ask for who stands: .xyz its middle.
    probe_rest: vec4<f32>,
    // .xyz how far that reaches from there, in the level's steps, .w 0 for who stands and 1 for who walks.
    probe_reach: vec4<f32>,
    // The part of it for who walks: .xyz its middle, and how far it reaches from there.
    probe_walk: vec4<f32>,
    probe_walk_reach: vec4<f32>,
};

@group(0) @binding(8) var<uniform> env: EnvUniforms;
// The prefiltered sky, equirectangular, roughness 0..1 across its mips.
@group(0) @binding(9) var env_specular: texture_2d<f32>;
// An HDRI sky as the background shows it (1x1 black for an analytic sky) - or,
// while there is air, its atlas (`air_at`): only the sky ever shows the HDRI,
// and then a pass of its own does (`sky_air.wgsl`).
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

// The instance's `flags.x` packs these (gpu/occluder_fade.zig's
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

// The material maps the second UV layout lays out (`UV1_*` in pbr.wgsl), and
// from bit 4 on how much of the weather the material turns away, in 127ths
// (`env_weather_share`): bits 9-12 and 14-20 of the lane. 0 for a material
// with neither, as it always was.
fn flags_second_uv(packed: f32) -> f32 {
    let bits = u32(max(packed, 0.0) + 0.5);
    return f32(((bits >> 9u) & 15u) | (((bits >> 14u) & 127u) << 4u));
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
