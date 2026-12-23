// The first two rows of the test card: the sky, and the formulas a lit surface is worked out with.
//
// The card is a floor of tiles, ten across and seven down, each showing what one of the engine's
// functions answers. A tile's own `p` runs from 0 to 1 across it and from 0 to 1 down it.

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

// Every direction there is: once around across the tile, from overhead to underfoot down it.
fn direction_at(p: vec2<f32>) -> vec3<f32> {
    let turn = (p.x - 0.5) * 2.0 * PI;
    let height = (0.5 - p.y) * PI;
    return vec3<f32>(sin(turn) * cos(height), sin(height), -cos(turn) * cos(height));
}

fn sky_tile(n: u32, p: vec2<f32>) -> vec3<f32> {
    let direction = direction_at(p);
    switch n {
        case 0u: { return sky_radiance(direction); }
        case 1u: { return sky_gradient(1.0 - p.y * 2.0); }
        case 2u: { return atmosphere_sky(direction); }
        case 3u: { return atmosphere_radiance(direction); }
        case 4u: {
            // From the ground to four fifths of the way up, and a third of the way around.
            let height = mix(env.atmosphere_camera.w, env.atmosphere_shape.x, 0.8 * (1.0 - p.y));
            let point = vec3<f32>(sin(p.x * 2.0), cos(p.x * 2.0), 0.0) * height;
            let depth = atmosphere_light_depth(point);
            return vec3<f32>(exp(-depth.x * env.atmosphere_scatter.b * 6.0), exp(-depth.y * env.atmosphere_scatter.w * 6.0), depth.z * 0.5);
        }
        case 5u: {
            let hit = atmosphere_intersect(vec3<f32>(0.0, 0.0, 3.0), normalize(vec3<f32>(p.x - 0.5, 0.5 - p.y, -1.0)), 1.0);
            return vec3<f32>(hit.x * 0.3, hit.y * 0.2, hit.z);
        }
        case 6u: { return env_specular_sample(direction, p.x); }
        case 7u: { return sh_irradiance(direction); }
        case 8u: { return vec3<f32>(env_brdf(p.x, p.y), 0.0); }
        default: { return vec3<f32>(equirect_uv(direction), env_panorama_direction(direction).x * 0.5 + 0.5); }
    }
}

fn formula_tile(n: u32, p: vec2<f32>) -> vec3<f32> {
    let f0 = vec3<f32>(p.y * 0.9, 0.3, 0.04);
    switch n {
        case 0u: { return fresnel_schlick(p.x, f0); }
        case 1u: { return fresnel_schlick_roughness(p.x, f0, p.y); }
        case 2u: {
            let share = distribution_ggx(0.7 + 0.3 * p.x, 0.1 + 0.9 * p.y);
            return vec3<f32>(share / (1.0 + share));
        }
        case 3u: { return vec3<f32>(geometry_schlick_ggx(p.x, p.y)); }
        case 4u: { return vec3<f32>(geometry_smith(p.x, p.y, 0.6)); }
        case 5u: { return vec3<f32>(attenuation(p.x * 6.0, 1.0 + p.y * 5.0)); }
        case 6u: { return aces_filmic(vec3<f32>(p.x * 4.0, p.y * 4.0, 1.0)); }
        case 7u: { return reinhard_tonemap(vec3<f32>(p.x * 4.0, p.y * 4.0, 1.0)); }
        case 8u: {
            // The disk's own points, as dots.
            var nearest = 1.0;
            for (var i: u32 = 0u; i < 24u; i = i + 1u) {
                nearest = min(nearest, distance(p * 2.0 - vec2<f32>(1.0), vogel_disk(i, 24u, 0.4) * 0.9));
            }
            return vec3<f32>(1.0 - smoothstep(0.05, 0.08, nearest));
        }
        default: { return vec3<f32>(fract(shadow_noise(vec3<f32>(floor(p * 8.0), 1.0)))); }
    }
}

fn surface(in: Surface) -> vec4<f32> {
    let tile = tile_at(in.world_position);
    var color: vec3<f32>;
    if (tile.row == 0u) {
        color = sky_tile(tile.column, tile.p);
    } else {
        color = formula_tile(tile.column, tile.p);
    }
    return framed(color, tile.p);
}
