// **The world's light at a place that has no surface** (docs/EFFECTS.md ->
// "Lit smoke"): which lights reach it, whether something stands between them
// and it, and what comes from everywhere. For a puff and for a cell of
// smoke alike.
//
// `scene_uniforms.wgsl`, `environment.wgsl` and `light_probes.wgsl` are in front: the
// lights, the clusters, the shadows, the sky and the light that bounces are the very
// ones the world is lit by.

const ONE_OVER_PI: f32 = 0.31830988618;

fn cluster_of(place: vec3<f32>) -> u32 {
    let clip = scene.view_proj * vec4<f32>(place, 1.0);
    let far_off = clip.xyz / max(clip.w, 1e-4);
    let across = clamp(vec2<f32>(far_off.x * 0.5 + 0.5, 0.5 - far_off.y * 0.5), vec2<f32>(0.0), vec2<f32>(0.99999));
    let near = scene.cluster_z_near;
    let far = scene.cluster_z_far;
    let depth = select(max(clip.w, near), near + far_off.z * (far - near), scene.orthographic == 1u);
    // `get_cluster_index` of pbr.wgsl.
    let first_slice = max(near, 0.0) + 9.5;
    let slice = u32(f32(scene.cluster_z) * log(max(depth, first_slice) / first_slice) / scene.cluster_log_ratio);
    return u32(across.x * f32(scene.cluster_x)) + u32(across.y * f32(scene.cluster_y)) * scene.cluster_x
        + min(slice, scene.cluster_z - 1u) * scene.cluster_x * scene.cluster_y;
}

// How much of the sun reaches `place`: one look at its map, a little before
// the place, since a puff has no surface that could shade itself.
fn sun_at(place: vec3<f32>, index: u32) -> f32 {
    let clip = shadow_data.cascade_view_proj[index] * vec4<f32>(place, 1.0);
    let there = clip.xyz / clip.w;
    let at = vec2<f32>(there.x * 0.5 + 0.5, 0.5 - there.y * 0.5);
    if (any(at < vec2<f32>(0.0)) || any(at > vec2<f32>(1.0)) || there.z < 0.0 || there.z > 1.0) {
        return 1.0;
    }
    let bias = 2.0 * shadow_data.cascade_params[index].x / max(shadow_data.cascade_params[index].y, 1e-4);
    // A kept map goes round its layer: `sun_lit` in pbr.wgsl.
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    let inside = clamp(at, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + shadow_data.cascade_offsets[index].xy;
    return textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, inside, i32(index), there.z - bias);
}

fn sun_reaches(place: vec3<f32>, right: vec3<f32>, up: vec3<f32>) -> f32 {
    if (shadow_data.sun_enabled == 0u) {
        return 1.0;
    }
    let count = clamp(shadow_data.cascade_count, 1u, 4u);
    var index = 0u;
    if (count > 1u) {
        let depth = dot(place - scene.camera_pos, shadow_data.camera_forward.xyz);
        for (; index < count; index = index + 1u) {
            if (depth <= shadow_data.cascade_splits[index]) {
                break;
            }
        }
        if (index >= count) {
            return 1.0;
        }
    }
    // Four places on it, so it comes out of a shadow bit by bit.
    return 0.25 * (sun_at(place + right * 0.5, index) + sun_at(place - right * 0.5, index)
        + sun_at(place + up * 0.5, index) + sun_at(place - up * 0.5, index));
}

// Which of up to eight maps is `light`'s, or -1.
fn map_of(owners: array<vec4<u32>, 2>, count: u32, light: u32) -> i32 {
    var maps = owners;
    for (var index = 0u; index < min(count, 8u); index = index + 1u) {
        if (maps[index / 4u][index % 4u] == light) {
            return i32(index);
        }
    }
    return -1;
}

// How much of a light with maps in the atlas (docs/RENDERING.md -> "More
// lights with shadows") reaches `place`, by its maps of now or those before.
fn atlas_reaches(entry: i32, latest: bool, place: vec3<f32>, spot: bool) -> f32 {
    let at = shadow_atlas_at(entry, latest, spot, place);
    if (at.distance == 0.0) {
        return 1.0;
    }
    let lens = shadow_atlas.lights[entry].lens;
    // Two centimetres before the place.
    let bias = 0.02 * lens.x / at.distance;
    let depth = lens.y * (at.distance - lens.x - bias) / (at.distance * (lens.y - lens.x));
    return shadow_atlas_tap(at.uv, at.place, at.page, depth);
}

// How much of a lamp or a spot reaches `place` past what stands between.
fn lamp_reaches(light: GpuLight, light_index: u32, place: vec3<f32>, spot: bool) -> f32 {
    if (light.params.z < 0.5) {
        return 1.0;
    }
    if (shadow_atlas.head.x != 0u) {
        let entry = shadow_atlas_entry(light_index);
        if (entry < 0) {
            return 1.0;
        }
        let blend = shadow_atlas.lights[entry].position_blend.w;
        let now = atlas_reaches(entry, true, place, spot);
        if (blend >= 1.0) {
            return now;
        }
        return mix(atlas_reaches(entry, false, place, spot), now, blend);
    }
    if (spot) {
        let map = map_of(shadow_data.spot_indices, shadow_data.spot_count, light_index);
        if (map < 0) {
            return 1.0;
        }
        let clip = shadow_data.spot_view_proj[map] * vec4<f32>(place, 1.0);
        if (clip.w <= shadow_data.spot_params[map].y) {
            return 1.0;
        }
        let there = clip.xyz / clip.w;
        let at = vec2<f32>(there.x * 0.5 + 0.5, 0.5 - there.y * 0.5);
        if (any(at < vec2<f32>(0.0)) || any(at > vec2<f32>(1.0)) || there.z > 1.0) {
            return 1.0;
        }
        return textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, at, map, there.z - lamp_shadow_bias(0.0005, 0.02, shadow_data.spot_params[map].y, shadow_data.spot_params[map].z, clip.w));
    }
    let map = map_of(shadow_data.light_indices, shadow_data.local_shadow_count, light_index);
    if (map < 0) {
        return 1.0;
    }
    let away = place - light.position_range.xyz;
    let axis = max(max(abs(away.x), abs(away.y)), abs(away.z));
    let far = max(light.position_range.w, 0.2);
    if (axis <= POINT_SHADOW_NEAR || axis >= far) {
        return 1.0;
    }
    let depth = far * (axis - POINT_SHADOW_NEAR) / (axis * (far - POINT_SHADOW_NEAR));
    return textureSampleCompareLevel(point_shadow_maps, shadow_sampler, normalize(away), map, depth - lamp_shadow_bias(0.002, 0.02, POINT_SHADOW_NEAR, far, axis));
}

// What the light probes know of the light all around `place`, where light
// bounces, and in w how much of it the sky says as it does without them.
fn known_around(place: vec3<f32>) -> vec4<f32> {
    if (!PROBE_LIT) {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    return probe_mean(place);
}

// What a surface that faces `way` gets from everywhere, as light it would
// send on if it were white: `known` is what `known_around` says of its place.
fn ambient_from(way: vec3<f32>, known: vec4<f32>) -> vec3<f32> {
    var sky = vec3<f32>(scene.ambient);
    if (env.lighting.x > 0.5) {
        sky = sh_irradiance(way) * env.lighting.y;
    }
    if (!PROBE_LIT) {
        return sky;
    }
    let light = known.rgb + sky * known.w;
    if (probe_lacks() > 0.0) {
        return probe_comes(light, sky);
    }
    return light;
}

// What one light brings to a place.
struct Arrives {
    // Where it comes from, and how far off that is; 1e9 for the sun.
    way: vec3<f32>,
    off_by: f32,
    // The light a white surface that faces it would send on.
    bright: vec3<f32>,
};

// Light `light_index` at `place`, which is as large as `half_right` and
// `half_up` say.
fn light_at(light_index: u32, place: vec3<f32>, half_right: vec3<f32>, half_up: vec3<f32>) -> Arrives {
    let light = lights[light_index];
    let kind = u32(light.direction_kind.w);
    var out = Arrives(vec3<f32>(0.0), 1e9, vec3<f32>(0.0));
    var strength = ONE_OVER_PI;
    if (kind == 0u) {
        out.way = normalize(-light.direction_kind.xyz);
        if (light.params.z > 0.5) {
            strength = strength * sun_reaches(place, half_right, half_up);
        }
        // The clouds stand before every sun, whether or not it has a map.
        strength = strength * env_cloud_shade(place, out.way);
    } else {
        let to_light = light.position_range.xyz - place;
        out.off_by = length(to_light);
        out.way = to_light / max(out.off_by, 1e-4);
        let range = light.position_range.w;
        if (range > 0.0) {
            let share = out.off_by / range;
            let window = saturate(1.0 - share * share * share * share);
            strength = strength * window * window / (out.off_by * out.off_by + 1.0);
        }
        if (kind == 2u) {
            strength = strength * smoothstep(light.params.y, light.params.x, dot(-out.way, normalize(light.direction_kind.xyz)));
        }
        if (strength > 0.0) {
            strength = strength * lamp_reaches(light, light_index, place, kind == 2u);
        }
    }
    out.bright = light.color_intensity.xyz * (light.color_intensity.w * strength);
    return out;
}
