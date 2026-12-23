// Rain, snow and sand (docs/RENDERING.md → "Rain, snow and sand"): one compute
// pass that says for each drop where it is, whether the sky is open over it,
// and how much light it sends to the camera. A drop has no state: it is one of
// a box of them that goes on for ever, moved by how far its kind has fallen and
// the wind has carried it, so every frame knows all of them anew.
//
// Concatenated after `air.wgsl`, whose look-ups of the sun and the lamps these
// ask, and `downfall_frame.wgsl`. `environment/downfall.zig` has the numbers.

@group(1) @binding(8) var<uniform> fall: FallFrame;
@group(1) @binding(9) var fall_map: texture_depth_2d;
@group(1) @binding(10) var<storage, read_write> fall_out: array<FallDrop>;

/// Three numbers from 0 to 1 of a drop's own (a PCG hash of three words).
fn fall_chance(index: u32, turn: u32, layer: u32) -> vec3<f32> {
    var v = vec3<u32>(index, turn, layer) * 1664525u + 1013904223u;
    v.x = v.x + v.y * v.z;
    v.y = v.y + v.z * v.x;
    v.z = v.z + v.x * v.y;
    v = v ^ (v >> vec3<u32>(16u));
    v.x = v.x + v.y * v.z;
    v.y = v.y + v.z * v.x;
    v.z = v.z + v.x * v.y;
    return vec3<f32>(v >> vec3<u32>(8u)) / 16777216.0;
}

/// A place as the map from above has it: along its sides, and over its middle.
fn fall_on_map(point: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(
        dot(fall.map_u.xyz, point) + fall.map_u.w,
        dot(fall.map_v.xyz, point) + fall.map_v.w,
        dot(fall.map_up.xyz, point) + fall.map_up.w);
}

/// How high the first thing under the sky stands there; far down where there is
/// none, or where the map ends.
fn fall_ground(at: vec2<f32>) -> f32 {
    let texel = vec2<i32>(floor((at / fall.map.x + 0.5) * fall.map.w));
    if (any(texel < vec2<i32>(0)) || any(texel >= vec2<i32>(i32(fall.map.w)))) {
        return -1e6;
    }
    let depth = textureLoad(fall_map, texel, 0);
    return select(fall.map.y - depth * fall.map.z, -1e6, depth >= 1.0);
}

/// Whether what falls along `velocity` comes to `at` from the open sky: nothing
/// over it, and nothing in its way for the last metres.
fn fall_reaches(at: vec3<f32>, velocity: vec3<f32>) -> bool {
    if (at.z < fall_ground(at.xy) - 0.03) {
        return false;
    }
    let down = max(-dot(fall.up.xyz, velocity), 0.5);
    var back = -vec2<f32>(dot(fall.map_u.xyz, velocity), dot(fall.map_v.xyz, velocity)) / down;
    if (down < 4.0) {
        // Snow and sand whirl about behind a wall: it keeps them off the strip
        // beside it, not off as much as the straight way in would have it.
        back = back * min(1.0, 0.5 / max(length(back), 1e-3));
    }
    for (var rise = 0.7; rise < 12.0; rise = rise * 2.1) {
        // What is nearly level comes from the side and never leaves the map.
        let way = back * rise;
        let onward = way * min(1.0, 8.0 / max(length(way), 1e-3));
        if (at.z + rise < fall_ground(at.xy + onward)) {
            return false;
        }
    }
    return true;
}

/// Metres before the camera, which an orthographic one's `w` does not know.
fn fall_depth(clip: vec4<f32>) -> f32 {
    return select(clip.w, scene.cluster_z_near + clip.z * (scene.cluster_z_far - scene.cluster_z_near), scene.orthographic == 1u);
}

/// Whether it is nearer than `least`, or before where an orthographic one begins
/// to see, which may be behind it.
fn fall_behind(clip: vec4<f32>, least: f32) -> bool {
    return select(clip.w <= least, clip.z < 0.0, scene.orthographic == 1u);
}

/// The light a drop at `point` sends to the camera, for a white one.
fn fall_light(point: vec3<f32>, clip: vec4<f32>, straight: f32) -> vec3<f32> {
    let ray = fall_ray(point);
    var sum = max(env.sh[0].rgb * 0.282095, vec3<f32>(0.0)) * env.lighting.y;
    let uv = clamp(vec2<f32>(clip.x, -clip.y) / clip.w * 0.5 + 0.5, vec2<f32>(0.0), vec2<f32>(0.9999));
    let cluster = cluster_offsets[cluster_of(uv, fall_depth(clip))];
    for (var i = 0u; i < cluster.count; i = i + 1u) {
        let index = cluster_light_indices[cluster.offset + i];
        let light = lights[index];
        let kind = u32(light.direction_kind.w);
        let strength = light.color_intensity.xyz * light.color_intensity.w;
        if (kind == 0u) {
            let onward = normalize(light.direction_kind.xyz);
            var lit = env_cloud_shade(point, -onward);
            if (light.params.z > 0.5 && lit > 0.0) {
                lit = lit * sun_reaches(point);
            }
            sum = sum + strength * (lit * air_phase(-dot(ray, onward), straight));
            continue;
        }
        let from_lamp = point - light.position_range.xyz;
        let distance = max(length(from_lamp), 0.001);
        let ratio = min(distance / max(light.position_range.w, 0.001), 1.0);
        let window = 1.0 - ratio * ratio * ratio * ratio;
        // Beside the lamp itself one is not brighter than the lamp. A drop
        // shows the whole lamp in it, which the mean over its face is not.
        var share = 4.0 * window * window / (distance * distance + 1.0);
        let onward = from_lamp / distance;
        if (kind == 2u) {
            share = share * smoothstep(light.params.y, light.params.x, dot(onward, normalize(light.direction_kind.xyz)));
        }
        if (share <= 1e-5) {
            continue;
        }
        share = share * lamp_reaches(light, index, point, kind == 2u);
        sum = sum + strength * (share * air_phase(-dot(ray, onward), straight));
    }
    return sum;
}

/// The way a bolt's line has got off its straight one: every fold has smaller
/// ones in it, and both ends stay where they are.
fn fall_folds(part: f32, line: u32, seed: u32) -> vec2<f32> {
    var sum = vec2<f32>(0.0);
    var size = 1.0;
    for (var cells = 4.0; cells < 65.0; cells = cells * 2.0) {
        let at = part * cells;
        let cell = u32(at);
        let one = fall_chance(cell, u32(cells) + line * 128u, seed).xy;
        let next = fall_chance(cell + 1u, u32(cells) + line * 128u, seed).xy;
        sum = sum + (mix(one, next, fract(at)) - 0.5) * size;
        size = size * 0.55;
    }
    return sum * min(1.0, 6.0 * min(part, 1.0 - part));
}

const BOLT_PARTS: u32 = 64u;
const BRANCH_PARTS: u32 = 16u;

/// A corner of a bolt: line 0 comes down from the cloud, the others leave it.
fn fall_corner(layer: FallLayer, line: u32, number: u32) -> vec3<f32> {
    let cloud = layer.velocity.xyz;
    let down = layer.moved.xyz - cloud;
    let long = length(down);
    let ahead = down / long;
    let aside = normalize(cross(ahead, vec3<f32>(0.31, 0.17, 0.93)));
    let other = cross(ahead, aside);
    let seed = layer.places.z;
    let own = fall_chance(line, 3u, seed);
    // A branch begins at a corner of the line itself.
    let root = select(6u + line * 9u + u32(own.x * 6.0), number, line == 0u);
    let along = f32(root) / f32(BOLT_PARTS);
    let folds = fall_folds(along, 0u, seed) * long * 0.13;
    let place = cloud + down * along + aside * folds.x + other * folds.y;
    if (line == 0u) {
        return place;
    }
    let part = f32(number) / f32(BRANCH_PARTS);
    let turn = own.y * 6.2831853;
    let reach = long * (0.12 + 0.16 * own.z);
    let out = normalize(ahead + (aside * cos(turn) + other * sin(turn)) * 0.8);
    let off = fall_folds(part, line, seed) * reach * 0.2;
    return place + out * (reach * part) + aside * off.x + other * off.y;
}

/// One straight piece of lightning, a streak like any other.
fn fall_bolt(layer: FallLayer, index: u32) -> FallDrop {
    var none: FallDrop;
    if (layer.shape.z <= 0.0) {
        return none;
    }
    var line = 0u;
    var number = index;
    if (index >= BOLT_PARTS) {
        line = 1u + (index - BOLT_PARTS) / BRANCH_PARTS;
        number = (index - BOLT_PARTS) % BRANCH_PARTS;
    }
    let one = fall_corner(layer, line, number);
    let next = fall_corner(layer, line, number + 1u);
    let middle = (one + next) * 0.5;
    let clip = fall.view_proj * vec4<f32>(middle, 1.0);
    if (fall_behind(clip, 1.0)) {
        return none;
    }
    // A branch is thinner and paler, the more the further it has come.
    let whole = select(0.6 * (1.0 - f32(number) / f32(BRANCH_PARTS)), 1.0, line == 0u);
    let thick = layer.shape.x * whole;
    let least = fall.eye.w * clip.w * 0.9;
    var drop: FallDrop;
    drop.place = vec4<f32>(middle, max(thick, least));
    drop.reach = vec4<f32>((next - one) * 0.5, FALL_BOLT);
    drop.light = vec4<f32>(layer.color.rgb, layer.shape.z * whole * min(0.35 + thick / least, 1.0));
    return drop;
}

fn fall_place(layer: FallLayer, number: u32, index: u32) -> FallDrop {
    var none: FallDrop;
    let kind = layer.moved.w;
    if (kind == FALL_BOLT) {
        return fall_bolt(layer, index);
    }
    let box = layer.velocity.w;
    // The fewer there are the more of the same places stay empty: none jumps.
    let own = fall_chance(index, 7u, number + 40u);
    if (own.x >= layer.shape.w) {
        return none;
    }
    var point: vec3<f32>;
    var at: vec3<f32>;
    var age = 0.0;
    if (kind == FALL_SPLASH) {
        // It is where a drop came down, for one life, then somewhere else.
        let life = own.y + fall.splash.y;
        age = fract(life);
        let turn = u32(fall.splash.x) + u32(life);
        let spot = fall_chance(index, turn, number).xy * box;
        let middle = fall_on_map(fall.eye.xyz);
        let flat = spot - box * floor((spot - middle.xy) / box + 0.5);
        at = vec3<f32>(flat, fall_ground(flat));
        if (at.z < -1e5 || abs(at.z - middle.z) > box) {
            return none;
        }
        point = fall.eye.xyz + fall.map_u.xyz * (at.x - middle.x) + fall.map_v.xyz * (at.y - middle.y) + fall.map_up.xyz * (at.z - middle.z);
    } else {
        point = fall_chance(index, 0u, number) * box + layer.moved.xyz;
        if (kind == FALL_FLAKE) {
            let turn = fall.up.w * floor(1.0 + own.y * 3.0) + own.z * 6.2831853;
            point = point + vec3<f32>(sin(turn), 0.4 * sin(turn * 2.0), cos(turn)) * 0.12;
        }
        point = point - box * floor((point - fall.eye.xyz) / box + 0.5);
        at = fall_on_map(point);
    }
    let clip = fall.view_proj * vec4<f32>(point, 1.0);
    let edge = clip.w * 1.1 + layer.shape.y * 4.0;
    if (fall_behind(clip, 0.05) || abs(clip.x) > edge || abs(clip.y) > edge) {
        return none;
    }
    // Gone before the box ends, and none on the eye itself.
    let distance = length(point - fall.eye.xyz);
    var hides = layer.shape.z * (1.0 - smoothstep(0.3, 0.48, distance / box));
    hides = hides * smoothstep(0.02, 0.09, distance / box);
    if (hides <= 0.001 || !fall_reaches(at, layer.velocity.xyz)) {
        return none;
    }
    // Thinner than a pixel it is a pixel thick and as much paler.
    let thick = layer.shape.x * (0.7 + 0.6 * own.z);
    let flake = kind == FALL_FLAKE;
    let least = fall.eye.w * clip.w * select(0.55, 0.9, flake);
    var drop: FallDrop;
    drop.place = vec4<f32>(point, max(thick, least));
    hides = hides * min(thick / least, 1.0);
    var reach = (layer.velocity.xyz - fall.eye_velocity.xyz) * layer.shape.y * 0.5;
    if (flake) {
        // A flake stays round, however hard it blows.
        reach = reach * min(1.0, 0.12 * drop.place.w / max(length(reach), 1e-6));
    }
    if (kind == FALL_SPLASH) {
        // No two alike: `downfall_draw.wgsl` reads these.
        reach = fall_chance(index, u32(fall.splash.x) + u32(own.y + fall.splash.y), number + 9u).xyz;
    }
    drop.reach = vec4<f32>(reach, kind + age * 0.99);
    drop.light = vec4<f32>(fall_light(point, clip, layer.color.w) * layer.color.rgb, hides);
    return drop;
}

@compute @workgroup_size(64)
fn cs_downfall(@builtin(global_invocation_id) id: vec3<u32>) {
    let index = id.x;
    if (index >= fall.count.y) {
        return;
    }
    var number = 0u;
    for (var i = 1u; i < fall.count.x; i = i + 1u) {
        if (index >= fall.layers[i].places.x) {
            number = i;
        }
    }
    let layer = fall.layers[number];
    fall_out[index] = fall_place(layer, layer.places.w, index - layer.places.x);
}
