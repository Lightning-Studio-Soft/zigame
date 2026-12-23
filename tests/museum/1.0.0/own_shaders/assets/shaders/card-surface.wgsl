// The last three rows of the test card (card-sky.wgsl says what that is): whole surfaces, numbers the engine keeps for a
// pixel, and helpers of this game's own.

const SKY_VIEW: f32 = 0.35;
const step: f32 = 0.25;

struct ProbeLight {
    toward: vec3<f32>,
    amount: f32,
}

// How thick the air is at a height, in metres.
fn air_density(height: f32) -> f32 {
    return exp(-max(height, 0.0) / 1.6);
}

// What is seen of the sky in a direction, through the air before it.
fn sky_view(direction: vec3<f32>) -> vec3<f32> {
    let haze = air_density(direction.y * 4.0);
    return mix(sky_radiance(direction), vec3<f32>(0.9, 0.75, 0.6), haze * 0.6);
}

// The light a probe holds, on a surface that faces `normal`.
fn probe_light(probe: ProbeLight, normal: vec3<f32>) -> vec3<f32> {
    return sky_view(probe.toward) * max(dot(normal, probe.toward), 0.0) * probe.amount;
}

// A vertex's colour under a light.
fn lit_vertex(color: vec3<f32>, light: vec3<f32>) -> vec3<f32> {
    return color * (light + vec3<f32>(SKY_VIEW));
}

const across: f32 = 10.0;
const down: f32 = 7.0;
const tile_metres: f32 = 2.0;

// The tile a place in the world is on, and where on it.
struct Tile {
    p: vec2<f32>,
    column: u32,
    row: u32,
}

fn tile_at(place: vec3<f32>) -> Tile {
    let board = place.xz / tile_metres + vec2<f32>(across, down) * 0.5;
    let cell = clamp(floor(board), vec2<f32>(0.0), vec2<f32>(across - 1.0, down - 1.0));
    return Tile(clamp(board - cell, vec2<f32>(0.0), vec2<f32>(1.0)), u32(cell.x), u32(cell.y));
}

// What a tile shows, with a line around it.
fn framed(color: vec3<f32>, p: vec2<f32>) -> vec4<f32> {
    let edge = min(min(p.x, 1.0 - p.x), min(p.y, 1.0 - p.y));
    if (edge < 0.02) {
        return vec4<f32>(vec3<f32>(0.02), 1.0);
    }
    return vec4<f32>(max(color, vec3<f32>(0.0)), 1.0);
}

fn as_color(direction: vec3<f32>) -> vec3<f32> {
    return direction * 0.5 + vec3<f32>(0.5);
}

// Every direction there is: once around across the tile, from overhead to underfoot down it.
fn direction_at(p: vec2<f32>) -> vec3<f32> {
    let turn = (p.x - 0.5) * 2.0 * PI;
    let height = (0.5 - p.y) * PI;
    return vec3<f32>(sin(turn) * cos(height), sin(height), -cos(turn) * cos(height));
}

// A ball lying on the tile, seen from above: its normal, and 1 where it is.
fn ball(p: vec2<f32>) -> vec4<f32> {
    let flat_at = (p - vec2<f32>(0.5)) * 2.2;
    let left_over = 1.0 - dot(flat_at, flat_at);
    if (left_over <= 0.0) {
        return vec4<f32>(0.0, 1.0, 0.0, 0.0);
    }
    return vec4<f32>(flat_at.x, sqrt(left_over), flat_at.y, 1.0);
}

// The first light of a kind (0 the sun, 1 a point, 2 a spot), or how many there are without one.
fn first_light(kind: f32) -> u32 {
    for (var i: u32 = 0u; i < scene.light_count; i = i + 1u) {
        if (lights[i].direction_kind.w == kind) {
            return i;
        }
    }
    return scene.light_count;
}

fn surface_tile(n: u32, p: vec2<f32>, s: Surface, v: VertexOut, maps: Maps, whole: Shaded, mapped: Shaded, toon: Shaded) -> vec3<f32> {
    switch n {
        case 0u: { return vec3<f32>(toon_level(1u, p.x)); }
        case 1u: { return vec3<f32>(toon_shadow(1u, p.x, p.y * 4.0)); }
        case 2u: { return vec3<f32>(face_light(1u, direction_at(p), p)); }
        case 3u: { return toon.color; }
        case 4u: { return whole.color; }
        case 5u: { return mapped.color; }
        case 6u: { return as_color(mapped_normal(v, s.normal, maps)); }
        case 7u: { return as_color(bend_normal(s.normal, maps.dp_dx, maps.dp_dy, maps.duv_dx, maps.duv_dy, normalize(vec3<f32>(p - vec2<f32>(0.5), 0.7)))); }
        case 8u: { return as_color(texel_normal(vec3<f32>(p, 0.0))); }
        default: { return vec3<f32>(fract(map_uv(v, UV1_NORMAL) * 4.0), 0.0); }
    }
}

fn number_tile(n: u32, p: vec2<f32>, s: Surface, maps: Maps) -> vec3<f32> {
    let pixel = s.clip_position.xy;
    let sun = first_light(0.0);
    switch n {
        case 0u: { return vec3<f32>(occluder_dither_threshold(pixel)); }
        case 1u: { return vec3<f32>(select(0.0, 1.0, faded_out(p.x, pixel))); }
        case 2u: { return fract(s.world_position.zxz * vec3<f32>(1.0, 0.5, 2.0)); }
        // How many lights reach here.
        case 3u: { return vec3<f32>(f32(cluster_offsets[get_cluster_index(s.clip_position)].count) * 0.25); }
        case 4u: {
            // Which of the three kinds of light has a map of its own: the sun, the lamp, the beam.
            let asked = first_light(floor(p.x * 3.0));
            return vec3<f32>(f32(get_shadow_index_for_light(asked)) + 1.0, f32(get_spot_shadow_index(asked)) + 1.0, f32(owned_map(shadow_data.spot_indices, shadow_data.spot_count, asked)) + 1.0) * 0.7;
        }
        case 5u: { return vec3<f32>(fog_factor(s.world_position + vec3<f32>(0.0, 0.0, -80.0 * p.x))); }
        case 6u: { return vec3<f32>(select(0.0, 0.8, pcss_filter_taps() > 0u), select(0.0, 0.5, env_active()), scene.ambient); }
        case 7u: { return vec3<f32>(shadow_texels_per_pixel(maps.dp_dx, maps.dp_dy, lights[sun].direction_kind.xyz, 0.1 + p.x)); }
        case 8u: { return tent_axis(p.x, 8.0, 1).weights; }
        default: {
            let ramp = textureSampleLevel(ramp_texture, material_sampler, p, 0.0).r;
            let panorama = textureSampleLevel(env_background, env_sampler, p, 0.0).g;
            return vec3<f32>(textureSampleLevel(env_brdf_lut, env_sampler, p, 0.0).r, ramp * p.x, panorama);
        }
    }
}

fn own_tile(n: u32, p: vec2<f32>, s: Surface, alphas: vec3<f32>) -> vec3<f32> {
    let shape = ball(p);
    switch n {
        case 0u: { return vec3<f32>(air_density(p.y * 4.0)); }
        case 1u: { return sky_view(direction_at(p)); }
        case 2u: { return probe_light(ProbeLight(normalize(vec3<f32>(0.4, 0.8, -0.3)), 1.5), shape.xyz); }
        case 3u: { return lit_vertex(s.color.rgb, vec3<f32>(p, 0.4)); }
        case 4u: { return vec3<f32>(floor(p.x / step) * step); }
        case 5u: { return s.base_color; }
        case 6u: { return s.emissive + vec3<f32>(s.metallic, s.roughness, s.occlusion) * 0.5; }
        case 7u: { return vec3<f32>(s.screen_uv, 0.3 + 0.3 * sin(s.time)); }
        case 8u: { return s.view_dir * 0.5 + vec3<f32>(0.5); }
        default: { return alphas * p.y; }
    }
}

fn surface(in: Surface) -> vec4<f32> {
    let tile = tile_at(in.world_position);
    var v: VertexOut;
    v.clip_position = in.clip_position;
    v.world_position = in.world_position;
    v.world_normal = in.normal;
    v.uv = vec4<f32>(in.uv, in.uv.yx);
    v.material = vec4<f32>(in.base_factor, in.alpha);
    v.pbr = vec4<f32>(0.2, 0.6, 1.0, 0.0);
    v.receive_shadows = in.receive_shadows;
    v.emissive = vec4<f32>(in.emissive_factor, 1.0);
    v.color = in.color;
    // What reads a texture with the pixel's own footprint comes first, once, outside every branch. So do these three shades:
    // Direct3D 12's older compiler refuses them inside a `switch`.
    let maps = read_maps(v);
    let whole = shade(v);
    let mapped = shade_maps(v, maps);
    let toon = shade_toon(v, 1u, cluster_offsets[get_cluster_index(in.clip_position)], vec3<f32>(0.9, 0.5, 0.4), 1.0, vec3<f32>(0.0), ball(tile.p).xyz, vec3<f32>(0.0, 1.0, 0.0), 0.0, 0.4, vec3<f32>(0.08), true, 0.0, maps.dp_dx, maps.dp_dy);
    let again = zg_surface(v);
    zg_occluder_fade(v);
    var color: vec3<f32>;
    if (tile.row == 4u) {
        color = surface_tile(tile.column, tile.p, again, v, maps, whole, mapped, toon);
    } else if (tile.row == 5u) {
        color = number_tile(tile.column, tile.p, in, maps);
    } else {
        color = own_tile(tile.column, tile.p, in, vec3<f32>(whole.alpha, mapped.alpha, toon.alpha));
    }
    return framed(color, tile.p);
}
