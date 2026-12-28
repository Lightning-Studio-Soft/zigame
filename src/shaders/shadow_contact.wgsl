// Contact shadows (docs/RENDERING.md → "Contact shadows"): where the picture's
// own depth shows something close by in a light's way, that light is taken out
// of the picture again. For what a texel of a shadow map is too coarse for: a
// cup's rim on a table, a foot on the ground.
//
// One triangle over the opaque picture, before anything is drawn on top. What
// was there is multiplied: with one less the part of the light at that point
// which the hidden lights brought. A surface's colour is in both,
// so it need not be known. Lights are looked up as `pbr.wgsl` does, which this
// is compiled with, so a point in a map's shadow loses nothing twice. Nothing
// here differs from pixel to pixel by itself: a scene may have no TAA.
//
// Every place is counted from the camera, on the rays of `environment/air.zig`'s
// `Rays`: out of the camera's whole inverse a surface is centimetres off once the
// camera is some hundred metres from zero.

struct ContactFrame {
    // The camera turned as it is and standing at zero.
    view_proj: mat4x4<f32>,
    // .xyz the camera, .w 1 when all rays go its way (orthographic).
    eye: vec4<f32>,
    // .xyz the way the camera looks.
    forward: vec4<f32>,
    // .xyz in the middle of the picture, and what a whole NDC x and y add to it.
    ray_middle: vec4<f32>,
    ray_across: vec4<f32>,
    ray_up: vec4<f32>,
    // .xy what a depth is made of, .z how far a shadow reaches, in metres.
    depths: vec4<f32>,
    // .xy the target's size in pixels.
    screen: vec4<f32>,
};

@group(1) @binding(8) var contact_depth: texture_depth_2d;
@group(1) @binding(9) var<uniform> contact: ContactFrame;
// The picture so far, where it is tone mapped already.
@group(1) @binding(10) var contact_picture: texture_2d<f32>;

const CONTACT_STEPS: u32 = 24u;
// Between two steps that differ so many looks are taken, and so many times on
// one light's way: 32 reads of the depth at most.
const CONTACT_LOOKS: u32 = 4u;
const CONTACT_SEARCHES: u32 = 2u;
// Of the lamps and spots at a point, the brightest this many are followed, and
// the sun.
const CONTACT_LAMPS: u32 = 2u;

@vertex
fn vs_contact(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

fn contact_depth_at(pixel: vec2<i32>) -> f32 {
    return textureLoad(contact_depth, clamp(pixel, vec2<i32>(0), vec2<i32>(contact.screen.xy) - 1), 0);
}

/// How deep the picture is where it holds `depth`, in metres along the camera's way.
fn contact_metres(depth: f32) -> f32 {
    if (contact.eye.w > 0.5) {
        return (contact.depths.y - depth) / contact.depths.x;
    }
    return contact.depths.y / (depth + contact.depths.x);
}

/// From the camera to what a pixel shows.
fn contact_place(pixel: vec2<i32>, depth: f32) -> vec3<f32> {
    let at = (vec2<f32>(pixel) + 0.5) / contact.screen.xy;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * (at.x * 2.0 - 1.0) + contact.ray_up.xyz * (1.0 - at.y * 2.0);
    let metres = contact_metres(depth);
    if (contact.eye.w > 0.5) {
        return ray + contact.forward.xyz * metres;
    }
    return ray * metres;
}

/// From one pixel to the next, on the side that is the same surface.
fn contact_step(pixel: vec2<i32>, depth: f32, place: vec3<f32>, by: vec2<i32>) -> vec3<f32> {
    let after = contact_depth_at(pixel + by);
    let before = contact_depth_at(pixel - by);
    if (abs(after - depth) <= abs(before - depth)) {
        return contact_place(pixel + by, after) - place;
    }
    return place - contact_place(pixel - by, before);
}

/// A light's way through the picture. A step on it is a step in clip space too.
struct ContactWay {
    from_clip: vec4<f32>,
    way_clip: vec4<f32>,
    from_deep: f32,
    way_deep: f32,
    // Behind a thing is from the first of these to the second, in metres.
    near: f32,
    far: f32,
};

const CONTACT_BEFORE: u32 = 0u;
const CONTACT_BEHIND: u32 = 1u;
// Deeper: the light goes by behind the thing in front.
const CONTACT_PAST: u32 = 2u;
const CONTACT_OUTSIDE: u32 = 3u;

/// Where the light's way is at `along` to what the picture shows there.
fn contact_state(way: ContactWay, along: f32) -> u32 {
    let clip = way.from_clip + way.way_clip * along;
    if (clip.w <= 0.0) {
        return CONTACT_OUTSIDE;
    }
    let at = clip.xy / clip.w;
    if (abs(at.x) >= 1.0 || abs(at.y) >= 1.0) {
        return CONTACT_OUTSIDE;
    }
    let depth = contact_depth_at(vec2<i32>(vec2<f32>(at.x * 0.5 + 0.5, 0.5 - at.y * 0.5) * contact.screen.xy));
    if (depth >= 1.0) {
        return CONTACT_BEFORE;
    }
    let behind = way.from_deep + way.way_deep * along - contact_metres(depth);
    if (behind <= way.near) {
        return CONTACT_BEFORE;
    }
    return select(CONTACT_PAST, CONTACT_BEHIND, behind < way.far);
}

// Keep each step scalar. Computing all four distances as a vector
// can round a tap onto the next pixel at the edge of a shadow.
fn contact_along(i: u32) -> f32 {
    let even = (f32(i) + 0.5) / f32(CONTACT_STEPS);
    return even * (0.2 + 0.8 * even);
}

/// How much something on the way from `start`, counted from the camera, along
/// `towards` hides: 1 close by, 0 at the end of the reach. `width` is a pixel's
/// on the surface.
///
/// Every pixel takes the same steps. An offset of its own for each would leave
/// dots wherever a step can miss what the next pixel's finds, and nothing but
/// TAA takes those away. Where two steps differ the place between them is
/// looked for: a surface the light went through is found there, however long the
/// step was, and past the edge of a thing in front there is none.
fn contact_hidden(start: vec3<f32>, towards: vec3<f32>, width: f32) -> f32 {
    let reach = contact.depths.z;
    var way: ContactWay;
    way.from_clip = contact.view_proj * vec4<f32>(start, 1.0);
    way.way_clip = contact.view_proj * vec4<f32>(towards * reach, 0.0);
    way.from_deep = dot(start, contact.forward.xyz);
    way.way_deep = dot(towards, contact.forward.xyz) * reach;
    way.near = width * 0.6;
    way.far = reach * 0.1 + width;
    var before = 0.0;
    var state = CONTACT_BEFORE;
    var searches = CONTACT_SEARCHES;
    // Issue 4 independent depth reads together. If none crosses an edge,
    // carry on. Otherwise follow those same steps in order and refine as before.
    for (var i: u32 = 0u; i < CONTACT_STEPS; i = i + 4u) {
        let steps = vec4<f32>(
            contact_along(i), contact_along(i + 1u),
            contact_along(i + 2u), contact_along(i + 3u));
        let states = vec4<u32>(
            contact_state(way, steps.x), contact_state(way, steps.y),
            contact_state(way, steps.z), contact_state(way, steps.w));
        if (all(states == vec4<u32>(state))) {
            before = steps.w;
            continue;
        }
        for (var j = 0u; j < 4u; j++) {
            let along = steps[j];
            let now = states[j];
            if (now == CONTACT_OUTSIDE) {
                return 0.0;
            }
            // All hits this close are solid. The search only moves them closer.
            if (now == CONTACT_BEHIND && along <= 0.5) {
                return 1.0;
            }
            var hit = now == CONTACT_BEHIND;
            var found = along;
            if (now != state && searches > 0u) {
                searches = searches - 1u;
                var low = before;
                var high = along;
                for (var look: u32 = 0u; look < CONTACT_LOOKS; look = look + 1u) {
                    let middle = (low + high) * 0.5;
                    let there = contact_state(way, middle);
                    if (there == CONTACT_BEHIND) {
                        hit = true;
                        found = middle;
                        high = middle;
                    } else if (there == now) {
                        high = middle;
                    } else {
                        low = middle;
                    }
                }
            }
            if (hit) {
                return 1.0 - smoothstep(0.5, 1.0, found);
            }
            before = along;
            state = now;
        }
    }
    return 0.0;
}

fn contact_factor(position: vec4<f32>) -> vec3<f32> {
    let pixel = vec2<i32>(position.xy);
    let depth = contact_depth_at(pixel);
    if (depth >= 1.0) {
        return vec3<f32>(1.0);
    }
    let place = contact_place(pixel, depth);
    let across = contact_step(pixel, depth, place, vec2<i32>(1, 0));
    let down = contact_step(pixel, depth, place, vec2<i32>(0, 1));
    let width = max(length(across), length(down));
    // Where a pixel is as wide as the shadow is long there is nothing to see.
    let strength = 1.0 - smoothstep(0.2, 0.5, width / contact.depths.z);
    let facing = cross(across, down);
    if (strength <= 0.0 || dot(facing, facing) <= 0.0) {
        return vec3<f32>(1.0);
    }
    var normal = normalize(facing);
    let away = select(place, contact.forward.xyz, contact.eye.w > 0.5);
    normal = select(-normal, normal, dot(normal, away) < 0.0);
    let world = contact.eye.xyz + place;
    // The sun, and the brightest lamps, as if no map had a shadow here.
    var follow = array<u32, 3>(0u, 0u, 0u);
    var brings = array<f32, 3>(0.0, 0.0, 0.0);
    let cluster = cluster_offsets[get_cluster_index(vec4<f32>(position.xy, depth, 1.0))];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        if (light.params.z <= 0.5) {
            continue;
        }
        let much = dot(light_radiance(light, world), vec3<f32>(1.0)) * dot(normal, light_direction(light, world));
        if (u32(light.direction_kind.w) == 0u) {
            if (much > brings[0]) {
                follow[0] = light_idx;
                brings[0] = much;
            }
        } else if (much > brings[1]) {
            follow[2] = follow[1];
            brings[2] = brings[1];
            follow[1] = light_idx;
            brings[1] = much;
        } else if (much > brings[2]) {
            follow[2] = light_idx;
            brings[2] = much;
        }
    }
    let start = place + normal * (width * 0.25 + 0.001);
    let all = brings[0] + brings[1] + brings[2];
    var hidden = array<f32, 3>(0.0, 0.0, 0.0);
    var any = 0.0;
    for (var i: u32 = 0u; i <= CONTACT_LAMPS; i = i + 1u) {
        // What brings a hundredth of the light can't be missed.
        if (brings[i] * 100.0 > all) {
            hidden[i] = contact_hidden(start, light_direction(lights[follow[i]], world), width);
            any = any + hidden[i];
        }
    }
    if (any <= 0.0) {
        return vec3<f32>(1.0);
    }
    // Only here, on few pixels, the maps are asked: how much light there is,
    // and how much of it the hidden lights bring.
    var total = vec3<f32>(scene.ambient * PI);
    if (env_active()) {
        total = sh_irradiance(normal) * env.lighting.y * PI;
    }
    var lost = vec3<f32>(0.0);
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        let n_dot_l = dot(normal, light_direction(light, world));
        if (n_dot_l <= 0.0) {
            continue;
        }
        let bright = light_radiance(light, world) * n_dot_l * light_shadow(light, light_idx, world, normal, true);
        total = total + bright;
        for (var one: u32 = 0u; one <= CONTACT_LAMPS; one = one + 1u) {
            if (brings[one] > 0.0 && follow[one] == light_idx) {
                lost = lost + bright * hidden[one];
            }
        }
    }
    let kept = 1.0 - saturate(lost / max(total, vec3<f32>(1e-6))) * strength;
    // Fog and the air lie over the shadow as over everything.
    return mix(vec3<f32>(1.0), kept, (1.0 - fog_factor(world)) * air_through(world));
}

/// The light `aces_filmic` makes `shown` of.
fn contact_light(shown: vec3<f32>) -> vec3<f32> {
    let square = 2.51 - 2.43 * shown;
    let linear = 0.03 - 0.59 * shown;
    return (sqrt(linear * linear + 4.0 * square * 0.14 * shown) - linear) / (2.0 * square);
}

/// The picture is tone mapped and gamma encoded already, as `fs_main` does: the
/// light is worked out of it, lessened and shown again. A shadow would else be
/// darker than the one of a map it goes over into.
@fragment
fn fs_contact(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let picture = textureLoad(contact_picture, vec2<i32>(position.xy), 0);
    let factor = contact_factor(position);
    if (all(factor >= vec3<f32>(1.0))) {
        return picture;
    }
    let light = contact_light(pow(picture.rgb, vec3<f32>(2.2))) * factor;
    return vec4<f32>(pow(aces_filmic(light), vec3<f32>(1.0 / 2.2)), picture.a);
}

@fragment
fn fs_contact_hdr(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(contact_factor(position), 1.0);
}
