// The materials of a height-mapped terrain (docs/RENDERING.md -> "Ground
// materials"): up to eight `TerrainMaterials` rows painted in order over the
// terrain's own material, each where its slope, its height and its mask say,
// blended where they meet. `terrain/ground_rules.zig` says the same on the CPU
// (what the scatter grows on); keep the two in step.
//
// After `pbr.wgsl` in a module of its own (`gpu/height_ground.zig`): a pixel
// works out its albedo, metal, roughness and normal here and is lit by the
// engine's own `shade_maps`, so shadows, fog, the sky and every light are the
// same as on any surface. The shader every other surface is drawn with does
// not hold a line of it.
//
// **No repeat seen across kilometres**: a picture is read twice, each read
// turned and shifted by a variant index that wanders slowly over the ground
// (a value noise a few repeats across), and the two blended as the index runs
// from one variant to the next. Nothing about it repeats, at any distance, for
// two reads a material; a second, larger scale would only move the repeat
// further out, and a cell grid with its own turn would need four reads to hide
// the cells' edges.

struct GroundLayer {
    // .rgb the albedo factor (linear), .a the picture's layer + 1 (0: none).
    color: vec4<f32>,
    // .x roughness, .y metallic, .z repeats a metre, .w the normal map's layer + 1 (0: none).
    surface: vec4<f32>,
    // .x the gentlest, .y the steepest, .z the blend, in degrees; .w the mask's layer + 1 (0: none, -1: missing).
    slope: vec4<f32>,
    // .x the lowest, .y the highest, .z the blend, in metres over black; .w the normal map's strength.
    height: vec4<f32>,
};

struct Ground {
    // The terrain's inverse model, the row that gives its own height.
    local_y: vec4<f32>,
    // .x the map's side in metres, .y rows in use.
    shape: vec4<f32>,
    // [0] the terrain's own material, [1 + i] row i.
    layers: array<GroundLayer, 9>,
};

@group(3) @binding(0) var<uniform> ground: Ground;
@group(3) @binding(1) var ground_colors: texture_2d_array<f32>;
@group(3) @binding(2) var ground_normals: texture_2d_array<f32>;
@group(3) @binding(3) var ground_masks: texture_2d_array<f32>;
@group(3) @binding(4) var ground_sampler: sampler;
@group(3) @binding(5) var ground_mask_sampler: sampler;

const GROUND_LOWEST: f32 = -10000.0;
const GROUND_HIGHEST: f32 = 10000.0;
/// Metres between the knots of the wavering a height edge is given.
const GROUND_WAVER_CELL: f32 = 16.0;
/// Repeats of a picture across one knot of its variant index.
const GROUND_VARIANT_CELL: f32 = 2.5;
/// Variants the index runs through.
const GROUND_VARIANTS: f32 = 8.0;
/// A share below this is not read.
const GROUND_LEAST: f32 = 0.004;

fn ground_smooth(low: f32, high: f32, x: f32) -> f32 {
    if (!(high > low)) {
        return select(0.0, 1.0, x >= low);
    }
    let t = clamp((x - low) / (high - low), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

/// `ground_rules.within`.
fn ground_within(value: f32, low: f32, high: f32, blend: f32, open_low: bool, open_high: bool) -> f32 {
    let half = max(blend, 0.0) * 0.5;
    var rise = 1.0;
    if (!open_low) {
        rise = ground_smooth(low - half, low + half, value);
    }
    var fall = 1.0;
    if (!open_high) {
        fall = 1.0 - ground_smooth(high - half, high + half, value);
    }
    return rise * fall;
}

/// `ground_rules.hashOf`.
fn ground_hash(column: i32, row: i32) -> u32 {
    var hash = (bitcast<u32>(column) * 0x8da6b343u) ^ (bitcast<u32>(row) * 0xd8163841u);
    hash = (hash ^ (hash >> 16u)) * 0x7feb352du;
    hash = (hash ^ (hash >> 15u)) * 0x846ca68bu;
    return hash ^ (hash >> 16u);
}

fn ground_knot(column: i32, row: i32) -> f32 {
    return f32(ground_hash(column, row) >> 8u) / 16777216.0;
}

/// A smooth value noise 0…1, one knot a unit: `ground_rules.waver` at
/// `point / waver_cell`.
fn ground_noise(point: vec2<f32>) -> f32 {
    let cell = floor(point);
    let column = i32(clamp(cell.x, -1.0e9, 1.0e9));
    let row = i32(clamp(cell.y, -1.0e9, 1.0e9));
    let part = point - cell;
    let blend = part * part * (3.0 - 2.0 * part);
    let top = mix(ground_knot(column, row), ground_knot(column + 1, row), blend.x);
    let bottom = mix(ground_knot(column, row + 1), ground_knot(column + 1, row + 1), blend.x);
    return mix(top, bottom, blend.y);
}

/// The turn (cosine, sine) and shift of variant `index`.
fn ground_variant(index: f32, layer: u32) -> vec4<f32> {
    let hash = ground_hash(i32(index), i32(layer) * 7919);
    let angle = f32(hash & 0xffffu) / 65536.0 * 6.2831853;
    let shift = vec2<f32>(f32((hash >> 16u) & 0xffu), f32(hash >> 24u)) / 256.0;
    return vec4<f32>(cos(angle), sin(angle), shift);
}

fn ground_turn(v: vec2<f32>, turn: vec4<f32>) -> vec2<f32> {
    return vec2<f32>(turn.x * v.x - turn.y * v.y, turn.y * v.x + turn.x * v.y);
}

/// The other way round: a vector of a turned picture in the ground's frame.
fn ground_unturn(v: vec2<f32>, turn: vec4<f32>) -> vec2<f32> {
    return vec2<f32>(turn.x * v.x + turn.y * v.y, -turn.y * v.x + turn.x * v.y);
}

/// What one material reads at a place: its picture's colour and its normal map
/// in the ground's frame, each two reads blended across the variant index.
struct GroundRead {
    color: vec3<f32>,
    normal: vec3<f32>,
};

fn ground_read(layer: GroundLayer, index: u32, place: vec2<f32>, d_x: vec2<f32>, d_y: vec2<f32>) -> GroundRead {
    var read: GroundRead;
    read.color = vec3<f32>(1.0);
    read.normal = vec3<f32>(0.0, 0.0, 1.0);
    let picture = i32(layer.color.a) - 1;
    let normals = i32(layer.surface.w) - 1;
    if (picture < 0 && normals < 0) {
        return read;
    }
    let repeats = layer.surface.z;
    let uv = place * repeats;
    let uv_x = d_x * repeats;
    let uv_y = d_y * repeats;
    let wander = ground_noise(uv / GROUND_VARIANT_CELL + vec2<f32>(37.0, 91.0) * f32(index)) * GROUND_VARIANTS;
    let first = floor(wander);
    let share = smoothstep(0.25, 0.75, wander - first);
    let a = ground_variant(first, index);
    let b = ground_variant(first + 1.0, index);
    let uv_a = ground_turn(uv, a) + a.zw;
    let uv_b = ground_turn(uv, b) + b.zw;
    if (picture >= 0) {
        let color_a = textureSampleGrad(ground_colors, ground_sampler, uv_a, picture, ground_turn(uv_x, a), ground_turn(uv_y, a)).rgb;
        let color_b = textureSampleGrad(ground_colors, ground_sampler, uv_b, picture, ground_turn(uv_x, b), ground_turn(uv_y, b)).rgb;
        read.color = mix(color_a, color_b, share);
    }
    if (normals >= 0) {
        let normal_a = texel_normal(textureSampleGrad(ground_normals, ground_sampler, uv_a, normals, ground_turn(uv_x, a), ground_turn(uv_y, a)).xyz);
        let normal_b = texel_normal(textureSampleGrad(ground_normals, ground_sampler, uv_b, normals, ground_turn(uv_x, b), ground_turn(uv_y, b)).xyz);
        let strength = layer.height.w;
        let tilted_a = vec3<f32>(ground_unturn(normal_a.xy, a) * strength, normal_a.z);
        let tilted_b = vec3<f32>(ground_unturn(normal_b.xy, b) * strength, normal_b.z);
        read.normal = normalize(mix(tilted_a, tilted_b, share));
    }
    return read;
}

/// `ground_rules.rowWeight`.
fn ground_weight(layer: GroundLayer, slope: f32, height: f32, waver: f32, uv: vec2<f32>, duv_x: vec2<f32>, duv_y: vec2<f32>) -> f32 {
    let steep = ground_within(slope, layer.slope.x, layer.slope.y, layer.slope.z, layer.slope.x <= 0.0, layer.slope.y >= 90.0);
    let level_at = height + (waver - 0.5) * layer.height.z;
    let level = ground_within(level_at, layer.height.x, layer.height.y, layer.height.z, layer.height.x <= GROUND_LOWEST, layer.height.y >= GROUND_HIGHEST);
    var masked = 1.0;
    let code = i32(layer.slope.w);
    if (code > 0) {
        masked = textureSampleGrad(ground_masks, ground_mask_sampler, uv, code - 1, duv_x, duv_y).r;
    } else if (code < 0) {
        masked = 0.0;
    }
    return clamp(steep * level * masked, 0.0, 1.0);
}

fn shade_ground(in: VertexOut) -> Shaded {
    // Every derivative first, in uniform control flow: the reads below take
    // theirs from these.
    let size = ground.shape.x;
    let uv = in.uv.xy;
    let place = (uv - vec2<f32>(0.5)) * size;
    let duv_dx = dpdx(uv);
    let duv_dy = dpdy(uv);
    var maps: Maps;
    maps.dp_dx = dpdx(in.world_position);
    maps.dp_dy = dpdy(in.world_position);
    maps.duv_dx = duv_dx * size;
    maps.duv_dy = duv_dy * size;
    // What the textures are read with: as sharp as the screen, however large
    // the scene is drawn.
    let duv_x = duv_dx * scene.gradient_scale;
    let duv_y = duv_dy * scene.gradient_scale;
    let d_x = duv_x * size;
    let d_y = duv_y * size;

    let normal = normalize(in.world_normal);
    let slope = degrees(acos(clamp(normal.y, -1.0, 1.0)));
    let height = dot(ground.local_y, vec4<f32>(in.world_position, 1.0));
    let waver = ground_noise(place / GROUND_WAVER_CELL);

    // Each row covers the ones before it by its weight (`ground_rules.shares`).
    let rows = u32(ground.shape.y);
    var shares: array<f32, 9>;
    var left = 1.0;
    for (var row = 8u; row >= 1u; row = row - 1u) {
        var weight = 0.0;
        if (row <= rows) {
            weight = ground_weight(ground.layers[row], slope, height, waver, uv, duv_x, duv_y);
        }
        shares[row] = left * weight;
        left = left * (1.0 - weight);
    }
    shares[0] = left;

    var albedo = vec3<f32>(0.0);
    var roughness = 0.0;
    var metallic = 0.0;
    var bent = vec3<f32>(0.0);
    var any_normal = 0.0;
    for (var index = 0u; index < 9u; index = index + 1u) {
        let share = shares[index];
        if (share < GROUND_LEAST) {
            continue;
        }
        let layer = ground.layers[index];
        let read = ground_read(layer, index, place, d_x, d_y);
        albedo = albedo + share * layer.color.rgb * read.color;
        roughness = roughness + share * layer.surface.x;
        metallic = metallic + share * layer.surface.y;
        bent = bent + share * read.normal;
        any_normal = max(any_normal, select(0.0, 1.0, layer.surface.w > 0.0));
    }
    maps.base = vec4<f32>(albedo, 1.0);
    maps.emissive = vec3<f32>(0.0);
    maps.surface = vec3<f32>(1.0, roughness, metallic);
    maps.occlusion = 1.0;
    maps.tangent_normal = normalize(select(vec3<f32>(0.0, 0.0, 1.0), bent, dot(bent, bent) > 1e-8));

    var surf = in;
    surf.material = vec4<f32>(1.0, 1.0, 1.0, in.material.w);
    surf.pbr = vec4<f32>(1.0, 1.0, 0.0, in.pbr.w);
    surf.emissive = vec4<f32>(0.0, 0.0, 0.0, any_normal);
    return shade_maps(surf, maps);
}

@fragment
fn fs_ground(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    let shaded = shade_ground(surf);
    var color = shaded.color;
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
    return vec4<f32>(air_smooth(pow(saturate(color), vec3<f32>(1.0 / 2.2)), in.clip_position), shaded.alpha);
}

@fragment
fn fs_ground_hdr(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    let shaded = shade_ground(surf);
    var color = shaded.color;
    if (shaded.fog > 0.0) {
        color = mix(color, env.fog_color.rgb, shaded.fog);
    }
    return vec4<f32>(air_over(color, in.world_position), shaded.alpha);
}
