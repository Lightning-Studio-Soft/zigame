// Clustered Forward PBR fragment shader.
// Cook-Torrance GGX specular + Lambertian diffuse.
// Matches shading model: metallic/roughness workflow, energy conservation,
// distance attenuation, and ACES filmic tone mapping.
// Shadows: one orthographic cascade for the sun, cubemaps for point lights,
// one perspective map per spot light.

const PI: f32 = 3.14159265359;

// ─── Material (group 1) ─────────────────────────────────────────────────────
// The maps of one material, all read through one sampler. Base colour and
// emissive are sRGB views (the hardware decodes to linear on sample); the
// metallic-roughness, normal and occlusion maps are linear views because they
// hold numbers, not colours. A slot a material does not use binds the pipeline's 1×1 fallback
// (white, or the flat normal), so every multiply below is a no-op by default.

@group(1) @binding(0) var base_color_texture: texture_2d<f32>;
@group(1) @binding(1) var material_sampler: sampler;
@group(1) @binding(2) var metallic_roughness_texture: texture_2d<f32>;
@group(1) @binding(3) var normal_map_texture: texture_2d<f32>;
@group(1) @binding(4) var emissive_texture: texture_2d<f32>;
// Phase 22 (docs/RENDERING.md -> "Toon shading", "Anime face shading"): a toon
// material's ramp (sampled across u by the light value; 1x1 white when none)
// and a face's SDF shadow map (1x1 white when none). Both are read with an
// explicit level, so the toon path may sample them inside its light loop.
@group(1) @binding(5) var ramp_texture: texture_2d<f32>;
@group(1) @binding(6) var face_shadow_texture: texture_2d<f32>;
// The occlusion, when it is a picture of its own (`LIT_OCCLUSION_MAP`).
@group(1) @binding(7) var occlusion_texture: texture_2d<f32>;

// ─── Shadow Sampling ────────────────────────────────────────────────────────
// Tuning for the sun's depth comparison. Only this file reads them; the geometry
// of the cascade itself is in gpu/constants.zig.

// Constant depth bias in metres, scaled into NDC with the cascade's depth range.
const SUN_DEPTH_BIAS: f32 = 0.02;
// Extra bias in metres at grazing incidence, multiplied by (1 - N·L).
const SUN_SLOPE_BIAS: f32 = 0.35;
// How many shadow texels a receiver is pushed along its normal before comparing.
const SUN_NORMAL_OFFSET_TEXELS: f32 = 1.5;
// Depth bias of a point light's cubemap comparison, in NDC units.
const POINT_DEPTH_BIAS: f32 = 0.002;

// The tent filter's reach, in shadow texels either side of the fragment: the
// 3x3 every PBR surface has always used, and the 5x5 a toon surface uses. A
// toon surface sharpens its filtered shadow into an edge (`toon_shadow`), and
// sharpening a 3x3 tent brings back the map's texel steps; a 5x5 tent halves
// how far its edge wanders across a texel (docs/RENDERING.md -> "Toon shading").
const SHADOW_TENT_PBR: i32 = 1;
const SHADOW_TENT_TOON: i32 = 2;

// Toon and face shading are in this pipeline (`LitVariant.toon` in
// gpu/forward_pipeline.zig). Code a frame has no use for still costs every
// pixel its registers, so a frame with no toon material is drawn by a pipeline
// without them (docs/RENDERING.md -> "What a lit pixel costs").
override LIT_TOON: bool = true;

// This pipeline may throw a pixel away: the alpha test and the occluder fade
// (`LitVariant.holes`). A shader with a `discard` in it holds its pixel's depth
// back until it has run, even where nothing is ever thrown away, so a draw
// with neither goes without.
override LIT_HOLES: bool = true;

// The same for what few models have. Some maps are laid out by a second UV
// layout: `in.pbr.w` says which of the maps below. Off, no pixel asks.
override LIT_UV1: bool = false;
const UV1_SURFACE: u32 = 1u;
const UV1_NORMAL: u32 = 2u;
const UV1_EMISSIVE: u32 = 4u;
const UV1_OCCLUSION: u32 = 8u;

// The occlusion is a texture of its own rather than the red channel of the
// metallic-roughness one.
override LIT_OCCLUSION_MAP: bool = false;

// The scene's sun has a size (`LitVariant.soft_sun`): `sun_pcss` asks the blocks of its map before it
// reads the map. Without, the shader holds nothing of them, and draws the same picture.
override LIT_SOFT_SUN: bool = false;

/// One axis of the tent: where the hardware-filtered taps go and what each
/// weighs. A tent of comparisons `radius` texels either side, every one of them
/// bilinear, gives the texels along an axis the weights 1-s, 2-s, 1+s, s
/// (radius 1) or 1-s, 2-s, 3-s, 2+s, 1+s, s (radius 2), `s` being how far the
/// point is past a texel's middle. One bilinear tap between two texels, nearer
/// the heavier, reads both at once: 2 taps an axis for the three, 3 for the
/// five, and the same sum (docs/RENDERING.md -> "What a lit pixel costs").
struct TentAxis {
    /// In map coordinates, 0 to 1.
    taps: vec3<f32>,
    weights: vec3<f32>,
};

fn tent_axis(coordinate: f32, map_size: f32, radius: i32) -> TentAxis {
    let position = coordinate * map_size - 0.5;
    let texel = floor(position);
    let s = position - texel;
    let first = 3.0 - 2.0 * s;
    let last = 1.0 + 2.0 * s;
    // ⚠ One way out, not a `return` for each reach: with two, Direct3D 12's old
    // compiler (FXC) gave back a value nobody had set for all that a soft sun
    // shone on, black or random, and no error. The soft sun's tests in
    // sun_meets_render_tests.zig see it on Windows.
    var taps = vec3<f32>(texel - 1.0 + (2.0 - s) / first, texel + 1.0 + s / last, texel);
    var weights = vec3<f32>(first, last, 0.0) / 4.0;
    if (radius > 1) {
        taps = vec3<f32>(texel - 2.0 + (2.0 - s) / first, texel + (2.0 + s) / 5.0, texel + 2.0 + s / last);
        weights = vec3<f32>(first, 5.0, last) / 9.0;
    }
    return TentAxis((taps + 0.5) / map_size, weights);
}

/// One hardware-filtered comparison in the sun's map: 1 is lit. `at` is in the
/// cascade's own window; past its edge the edge goes on, as with a sampler that
/// clamps, and where the window lies in the layer, the layer goes round.
fn sun_lit(at: vec2<f32>, layer: i32, compare_depth: f32) -> f32 {
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    let inside = clamp(at, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel));
    return textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, inside + shadow_data.cascade_offsets[layer].xy, layer, compare_depth);
}

/// The tent filter over the sun's map, `radius` texels either side of `uv`:
/// four taps for the nine comparisons a PBR surface has always had, nine for a
/// toon surface's twenty-five.
fn sun_tent(uv: vec2<f32>, layer: i32, compare_depth: f32, radius: i32) -> f32 {
    let map_size = f32(textureDimensions(sun_shadow_map).x);
    let u = tent_axis(uv.x, map_size, radius);
    let v = tent_axis(uv.y, map_size, radius);
    // Written out, not looped: a fifth off a frame on an Apple M5, nothing on
    // a Radeon, which unrolls it by itself ("What a lit pixel costs").
    var lit = u.weights.x * v.weights.x * sun_lit(vec2<f32>(u.taps.x, v.taps.x), layer, compare_depth);
    lit = lit + u.weights.y * v.weights.x * sun_lit(vec2<f32>(u.taps.y, v.taps.x), layer, compare_depth);
    lit = lit + u.weights.x * v.weights.y * sun_lit(vec2<f32>(u.taps.x, v.taps.y), layer, compare_depth);
    lit = lit + u.weights.y * v.weights.y * sun_lit(vec2<f32>(u.taps.y, v.taps.y), layer, compare_depth);
    if (radius > 1) {
        lit = lit + u.weights.z * v.weights.x * sun_lit(vec2<f32>(u.taps.z, v.taps.x), layer, compare_depth);
        lit = lit + u.weights.z * v.weights.y * sun_lit(vec2<f32>(u.taps.z, v.taps.y), layer, compare_depth);
        lit = lit + u.weights.x * v.weights.z * sun_lit(vec2<f32>(u.taps.x, v.taps.z), layer, compare_depth);
        lit = lit + u.weights.y * v.weights.z * sun_lit(vec2<f32>(u.taps.y, v.taps.z), layer, compare_depth);
        lit = lit + u.weights.z * v.weights.z * sun_lit(vec2<f32>(u.taps.z, v.taps.z), layer, compare_depth);
    }
    return lit;
}

/// Sample the sun's shadow. Returns 1.0 fully lit, 0.0 fully shadowed.
fn sample_sun_shadow(world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32) -> f32 {
    return sample_sun_shadow_tent(world_pos, normal, n_dot_l, SHADOW_TENT_PBR);
}

/// The tent's reach for a surface of this `style` (`shade_lights`).
fn sun_tent_of(style: f32) -> i32 {
    return select(SHADOW_TENT_PBR, SHADOW_TENT_TOON, LIT_TOON && u32(style + 0.5) > 0u);
}

/// `sample_sun_shadow` with the tent's reach given (`SHADOW_TENT_*`).
///
/// Two to four cascades (docs/RENDERING.md -> "Cascades"): the one the
/// fragment's view depth falls in, faded into the next across the far
/// `cascade_blend` of its range so the split never shows as a seam. The last
/// cascade fades to lit, so the shadow's reach ends softly too.
fn sample_sun_shadow_tent(world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, tent: i32) -> f32 {
    if (shadow_data.sun_enabled == 0u) {
        return 1.0;
    }
    // A pixel that has found it out already (`sun_see`).
    if (sun_seen >= 0.0 && !(LIT_TOON && sun_shades_itself) && !(SUN_ASKS_ELSEWHERE && any(world_pos != sun_normal_place))) {
        return sun_seen;
    }
    // One hard cascade — every scene that does not ask for more — is read
    // whatever the depth, with the bias it has always had (`sample_cascade`).
    let single = shadow_data.cascade_count <= 1u && shadow_data.sun_penumbra <= 0.0;
    var cascades = SunCascades(0u, 1u, 0.0);
    if (!single) {
        cascades = sun_cascades(world_pos);
    }
    // A loop, not two calls: the filter is the biggest thing in this shader,
    // and every call is another copy of it ("What a lit pixel costs").
    // ⚠ Never `lit[i] =` here: NVIDIA's Vulkan driver lost such a write to a
    // vector by a running index, and no sun cast a shadow (an RTX 4080 SUPER,
    // 2026-12-13).
    var here: f32 = 1.0;
    var next: f32 = 1.0;
    for (var i: u32 = 0u; i < cascades.layers; i = i + 1u) {
        let lit = sample_cascade(cascades.index + i, world_pos, normal, n_dot_l, tent, single);
        if (i == 0u) {
            here = lit;
        } else {
            next = lit;
        }
    }
    return mix(here, next, cascades.fade);
}

/// Which cascades of the sun's map a point is read from (`sun_cascades`).
struct SunCascades {
    index: u32,
    /// How many, from `index` on: 0 past them all, where everything is lit.
    layers: u32,
    /// How far into the next one: 0 is this one alone.
    fade: f32,
}

fn sun_cascades(world_pos: vec3<f32>) -> SunCascades {
    let depth = dot(world_pos - scene.camera_pos, shadow_data.camera_forward.xyz);
    let count = min(shadow_data.cascade_count, 4u);
    var index = count;
    for (var i: u32 = 0u; i < count; i = i + 1u) {
        if (depth <= shadow_data.cascade_splits[i]) {
            index = i;
            break;
        }
    }
    // ⚠ One way out: `tent_axis`.
    var found = SunCascades(0u, 0u, 0.0);
    if (index < count) {
        var start: f32 = 0.0;
        if (index > 0u) {
            start = shadow_data.cascade_splits[index - 1u];
        }
        let end = shadow_data.cascade_splits[index];
        let band = shadow_data.cascade_blend * (end - start);
        found = SunCascades(index, 1u, 0.0);
        if (band > 0.0 && depth > end - band) {
            found = SunCascades(index, select(1u, 2u, index + 1u < count), smoothstep(0.0, 1.0, (depth - (end - band)) / band));
        }
    }
    return found;
}

// The cascaded path's bias, in shadow texels of the cascade being read: the
// cascades' texels differ by an order of magnitude, so a bias in metres tuned
// for one would acne the far cascade or float shadows off the near one.
const CASCADE_BIAS_TEXELS: f32 = 1.2;
const CASCADE_SLOPE_BIAS_TEXELS: f32 = 20.0;

/// How many metres nearer to the light than itself a surface is asked for: `slope` is 1 less the cosine of the light's angle.
fn sun_world_bias(texel: f32, slope: f32, single: bool) -> f32 {
    return select(
        texel * (CASCADE_BIAS_TEXELS + CASCADE_SLOPE_BIAS_TEXELS * slope),
        SUN_DEPTH_BIAS + SUN_SLOPE_BIAS * slope,
        single,
    );
}

/// Cascade `index` of the sun's map, with its own normal offset, bias and
/// filter. `single` is the one hard cascade every scene had before cascades
/// existed (it repeats `sun_view_proj`), with its bias in metres.
fn sample_cascade(index: u32, world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, tent: i32, single: bool) -> f32 {
    if (sun_shadow_meets() && !(LIT_TOON && sun_shades_itself)) {
        let own_normal = sun_normal_at(world_pos, normal);
        // Only a game's own shader may ask for a place and not know its normal.
        if (!SUN_ASKS_ELSEWHERE || any(own_normal != vec3<f32>(0.0))) {
            return sun_meets_again(index, world_pos, own_normal, tent);
        }
    }
    let params = cascade_params(index);
    let texel_world = params.x;
    // Push the sample point off the surface along its normal before projecting: the
    // cheapest cure for the self-shadowing stripes a raked light produces.
    // Its world-space distance scales down as the shadow resolution increases.
    let offset_pos = world_pos + normal * (texel_world * SUN_NORMAL_OFFSET_TEXELS);
    let light_clip = shadow_data.cascade_view_proj[index] * vec4<f32>(offset_pos, 1.0);
    let proj_coords = light_clip.xyz / light_clip.w;

    // Convert from NDC [-1,1] to texture coords [0,1]
    let shadow_uv = vec2<f32>(proj_coords.x * 0.5 + 0.5, -proj_coords.y * 0.5 + 0.5);

    // Outside the cascade — or outside its depth range — there is nothing to compare
    // against, so treat the fragment as lit.
    if (shadow_uv.x < 0.0 || shadow_uv.x > 1.0 || shadow_uv.y < 0.0 || shadow_uv.y > 1.0 || proj_coords.z < 0.0 || proj_coords.z > 1.0) {
        return 1.0;
    }

    // Slope-scaled bias in metres, converted to the cascade's NDC depth units.
    let slope = 1.0 - clamp(n_dot_l, 0.0, 1.0);
    let world_bias = sun_world_bias(texel_world, slope, single);
    let compare_depth = proj_coords.z - world_bias / params.y;
    let layer = i32(index);
    if (SUN_GOES_SOFT && shadow_data.sun_penumbra > 0.0) {
        return sun_pcss(layer, shadow_uv, compare_depth, params, shadow_noise(world_pos));
    }
    // `shadow_quality = low` (docs/RENDERING.md → "Environment"): one
    // hardware-filtered comparison instead of the tent. 0 without an
    // Environment, so every older scene keeps the tent below.
    if (env.lighting.w > 0.5) {
        return sun_lit(shadow_uv, layer, compare_depth);
    }
    // Separable tent PCF: the centre carries more weight than the edges,
    // smoothing the shadow map's steps.
    return sun_tent(shadow_uv, layer, compare_depth, tent);
}

// ─── Contact-hardening shadows (PCSS) ─────────────────────────────────────
// docs/RENDERING.md -> "Soft shadows": find the average depth of what blocks
// the light around the receiver, turn the gap between blocker and receiver
// into a penumbra width, and filter that wide. Vogel-disk taps, rotated per
// point so the few taps band into noise instead of rings.

//
// ⚠ How many taps comes from the uniform (`camera_forward.w`: 32 to filter,
// half of them to find the blockers), never from a constant. A driver unrolls
// a loop whose count it knows, at every place the function is inlined: that
// made the lit shader 8,700 instructions with 496 texture reads and three
// times the registers, and every pixel paid for them with no soft light in
// the scene (docs/RENDERING.md -> "What a lit pixel costs").
fn pcss_filter_taps() -> u32 {
    return u32(shadow_data.camera_forward.w);
}
// The widest search and filter, in shadow-map texels either way.
const PCSS_MAX_TEXELS: f32 = 64.0;

/// Tap `index` of `count` on a unit Vogel disk, turned by `phi`.
fn vogel_disk(index: u32, count: u32, phi: f32) -> vec2<f32> {
    let radius = sqrt((f32(index) + 0.5) / f32(count));
    let theta = f32(index) * 2.39996323 + phi;
    return vec2<f32>(cos(theta), sin(theta)) * radius;
}

/// A stable angle per world point, for the tap rotation.
fn shadow_noise(point: vec3<f32>) -> f32 {
    return fract(sin(dot(point, vec3<f32>(12.9898, 78.233, 37.719))) * 43758.5453) * 6.2831853;
}

/// PCSS in a spot's (perspective) map: a light disc of `radius` metres, the
/// similar-triangles penumbra `radius (receiver - blocker) / blocker`, and the
/// map's width at the receiver's distance to turn metres into UV.
fn spot_pcss(spot_index: i32, uv: vec2<f32>, compare_depth: f32, receiver: f32, params: vec4<f32>, phi: f32) -> f32 {
    let map_size = f32(textureDimensions(spot_shadow_maps).x);
    let texel_uv = 1.0 / map_size;
    let radius = params.x;
    let near = params.y;
    let far = params.z;
    let width_per_metre = 2.0 * params.w;
    // The light's disc seen through the receiver, at the near plane.
    let search_uv = clamp(radius * (receiver - near) / (receiver * width_per_metre * near), texel_uv, PCSS_MAX_TEXELS * texel_uv);
    let filter_taps = pcss_filter_taps();
    let blocker_taps = filter_taps / 2u;
    var blocker_sum: f32 = 0.0;
    var blockers: f32 = 0.0;
    for (var i: u32 = 0u; i < blocker_taps; i = i + 1u) {
        let tap = uv + vogel_disk(i, blocker_taps, phi) * search_uv;
        let coords = clamp(vec2<i32>(tap * map_size), vec2<i32>(0), vec2<i32>(i32(map_size) - 1));
        let depth = textureLoad(spot_shadow_maps, coords, spot_index, 0);
        if (depth < compare_depth) {
            // Back to metres along the axis before averaging.
            blocker_sum = blocker_sum + near * far / (far - depth * (far - near));
            blockers = blockers + 1.0;
        }
    }
    if (blockers < 0.5) {
        return 1.0;
    }
    let blocker = max(blocker_sum / blockers, near);
    let penumbra = radius * max(receiver - blocker, 0.0) / blocker;
    let filter_uv = clamp(penumbra / (receiver * width_per_metre), texel_uv, PCSS_MAX_TEXELS * texel_uv);
    var lit: f32 = 0.0;
    for (var i: u32 = 0u; i < filter_taps; i = i + 1u) {
        let tap = uv + vogel_disk(i, filter_taps, phi) * filter_uv;
        lit = lit + textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, tap, spot_index, compare_depth);
    }
    return lit / f32(filter_taps);
}

/// How wide a texel of a point light's cubemap is where `world_pos` lies, in metres.
fn point_shadow_texel(world_pos: vec3<f32>, light_pos: vec3<f32>) -> f32 {
    let away = abs(world_pos - light_pos);
    return 2.0 * max(max(away.x, away.y), away.z) / f32(textureDimensions(point_shadow_maps).x);
}

/// Sample a point light's cubemap shadow. Returns 1.0 if lit, 0.0 if in shadow. For who doesn't know which way the surface
/// looks, so its margin is that of one the light falls on far aslant.
fn sample_point_shadow(world_pos: vec3<f32>, light_pos: vec3<f32>, light_range: f32, shadow_index: i32) -> f32 {
    let world_bias = SPOT_DEPTH_BIAS + point_shadow_texel(world_pos, light_pos) * (SPOT_SLOPE_BIAS_TEXELS + SPOT_NORMAL_OFFSET_TEXELS);
    return sample_point_shadow_beside(world_pos, light_pos, light_range, shadow_index, world_bias);
}

/// The same where shadows meet what throws them, with the offset and the slope of `sample_spot_shadow`.
fn sample_point_shadow_facing(world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, light_pos: vec3<f32>, light_range: f32, shadow_index: i32) -> f32 {
    let texel_world = select(0.0, point_shadow_texel(world_pos, light_pos), shadows_meet());
    let world_bias = SPOT_DEPTH_BIAS + texel_world * SPOT_SLOPE_BIAS_TEXELS * (1.0 - clamp(n_dot_l, 0.0, 1.0));
    return sample_point_shadow_beside(world_pos + normal * (texel_world * SPOT_NORMAL_OFFSET_TEXELS), light_pos, light_range, shadow_index, world_bias);
}

fn sample_point_shadow_beside(world_pos: vec3<f32>, light_pos: vec3<f32>, light_range: f32, shadow_index: i32, world_bias: f32) -> f32 {
    let to_frag = world_pos - light_pos;
    // The cube face that will be sampled looks down its major axis, so the depth the
    // map holds is the perspective encoding of THAT distance, not the radial one.
    let axis_distance = max(max(abs(to_frag.x), abs(to_frag.y)), abs(to_frag.z));
    let far = max(light_range, 0.2);
    if (axis_distance <= POINT_SHADOW_NEAR || axis_distance >= far) {
        return 1.0;
    }
    // Mirrors zmath's perspectiveFovRh (and shadow_system.pointShadowDepth).
    let depth = far * (axis_distance - POINT_SHADOW_NEAR) / (axis_distance * (far - POINT_SHADOW_NEAR));
    let dir = normalize(to_frag);
    return textureSampleCompareLevel(point_shadow_maps, shadow_sampler, dir, shadow_index, depth - lamp_shadow_bias(POINT_DEPTH_BIAS, world_bias, POINT_SHADOW_NEAR, far, axis_distance));
}

// Constant depth bias of a spot light's comparison, in metres at the fragment.
const SPOT_DEPTH_BIAS: f32 = 0.01;
// Extra bias at grazing incidence, in shadow texels, multiplied by (1 - N·L).
const SPOT_SLOPE_BIAS_TEXELS: f32 = 3.0;
// How many spot-map texels a receiver is pushed along its normal.
const SPOT_NORMAL_OFFSET_TEXELS: f32 = 1.5;

/// `sun_lit` in the spots' maps.
fn spot_lit(at: vec2<f32>, spot_index: i32, compare_depth: f32) -> f32 {
    return textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, at, spot_index, compare_depth);
}

/// Sample spot map `spot_index` (docs/RENDERING.md -> "Spot lights"): the same
/// normal offset and 3x3 tent as the sun, with the bias converted into the
/// perspective map's NDC depth at the fragment's own distance.
fn sample_spot_shadow(world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, light_pos: vec3<f32>, spot_index: i32, tent: i32) -> f32 {
    let params = shadow_data.spot_params[spot_index];
    let near = params.y;
    let far = params.z;
    let map_size = f32(textureDimensions(spot_shadow_maps).x);
    // One texel's width at this distance from the light: the offset unit.
    let texel_world = 2.0 * length(world_pos - light_pos) * params.w / map_size;
    let offset_pos = world_pos + normal * (texel_world * SPOT_NORMAL_OFFSET_TEXELS);
    let clip = shadow_data.spot_view_proj[spot_index] * vec4<f32>(offset_pos, 1.0);
    if (clip.w <= near) {
        return 1.0;
    }
    let ndc = clip.xyz / clip.w;
    let uv = vec2<f32>(ndc.x * 0.5 + 0.5, -ndc.y * 0.5 + 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || ndc.z < 0.0 || ndc.z > 1.0) {
        return 1.0;
    }
    // d(ndc)/d(distance) of the perspective encoding is far*near / (z^2 (far - near)).
    let world_bias = SPOT_DEPTH_BIAS + texel_world * SPOT_SLOPE_BIAS_TEXELS * (1.0 - clamp(n_dot_l, 0.0, 1.0));
    let compare_depth = ndc.z - world_bias * far * near / (clip.w * clip.w * (far - near));
    if (params.x > 0.0) {
        return spot_pcss(spot_index, uv, compare_depth, clip.w, params, shadow_noise(world_pos));
    }
    // `sun_tent` over the spots' maps: WGSL passes no texture of another kind.
    let u = tent_axis(uv.x, map_size, tent);
    let v = tent_axis(uv.y, map_size, tent);
    var lit = u.weights.x * v.weights.x * spot_lit(vec2<f32>(u.taps.x, v.taps.x), spot_index, compare_depth);
    lit = lit + u.weights.y * v.weights.x * spot_lit(vec2<f32>(u.taps.y, v.taps.x), spot_index, compare_depth);
    lit = lit + u.weights.x * v.weights.y * spot_lit(vec2<f32>(u.taps.x, v.taps.y), spot_index, compare_depth);
    lit = lit + u.weights.y * v.weights.y * spot_lit(vec2<f32>(u.taps.y, v.taps.y), spot_index, compare_depth);
    if (tent > 1) {
        lit = lit + u.weights.z * v.weights.x * spot_lit(vec2<f32>(u.taps.z, v.taps.x), spot_index, compare_depth);
        lit = lit + u.weights.z * v.weights.y * spot_lit(vec2<f32>(u.taps.z, v.taps.y), spot_index, compare_depth);
        lit = lit + u.weights.x * v.weights.z * spot_lit(vec2<f32>(u.taps.x, v.taps.z), spot_index, compare_depth);
        lit = lit + u.weights.y * v.weights.z * spot_lit(vec2<f32>(u.taps.y, v.taps.z), spot_index, compare_depth);
        lit = lit + u.weights.z * v.weights.z * spot_lit(vec2<f32>(u.taps.z, v.taps.z), spot_index, compare_depth);
    }
    return lit;
}

/// The first of the `count` owners that is this light, or -1: all eight
/// compared at once, a light owns one map at most.
fn owned_map(owners: array<vec4<u32>, 2>, count: u32, light_idx: u32) -> i32 {
    let light = vec4<u32>(light_idx);
    let low = select(vec4<u32>(8u), vec4<u32>(0u, 1u, 2u, 3u), owners[0] == light);
    let high = select(vec4<u32>(8u), vec4<u32>(4u, 5u, 6u, 7u), owners[1] == light);
    let nearest = min(low, high);
    let index = min(min(nearest.x, nearest.y), min(nearest.z, nearest.w));
    return select(-1, i32(index), index < min(count, 8u));
}

/// Which spot map a light owns this frame, or -1.
fn get_spot_shadow_index(light_idx: u32) -> i32 {
    return owned_map(shadow_data.spot_indices, shadow_data.spot_count, light_idx);
}

/// Check if a light index has a shadow map assigned. Returns shadow_index or -1.
fn get_shadow_index_for_light(light_idx: u32) -> i32 {
    return owned_map(shadow_data.light_indices, shadow_data.local_shadow_count, light_idx);
}

/// `spot_pcss` in the map at `place`.
fn shadow_atlas_soft(uv: vec2<f32>, place: vec3<f32>, page: i32, compare_depth: f32, receiver: f32, lens: vec4<f32>, phi: f32) -> f32 {
    let map_size = place.z * f32(textureDimensions(spot_shadow_maps).x);
    let corner = vec2<i32>(round(place.xy * f32(textureDimensions(spot_shadow_maps).x)));
    let texel_uv = 1.0 / map_size;
    let width_per_metre = 2.0 * lens.z;
    let widest = max(min(PCSS_MAX_TEXELS * texel_uv, 0.25), texel_uv);
    let search_uv = clamp(lens.w * (receiver - lens.x) / (receiver * width_per_metre * lens.x), texel_uv, widest);
    let filter_taps = pcss_filter_taps();
    let blocker_taps = filter_taps / 2u;
    var blocker_sum: f32 = 0.0;
    var blockers: f32 = 0.0;
    for (var i: u32 = 0u; i < blocker_taps; i = i + 1u) {
        let tap = uv + vogel_disk(i, blocker_taps, phi) * search_uv;
        let coords = clamp(vec2<i32>(tap * map_size), vec2<i32>(0), vec2<i32>(i32(map_size) - 1));
        let depth = textureLoad(spot_shadow_maps, corner + coords, page, 0);
        if (depth < compare_depth) {
            blocker_sum = blocker_sum + lens.x * lens.y / (lens.y - depth * (lens.y - lens.x));
            blockers = blockers + 1.0;
        }
    }
    if (blockers < 0.5) {
        return 1.0;
    }
    let blocker = max(blocker_sum / blockers, lens.x);
    let penumbra = lens.w * max(receiver - blocker, 0.0) / blocker;
    let filter_uv = clamp(penumbra / (receiver * width_per_metre), texel_uv, widest);
    var lit: f32 = 0.0;
    for (var i: u32 = 0u; i < filter_taps; i = i + 1u) {
        lit = lit + shadow_atlas_tap(uv + vogel_disk(i, filter_taps, phi) * filter_uv, place, page, compare_depth);
    }
    return lit / f32(filter_taps);
}

/// How much of the light of `entry` reaches `world_pos`, by its maps of now or
/// those before.
fn shadow_atlas_map(entry: i32, latest: bool, spot: bool, world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, tent: i32) -> f32 {
    let lens = shadow_atlas.lights[entry].lens;
    let light_pos = shadow_atlas.lights[entry].position_blend.xyz;
    // All of a light's maps are as large as its first.
    let row = shadow_atlas.lights[entry].maps[0];
    let first = select(row.z, row.x, latest);
    let map_size = f32(first >> 24u) * 64.0;
    if (map_size == 0.0) {
        return 1.0;
    }
    let texel_world = 2.0 * length(world_pos - light_pos) * lens.z / map_size;
    let at = shadow_atlas_at(entry, latest, spot, world_pos + normal * (texel_world * SPOT_NORMAL_OFFSET_TEXELS));
    if (at.distance == 0.0) {
        return 1.0;
    }
    let uv = at.uv;
    let place = at.place;
    let page = at.page;
    let distance = at.distance;
    let depth = lens.y * (distance - lens.x) / (distance * (lens.y - lens.x));
    let world_bias = SPOT_DEPTH_BIAS + texel_world * SPOT_SLOPE_BIAS_TEXELS * (1.0 - clamp(n_dot_l, 0.0, 1.0));
    let compare_depth = depth - world_bias * lens.y * lens.x / (distance * distance * (lens.y - lens.x));
    if (lens.w > 0.0) {
        return shadow_atlas_soft(uv, place, page, compare_depth, distance, lens, shadow_noise(world_pos));
    }
    let u = tent_axis(uv.x, map_size, tent);
    let v = tent_axis(uv.y, map_size, tent);
    var lit = u.weights.x * v.weights.x * shadow_atlas_tap(vec2<f32>(u.taps.x, v.taps.x), place, page, compare_depth);
    lit = lit + u.weights.y * v.weights.x * shadow_atlas_tap(vec2<f32>(u.taps.y, v.taps.x), place, page, compare_depth);
    lit = lit + u.weights.x * v.weights.y * shadow_atlas_tap(vec2<f32>(u.taps.x, v.taps.y), place, page, compare_depth);
    lit = lit + u.weights.y * v.weights.y * shadow_atlas_tap(vec2<f32>(u.taps.y, v.taps.y), place, page, compare_depth);
    if (tent > 1) {
        lit = lit + u.weights.z * v.weights.x * shadow_atlas_tap(vec2<f32>(u.taps.z, v.taps.x), place, page, compare_depth);
        lit = lit + u.weights.z * v.weights.y * shadow_atlas_tap(vec2<f32>(u.taps.z, v.taps.y), place, page, compare_depth);
        lit = lit + u.weights.x * v.weights.z * shadow_atlas_tap(vec2<f32>(u.taps.x, v.taps.z), place, page, compare_depth);
        lit = lit + u.weights.y * v.weights.z * shadow_atlas_tap(vec2<f32>(u.taps.y, v.taps.z), place, page, compare_depth);
        lit = lit + u.weights.z * v.weights.z * shadow_atlas_tap(vec2<f32>(u.taps.z, v.taps.z), place, page, compare_depth);
    }
    return lit;
}

/// The same from one size of its maps to the next. A loop, not two calls: every
/// call is another copy of all of it ("What a lit pixel costs").
fn shadow_atlas_lit(entry: i32, spot: bool, world_pos: vec3<f32>, normal: vec3<f32>, n_dot_l: f32, tent: i32) -> f32 {
    let blend = shadow_atlas.lights[entry].position_blend.w;
    let sizes = select(1u, 2u, blend < 1.0);
    var lit: f32 = 1.0;
    for (var i: u32 = 0u; i < sizes; i = i + 1u) {
        let here = shadow_atlas_map(entry, i == 0u, spot, world_pos, normal, n_dot_l, tent);
        if (i == 0u) {
            lit = here;
        } else {
            lit = mix(here, lit, blend);
        }
    }
    return lit;
}

// ─── PBR BRDF Functions ─────────────────────────────────────────────────────

/// GGX/Trowbridge-Reitz Normal Distribution Function.
/// Returns the statistical probability of microfacets aligned with the half vector.
fn distribution_ggx(n_dot_h: f32, roughness: f32) -> f32 {
    let a = roughness * roughness;
    let a2 = a * a;
    let denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
    return a2 / (PI * denom * denom);
}

/// Schlick-GGX geometry function (single direction).
fn geometry_schlick_ggx(n_dot_v: f32, roughness: f32) -> f32 {
    let r = roughness + 1.0;
    let k = (r * r) / 8.0; // k = (roughness+1)^2 / 8 for direct lighting
    return n_dot_v / (n_dot_v * (1.0 - k) + k);
}

/// Smith's method: combines geometry obstruction and shadowing.
fn geometry_smith(n_dot_v: f32, n_dot_l: f32, roughness: f32) -> f32 {
    return geometry_schlick_ggx(n_dot_v, roughness) * geometry_schlick_ggx(n_dot_l, roughness);
}

/// Fresnel-Schlick approximation.
/// F0 = base reflectance at normal incidence (0.04 for dielectrics, albedo for metals).
fn fresnel_schlick(cos_theta: f32, f0: vec3<f32>) -> vec3<f32> {
    return f0 + (vec3<f32>(1.0) - f0) * pow(saturate(1.0 - cos_theta), 5.0);
}

// ─── Attenuation ───────────────────────────────────────────────────

/// Smooth distance attenuation with windowing function.
/// Formula: saturate(1 - (d/r)^4)^2 / (d^2 + 1)
/// Provides smooth falloff without a hard cutoff at range boundary.
fn attenuation(dist: f32, range: f32) -> f32 {
    let ratio = dist / range;
    let ratio2 = ratio * ratio;
    let ratio4 = ratio2 * ratio2;
    let window = saturate(1.0 - ratio4);
    let window2 = window * window;
    return window2 / (dist * dist + 1.0);
}

// ─── Light Calculation (PBR) ────────────────────────────────────────────────

/// The unit vector from the surface towards `light`.
fn light_direction(light: GpuLight, world_pos: vec3<f32>) -> vec3<f32> {
    if (u32(light.direction_kind.w) == 0u) {
        return normalize(-light.direction_kind.xyz);
    }
    return normalize(light.position_range.xyz - world_pos);
}

fn calculate_light_pbr(
    light: GpuLight,
    world_pos: vec3<f32>,
    normal: vec3<f32>,
    view_dir: vec3<f32>,
    albedo: vec3<f32>,
    metallic: f32,
    roughness: f32,
    f0: vec3<f32>,
) -> vec3<f32> {
    let kind = u32(light.direction_kind.w);
    let light_color = light.color_intensity.xyz;
    let intensity = light.color_intensity.w;

    var light_dir: vec3<f32>;
    var atten: f32 = 1.0;

    if (kind == 0u) {
        // Directional light — no attenuation
        light_dir = normalize(-light.direction_kind.xyz);
    } else {
        // Point or Spot light
        let to_light = light.position_range.xyz - world_pos;
        let dist = length(to_light);
        light_dir = to_light / dist;

        let range = light.position_range.w;
        if (range > 0.0) {
            atten = attenuation(dist, range);
        }

        if (kind == 2u) {
            // Spot cone attenuation
            let spot_dir = normalize(light.direction_kind.xyz);
            let cos_angle = dot(-light_dir, spot_dir);
            let inner_cone = light.params.x;
            let outer_cone = light.params.y;
            let spot_factor = smoothstep(outer_cone, inner_cone, cos_angle);
            atten *= spot_factor;
        }
    }

    // Radiance from this light
    let radiance = light_color * intensity * atten;

    // Half vector
    let half_dir = normalize(view_dir + light_dir);

    // Dot products (clamped)
    let n_dot_l = max(dot(normal, light_dir), 0.0);
    let n_dot_v = max(dot(normal, view_dir), 0.001); // avoid division by zero
    let n_dot_h = max(dot(normal, half_dir), 0.0);
    let h_dot_v = max(dot(half_dir, view_dir), 0.0);

    // Cook-Torrance BRDF
    let D = distribution_ggx(n_dot_h, roughness);
    let G = geometry_smith(n_dot_v, n_dot_l, roughness);
    let F = fresnel_schlick(h_dot_v, f0);

    // Specular (Cook-Torrance)
    let numerator = D * G * F;
    let denominator = 4.0 * n_dot_v * n_dot_l + 0.0001;
    let specular = numerator / denominator;

    // Energy conservation: diffuse = (1 - F) * (1 - metallic)
    // Metals have no diffuse (all energy goes to specular reflection)
    let kS = F;
    let kD = (vec3<f32>(1.0) - kS) * (1.0 - metallic);

    // Lambertian diffuse
    let diffuse = kD * albedo / PI;

    return (diffuse + specular) * radiance * n_dot_l;
}

/// The radiance `light` delivers at `world_pos`: colour x intensity, with a
/// point or spot light's distance (and cone) attenuation — the factor
/// `calculate_light_pbr` multiplies its BRDF by, for the paths that are not
/// the BRDF (toon, custom materials).
fn light_radiance(light: GpuLight, world_pos: vec3<f32>) -> vec3<f32> {
    let kind = u32(light.direction_kind.w);
    var atten: f32 = 1.0;
    if (kind != 0u) {
        let to_light = light.position_range.xyz - world_pos;
        let dist = length(to_light);
        let range = light.position_range.w;
        if (range > 0.0) {
            atten = attenuation(dist, range);
        }
        if (kind == 2u) {
            let spot_dir = normalize(light.direction_kind.xyz);
            let cos_angle = dot(-(to_light / dist), spot_dir);
            atten *= smoothstep(light.params.y, light.params.x, cos_angle);
        }
    }
    return light.color_intensity.xyz * light.color_intensity.w * atten;
}

/// How much of `light` (index `light_idx` of the frame's list) reaches
/// `world_pos`: 1 lit, 0 in shadow, through whichever map the budget gave the
/// light this frame. The one shadow lookup every shading path shares.
fn light_shadow(light: GpuLight, light_idx: u32, world_pos: vec3<f32>, normal: vec3<f32>, receives_shadows: bool) -> f32 {
    return light_shadow_tent(light, light_idx, world_pos, normal, receives_shadows, SHADOW_TENT_PBR);
}

/// `light_shadow` with the sun's and spots' tent reach given (`SHADOW_TENT_*`).
fn light_shadow_tent(light: GpuLight, light_idx: u32, world_pos: vec3<f32>, normal: vec3<f32>, receives_shadows: bool, tent: i32) -> f32 {
    // The clouds stand before every sun, whether or not it has a map. Asked first: after it, the lookup would keep the sun's way for them.
    var clouds: f32 = 1.0;
    if (env.clouds_cover.w > 0.0 && receives_shadows && u32(light.direction_kind.w) == 0u) {
        clouds = env_cloud_shade(world_pos, -normalize(light.direction_kind.xyz));
    }
    var shadow_factor: f32 = 1.0;
    if (receives_shadows && light.params.z > 0.5) {
        let kind = u32(light.direction_kind.w);
        let n_dot_l = dot(normal, light_direction(light, world_pos));
        if (kind == 0u) {
            shadow_factor = sample_sun_shadow_tent(world_pos, normal, n_dot_l, tent);
        } else if (shadow_atlas.head.x != 0u) {
            let entry = shadow_atlas_entry(light_idx);
            if (entry >= 0) {
                shadow_factor = shadow_atlas_lit(entry, kind == 2u, world_pos, normal, n_dot_l, tent);
            }
        } else if (kind == 1u) {
            // Point light — only if the budget gave it a cubemap this frame.
            let shadow_idx = get_shadow_index_for_light(light_idx);
            if (shadow_idx >= 0) {
                shadow_factor = sample_point_shadow_facing(
                    world_pos,
                    normal,
                    n_dot_l,
                    light.position_range.xyz,
                    light.position_range.w,
                    shadow_idx,
                );
            }
        } else {
            // Spot light — only if the budget gave it a map this frame.
            let spot_idx = get_spot_shadow_index(light_idx);
            if (spot_idx >= 0) {
                shadow_factor = sample_spot_shadow(world_pos, normal, n_dot_l, light.position_range.xyz, spot_idx, tent);
            }
        }
    }
    return shadow_factor * clouds;
}

// ─── Cluster Lookup ─────────────────────────────────────────────────────────

/// Compute cluster index from fragment position (screen-space + depth).
fn get_cluster_index(frag_coord: vec4<f32>) -> u32 {
    let tile_x = u32(frag_coord.x / (scene.screen_width / f32(scene.cluster_x)));
    let tile_y = u32(frag_coord.y / (scene.screen_height / f32(scene.cluster_y)));

    // Z slice from linear depth (logarithmic with near offset)
    let z_ndc = frag_coord.z;
    let near = scene.cluster_z_near;
    let far = scene.cluster_z_far;
    let linear_depth = select(
        near * far / (far - z_ndc * (far - near)),
        near + z_ndc * (far - near),
        scene.orthographic == 1u,
    );

    let effective_near = max(near, 0.0) + 9.5;
    var slice_z = u32(f32(scene.cluster_z) * log(max(linear_depth, effective_near) / effective_near) / scene.cluster_log_ratio);
    slice_z = min(slice_z, scene.cluster_z - 1u);

    let cx = min(tile_x, scene.cluster_x - 1u);
    let cy = min(tile_y, scene.cluster_y - 1u);

    return cx + cy * scene.cluster_x + slice_z * scene.cluster_x * scene.cluster_y;
}

// ─── Normal Mapping ─────────────────────────────────────────────────────────

/// Rebuild a tangent frame from screen-space derivatives and bend `normal` by a
/// tangent-space `sample`.
///
/// The engine's vertices are position + normal + uv only — there is no tangent
/// attribute to interpolate — so the frame comes from how the world position and
/// the UV change across the pixel quad (Schüler's cotangent frame). It is exact
/// enough for a normal map and costs nothing in memory or import work.
///
/// ⚠ The derivatives are taken by the CALLER, in uniform control flow: WGSL's
/// `derivative_uniformity` rule makes `dpdx`/`dpdy` inside a branch an error, and
/// the branch here is per-instance data the compiler cannot prove uniform.
fn bend_normal(
    normal: vec3<f32>,
    dp_dx: vec3<f32>,
    dp_dy: vec3<f32>,
    duv_dx: vec2<f32>,
    duv_dy: vec2<f32>,
    sample: vec3<f32>,
) -> vec3<f32> {
    // Screen y runs down, so these are the other way round from the paper's.
    let dp2perp = cross(normal, dp_dy);
    let dp1perp = cross(dp_dx, normal);
    // Red leans the way u grows; green up the picture, the way v falls.
    let tangent = dp2perp * duv_dx.x + dp1perp * duv_dy.x;
    let bitangent = -(dp2perp * duv_dx.y + dp1perp * duv_dy.y);
    // Degenerate UVs (a mesh with none, a collapsed triangle) give a zero frame;
    // keep the geometric normal rather than producing a NaN.
    let scale = max(dot(tangent, tangent), dot(bitangent, bitangent));
    if (scale < 1e-16) {
        return normal;
    }
    let inv_max = inverseSqrt(scale);
    let frame = mat3x3<f32>(tangent * inv_max, bitangent * inv_max, normal);
    return normalize(frame * sample);
}

// ─── Shading (shared by the LDR and HDR fragment entry points) ────────────
//
// `aces_filmic`/`reinhard_tonemap` live in `tonemap.wgsl`, concatenated into
// this shader module ahead of this file (`gpu/forward_pipeline.zig`) so the
// LDR `fs_main` and the post-processing composite pass never disagree about
// what "ACES" means.

/// Everything `shade` computes before any tone-mapping/gamma decision:
/// **linear, un-tone-mapped** colour (radiance for a lit surface, `albedo +
/// emissive` for an unlit one — never clamped, so an emissive value above 1
/// survives all the way to whichever fragment entry point calls this), the
/// alpha to carry through, and whether the surface opted out of lighting.
struct Shaded {
    color: vec3<f32>,
    alpha: f32,
    unlit: bool,
    /// How much of the Environment's fog colour this pixel takes (0 without
    /// fog, which is every scene without an Environment). Applied by the
    /// entry points, because an unlit LDR pixel and a lit one meet the fog in
    /// different colour spaces.
    fog: f32,
};

/// The light the sky throws on a surface (docs/RENDERING.md → "Environment"):
/// the split-sum image-based lighting. The diffuse half is the SH irradiance,
/// the specular half the prefiltered sky along the reflection vector times
/// the BRDF table's scale and bias — so a metal reflects the sky instead of
/// reading the flat `scene.ambient` grey.
///
/// A game's own shader that calls this where light bounces gets what arrives at
/// the pixel it draws instead (`probe_ambient`).
fn ambient_image_based(
    normal: vec3<f32>,
    view_dir: vec3<f32>,
    albedo: vec3<f32>,
    metallic: f32,
    roughness: f32,
    f0: vec3<f32>,
) -> vec3<f32> {
    if (PROBE_LIT) {
        return probe_ambient(probe_own_position, probe_own_face, normal, view_dir, albedo, metallic, roughness);
    }
    let n_dot_v = max(dot(normal, view_dir), 0.0);
    let reflected = reflect(-view_dir, normal);
    let fresnel = fresnel_schlick_roughness(n_dot_v, f0, roughness);
    let diffuse_weight = (vec3<f32>(1.0) - fresnel) * (1.0 - metallic);
    let brdf = env_brdf(n_dot_v, roughness);
    let diffuse = diffuse_weight * albedo * sh_irradiance(normal) * env.lighting.y;
    let specular = env_specular_sample(reflected, roughness) * (fresnel * brdf.x + brdf.y) * env.lighting.z;
    return diffuse + specular;
}

/// The pixel a game's own shader draws, for what doesn't ask where it is: how far it
/// asks nearer (`probe_nearer`), where that is, and its normal without the normal map
/// (`zg_surface` in custom_material.wgsl).
var<private> probe_own_nearer: vec3<f32>;
var<private> probe_own_position: vec3<f32>;
var<private> probe_own_face: vec3<f32>;

/// From a pixel at `position` to where it asks the probes: half of what it covers
/// nearer to the eye, which is as wide as it is `across` and `down` to the next ones.
/// With several samples to a pixel its middle may lie past the edge of what it shows,
/// and where a ceiling ends at a wall that is inside the wall, or outdoors. On the way
/// to the eye everything is open. Without perspective that way is straight back, as far as the pixel is deep.
fn probe_nearer(position: vec3<f32>, across: vec3<f32>, down: vec3<f32>) -> vec3<f32> {
    var eye = scene.camera_pos - position;
    probe_look(eye, across, down);
    if (scene.orthographic == 1u) {
        let back = scene_to_eye(position);
        eye = back * max(dot(eye, back), 0.0);
    }
    return eye * min(0.5 * (length(across) + length(down)) / max(length(eye), 1.0e-4), 0.1);
}

/// Where in the picture this pixel is, in its pixels, and 1 over how far away what it shows
/// is (`probe_open_line` in light_contact.wgsl): here, and how much more it is in the next one
/// to the right and down.
var<private> probe_pixel: vec2<f32>;
var<private> probe_line: vec3<f32>;
/// How much of its light is from texels that show its own surface, from 0 to 1.
var<private> probe_fits: f32;

/// Of the pixel whose surface is `eye` away from the camera and goes on by `across` and `down`.
fn probe_look(eye: vec3<f32>, across: vec3<f32>, down: vec3<f32>) {
    if (PROBE_IN_AIR || env.probe_picture.w <= 0.0) {
        return;
    }
    let clip = scene.view_proj * vec4<f32>(scene.camera_pos - eye, 1.0);
    probe_pixel = (clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * env.probe_picture.yz;
    // The way the camera looks: what is farther along it is deeper.
    let rows = transpose(scene.view_proj);
    let flat = dot(rows[3].xyz, rows[3].xyz) == 0.0;
    let forward = select(rows[3].xyz, normalize(rows[2].xyz), flat);
    let metres = vec3<f32>(0.0, dot(across, forward), dot(down, forward)) - dot(eye, forward);
    let line = select(1.0 / max(metres, vec3<f32>(1.0e-4)), metres, flat);
    probe_line = vec3<f32>(line.x, line.yz - line.x);
}

// How far around it a surface is closed in by what is near, in metres, at most (`reachOf` in
// gpu/bounced_light.zig): else as far as the finest probes stand apart.
const PROBE_TOUCHES: f32 = 0.75;

// How much of its light a pixel has at least from those of the four texels around it that show its
// surface, before the closest of the others has a say.
const PROBE_ENOUGH: f32 = 0.1;

/// The light that has bounced for the pixel `probe_look` was told of, from the picture of it
/// (light_picture.wgsl): of the nearest four texels those that show the same surface. Where
/// hardly one does, at a wire or the edge of a leaf, the one whose surface is closest to this has a
/// say. To look for a better one farther away costs more than all else here, and in a picture of
/// small things most pixels are at some edge. What is drawn without being in that picture's depth, as
/// glass, has the light in the air there.
fn probe_light_here(position: vec3<f32>, face: vec3<f32>, normal: vec3<f32>, mirror: vec3<f32>, shiny: bool) -> ProbeLight {
    var light = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    if (PROBE_IN_AIR) {
        light = probe_in_air(position, normal, mirror);
    } else if (env.probe_picture.w > 0.0) {
        light = probe_light_beside(face, normal, shiny);
    }
    return light;
}

// The same where there is such a picture.
fn probe_light_beside(face: vec3<f32>, normal: vec3<f32>, shiny: bool) -> ProbeLight {
    let wide = env.probe_picture.w;
    let sides = ceil(env.probe_picture.yz / wide);
    // Not quite to the middle of the last ones: beyond them another part begins, where the sky is
    // -65500, and a filter that rounds its place takes a little of that.
    let at = clamp((probe_pixel - 0.5) / wide, vec2<f32>(0.0), sides - 1.0 - 1.0 / 128.0);
    let first = min(floor(at), max(sides - 2.0, vec2<f32>(0.0)));
    let part = at - first;
    // The four at once: lower left, lower right, upper right and upper left, as a gather has them.
    let corner = (first + 1.0 + vec2<f32>(0.0, env.probe_picture.x + sides.y)) * env.probe_flags.yz;
    let lines = textureGather(2, env_brdf_lut, env_sampler, corner);
    let marked = textureGather(0, env_brdf_lut, env_sampler, corner);
    // Those that have the light of something thinner than a texel as well.
    let second = floor((marked + 2.0) * 0.25);
    let flat_x = marked - 4.0 * second;
    let flat_y = textureGather(1, env_brdf_lut, env_sampler, corner);
    // `probe_unfold` of each.
    let up = 1.0 - abs(flat_x) - abs(flat_y);
    let folded = max(-up, vec4<f32>(0.0));
    let right = flat_x - select(-folded, folded, flat_x >= vec4<f32>(0.0));
    let ahead = flat_y - select(-folded, folded, flat_y >= vec4<f32>(0.0));
    let long = inverseSqrt(right * right + up * up + ahead * ahead);
    let faces = (right * face.x + up * face.y + ahead * face.z) * long;
    // How far off the pixel's plane each is, as a share of how far one may be: about as far as
    // `probe_open_same` lets it, and a thing's rim falls off by half a pixel.
    let flat = scene.view_proj[0].w == 0.0 && scene.view_proj[1].w == 0.0 && scene.view_proj[2].w == 0.0;
    let metres = select(1.0 / probe_line.x, probe_line.x, flat);
    let by_line = select(metres * metres, 1.0, flat);
    let room = 0.02 * min(env.probe_levels[0].w, PROBE_TOUCHES) + 0.001 * metres + 0.5 * by_line * (abs(probe_line.y) + abs(probe_line.z));
    let across = first.x * wide + 0.5 - probe_pixel.x + vec4<f32>(0.0, wide, wide, 0.0);
    let down = first.y * wide + 0.5 - probe_pixel.y + vec4<f32>(wide, wide, 0.0, 0.0);
    let off = abs(lines - probe_line.x - probe_line.y * across - probe_line.z * down) * by_line / room;
    let fits = saturate(3.0 * faces - 1.0) * saturate(1.5 - 1.5 * off);
    let least = min(min(fits.x, fits.y), min(fits.z, fits.w));
    var weights = vec4<f32>(1.0 - part.x, part.x, part.x, 1.0 - part.x) * vec4<f32>(part.y, part.y, 1.0 - part.y, 1.0 - part.y);
    weights = (weights + 0.02 * (1.0 - least)) * fits;
    let whole = dot(weights, vec4<f32>(1.0));
    // How much of the light is from texels that show its own surface.
    let own = saturate(whole / PROBE_ENOUGH);
    probe_fits = own;
    var sky = false;
    var thin = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 0.0, 0.0);
    if (whole < PROBE_ENOUGH) {
        // What is on no texel's own surface may be on something thin that one of them has as well.
        for (var turn = 0u; turn < 4u; turn++) {
            if (second[turn] < 1.0) {
                continue;
            }
            let texel = first + vec2<f32>(f32(turn == 1u || turn == 2u), f32(turn < 2u));
            let near = 1.0 - min(abs(texel - at), vec2<f32>(1.0));
            let begins = vec2<i32>(texel + vec2<f32>(0.0, env.probe_picture.x + 2.0 * sides.y));
            let surface = textureLoad(env_brdf_lut, begins + vec2<i32>(i32(sides.x), 0), 0);
            let apart = abs(surface.z - probe_line.x - dot(probe_line.yz, texel * wide + 0.5 - probe_pixel)) * by_line / room;
            let faced = 0.01 + saturate(3.0 * dot(normalize(probe_unfold(surface.xy)), face) - 1.0);
            let weight = (near.x * near.y + 0.02) * faced * saturate(1.5 - 1.5 * apart);
            thin.matte += textureLoad(env_brdf_lut, begins, 0) * weight;
            thin.share += surface.w * weight;
            thin.seen += weight;
        }
        // The closest of the four, but not the sky.
        let apart = min(off, vec4<f32>(100.0)) + 4.0 * (1.0 - faces) + select(vec4<f32>(0.0), vec4<f32>(1000.0), lines <= vec4<f32>(-1.0));
        let nearest = min(min(apart.x, apart.y), min(apart.z, apart.w));
        if (nearest < 1000.0) {
            var taken = vec4<f32>(0.0, 0.0, 0.0, 1.0);
            taken = select(taken, vec4<f32>(0.0, 0.0, 1.0, 0.0), apart.z == nearest);
            taken = select(taken, vec4<f32>(0.0, 1.0, 0.0, 0.0), apart.y == nearest);
            taken = select(taken, vec4<f32>(1.0, 0.0, 0.0, 0.0), apart.x == nearest);
            weights += (PROBE_ENOUGH - whole) * taken;
        } else if (whole <= 0.0 && thin.seen <= 0.0) {
            // Nothing but sky around it.
            sky = true;
        }
    }
    weights /= max(dot(weights, vec4<f32>(1.0)), 1.0e-6);
    var out = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 0.0, 1.0);
    var way = vec4<f32>(0.0);
    if (least >= 1.0) {
        // All of them show it, as nearly everywhere: the card's own filter mixes them.
        // Not quite in the middle of the first ones either: above them the probes' distances end, and left of `way` is where the sky
        // is -65500. A filter that doesn't round its place takes a little of those.
        let here = max(at, vec2<f32>(1.0 / 1024.0)) + 0.5 + vec2<f32>(0.0, env.probe_picture.x);
        out.matte = textureSampleLevel(env_brdf_lut, env_sampler, here * env.probe_flags.yz, 0.0);
        out.share = textureSampleLevel(env_brdf_lut, env_sampler, (here + vec2<f32>(0.0, sides.y)) * env.probe_flags.yz, 0.0).w;
        way = textureSampleLevel(env_brdf_lut, env_sampler, (here + sides) * env.probe_flags.yz, 0.0);
        if (shiny) {
            out.mirror = textureSampleLevel(env_brdf_lut, env_sampler, (here + vec2<f32>(sides.x, 0.0)) * env.probe_flags.yz, 0.0);
        }
    } else {
        for (var turn = 0u; turn < 4u; turn++) {
            let weight = weights[turn];
            if (weight <= 0.0) {
                continue;
            }
            let texel = vec2<i32>(first + vec2<f32>(f32(turn == 1u || turn == 2u), f32(turn < 2u) + env.probe_picture.x));
            out.matte += textureLoad(env_brdf_lut, texel, 0) * weight;
            out.share += textureLoad(env_brdf_lut, texel + vec2<i32>(0, i32(sides.y)), 0).w * weight;
            way += textureLoad(env_brdf_lut, texel + vec2<i32>(sides), 0) * weight;
            if (shiny) {
                out.mirror += textureLoad(env_brdf_lut, texel + vec2<i32>(i32(sides.x), 0), 0) * weight;
            }
        }
    }
    // That light is a surface's that faces as they do on average. A round thing goes on turning
    // from there, and its normal map leans it. At its rim a texel may be wrong about which way it
    // faces, and what another normal would get on something else is no more than a guess.
    let there = vec3<f32>(dot(right * long, weights), dot(up * long, weights), dot(ahead * long, weights));
    let ahead_way = select(vec3<f32>(scene.view_proj[0].w, scene.view_proj[1].w, scene.view_proj[2].w), vec3<f32>(scene.view_proj[0].z, scene.view_proj[1].z, scene.view_proj[2].z), flat);
    let frame = probe_leans(there / max(length(there), 1.0e-4), normalize(vec3<f32>(scene.view_proj[0].x, scene.view_proj[1].x, scene.view_proj[2].x)), normalize(vec3<f32>(scene.view_proj[0].y, scene.view_proj[1].y, scene.view_proj[2].y)), -normalize(ahead_way));
    let turned = vec2<f32>(dot(frame.one, face - there), dot(frame.other, face - there));
    let leaned = vec2<f32>(dot(frame.one, normal - face), dot(frame.other, normal - face));
    out.matte *= clamp(1.0 + own * (clamp(dot(way.xy, turned), -0.3, 0.3) + dot(way.xy, leaned)), 0.25, 3.0);
    out.mirror = vec4<f32>(out.mirror.rgb * clamp(1.0 + own * dot(way.zw, clamp(turned + leaned, vec2<f32>(-0.45), vec2<f32>(0.45))), 0.2, 3.0), out.mirror.a);
    if (thin.seen > 0.0) {
        let taken = (1.0 - own) * saturate(100.0 * thin.seen);
        out.matte = mix(out.matte, thin.matte / thin.seen, taken);
        out.mirror = mix(out.mirror, thin.matte / thin.seen, taken);
        out.share = mix(out.share, thin.share / thin.seen, taken);
    }
    if (sky) {
        out = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    }
    return out;
}

/// Which colour more a bump of metal mirrors than the plate it is on: the picture of the light has only
/// how much lighter or darker. Of the eight probes around it, by what they have that way and straight on.
fn probe_bump_tint(position: vec3<f32>, face: vec3<f32>, straight: vec3<f32>, bent: vec3<f32>) -> vec3<f32> {
    let texel = env.probe_flags.yz;
    let rows = vec2<f32>(0.0, probe_shine_below());
    let at_straight = (probe_inside(probe_fold(straight), PROBE_LIGHT_TEXELS) + rows) * texel;
    let at_bent = (probe_inside(probe_fold(bent), PROBE_LIGHT_TEXELS) + rows) * texel;
    var level = 0.0;
    while (level < env.probe_size.w - 1.0 && probe_within(level, position) < 0.5) {
        level += 1.0;
    }
    let spacing = env.probe_levels[0].w * exp2(level);
    let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT) + face * PROBE_LIFT;
    let part = fract(asks);
    var one = vec3<f32>(0.0);
    var other = vec3<f32>(0.0);
    for (var corner = 0u; corner < 8u; corner++) {
        let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
        let aside = upper - part;
        let between = 1.0 - abs(aside);
        // Those behind the plate see another room.
        let weight = between.x * between.y * between.z * saturate(2.0 * dot(aside, face) + 0.5);
        let at = probe_light_corner(probe_slot(floor(asks) + upper), u32(level)) * texel;
        one += probe_lit(at + at_straight).rgb * weight;
        other += probe_lit(at + at_bent).rgb * weight;
    }
    const shade = vec3<f32>(0.3, 0.6, 0.1);
    let tint = other * max(dot(one, shade), 1.0e-9) / max(one * max(dot(other, shade), 1.0e-9), vec3<f32>(1.0e-9));
    return clamp(tint, vec3<f32>(0.1), vec3<f32>(6.0));
}

/// With light probes (docs/RENDERING.md → "Bounced light"), what
/// `ambient_image_based` is without: both halves are what really arrives at
/// `position`, light that has bounced, and the sky only where it can be seen.
/// `face` is the normal without the normal map.
fn probe_ambient(
    position: vec3<f32>,
    face: vec3<f32>,
    normal: vec3<f32>,
    view_dir: vec3<f32>,
    albedo: vec3<f32>,
    metallic: f32,
    roughness: f32,
) -> vec3<f32> {
    // First what costs most, while there is little to keep in the meantime.
    let bent = probe_lean(normal * (2.0 * dot(normal, view_dir)) - view_dir, normal, roughness);
    var around = probe_light_here(position, face, normal, bent, roughness < PROBE_DULL);
    if (metallic > 0.5 && dot(normal, face) < 0.9998 && env.probe_picture.w > 0.0) {
        let tinted = around.mirror.rgb * probe_bump_tint(position, face, probe_lean(face * (2.0 * dot(face, view_dir)) - view_dir, face, roughness), bent);
        let shade = vec3<f32>(0.3, 0.6, 0.1);
        around.mirror = vec4<f32>(tinted * (dot(around.mirror.rgb, shade) / max(dot(tinted, shade), 1.0e-9)), around.mirror.a);
    }
    let table = env_brdf(max(dot(normal, view_dir), 0.0), roughness);
    let base = mix(vec3<f32>(0.04), albedo, metallic);
    // That a surface shines more seen from low down is in the table already: with
    // the sky's Fresnel term it would count twice.
    let matte = (vec3<f32>(1.0) - base) * (1.0 - metallic) * albedo * probe_matte(around, normal);
    let shine = probe_mirror(around, reflect(-view_dir, normal), normal, roughness) * (base * table.x + table.y);
    if (probe_lacks() > 0.0) {
        // As `ambient_image_based` has it without.
        let fresnel = fresnel_schlick_roughness(max(dot(normal, view_dir), 0.0), base, roughness);
        let sky = (vec3<f32>(1.0) - fresnel) * (1.0 - metallic) * albedo * sh_irradiance(normal) * env.lighting.y;
        let mirrored = env_specular_sample(reflect(-view_dir, normal), roughness) * (fresnel * table.x + table.y) * env.lighting.z;
        return probe_comes(matte, sky) + probe_comes(shine, mirrored);
    }
    return matte + shine;
}

/// What a pixel's material maps say, and the screen derivatives the tangent
/// frame is rebuilt from (see `bend_normal`).
struct Maps {
    base: vec4<f32>,
    emissive: vec3<f32>,
    /// glTF packing: green = roughness, blue = metallic.
    surface: vec3<f32>,
    /// How much of the light from around reaches here, 1 = all of it.
    occlusion: f32,
    tangent_normal: vec3<f32>,
    dp_dx: vec3<f32>,
    dp_dy: vec3<f32>,
    duv_dx: vec2<f32>,
    duv_dy: vec2<f32>,
};

/// The UV `map` (`UV1_*`) is read at.
fn map_uv(in: VertexOut, map: u32) -> vec2<f32> {
    if (!LIT_UV1) {
        return in.uv.xy;
    }
    return select(in.uv.xy, in.uv.zw, (u32(in.pbr.w + 0.5) & map) != 0u);
}

/// Every implicit-derivative read of a lit pixel, before the first branch on a
/// per-fragment value: WGSL allows `textureSample`/`dpdx` only in uniform
/// control flow. naga (native) does not check that rule; Tint (every browser)
/// refuses the whole module when it is broken ("'textureSample' must only be
/// called from uniform control flow", found by `node tools/web/check.mjs`).
/// An unlit fragment reads texels it does not use. The 1×1 fallbacks (white,
/// the flat normal) leave every factor alone. `scene.mip_bias` keeps a scene
/// drawn smaller than it is shown as sharp as the screen.
fn read_maps(in: VertexOut) -> Maps {
    var maps: Maps;
    maps.base = textureSampleBias(base_color_texture, material_sampler, in.uv.xy, scene.mip_bias);
    maps.emissive = textureSampleBias(emissive_texture, material_sampler, map_uv(in, UV1_EMISSIVE), scene.mip_bias).rgb;
    let surface = textureSampleBias(metallic_roughness_texture, material_sampler, map_uv(in, UV1_SURFACE), scene.mip_bias);
    maps.surface = surface.rgb;
    // The occlusion is the red the metallic-roughness read brought along (an
    // ORM picture), or a texture of its own. A strength of 0 is no occlusion.
    var occlusion = surface.r;
    if (LIT_OCCLUSION_MAP) {
        occlusion = textureSampleBias(occlusion_texture, material_sampler, map_uv(in, UV1_OCCLUSION), scene.mip_bias).r;
    }
    maps.occlusion = 1.0 + in.pbr.z * (occlusion - 1.0);
    let normal_uv = map_uv(in, UV1_NORMAL);
    maps.tangent_normal = texel_normal(textureSampleBias(normal_map_texture, material_sampler, normal_uv, scene.mip_bias).xyz);
    maps.dp_dx = dpdx(in.world_position);
    maps.dp_dy = dpdy(in.world_position);
    maps.duv_dx = dpdx(normal_uv);
    maps.duv_dy = dpdy(normal_uv);
    return maps;
}

/// The shading normal: the mesh's, bent by the normal map. A scale of 0, which
/// is every surface without one, skips the frame reconstruction entirely.
fn mapped_normal(in: VertexOut, geometric_normal: vec3<f32>, maps: Maps) -> vec3<f32> {
    let normal_scale = in.emissive.w;
    if (normal_scale == 0.0) {
        return geometric_normal;
    }
    return bend_normal(
        geometric_normal,
        maps.dp_dx,
        maps.dp_dy,
        maps.duv_dx,
        maps.duv_dy,
        normalize(vec3<f32>(maps.tangent_normal.xy * normal_scale, maps.tangent_normal.z)),
    );
}

// ─── What the weather leaves (docs/RENDERING.md -> "Wet and snowed-on ground") ─

// Whether the scene has a `Weather`. Without one the shader holds none of what
// follows.
override LIT_WEATHER: bool = false;
// Whether it only makes things darker and smoother, or white.
override LIT_WEATHER_PLAIN: bool = false;
// Whether water stands and snow lies on this: not on a body that moves its own
// limbs, which only gets wet.
override LIT_WEATHER_LIES: bool = true;

// The map from above (`gpu/downfall.zig`), row by row: how far down from its
// top the first thing stands, 0 to 1. A buffer, because a stage's sixteen
// textures are all in use. Read only while something is wet or snowed on.
@group(0) @binding(17) var<storage, read> env_rain_map: array<f32>;

// Fresh snow gives back nine tenths of the light.
const ENV_SNOW: vec3<f32> = vec3<f32>(0.88, 0.9, 0.93);

/// A surface's numbers, as the light meets them.
struct Weathered {
    albedo: vec3<f32>,
    metallic: f32,
    roughness: f32,
    occlusion: f32,
    normal: vec3<f32>,
    /// How much of a film of water is on it, and how much of it snow hides.
    film: f32,
    snow: f32,
};

/// The share of the weather a surface takes, `Material.weather`, from what the
/// instance's packed flags say it turns away (`flags_second_uv`).
fn env_weather_share(packed: f32) -> f32 {
    return 1.0 - f32((u32(packed + 0.5) >> 4u) & 127u) / 127.0;
}

/// Metres over the map's middle of what stands highest at a texel.
fn env_rain_top(texel: vec2<f32>) -> f32 {
    let size = env.wet_map.w;
    let at = vec2<u32>(clamp(texel, vec2<f32>(0.0), vec2<f32>(size - 1.0)));
    return env.wet_map.y - env_rain_map[at.y * u32(size) + at.x] * env.wet_map.z;
}

/// .x how much of the sky's rain and snow reaches `point`, soft at a roof's
/// edge; .y how high the map has the ground around it, in metres.
fn env_open_sky(point: vec3<f32>) -> vec2<f32> {
    let size = env.wet_map.w;
    if (size < 1.0) {
        return vec2<f32>(1.0, 0.0);
    }
    let flat = vec2<f32>(dot(env.wet_map_u.xyz, point) + env.wet_map_u.w, dot(env.wet_map_v.xyz, point) + env.wet_map_v.w) / env.wet_map.x;
    // By the way from the camera (`env_from_map_place`), which is never more than eight metres from the
    // middle: what lies under a far roof changes with the distance, not at once
    // when the map moves on.
    let away = env_from_map_place(point);
    let edge = max(abs(dot(env.wet_map_u.xyz, away)), abs(dot(env.wet_map_v.xyz, away))) * 2.0 / env.wet_map.x;
    if (edge >= 0.81 || max(abs(flat.x), abs(flat.y)) > 0.49) {
        return vec2<f32>(1.0, 0.0);
    }
    let high = dot(env.wet_map_up.xyz, point) + env.wet_map_up.w;
    // Four reads, a fifth of a metre apart in a map of either size.
    let apart = max(floor(size / 512.0), 1.0);
    let place = (flat + 0.5) * size / apart - 0.5;
    let first = floor(place);
    let part = place - first;
    let tops = vec4<f32>(
        env_rain_top(first * apart),
        env_rain_top((first + vec2<f32>(1.0, 0.0)) * apart),
        env_rain_top((first + vec2<f32>(0.0, 1.0)) * apart),
        env_rain_top((first + vec2<f32>(1.0, 1.0)) * apart),
    );
    let open = vec4<f32>(1.0) - saturate((tops - vec4<f32>(high + 0.1)) * 4.0);
    let rows = mix(open.xz, open.yw, part.x);
    let reached = smoothstep(0.0, 1.0, mix(rows.x, rows.y, part.y));
    return vec2<f32>(mix(reached, 1.0, smoothstep(0.69, 0.81, edge)), dot(tops, vec4<f32>(0.25)));
}

/// How much lower the ground is here than a step and a half away to both
/// sides, in metres, with `map_high` what the map has around it: a gutter, a
/// rut, a dent. A slope is none, and neither is the foot of a wall.
fn env_hollow(point: vec3<f32>, map_high: f32) -> f32 {
    let size = env.wet_map.w;
    let flat = vec2<f32>(dot(env.wet_map_u.xyz, point) + env.wet_map_u.w, dot(env.wet_map_v.xyz, point) + env.wet_map_v.w) / env.wet_map.x;
    if (size < 1.0 || max(abs(flat.x), abs(flat.y)) > 0.47) {
        return 0.0;
    }
    // The pixel's own height has no steps as the map's has; ground that is not
    // in the map has only the map's.
    let high = dot(env.wet_map_up.xyz, point) + env.wet_map_up.w;
    let here = select(map_high, high, abs(high - map_high) < 0.3);
    let middle = (flat + 0.5) * size;
    let away = 1.2 * size / env.wet_map.x;
    let rise = vec4<f32>(
        env_rain_top(middle + vec2<f32>(away, 0.0)),
        env_rain_top(middle + vec2<f32>(0.0, away)),
        env_rain_top(middle - vec2<f32>(away, 0.0)),
        env_rain_top(middle - vec2<f32>(0.0, away)),
    ) - vec4<f32>(here);
    let ground = rise * (1.0 - smoothstep(vec4<f32>(0.3), vec4<f32>(0.6), abs(rise)));
    // Less than the map's own steps make on a gentle wave is none.
    let dent = clamp((ground.xy + ground.zw) * 0.5 - 0.015, vec2<f32>(0.0), vec2<f32>(0.12));
    return dent.x + dent.y;
}

/// The two of the world's own axes the ground lies along, for patterns that
/// stay where they are when the map moves on.
fn env_on_ground(point: vec3<f32>, up: vec3<f32>) -> vec2<f32> {
    let most = abs(up);
    if (most.y >= max(most.x, most.z)) {
        return point.xz;
    }
    if (most.x >= most.z) {
        return point.yz;
    }
    return point.xy;
}

fn env_off_ground(slope: vec2<f32>, up: vec3<f32>) -> vec3<f32> {
    let most = abs(up);
    if (most.y >= max(most.x, most.z)) {
        return vec3<f32>(slope.x, 0.0, slope.y);
    }
    if (most.x >= most.z) {
        return vec3<f32>(0.0, slope.x, slope.y);
    }
    return vec3<f32>(slope, 0.0);
}

/// Four numbers of a square's own, 0 to 1 (Jarzynski and Olano 2020, "pcg2d"
/// mixed once more).
fn env_square_chance(square: vec2<f32>, turn: f32) -> vec4<f32> {
    var v = bitcast<vec2<u32>>(vec2<i32>(square)) * 1664525u + vec2<u32>(1013904223u + u32(turn) * 40503u, 2531011u);
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    return vec4<f32>(vec2<f32>(v & vec2<u32>(65535u)), vec2<f32>(v >> vec2<u32>(16u))) / 65535.0;
}

/// Smooth hills and hollows between 0 and 1, about a unit apart. Its chance is
/// made of a few products of parts (after Hoskins 2014, "Hash without sine"):
/// every pixel of the ground asks, and whole numbers multiply slowly on a card
/// that shares the computer's memory.
fn env_patches(at: vec2<f32>) -> f32 {
    let square = floor(at);
    let part = at - square;
    let x = square.x + vec4<f32>(0.0, 1.0, 0.0, 1.0);
    let y = square.y + vec4<f32>(0.0, 0.0, 1.0, 1.0);
    // The same again after 256 squares, where the products still have their parts.
    let a = fract((x - 256.0 * floor(x / 256.0)) * 0.1031);
    let b = fract((y - 256.0 * floor(y / 256.0)) * 0.1031);
    let mixed = a * (b + 33.33) + b * (a + 33.33) + a * (a + 33.33);
    let chance = fract((a + b + 2.0 * mixed) * (a + mixed));
    let blend = part * part * (3.0 - 2.0 * part);
    let rows = mix(chance.xz, chance.yw, blend.x);
    return mix(rows.x, rows.y, blend.y);
}

/// The slope of the rings that drops draw in standing water. One drop at a time
/// in each square, somewhere else each time; the less it rains the more
/// squares have none.
fn env_rings(at: vec2<f32>) -> vec2<f32> {
    let square = floor(at);
    let own = env_square_chance(square, 1.0);
    let life = own.x + env.wet_state.w * 1.25;
    let age = fract(life);
    let drop = env_square_chance(square, 2.0 + floor(life));
    if (drop.z >= env.wet_state.z) {
        return vec2<f32>(0.0);
    }
    let from_drop = at - square - (0.35 + 0.3 * drop.xy);
    let distance = max(length(from_drop), 1e-3);
    let behind = (distance - 0.32 * age) * 26.0;
    return from_drop / distance * (sin(behind * 2.0) * exp(-behind * behind * 0.5) * (1.0 - age) * smoothstep(0.0, 0.1, age));
}

/// How dark what soaks water up is: the first water darkens it the most, more
/// than half of all at a third of the wetness, and what comes later shines.
fn env_soaked(wet: f32) -> f32 {
    return wet * (2.0 - wet);
}

/// `env_weathered` for a card without a memory of its own, where the lit pixel
/// has hardly a register left: one read of the map and no pattern.
fn env_weathered_plain(point: vec3<f32>, facing: vec3<f32>, share: f32, dry: Weathered) -> Weathered {
    let size = env.wet_map.w;
    let here = vec4<f32>(point + facing * 0.15, 1.0);
    let flat = vec2<f32>(dot(env.wet_map_u, here), dot(env.wet_map_v, here)) / env.wet_map.x + 0.5;
    var reach = share;
    if (size > 0.0 && all(abs(flat - 0.5) < vec2<f32>(0.49))) {
        let at = vec2<u32>(flat * size);
        let top = env.wet_map.y - env_rain_map[at.y * u32(size) + at.x] * env.wet_map.z;
        let away = env_from_map_place(point);
        let edge = max(abs(dot(env.wet_map_u.xyz, away)), abs(dot(env.wet_map_v.xyz, away))) * 2.0 / env.wet_map.x;
        reach = share * (1.0 - saturate((top - dot(env.wet_map_up, here) - 0.25) * 4.0) * saturate((0.81 - edge) * 8.0));
    }
    let level = dot(facing, env.wet_map_up.xyz);
    reach = reach * saturate(1.5 + 2.0 * level);
    let up = saturate(level);
    let wet = env.wet_state.x * reach * (0.6 + 0.4 * up);
    // Nothing shows here where water stands, so all of it is as dark as wet
    // ground is with its puddles, and never as smooth: its gloss would give
    // back what the water takes.
    let porous = saturate((dry.roughness - 0.15) * 2.5) * (1.0 - dry.metallic) * env_soaked(wet);
    var snow = 0.0;
    if (LIT_WEATHER_LIES) {
        snow = env.wet_state.y * reach * smoothstep(0.35, 0.75, up);
    }
    var out = dry;
    out.albedo = mix(dry.albedo * (1.0 - porous * (0.66 - 0.3 * dry.albedo)), ENV_SNOW, snow);
    out.metallic = dry.metallic * (1.0 - snow);
    out.roughness = mix(max(dry.roughness * (1.0 - 0.35 * wet), min(dry.roughness, 0.45)), 0.8, snow);
    out.film = wet * 0.6 * (1.0 - snow);
    out.snow = snow;
    return out;
}

/// What `dry` is out in this weather, at `point` with the mesh's own normal
/// `facing`: darker and smoother where it is wet, water standing in hollows and
/// on flat ground, snow on what faces up. `share` is `Material.weather`.
fn env_weathered(point: vec3<f32>, facing: vec3<f32>, share: f32, dry: Weathered) -> Weathered {
    if (max(env.wet_state.x, env.wet_state.y) * share <= 0.0) {
        return dry;
    }
    if (LIT_WEATHER_PLAIN) {
        return env_weathered_plain(point, facing, share, dry);
    }
    // Off the surface a little: a wall is wet as far as the ground at its foot is.
    let sky = env_open_sky(point + facing * 0.15);
    if (sky.x <= 0.0) {
        return dry;
    }
    let up = env.wet_map_up.xyz;
    let level = dot(facing, up);
    // What faces down stays dry, however thin the roof it is part of; a bump in a
    // wall does not.
    let reach = sky.x * share * saturate(1.5 + 2.0 * level);
    var distance = length(scene.camera_pos - point);
    var sinks = abs(dot(facing, scene.camera_pos - point)) / max(distance, 1e-3);
    if (scene.orthographic == 1u) {
        // As far as a pixel is this large with perspective, wherever the camera stands: the picture's height is in the matrix' second row.
        distance = 2.0 / 1.1 / length(vec3<f32>(scene.view_proj[0].y, scene.view_proj[1].y, scene.view_proj[2].y));
        sinks = abs(dot(facing, scene_to_eye(point)));
    }
    let ground = env_on_ground(point, up);
    // Metres of ground one pixel sees: where it holds many patches it shows
    // their mean.
    let wide = distance * 1.1 / max(scene.screen_height, 1.0) / max(sinks, 1e-3);
    let blur = smoothstep(0.12, 0.9, wide);
    // Both come again after 512 metres, a cell of the floating origin: they lie
    // where they lay when it moves.
    let patches = mix(env_patches(ground * 0.5) * 0.65 + env_patches(ground * 1.5) * 0.35, 0.5, blur);

    var out = dry;
    let wet = env.wet_state.x * reach * mix(0.6, 1.0, saturate(level));
    // What soaks water up goes dark and deeper in colour; what does not only shines.
    let porous = saturate((dry.roughness - 0.25) * 2.0) * (1.0 - dry.metallic);
    out.albedo = dry.albedo * mix(vec3<f32>(1.0), 0.45 + 0.35 * dry.albedo, porous * env_soaked(wet));
    out.roughness = min(dry.roughness, mix(dry.roughness, max(dry.roughness * 0.45, 0.08), wet));
    out.film = wet * 0.6;
    if (LIT_WEATHER_LIES) {
        let flatness = smoothstep(0.96, 0.995, level);
        // Grass and loose earth, as rough as can be, drink most of it.
        let fill = smoothstep(0.35, 1.0, wet) * (1.0 - 0.6 * smoothstep(0.92, 1.0, dry.roughness));
        if (flatness * fill > 0.0) {
            let low = 1.0 - patches + 3.0 * env_hollow(point, sky.y) + 0.25 * (1.0 - dry.occlusion);
            let brim = mix(1.05, 0.56, fill);
            let water = flatness * mix(smoothstep(brim - 0.02 - 0.1 * wide, brim + 0.05 + 0.1 * wide, low), 0.3 * fill, blur);
            var still = up;
            let rings = env.wet_state.z * water * (1.0 - smoothstep(5.0, 15.0, distance));
            if (rings > 0.0) {
                still = normalize(up + env_off_ground(env_rings(ground * 3.1) + env_rings(ground * 4.7 + 17.3), up) * 0.22 * rings);
            }
            out.albedo = out.albedo * (1.0 - 0.45 * water);
            out.roughness = mix(out.roughness, 0.05, water);
            out.normal = normalize(mix(out.normal, still, water));
            out.film = max(out.film, water);
        }
        // Thinner the steeper it is, by the mesh and by its normal map both.
        let hold = smoothstep(0.35, 0.75, mix(level, dot(dry.normal, up), 0.5));
        let snow = smoothstep(patches * 0.55, patches * 0.55 + 0.3, env.wet_state.y * reach * hold);
        out.albedo = mix(out.albedo, ENV_SNOW, snow);
        out.metallic = out.metallic * (1.0 - snow);
        out.roughness = mix(out.roughness, 0.8, snow);
        out.occlusion = mix(out.occlusion, 1.0, 0.5 * snow);
        out.normal = normalize(mix(out.normal, facing, 0.7 * snow));
        out.film = out.film * (1.0 - snow);
        out.snow = snow;
    }
    return out;
}

fn shade(in: VertexOut) -> Shaded {
    return shade_maps(in, read_maps(in));
}

/// `shade` with the maps already read.
fn shade_maps(in: VertexOut, maps: Maps) -> Shaded {
    let geometric_normal = normalize(in.world_normal);
    let view_dir = scene_to_eye(in.world_position);

    // Unpack the material: the instance carries the factors, the maps multiply in.
    var albedo = in.material.xyz * maps.base.rgb;
    let alpha = in.material.w * maps.base.a;

    // Alpha test (`cutout`): discard below `alpha_cutoff`, keeping the draw in
    // the opaque and shadow passes. Translucent meshes also honor `base_texel.a`.
    let cut_out = in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff;
    // The occluder fade (docs/RENDERING.md -> "Fading what is in the way"):
    // something standing between the game camera and its target drops the
    // share of its pixels its fade says, through a fixed screen door. 0 —
    // every other instance — is one compare against a constant, like the
    // alpha test above.
    //
    // ONE `discard` for both, never one each: Direct3D 12's FXC fails on two
    // in a row here ("internal error: argument pulled into unrelated
    // predicate"), so the pipeline is never built (docs/RENDERING.md ->
    // "Traps"). Both tests are pure, so the pixels thrown away are the same.
    if (LIT_HOLES && (cut_out || faded_out(in.fade, in.clip_position.xy))) {
        discard;
    }
    let emissive = in.emissive.xyz * maps.emissive;

    // Unlit: the authored colour and nothing else. No lighting, no tone
    // mapping, no shadow lookups — the caller decides how (or whether) to
    // clamp/encode it.
    if (in.unlit > 0.5) {
        return Shaded(albedo + emissive, alpha, true, fog_factor(in.world_position));
    }

    var metallic = clamp(in.pbr.x * maps.surface.b, 0.0, 1.0);
    var roughness = max(in.pbr.y * maps.surface.g, 0.04); // clamp to avoid singularities
    var ao = maps.occlusion;
    let receives_shadows = in.receive_shadows > 0.5;
    var normal = mapped_normal(in, geometric_normal, maps);
    if (LIT_WEATHER) {
        let out = env_weathered(in.world_position, geometric_normal, env_weather_share(in.pbr.w), Weathered(albedo, metallic, roughness, ao, normal, 0.0, 0.0));
        albedo = out.albedo;
        metallic = out.metallic;
        roughness = out.roughness;
        ao = out.occlusion;
        normal = out.normal;
    }

    // F0: base reflectance. Dielectrics = 0.04, metals = albedo color.
    let f0 = mix(vec3<f32>(0.04), albedo, metallic);

    // Packed before the probes are asked: kept at full precision through that, they took a toon surface over a step, and fewer pixels ran side by side.
    let pixel_sides = packed_sides(maps.dp_dx, maps.dp_dy);

    // Ambient: the sky's image-based lighting when the scene has an
    // Environment, otherwise the flat term every scene had before one existed
    // (kept: `gpu/environment_render_tests.zig` holds five pictures of it).
    var color: vec3<f32>;
    if (!env_active()) {
        color = albedo * scene.ambient * ao;
    } else if (PROBE_LIT) {
        // ⚠ `probe_nearer` in here, never ahead of the branch: Windows' own software driver then lit a ball from the wrong side, and at one start of
        // five drew the ground black (`sun_hard_render_tests.zig`).
        let asks = in.world_position + probe_nearer(in.world_position, maps.dp_dx, maps.dp_dy);
        color = probe_ambient(asks, geometric_normal, normal, view_dir, albedo, metallic, roughness) * ao;
    } else {
        color = ambient_image_based(normal, view_dir, albedo, metallic, roughness, f0) * ao;
    }

    // Look up this fragment's cluster
    let cluster_idx = get_cluster_index(in.clip_position);
    let cluster = cluster_offsets[cluster_idx];

    // A toon or face-shaded surface (docs/RENDERING.md -> "Toon shading") has
    // the same lights and the same shadows, stepped instead of integrated.
    // Index 0 is every scene that never asked.
    let style_index = u32(in.style + 0.5);
    color = shade_lights(in, LIT_TOON && style_index > 0u, style_index, cluster, albedo, normal, view_dir, metallic, roughness, color, receives_shadows, pixel_sides);

    // Emission is radiance like any other, so it goes in before the tone mapper:
    // a strength above 1 then survives the curve and reads as a glow.
    color += emissive;

    // Known only now: before the lights they would keep it.
    return Shaded(color, alpha, false, fog_factor(in.world_position));
}

// ─── Toon shading (docs/RENDERING.md -> "Toon shading") ──────────────────────

/// How much of a light's radiance the shadow side of a toon surface keeps
/// (times the material's shadow tint): the anime look is a tinted shadow, not
/// a black one, and the flat ambient term alone is too dim to read a tint in.
const TOON_SHADOW_LEAK: f32 = 0.5;

/// With bounced light it keeps that only of a light that gets round to where it is, or a toon surface glows in a room with its door shut. For the
/// sun one of two things is enough (`probe_arrives`): the light from everywhere around, by what the sun brings there, which is 11 hundredths and
/// more in a building's shadow or an alley and 9 at most on a wall indoors beside a wide door. By the square of the way from the first number to
/// the second: the picture shows a little light most, and the tone would begin at an edge.
const TOON_AROUND: vec2<f32> = vec2<f32>(0.082, 0.112);

fn toon_bright(color: vec3<f32>) -> f32 {
    return dot(color, vec3<f32>(0.2126, 0.7152, 0.0722));
}

/// How much of its shadow side's light a toon surface keeps of a lamp `away` metres from it whose light gets round to it so far on the long way
/// (`toon_ways`): close to the lamp the way is a short one.
fn toon_kept(share: f32, unsure: f32, away: f32) -> f32 {
    let wider = 2.0 * unsure * TOON_UNSURE;
    let short_way = (TOON_ARRIVES.y - TOON_ARRIVES.x + wider) / (TOON_ARRIVES.z - TOON_ARRIVES.x + wider);
    return smoothstep(0.0, mix(short_way, 1.0, smoothstep(TOON_CLOSE.x, TOON_CLOSE.y, away)), share);
}

/// What the probes say of the place that this pixel of a toon surface shows (`toon_see`), in the numbers that `shade_lights` keeps while it looks up
/// a shadow: how much of each lamp's light gets round to there (`toon_shares`), by the lamp's number, a byte each, and first that of the suns. In w the
/// light from everywhere around as a half; and a byte each, how much of that the surface's own light has to tell, and how much nobody can.
var<private> toon_told: vec4<u32>;

/// At the edge of a surface a texel of the toon surfaces' picture may show so many metres nearer or farther along it; none from twice that on.
const TOON_ALONG: f32 = 0.03;

/// How much of each lamp's light gets round to a toon surface (`TOON_ARRIVES`), and how bright it is around. At the top of a fragment stage, where
/// every pixel of a quad comes by. From the picture of that (`cs_probe_toon` in light_picture.wgsl), as ordinary surfaces have their light from one;
/// at the edge of a thing or on a thin one from what those beside it show nearest to it (`toon_beside`). Only what blends asks the probes itself.
fn toon_see(in: VertexOut) {
    if (!(LIT_TOON && PROBE_LIT)) {
        return;
    }
    let across = dpdx(in.world_position);
    let down = dpdy(in.world_position);
    if (u32(in.style + 0.5) == 0u || in.unlit > 0.5) {
        return;
    }
    if (env.probe_toon.w <= 0.0) {
        // At this level the tone is everywhere: nobody can tell anything.
        toon_told = vec4<u32>(0u, 0u, 0u, 0xff000000u);
        return;
    }
    if (!PROBE_IN_AIR) {
        if (env.probe_toon.x <= 0.0) {
            // The first picture with something toon in it: the next one has them.
            toon_told = vec4<u32>(0u, 0u, 0u, 0xff000000u);
            return;
        }
        _ = probe_nearer(in.world_position, across, down);
        let sides = toon_sides();
        let place = toon_beside(sides);
        let around = textureSampleLevel(env_brdf_lut, env_sampler, (place + vec2<f32>(3.0 * sides.x, env.probe_toon.x)) * env.probe_flags.yz, 0.0).yzw;
        toon_told = vec4<u32>(pack2x16unorm(place / (sides * vec2<f32>(1.0, 2.0))), 0u, 0u, toon_packed(around));
        return;
    }
    let told = toon_ask(in.world_position, normalize(in.world_normal), scene_to_eye(in.world_position));
    toon_told = vec4<u32>(
        pack4x8unorm(told.lamps_0),
        pack4x8unorm(told.lamps_4),
        pack4x8unorm(told.lamps_8),
        toon_packed(told.around),
    );
}

fn toon_packed(around: vec3<f32>) -> u32 {
    return (pack2x16float(vec2<f32>(around.x, 0.0)) & 0xffffu) | (pack4x8unorm(vec4<f32>(0.0, 0.0, around.yz)) & 0xffff0000u);
}

/// How many texels that picture has across and down for one of its surfaces.
fn toon_sides() -> vec2<f32> {
    // Half a pixel less, for no card has to divide exactly.
    return ceil((env.probe_picture.yz - 0.5) / env.probe_toon.y);
}

/// Where in that picture, in texels, what the pixel `probe_look` was told of has its shares: between those of the nearest four texels that show its
/// surface, and where none does at the one of eight that is nearest to it: each has a second surface below.
fn toon_beside(sides: vec2<f32>) -> vec2<f32> {
    let wide = env.probe_toon.y;
    // Each texel is of the pixel in its middle.
    let at = clamp((probe_pixel - floor(0.5 * wide) - 0.5) / wide, vec2<f32>(0.0), sides - 1.0 - 1.0 / 128.0);
    let first = min(floor(at), max(sides - 2.0, vec2<f32>(0.0)));
    // Lower left, lower right, upper right and upper left, as a gather has them: 1 over how far away what they show is.
    let corner = first + 1.0 + vec2<f32>(3.0 * sides.x, env.probe_toon.x);
    let lines = textureGather(0, env_brdf_lut, env_sampler, corner * env.probe_flags.yz);
    let flat = scene.view_proj[0].w == 0.0 && scene.view_proj[1].w == 0.0 && scene.view_proj[2].w == 0.0;
    let metres = select(1.0 / probe_line.x, probe_line.x, flat);
    let by_line = select(metres * metres, 1.0, flat);
    let room = TOON_BESIDE + 0.001 * metres + 0.5 * by_line * (abs(probe_line.y) + abs(probe_line.z));
    let begins = (first * wide + floor(0.5 * wide) + 0.5) - probe_pixel;
    let plane = probe_line.x + probe_line.y * (begins.x + vec4<f32>(0.0, wide, wide, 0.0)) + probe_line.z * (begins.y + vec4<f32>(wide, wide, 0.0, 0.0));
    let off = abs(lines - plane) * by_line / room;
    if (max(max(off.x, off.y), max(off.z, off.w)) <= 1.0 / 3.0) {
        // All of them show it, as nearly everywhere.
        return max(at, vec2<f32>(1.0 / 1024.0)) + 0.5;
    }
    // Beside an edge the pixel lies past those that show its surface, not between them, and on one seen from the side they may be far along it.
    let part = at - first;
    let between = vec4<f32>(1.0 - part.x, part.x, part.x, 1.0 - part.x) * vec4<f32>(part.y, part.y, 1.0 - part.y, 1.0 - part.y);
    let weights = between * saturate(1.5 - 1.5 * off) * saturate(2.0 - abs(lines - probe_line.x) * by_line / TOON_ALONG);
    let whole = dot(weights, vec4<f32>(1.0));
    if (whole >= PROBE_ENOUGH) {
        // A row or a column of them or a single one, nearly always: the card's own filter mixes these where the pixel is moved to between them.
        let to = vec2<f32>(weights.y + weights.z, weights.x + weights.y) / whole;
        let mixes = vec4<f32>(1.0 - to.x, to.x, to.x, 1.0 - to.x) * vec4<f32>(to.y, to.y, 1.0 - to.y, 1.0 - to.y);
        let strays = dot(mixes, select(vec4<f32>(0.0), vec4<f32>(1.0), weights <= vec4<f32>(0.0))) > 0.02;
        return first + select(to, toon_corner(weights), strays) + 0.5;
    }
    let seconds = textureGather(0, env_brdf_lut, env_sampler, (corner + vec2<f32>(0.0, sides.y)) * env.probe_flags.yz);
    // How far away along its plane a texel shows it counts less than how far off that plane.
    let far_one = off + abs(lines - probe_line.x) * by_line;
    // The second one is of any of the texel's pixels, not of the one in its middle.
    let reach = 0.5 * wide * (abs(probe_line.y) + abs(probe_line.z));
    let far_other = max(abs(seconds - plane) - reach, vec4<f32>(0.0)) * by_line / room + abs(seconds - probe_line.x) * by_line;
    let below = min(min(far_other.x, far_other.y), min(far_other.z, far_other.w)) <= min(min(far_one.x, far_one.y), min(far_one.z, far_one.w));
    return first + toon_corner(-select(far_one, far_other, below)) + vec2<f32>(0.5, 0.5 + select(0.0, sides.y, below));
}

/// Which of the four, as a gather has them, has the most.
fn toon_corner(has: vec4<f32>) -> vec2<f32> {
    let most = max(max(has.x, has.y), max(has.z, has.w));
    return select(select(select(vec2<f32>(0.0), vec2<f32>(1.0, 0.0), has.z == most), vec2<f32>(1.0), has.y == most), vec2<f32>(0.0, 1.0), has.x == most);
}

/// The toon light level for a half-Lambert value `x` (0 facing away, 1 facing
/// the light): each band steps in at its threshold, 0 is the shadow tone and
/// 1 full light.
fn toon_level(style_index: u32, x: f32) -> f32 {
    let bands = clamp(u32(styles[style_index].kind.x + 0.5), 1u, 4u);
    let thresholds = styles[style_index].thresholds;
    let softness = max(styles[style_index].softness, vec4<f32>(1e-4));
    // All four at once: every lit toon pixel asks, once for each light.
    let steps = select(vec4<f32>(0.0), smoothstep(thresholds - softness, thresholds + softness, vec4<f32>(x)), vec4<u32>(0u, 1u, 2u, 3u) < vec4<u32>(bands));
    return (steps.x + steps.y + steps.z + steps.w) / f32(bands);
}

/// Anime face shading (docs/RENDERING.md -> "Anime face shading"): the light's
/// angle around the head, from the front toward the head's +X side, sweeps a
/// threshold through the SDF map — a texel is lit while its value is past the
/// angle. The map is mirrored when the light comes from the -X side.
fn face_light(style_index: u32, light_dir: vec3<f32>, uv: vec2<f32>) -> f32 {
    let forward = styles[style_index].face_forward.xyz;
    let side = styles[style_index].face_side.xyz;
    let up = normalize(cross(side, forward));
    // The light projected onto the head's horizontal plane.
    let flat = light_dir - up * dot(light_dir, up);
    let flat_len = length(flat);
    if (flat_len < 1e-4) {
        // Straight overhead (or under): no side to shadow from.
        return 1.0;
    }
    let dir = flat / flat_len;
    let cos_front = dot(dir, forward);
    let cos_side = dot(dir, side);
    let angle = atan2(abs(cos_side), cos_front);
    let threshold = angle / PI;
    var sample_uv = uv;
    if (cos_side < 0.0) {
        sample_uv.x = 1.0 - uv.x;
    }
    let sdf = textureSampleLevel(face_shadow_texture, material_sampler, sample_uv, 0.0).r;
    let softness = max(styles[style_index].specular.y, 1e-4);
    return smoothstep(threshold - softness, threshold + softness, sdf);
}

// A toon shadow's edge (`toon_shadow`) is the middle of the filtered
// shadow's 0..1 coverage, half `TOON_SHADOW_EDGE` either side of 0.5. The 5x5
// tent's coverage climbs about a third per shadow texel through its middle,
// so 0.05 spans 0.3 of a texel: a drawn line where a texel covers many
// pixels, its course the filter's own — round where the map's texels make
// corners.
const TOON_SHADOW_EDGE: f32 = 0.05;
// The narrowest the edge is drawn, in pixels, so a far shadow (a texel under
// a pixel) is antialiased rather than a hard pixel step.
const TOON_SHADOW_EDGE_PIXELS: f32 = 1.5;

/// One shadow-map texel's width in metres at `world_pos` for this light, or 0
/// when its shadow is not filtered from a map the tent reads (a point light).
fn light_shadow_texel(light: GpuLight, light_idx: u32, world_pos: vec3<f32>) -> f32 {
    let kind = u32(light.direction_kind.w);
    if (kind == 0u) {
        if (shadow_data.cascade_count <= 1u && shadow_data.sun_penumbra <= 0.0) {
            return shadow_data.sun_texel_world;
        }
        // The cascade `sample_sun_shadow_tent` reads.
        let depth = dot(world_pos - scene.camera_pos, shadow_data.camera_forward.xyz);
        let count = max(min(shadow_data.cascade_count, 4u), 1u);
        var index = count - 1u;
        for (var i: u32 = 0u; i < count; i = i + 1u) {
            if (depth <= shadow_data.cascade_splits[i]) {
                index = i;
                break;
            }
        }
        return cascade_params(index).x;
    }
    let entry = shadow_atlas_entry(light_idx);
    if (entry >= 0) {
        let map_size = f32(shadow_atlas.lights[entry].maps[0].x >> 24u) * 64.0;
        return 2.0 * length(world_pos - light.position_range.xyz) * shadow_atlas.lights[entry].lens.z / max(map_size, 1.0);
    }
    if (kind == 2u) {
        let spot_idx = get_spot_shadow_index(light_idx);
        if (spot_idx >= 0) {
            let params = shadow_data.spot_params[spot_idx];
            return 2.0 * length(world_pos - light.position_range.xyz) * params.w / f32(textureDimensions(spot_shadow_maps).x);
        }
    }
    return 0.0;
}

/// How lit a toon surface is by a light whose filtered shadow coverage is
/// `coverage` (1 lit, 0 shadowed): the coverage sharpened around its half
/// way into a crisp edge, never cut near 0 or 1 — there a cut follows the
/// shadow map's texels and draws them as stair-steps. The edge is
/// `TOON_SHADOW_EDGE` wide, wider for a soft style (twice its first band's
/// softness: the coverage runs 0..1 where the lit half's light runs 0.5..1),
/// and never under `TOON_SHADOW_EDGE_PIXELS` on screen: `texels_per_pixel`
/// is how many of the light's texels one pixel spans across the surface.
fn toon_shadow(style_index: u32, coverage: f32, texels_per_pixel: f32) -> f32 {
    let on_screen = texels_per_pixel * TOON_SHADOW_EDGE_PIXELS / 6.0;
    let half_width = min(max(max(TOON_SHADOW_EDGE, 2.0 * styles[style_index].softness.x), on_screen), 0.5);
    return smoothstep(0.5 - half_width, 0.5 + half_width, coverage);
}

/// How many of a light's shadow texels (each `texel_world` metres) one pixel
/// spans at the most, from the fragment's screen derivatives laid onto the
/// map's plane (across the light's travel `light_dir`); 0 with no texel.
fn shadow_texels_per_pixel(dp_dx: vec3<f32>, dp_dy: vec3<f32>, light_dir: vec3<f32>, texel_world: f32) -> f32 {
    if (texel_world <= 0.0) {
        return 0.0;
    }
    let across_x = dp_dx - light_dir * dot(dp_dx, light_dir);
    let across_y = dp_dy - light_dir * dot(dp_dy, light_dir);
    return max(length(across_x), length(across_y)) / texel_world;
}

// Where the painted highlight fades with roughness: whole up to 0.25, half at
// 0.375, gone by 0.5. A GGX lobe's peak over a mid-grey diffuse is
// 0.02 / r^4: five times it at 0.25 (a glint), about equal at 0.375, a third
// at 0.5 and spread wide (a sheen, never a dot) — so a toon twin paints a dot
// only where its PBR twin shows one, and a surface left at the default 0.5
// carries none (docs/RENDERING.md -> "Toon shading").
const TOON_GLOSS_FULL: f32 = 0.25;
const TOON_GLOSS_GONE: f32 = 0.5;
/// The half-Lambert the painted highlight starts at: none on the shadow side.
const TOON_DOT_FROM: f32 = 0.2;

/// The pixel's sides on the world (`dpdx` and `dpdy` of its place) as halves, none past `HALF_MOST`: three numbers for six.
fn packed_sides(dp_dx: vec3<f32>, dp_dy: vec3<f32>) -> vec3<u32> {
    let across = clamp(dp_dx, vec3<f32>(-HALF_MOST), vec3<f32>(HALF_MOST));
    let down = clamp(dp_dy, vec3<f32>(-HALF_MOST), vec3<f32>(HALF_MOST));
    return vec3<u32>(pack2x16float(across.xy), pack2x16float(vec2<f32>(across.z, down.x)), pack2x16float(down.yz));
}

/// What the lights of `cluster` add to `ambient`, the ambient term `shade`
/// already computed (flat or image-based): the toon model for a surface with a
/// style, else the BRDF. An Environment lights both kinds' base the same way.
fn shade_lights(
    in: VertexOut,
    toon: bool,
    style_index: u32,
    cluster: ClusterOffset,
    albedo: vec3<f32>,
    normal: vec3<f32>,
    view_dir: vec3<f32>,
    metallic: f32,
    roughness: f32,
    ambient: vec3<f32>,
    receives_shadows: bool,
    pixel_sides: vec3<u32>,
) -> vec3<f32> {
    var color = ambient;
    var lit_max: f32 = 0.0;
    var use_ramp = false;
    var face = false;
    var gloss: f32 = 0.0;
    var paints_dot = false;
    // The rim light: a band along the silhouette, brighter on the lit side.
    var rim: f32 = 0.0;
    if (toon) {
        use_ramp = styles[style_index].kind.w > 0.5;
        face = styles[style_index].kind.z > 0.5;
        if (face) {
            // The map of the face says where it shades itself, so the sun's has to leave it alone: with 1.0's bias it does.
            sun_shades_itself = true;
        }
        gloss = 1.0 - smoothstep(TOON_GLOSS_FULL, TOON_GLOSS_GONE, roughness);
        paints_dot = styles[style_index].rim.w > 0.0 && gloss > 0.0;
        let rim_width = styles[style_index].shadow_tint.w;
        if (rim_width > 0.0) {
            let edge = 1.0 - rim_width;
            rim = smoothstep(edge - 0.05, edge + 0.05, 1.0 - saturate(dot(normal, view_dir)));
        }
    }
    // The light from everywhere around, and how much of it all the probes can't tell (`toon_see`). Far from the eye, where hardly any probe surely sees
    // the place, the light that the surface itself gets says it. The loop keeps this while it looks up a shadow, where the shader needs the most registers.
    var told_rest = 0u;
    if (PROBE_LIT && toon) {
        let own = toon_bright(ambient) / max(toon_bright(albedo), 1.0e-4);
        let around = min(unpack2x16float(toon_told.w & 0xffffu).x + own * unpack4x8unorm(toon_told.w).z, HALF_MOST);
        told_rest = (pack2x16float(vec2<f32>(around, 0.0)) & 0xffffu) | (toon_told.w & 0xffff0000u);
    }
    // ⚠ All that a light's own numbers say is worked out before its shadow is looked up: whatever is read of it after that, the lookup
    // keeps, and there every pixel needs the most registers (docs/RENDERING.md -> "What a lit pixel costs").
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        var light_dir: vec3<f32>;
        // For a plain surface all that the light gives it.
        var radiance: vec3<f32>;
        // And for a toon one: where the light stands in its ramp, or else its band; how much of its painted dot lies here; how many of
        // the map's texels one pixel spans.
        var tells: f32 = 0.0;
        var painted: f32 = 0.0;
        var texels: f32 = 0.0;
        var reads = true;
        if (toon) {
            light_dir = light_direction(light, in.world_position);
            radiance = light_radiance(light, in.world_position);
            // A light of the cluster that stops short of this pixel adds nothing
            // but its side of the rim.
            if (rim <= 0.0 && all(radiance == vec3<f32>(0.0))) {
                continue;
            }
            // Half-Lambert: 0 facing away, 0.5 at the terminator, 1 facing the
            // light — or the face map's answer for this light's angle.
            var half_lambert = dot(normal, light_dir) * 0.5 + 0.5;
            if (face) {
                half_lambert = face_light(style_index, light_dir, in.uv.xy);
            }
            tells = half_lambert;
            if (!use_ramp) {
                tells = toon_level(style_index, half_lambert);
            }
            // The bands step the light's angle; a cast shadow is its own crisp
            // edge laid over them (`toon_shadow`), so the bands never threshold
            // the filtered shadow into the map's texel steps.
            //
            // Looking it up is most of what a light costs, so only where something
            // below reads it: on the shadow side of a hard-stepped surface the
            // band is 0 whatever the map says.
            reads = use_ramp || tells > 0.0 || (paints_dot && half_lambert > TOON_DOT_FROM);
            // The stylized specular: a painted dot where the half vector nears the
            // normal, its size the share of the lobe painted, its edge as hard as
            // asked — only on the lit side, and only on a glossy surface: grass,
            // rock and fur carry none.
            if (paints_dot) {
                let half_dir = normalize(view_dir + light_dir);
                let n_dot_h = max(dot(normal, half_dir), 0.0);
                let edge = 1.0 - styles[style_index].rim.w * 0.5;
                let soft = mix(0.15, 0.002, styles[style_index].specular.x);
                painted = smoothstep(edge - soft, edge + soft, n_dot_h) * smoothstep(TOON_DOT_FROM, 0.6, half_lambert);
            }
            if (reads) {
                let middle = unpack2x16float(pixel_sides.y);
                let side_x = vec3<f32>(unpack2x16float(pixel_sides.x), middle.x);
                let side_y = vec3<f32>(middle.y, unpack2x16float(pixel_sides.z));
                texels = shadow_texels_per_pixel(side_x, side_y, light_dir, light_shadow_texel(light, light_idx, in.world_position));
            }
        } else {
            // `f0` anew for each light: kept through the loop and the probes' it takes three registers more, and fewer pixels run side by side.
            radiance = calculate_light_pbr(light, in.world_position, normal, view_dir, albedo, metallic, roughness, mix(vec3<f32>(0.04), albedo, metallic));
        }
        // ⚠ One lookup for toon and plain surfaces: a toon pipeline shades both,
        // and with a loop for each it held all of the lookup twice.
        var shadow: f32 = 1.0;
        if (reads) {
            shadow = light_shadow_tent(light, light_idx, in.world_position, normal, receives_shadows, select(SHADOW_TENT_PBR, SHADOW_TENT_TOON, toon));
        }
        if (!toon) {
            color += radiance * shadow;
            continue;
        }
        if (reads) {
            shadow = toon_shadow(style_index, shadow, texels);
        }
        var kept: f32 = 1.0;
        // At its lightest a surface has nothing of that tone.
        if (PROBE_LIT && (use_ramp || tells * shadow < 1.0)) {
            let around_here = unpack2x16float(told_rest & 0xffffu).x;
            let rest = unpack4x8unorm(told_rest).zw;
            let number = lamp_number(light.params.z);
            var share = 0.0;
            if (PROBE_IN_AIR) {
                share = f32((toon_told[number / 4u] >> (8u * (number % 4u))) & 255u) / 255.0;
            } else {
                // Read here, and not before the loop: what that would have to keep while a shadow is looked up lets fewer pixels run side by side.
                let sides = toon_sides();
                let place = unpack2x16unorm(toon_told.x) * sides * vec2<f32>(1.0, 2.0) + vec2<f32>(f32(number / 4u) * sides.x, env.probe_toon.x);
                let four = textureSampleLevel(env_brdf_lut, env_sampler, place * env.probe_flags.yz, 0.0);
                share = dot(four, select(vec4<f32>(0.0), vec4<f32>(1.0), vec4<u32>(number % 4u) == vec4<u32>(0u, 1u, 2u, 3u)));
            }
            let sun = u32(light.direction_kind.w) == 0u;
            kept = toon_kept(share, rest.x, select(length(light.position_range.xyz - in.world_position), 0.0, sun));
            let around = select(0.0, saturate((around_here * PI / max(toon_bright(radiance), 1.0e-9) - TOON_AROUND.x) / (TOON_AROUND.y - TOON_AROUND.x)), sun);
            kept = max(around * around, kept);
            kept = mix(kept, 1.0, rest.y);
        }
        var tone: vec3<f32>;
        var level: f32;
        if (use_ramp) {
            // The ramp's tone for the angle, down to its darkest end in shadow.
            let lit_tone = textureSampleLevel(ramp_texture, material_sampler, vec2<f32>(tells, 0.5), 0.0).rgb;
            let dark_tone = textureSampleLevel(ramp_texture, material_sampler, vec2<f32>(0.0, 0.5), 0.0).rgb;
            tone = mix(dark_tone * kept, lit_tone, shadow);
            level = tells * shadow;
        } else {
            // A shadow pulls the band down into the shadow tone.
            level = tells * shadow;
            tone = mix(styles[style_index].shadow_tint.rgb * (TOON_SHADOW_LEAK * kept), vec3<f32>(1.0), level);
        }
        lit_max = max(lit_max, level);
        // On Lambert's scale (`calculate_light_pbr`'s albedo / PI): a toon
        // surface at full light is as bright as its PBR twin, so the same
        // 2.5 sun lights both and a toon scene is not washed out.
        color = color + albedo * tone * radiance / PI;
        if (paints_dot) {
            let spot = painted * shadow * gloss;
            color = color + spot * radiance * mix(vec3<f32>(1.0), albedo, metallic);
        }
    }
    if (rim > 0.0) {
        color = color + rim * styles[style_index].rim.rgb * (0.25 + 0.75 * lit_max);
    }
    return color;
}

/// The toon model: `shade`'s second half for a surface with a style.
fn shade_toon(
    in: VertexOut,
    style_index: u32,
    cluster: ClusterOffset,
    albedo: vec3<f32>,
    alpha: f32,
    emissive: vec3<f32>,
    normal: vec3<f32>,
    view_dir: vec3<f32>,
    metallic: f32,
    roughness: f32,
    ambient: vec3<f32>,
    receives_shadows: bool,
    fog: f32,
    dp_dx: vec3<f32>,
    dp_dy: vec3<f32>,
) -> Shaded {
    let color = shade_lights(in, true, style_index, cluster, albedo, normal, view_dir, metallic, roughness, ambient, receives_shadows, packed_sides(dp_dx, dp_dy));
    return Shaded(color + emissive, alpha, false, fog);
}

// ─── Fragment Shader (LDR: the picture as it has always looked) ───────────

@fragment
fn fs_main(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    // Double-sided meshes (cloth, foliage, ribbons) disable back-face culling;
    // flip the shading normal on back faces so garment interiors light naturally.
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    sun_see(surf.world_normal, surf.world_position, in.clip_position.xy, sun_tent_of(in.style), in.receive_shadows > 0.5 && in.unlit <= 0.5);
    toon_see(surf);
    // What smooths the air's steps (`air_smooth`), so that the lights keep one number and not the pixel's place.
    var smooths: f32 = 0.0;
    if (!air_none()) {
        smooths = air_half_level(in.clip_position.xy);
    }
    let shaded = shade(surf);
    var color = shaded.color;
    // Unlit skipped tone mapping before this refactor and still does; `shade`
    // no longer saturates for it, so this path does — `pow(saturate(x), ..)`
    // is exactly what the old inline unlit branch computed. `aces_filmic`
    // already saturates its own output, so wrapping it again below is a
    // no-op for the lit path, not a second clamp with different behaviour.
    //
    // Fog (docs/RENDERING.md → "Environment") joins a lit pixel as radiance,
    // before the tone map, so it matches a sky of the same colour; an unlit
    // pixel is never tone-mapped, so it fades toward the fog colour as a lit
    // surface in full fog shows it. `shaded.fog` is 0 with no fog.
    if (!shaded.unlit) {
        if (shaded.fog > 0.0) {
            color = mix(color, env.fog_color.rgb, shaded.fog);
        }
        color = aces_filmic(air_over(color, in.world_position));
    } else {
        if (shaded.fog > 0.0) {
            color = mix(color, aces_filmic(env.fog_color.rgb), shaded.fog);
        }
        color = air_over_shown(color, in.world_position);
    }
    color = pow(saturate(color), vec3<f32>(1.0 / 2.2)) + smooths;
    return vec4<f32>(color, shaded.alpha);
}

// ─── Fragment Shader (HDR: feeds the post-processing composite pass) ──────
//
// Selected instead of `fs_main` by `ForwardPipeline`'s HDR pipeline variants
// (`fragment.entryPoint = "fs_main_hdr"`), built only while some camera's
// `PostProcess` is active (docs/RENDERING.md → "Post-processing"). Identical
// lighting to `fs_main`, but returns the **linear, un-tone-mapped** colour —
// bloom needs genuine unclamped radiance to threshold against, and the
// composite pass applies exactly one tone-mapping curve and one gamma encode
// over the whole graded image, not one per draw.
@fragment
fn fs_main_hdr(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    sun_see(surf.world_normal, surf.world_position, in.clip_position.xy, sun_tent_of(in.style), in.receive_shadows > 0.5 && in.unlit <= 0.5);
    toon_see(surf);
    let shaded = shade(surf);
    var color = shaded.color;
    if (shaded.fog > 0.0) {
        color = mix(color, env.fog_color.rgb, shaded.fog);
    }
    return vec4<f32>(air_over(color, in.world_position), shaded.alpha);
}
