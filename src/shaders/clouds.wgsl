// The clouds of the sky (docs/RENDERING.md → "Clouds"): two compute passes.
// `cs_cloud_noise` makes the small shapes once, `cs_cloud_march` walks each
// ray through the layer and leaves what the clouds along it send to the camera
// and what they let through. `cloud_layer.wgsl` lays that over the scene,
// `gpu/clouds.zig` runs them, `environment/clouds.zig` says which clouds.
//
// A ray in four is walked in a frame; the other three show what they had,
// brought to where it is seen now. A ray with nothing to go on with is walked.
// The walk starts at a place of the ray's own that never changes, so a still
// picture comes to rest, and one picture is what a window settles at.
//
// The light that scatters more than once: M. Wrenninge et al., "Oz: The Great
// and Volumetric" (SIGGRAPH 2013). Concatenated after `scene_uniforms.wgsl`
// and `environment.wgsl`.

struct CloudFrame {
    // Of a camera at the origin: a ray's way does not drown in where it is.
    inv_view_proj: mat4x4<f32>,
    previous_view_proj: mat4x4<f32>,
    // .w height over the ground.
    eye: vec4<f32>,
    // .xyz away from the ground at the eye, .w the ground's radius.
    up: vec4<f32>,
    // .xyz toward the sun, .w how far clouds are drawn.
    sun: vec4<f32>,
    // .rgb its light, .w samples along a ray.
    sun_light: vec4<f32>,
    // .rgb the sky's light from above, .w which ray of four has its turn.
    sky_light: vec4<f32>,
    // .rgb the ground's from below, .w: 0 no frame before this one, 1 there is
    // one, 2 and the camera has not moved since.
    ground_light: vec4<f32>,
    // .rgb the clouds' own colour, .w how much of the sky a closed layer over
    // the eye takes where it ends far away.
    color: vec4<f32>,
};

@group(1) @binding(0) var<uniform> clouds: CloudFrame;
@group(1) @binding(1) var cloud_shapes: texture_3d<f32>;
@group(1) @binding(2) var cloud_sampler: sampler;
@group(1) @binding(3) var kept_light: texture_2d<f32>;
@group(1) @binding(4) var kept_distance: texture_2d<f32>;
@group(1) @binding(5) var light_out: texture_storage_2d<rgba16float, write>;
@group(1) @binding(6) var distance_out: texture_storage_2d<r32float, write>;

struct CloudSeen {
    light: vec3<f32>,
    through: f32,
    distance: f32,
};

/// The nearer and the farther way along a ray to the shell `height` over the
/// ground, and 1 where it meets it at all. Written so that a planet's radius
/// never swallows a camera's few metres.
fn cloud_shell(rise: f32, height: f32) -> vec3<f32> {
    let ground = clouds.up.w;
    let eye = clouds.eye.w;
    let half = (ground + eye) * rise;
    let apart = (eye - height) * (2.0 * ground + eye + height);
    let inside = half * half - apart;
    if (inside < 0.0) {
        return vec3<f32>(0.0);
    }
    let root = sqrt(inside);
    if (half >= 0.0) {
        return vec3<f32>(-(half + root), -apart / max(half + root, 1e-6), 1.0);
    }
    return vec3<f32>(apart / max(root - half, 1e-6), root - half, 1.0);
}

/// Where a ray comes into the shell between two heights and where it leaves
/// it; the second is not over the first where it never does.
fn cloud_span(rise: f32, bottom: f32, top: f32) -> vec2<f32> {
    let eye = clouds.eye.w;
    let low = cloud_shell(rise, bottom);
    let high = cloud_shell(rise, top);
    if (eye < bottom) {
        // The ground is before any cloud a ray going down would come to.
        if (rise < 0.0) {
            let ground = cloud_shell(rise, 0.0);
            if (eye <= 0.0 || ground.z > 0.5) {
                return vec2<f32>(0.0);
            }
        }
        return vec2<f32>(low.y, high.y);
    }
    let enters = eye > top;
    if (enters && (rise >= 0.0 || high.z < 0.5)) {
        return vec2<f32>(0.0);
    }
    let start = select(0.0, high.x, enters);
    return vec2<f32>(start, select(high.y, low.x, rise < 0.0 && low.z > 0.5));
}

/// How much one metre of the cloud at `world_pos` takes away, and in .y how many
/// metres of it are over that point, its lumps thicker than the gaps between. `fine` adds the small shapes.
fn cloud_density(world_pos: vec3<f32>, blur: f32, fine: bool) -> vec2<f32> {
    let place = env_cloud_place(world_pos);
    let bottom = env.clouds_layer.x;
    let layer = env.clouds_layer.y - bottom;
    if (place.w <= bottom || place.w >= env.clouds_layer.y) {
        return vec2<f32>(0.0);
    }
    let cover = env_cloud_cover(place.xyz, blur);
    if (cover <= 0.0) {
        return vec2<f32>(0.0);
    }
    var at = vec3<f32>(place.x, place.w / env.clouds_moved.w, place.z);
    if (env.clouds_planet.w > 0.0) {
        // Only the place grows with the height, not the way the pattern has come.
        let moved = vec3<f32>(env.clouds_moved.x, 0.0, env.clouds_moved.y);
        at = (place.xyz + moved) * (1.0 + place.w / env.clouds_planet.w) - moved;
    }
    // Every size of shape goes a whole number of times into the 32,768 metres
    // after which the wind's way starts over: nothing jumps there.
    // Broad swells, so that a closed sky is no slab: here thicker, there thin,
    // and its underside hangs.
    let swell = textureSampleLevel(cloud_shapes, cloud_sampler, at / 8192.0, 0.0).r;
    let tall = max(env_cloud_tall(cover) * (0.55 + 0.6 * swell), 1e-3);
    let up = (place.w - bottom) / (layer * tall) - (0.7 - swell) * 0.14;
    if (up <= 0.0 || up >= 1.0) {
        return vec2<f32>(0.0);
    }
    // A flat bottom and a round top, and thinner to the sides.
    let body = smoothstep(0.0, 0.12, up) * (1.0 - up * up) * min(cover * 1.8, 1.0);
    // Many of them in one ray's width are their mean.
    let shape = mix(textureSampleLevel(cloud_shapes, cloud_sampler, at / 1638.4, 0.0).r, 0.55, saturate(blur / 400.0 - 0.5));
    var worn = (1.0 - shape) * 0.85;
    if (fine && env.clouds_layer.w > 0.0) {
        let small = textureSampleLevel(cloud_shapes, cloud_sampler, at * (82.0 / 32768.0), 0.0).g;
        // The edges fray, the middle does not.
        worn = worn + (1.0 - small) * 0.6 * env.clouds_layer.w * (1.0 - body * 0.5);
    }
    return vec2<f32>(saturate((body - worn) * 3.0) * env.clouds_cover.w, layer * tall * (1.0 - up) * (0.25 + 2.0 * shape * swell));
}

/// What stands between a point in a cloud and the sun.
fn cloud_depth_to_sun(world_pos: vec3<f32>, blur: f32) -> f32 {
    let scale = env.clouds_moved.w;
    var depth = 0.0;
    var before = 0.0;
    for (var index = 0u; index < 4u; index = index + 1u) {
        // 60, 200, 480 and 1040 metres.
        let end = scale * 80.0 * (exp2(f32(index) + 1.0) - 1.25);
        let middle = (before + end) * 0.5;
        depth = depth + cloud_density(world_pos + clouds.sun.xyz * middle, max(blur, middle * 0.3 / scale), false).x * (end - before);
        before = end;
    }
    return depth;
}

/// The share of the sun's light sent to the camera, over all the times it is
/// scattered: each time weaker, less forward, and through less of the cloud.
fn cloud_scatter(cosine: f32, depth: f32) -> f32 {
    var sum = 0.0;
    var strength = 1.0;
    var reach = 1.0;
    var forward = 1.0;
    for (var times = 0u; times < 4u; times = times + 1u) {
        let phase = mix(air_phase(cosine, 0.8 * forward), air_phase(cosine, -0.25 * forward), 0.35);
        sum = sum + strength * phase * exp(-depth * reach);
        strength = strength * 0.68;
        reach = reach * 0.32;
        forward = forward * 0.55;
    }
    return sum * 1.5;
}

/// The thin ones far over the layer: one look where the ray meets their height.
fn cloud_high(direction: vec3<f32>, rise: f32) -> CloudSeen {
    var seen = CloudSeen(vec3<f32>(0.0), 1.0, clouds.sun.w);
    let height = max(9000.0 * env.clouds_moved.w, env.clouds_layer.y * 1.3);
    let shell = cloud_shell(rise, height);
    var distance = shell.y;
    if (clouds.eye.w < height) {
        let ground = cloud_shell(rise, 0.0);
        if (rise < 0.0 && (clouds.eye.w <= 0.0 || ground.z > 0.5)) {
            return seen;
        }
    } else {
        distance = shell.x;
    }
    if (env.clouds_layer.z <= 0.0 || shell.z < 0.5 || distance <= 0.0) {
        return seen;
    }
    let at = env_cloud_place(clouds.eye.xyz + direction * distance).xyz;
    let far = saturate(distance / (clouds.sun.w * 1.5));
    // Drawn out along one way, as the wind up there leaves them.
    // Whole numbers, or it would not come again with the pattern.
    let drawn = vec3<f32>(at.x, at.y + 700.0, at.z * 3.0 - at.x);
    let bent = textureSampleLevel(cloud_shapes, cloud_sampler, at / 32768.0, 0.0).rg;
    let broad = textureSampleLevel(cloud_shapes, cloud_sampler, drawn / 32768.0 + vec3<f32>(bent * 0.4, 0.0), 0.0).r;
    let thin = textureSampleLevel(cloud_shapes, cloud_sampler, drawn / 8192.0 + vec3<f32>(bent * 0.9, 0.0), 0.0).g;
    let threads = smoothstep(0.62 - 0.35 * env.clouds_layer.z, 1.05, broad * 0.75 + thin * 0.45);
    let depth = threads * env.clouds_layer.z * 1.4 * exp(-far * far * 6.0);
    seen.through = exp(-depth);
    let lit = clouds.sun_light.rgb * cloud_scatter(dot(direction, clouds.sun.xyz), 0.15) + clouds.sky_light.rgb;
    seen.light = lit * clouds.color.rgb * (1.0 - seen.through);
    seen.distance = distance;
    return seen;
}

/// A place of its own for every ray to begin at, spread so that any nine
/// neighbours fill a step evenly (J. Jimenez, "Next Generation Post
/// Processing in Call of Duty: Advanced Warfare", SIGGRAPH 2014).
fn cloud_start(ray: vec2<u32>) -> f32 {
    return fract(52.9829189 * fract(dot(vec2<f32>(ray), vec2<f32>(0.06711056, 0.00583715))));
}

/// `seen` with `share` of what is still behind it in the colour a closed layer
/// has from below.
fn cloud_veil(seen: CloudSeen, share: f32) -> CloudSeen {
    let above = clouds.sky_light.rgb + clouds.sun_light.rgb * max(dot(clouds.sun.xyz, clouds.up.xyz), 0.0) * 0.1;
    let deep = env.clouds_cover.w * (env.clouds_layer.y - env.clouds_layer.x) * env_cloud_tall(1.0) * 0.6;
    let own = (above / (1.0 + 0.055 * deep) + clouds.ground_light.rgb * 0.5) * clouds.color.rgb;
    return CloudSeen(seen.light + seen.through * share * own, seen.through * (1.0 - share), seen.distance);
}

fn cloud_walk(direction: vec3<f32>, start_at: f32) -> CloudSeen {
    let rise = dot(direction, clouds.up.xyz);
    let bottom = env.clouds_layer.x;
    let top = env.clouds_layer.y;
    let far = clouds.sun.w;
    let span = cloud_span(rise, bottom, top);
    let high = cloud_high(direction, rise);
    let way = min(span.y, far) - span.x;
    // `cover` asks for more than the pattern ever has where there are none.
    if (way <= 0.0 || env.clouds_cover.x > 1.0) {
        // Under a closed layer the last strip over the ground, and whatever
        // sky is under it, is that layer's too, not the bright one behind it.
        return cloud_veil(high, select(0.0, clouds.color.w, rise < 0.2));
    }
    let samples = clouds.sun_light.w;
    // Closer together where the ray begins, the more the longer it is.
    let bend = saturate(way / (8.0 * (top - bottom)));
    let cosine = dot(direction, clouds.sun.xyz);
    let above = clouds.sky_light.rgb + clouds.sun_light.rgb * max(dot(clouds.sun.xyz, clouds.up.xyz), 0.0) * 0.1;
    var light = vec3<f32>(0.0);
    var through = 1.0;
    var reached = 0.0;
    var weight = 0.0;
    for (var index = 0.0; index < samples; index = index + 1.0) {
        let share = (index + start_at) / samples;
        let distance = span.x + way * share * mix(1.0, share, bend);
        let step = way * (1.0 - bend + 2.0 * bend * share) / samples;
        let point = clouds.eye.xyz + direction * distance;
        // What is smaller than a step is its mean: read as it is, one step in
        // many falls on a lit side far away, and shows as a bright speck.
        let blur = max(distance * 0.003, step * 2.5) / env.clouds_moved.w;
        let there = cloud_density(point, blur, distance < far * 0.25);
        let taken = there.x;
        if (taken <= 0.0) {
            continue;
        }
        let sun = clouds.sun_light.rgb * cloud_scatter(cosine, cloud_depth_to_sun(point, blur));
        // What comes from above has lost its way: a thick cloud lets it by in
        // the measure of its depth, never by a power of it.
        let sinks = 1.0 / (1.0 + 0.055 * env.clouds_cover.w * there.y);
        let around = above * sinks + clouds.ground_light.rgb * 0.5;
        let stays = exp(-taken * step);
        let shows = through * (1.0 - stays);
        light = light + shows * (sun + around);
        reached = reached + shows * distance;
        weight = weight + shows;
        through = through * stays;
        if (through < 0.01) {
            through = 0.0;
            break;
        }
    }
    let middle = select(span.x, reached / max(weight, 1e-6), weight > 1e-4);
    // Farther than the air lets anything be seen they go into the sky.
    let left = exp(-pow(middle / (far * 0.55), 2.0));
    if (weight <= 1e-4) {
        return cloud_veil(high, clouds.color.w * (1.0 - left));
    }
    var seen = CloudSeen(light * clouds.color.rgb * left, mix(1.0, through, left), middle);
    if (clouds.eye.w < high_side()) {
        seen.light = seen.light + seen.through * high.light;
    } else {
        seen.light = high.light + high.through * seen.light;
        seen.distance = select(seen.distance, high.distance, high.through < 0.5);
    }
    seen.through = seen.through * high.through;
    return cloud_veil(seen, clouds.color.w * (1.0 - left));
}

/// Under this height the thin ones are behind the layer, over it before it.
fn high_side() -> f32 {
    return max(9000.0 * env.clouds_moved.w, env.clouds_layer.y * 1.3);
}

/// Where the frame before saw a point: .z 1 when it did.
fn cloud_before(point: vec3<f32>) -> vec3<f32> {
    let clip = clouds.previous_view_proj * vec4<f32>(point, 1.0);
    if (clip.w <= 0.0) {
        return vec3<f32>(0.0);
    }
    let ndc = clip.xy / clip.w;
    let uv = vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    let seen = all(uv >= vec2<f32>(0.0)) && all(uv <= vec2<f32>(1.0));
    return vec3<f32>(uv, select(0.0, 1.0, seen));
}

/// Each one takes four rays, the ones whose turns differ: all of a group walk
/// at the same time then, where one in four would hold up its idle neighbours.
@compute @workgroup_size(8, 8, 1)
fn cs_cloud_march(@builtin(global_invocation_id) id: vec3<u32>) {
    for (var turn = 0u; turn < 4u; turn = turn + 1u) {
        let across = turn & 1u;
        cloud_ray(id.xy * 2u + vec2<u32>(across, across ^ (turn >> 1u)), turn);
    }
}

fn cloud_ray(ray: vec2<u32>, turn: u32) {
    let size = textureDimensions(light_out);
    if (any(ray >= size)) {
        return;
    }
    let uv = (vec2<f32>(ray) + 0.5) / vec2<f32>(size);
    let ndc = vec2<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    let near_point = clouds.inv_view_proj * vec4<f32>(ndc, 0.0, 1.0);
    let far_point = clouds.inv_view_proj * vec4<f32>(ndc, 1.0, 1.0);
    let direction = normalize(far_point.xyz / far_point.w - near_point.xyz / near_point.w);

    if (clouds.ground_light.w > 0.5 && turn != u32(clouds.sky_light.w)) {
        if (clouds.ground_light.w > 1.5) {
            textureStore(light_out, ray, textureLoad(kept_light, ray, 0));
            textureStore(distance_out, ray, textureLoad(kept_distance, ray, 0));
            return;
        }
        // How far the clouds that way were, as the frame before knew it: the
        // nearest ones around it, which are the ones that move over the others.
        let first = cloud_before(clouds.eye.xyz + direction * clouds.sun.w);
        let texel = vec2<i32>(clamp(first.xy, vec2<f32>(0.0), vec2<f32>(1.0)) * vec2<f32>(size));
        let last = vec2<i32>(size) - 1;
        var distance = clouds.sun.w;
        for (var corner = 0; corner < 9; corner = corner + 1) {
            let beside = clamp(texel + vec2<i32>(corner % 3 - 1, corner / 3 - 1), vec2<i32>(0), last);
            distance = min(distance, textureLoad(kept_distance, beside, 0).r);
        }
        let place = cloud_before(clouds.eye.xyz + direction * max(distance, 1.0));
        // One that rushes by has no neighbour to be told from: walked anew.
        let rushes = any(abs(place.xy - first.xy) * vec2<f32>(size) > vec2<f32>(4.0));
        if (place.z > 0.5 && !rushes) {
            let edge = 0.5 / vec2<f32>(size);
            let there = clamp(place.xy, edge, 1.0 - edge);
            textureStore(light_out, ray, textureSampleLevel(kept_light, cloud_sampler, there, 0.0));
            textureStore(distance_out, ray, textureLoad(kept_distance, min(vec2<i32>(place.xy * vec2<f32>(size)), last), 0));
            return;
        }
    }
    let seen = cloud_walk(direction, cloud_start(ray));
    // A half float holds no more, and a NaN would stay in the history.
    let light = clamp(select(vec3<f32>(0.0), seen.light, seen.light == seen.light), vec3<f32>(0.0), vec3<f32>(60000.0));
    textureStore(light_out, ray, vec4<f32>(light, saturate(seen.through)));
    textureStore(distance_out, ray, vec4<f32>(seen.distance, 0.0, 0.0, 0.0));
}
