// The next two rows of the test card (card-sky.wgsl says what that is): the lights, and their shadows.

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

// What the lights that reach here add up to, a part for each tile that shows one.
struct Around {
    toward: vec3<f32>,
    radiance: vec3<f32>,
    shadow: f32,
    tent: f32,
    texel: f32,
    on_ball: vec3<f32>,
}

fn lights_around(s: Surface, normal: vec3<f32>) -> Around {
    var sum: Around;
    let cluster = cluster_offsets[get_cluster_index(s.clip_position)];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let index = cluster_light_indices[cluster.offset + i];
        let light = lights[index];
        let toward = light_direction(light, s.world_position);
        sum.toward = sum.toward + as_color(toward) * 0.3;
        sum.radiance = sum.radiance + light_radiance(light, s.world_position) * 0.3;
        sum.shadow = sum.shadow + light_shadow(light, index, s.world_position, s.normal, true) * 0.3;
        sum.tent = sum.tent + light_shadow_tent(light, index, s.world_position, s.normal, true, SHADOW_TENT_TOON) * 0.3;
        // A light with a map the tent reads has a texel's width, a point light has none.
        sum.texel = sum.texel + select(0.05, 0.3, light_shadow_texel(light, index, s.world_position) > 0.0);
        let facing = max(dot(normal, toward), 0.0);
        sum.on_ball = sum.on_ball + calculate_light_pbr(light, s.world_position, normal, s.view_dir, vec3<f32>(0.3, 0.5, 0.9), 0.0, 0.5, vec3<f32>(0.04)) * facing;
    }
    return sum;
}

fn light_tile(n: u32, p: vec2<f32>, s: Surface, direct: vec3<f32>, sum: Around) -> vec3<f32> {
    let shape = ball(p);
    switch n {
        case 0u: {
            // A lamp of the shader's own, built by hand.
            let lamp = GpuLight(
                vec4<f32>(0.0, -1.0, 0.0, 1.0),
                vec4<f32>(1.0, 0.8, 0.5, 6.0),
                vec4<f32>(s.world_position + vec3<f32>(0.6, 1.2, 0.2), 4.0),
                vec4<f32>(0.0),
            );
            return calculate_light_pbr(lamp, s.world_position, shape.xyz, vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(0.9, 0.4, 0.2), 0.1, 0.35, vec3<f32>(0.04)) * shape.w;
        }
        case 1u: { return direct * 0.25; }
        case 2u: { return ambient_light(s); }
        case 3u: {
            let base = vec3<f32>(0.9, 0.7, 0.3);
            return ambient_image_based(shape.xyz, vec3<f32>(0.0, 1.0, 0.0), base, p.x, 0.05 + 0.9 * p.y, mix(vec3<f32>(0.04), base, p.x));
        }
        case 4u: { return sum.toward; }
        case 5u: { return sum.radiance; }
        case 6u: { return vec3<f32>(sum.shadow); }
        case 7u: { return vec3<f32>(sum.tent); }
        case 8u: { return vec3<f32>(sum.texel); }
        default: { return sum.on_ball; }
    }
}

fn shadow_tile(n: u32, p: vec2<f32>, s: Surface) -> vec3<f32> {
    let sun = first_light(0.0);
    let point = first_light(1.0);
    let spot = first_light(2.0);
    let facing = dot(s.normal, -normalize(lights[sun].direction_kind.xyz));
    // Where this place is in the sun's map and in the spot's, and how deep, five centimetres nearer.
    let sun_params = shadow_data.cascade_params[0];
    let in_sun = shadow_data.cascade_view_proj[0] * vec4<f32>(s.world_position, 1.0);
    let sun_at = vec2<f32>(0.5 + in_sun.x * 0.5, 0.5 - in_sun.y * 0.5);
    let sun_depth = in_sun.z - 0.05 / sun_params.y;
    let beam = shadow_data.spot_params[0];
    let in_spot = shadow_data.spot_view_proj[0] * vec4<f32>(s.world_position, 1.0);
    let spot_at = vec2<f32>(0.5 + 0.5 * in_spot.x / in_spot.w, 0.5 - 0.5 * in_spot.y / in_spot.w);
    let spot_depth = in_spot.z / in_spot.w - 0.05 * beam.y * beam.z / (in_spot.w * in_spot.w * (beam.z - beam.y));
    switch n {
        case 0u: { return vec3<f32>(sample_sun_shadow(s.world_position, s.normal, facing)); }
        case 1u: { return vec3<f32>(sample_sun_shadow_tent(s.world_position, s.normal, facing, SHADOW_TENT_TOON)); }
        case 2u: { return vec3<f32>(sample_cascade(0u, s.world_position, s.normal, facing, SHADOW_TENT_PBR, true)); }
        case 3u: {
            let place = lights[point].position_range;
            return vec3<f32>(sample_point_shadow(s.world_position, place.xyz, place.w, get_shadow_index_for_light(point)));
        }
        case 4u: {
            let place = lights[spot].position_range.xyz;
            let toward = normalize(place - s.world_position);
            return vec3<f32>(sample_spot_shadow(s.world_position, s.normal, dot(s.normal, toward), place, get_spot_shadow_index(spot), SHADOW_TENT_PBR));
        }
        case 5u: { return vec3<f32>(spot_lit(spot_at, 0, spot_depth)); }
        case 6u: { return vec3<f32>(spot_pcss(0, spot_at, spot_depth, in_spot.w, vec4<f32>(0.25, beam.yzw), shadow_noise(s.world_position))); }
        case 7u: { return vec3<f32>(sun_lit(sun_at, 0, sun_depth)); }
        case 8u: { return vec3<f32>(sun_tent(sun_at, 0, sun_depth, SHADOW_TENT_PBR)); }
        default: { return vec3<f32>(sun_pcss(0, sun_at, sun_depth, sun_params, shadow_noise(s.world_position))); }
    }
}

fn surface(in: Surface) -> vec4<f32> {
    let tile = tile_at(in.world_position);
    // What goes over the lights comes first, once, outside every branch.
    let direct = direct_light(in);
    let sum = lights_around(in, ball(tile.p).xyz);
    var color: vec3<f32>;
    if (tile.row == 2u) {
        color = light_tile(tile.column, tile.p, in, direct, sum);
    } else {
        color = shadow_tile(tile.column, tile.p, in);
    }
    return framed(color, tile.p);
}
