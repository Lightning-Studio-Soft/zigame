// From under water one sees into (docs/RENDERING.md -> "Under water"). After
// `water_surface.wgsl` in the same module, its pipeline made the first time a camera
// goes under (`gpu/water_below.zig`). One triangle over the picture once the
// surface is in it: what the water takes away of all one sees, what it scatters,
// the sun's shafts in it and the sun's light on what stands in it.

/// The mean of `below_shaft`'s patches, so that all of them together are as bright as a
/// sun without any.
const BELOW_PATCHES: f32 = 0.234;

/// How bright the shafts of the sun are at `point` of the surface, 1 on the whole: soft
/// patches that drift, of which one sees the edges all the way down. A step that goes
/// `wide` metres across them has the mean of what it goes over. They stand out by `clear`.
fn below_shaft(point: vec3<f32>, wide: f32, clear: f32) -> f32 {
    let drift = water_data.wind.xy * scene.time;
    // Those a step goes over whole are not asked for.
    if (wide >= 2.4) {
        return 1.0;
    }
    let large = water_patches(point.xz * 0.8 + drift * 0.22);
    var small = 0.5;
    if (wide < 0.9) {
        small = mix(water_patches(point.xz * 2.3 - drift * 0.31 + 11.0), 0.5, smoothstep(0.2, 0.9, wide));
    }
    let patches = mix(smoothstep(0.42, 0.85, large * 0.6 + small * 0.4), BELOW_PATCHES, smoothstep(0.6, 2.4, wide));
    return 1.0 + 2.6 * clear * (patches - BELOW_PATCHES) * (0.4 + water_data.look.z);
}

/// What is left of the light on a place `deep` metres down, for an eye `eye_deep` metres
/// down. From over the water its floor and its colour are lit as in the dry, and
/// `clarity` has all the darkness of its depth in it (`water_look.wgsl`), so it begins
/// with that right under the surface, and it dims as one goes down.
fn below_dims(takes: vec3<f32>, deep: f32, eye_deep: f32) -> vec3<f32> {
    return exp(-0.2 * takes * min(deep, eye_deep));
}

/// Over how many steps one looks through the water, fewer for a lower quality.
fn below_steps() -> u32 {
    if (WATER_DETAIL == 0u) {
        return 12u;
    }
    return select(4u, 7u, WATER_DETAIL == 1u);
}

/// In how many places of a step the sun is asked for. A shadow has an edge, where all else changes gently:
/// with fewer steps it needs more places in each, or it lies in the water in bands.
fn below_asks() -> u32 {
    return select(1u, 2u, WATER_DETAIL > 0u);
}

/// The mean of `value` over the four pixels that are shaded together, `corner` being
/// which of them this is: but for one that looks through less water, or through more. That
/// tells `all`, how much light comes on its way, and not how long it is: level with the eye
/// that changes a lot from one row to the next, far off, where nothing more comes from.
fn below_shared(value: vec3<f32>, all: f32, corner: vec2<f32>) -> vec3<f32> {
    let row = value + dpdxFine(value) * select(0.0, 0.5 - corner.x, abs(dpdxFine(all)) < 0.1 * all);
    return row + dpdyFine(row) * select(0.0, 0.5 - corner.y, abs(dpdyFine(all)) < 0.1 * all);
}

/// How far along the way the light that comes from before is `share` of all there is, in metres.
fn below_metres(share: f32, all: f32, least: f32) -> f32 {
    return -log(1.0 - all * share) / least;
}

/// The way one looks along in one cascade of the sun's map: straight through the water, it is straight in the map too. So
/// what `water_sun_past_things` works out for a place is worked out here once for a cascade, and a place on the way is
/// a step along a line. That is most of what asking for the sun costs.
struct BelowSun {
    index: u32,
    /// Where the eye is in the cascade's picture and depth, and how far one metre of the way goes there.
    eye: vec3<f32>,
    metre: vec3<f32>,
    bias: f32,
    /// Where in the map the cascade's picture begins.
    corner: vec2<f32>,
    /// The last one fades to lit: from how far ahead of the camera, and one over how many metres.
    fade: vec2<f32>,
}

fn below_sun(index: u32, eye: vec3<f32>, way: vec3<f32>) -> BelowSun {
    let count = shadow_data.cascade_count;
    let texel = cascade_params(index).xy;
    let map = shadow_data.cascade_view_proj[index];
    let begins = map * vec4<f32>(eye + vec3<f32>(0.0, texel.x * SUN_NORMAL_OFFSET_TEXELS, 0.0), 1.0);
    let metre = map * vec4<f32>(way, 0.0);
    var fade = vec2<f32>(0.0);
    if (count > 1u && index + 1u == count) {
        let end = shadow_data.cascade_splits[index];
        // ⚠ Not `index - 1u`: Direct3D's older compiler works that out for the first one too, and refuses the shader.
        let band = shadow_data.cascade_blend * (end - shadow_data.cascade_splits[max(index, 1u) - 1u]);
        fade = select(vec2<f32>(0.0), vec2<f32>(end - band, 1.0 / max(band, 1e-6)), band > 0.0);
    }
    return BelowSun(
        index,
        vec3<f32>(begins.x * 0.5 + 0.5, 0.5 - begins.y * 0.5, begins.z),
        vec3<f32>(metre.x * 0.5, metre.y * -0.5, metre.z),
        sun_world_bias(texel.x, 1.0 - water_data.sun.y, count <= 1u) / texel.y,
        shadow_data.cascade_offsets[index].xy,
        fade,
    );
}

/// Which cascade a place is in that is `ahead` of the camera: how many have ended before it.
fn below_cascade(ahead: f32, ends: vec4<f32>) -> u32 {
    return dot(vec4<u32>(vec4<f32>(ahead) > ends), vec4<u32>(1u));
}

/// What comes past the things of the sun's light to the place `metres` on, `ahead` of the camera.
fn below_lit(sun: BelowSun, metres: f32, ahead: f32) -> f32 {
    let place = sun.eye + sun.metre * metres;
    if (any(place <= vec3<f32>(0.0)) || any(place >= vec3<f32>(1.0))) {
        return 1.0;
    }
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    let inside = clamp(place.xy, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + sun.corner;
    let lit = textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, inside, i32(sun.index), place.z - sun.bias);
    return mix(lit, 1.0, smoothstep(0.0, 1.0, (ahead - sun.fade.x) * sun.fade.y));
}

fn below_color(position: vec4<f32>) -> vec4<f32> {
    let uv = position.xy * water_data.size.zw;
    let path = water_path(uv);
    let under = water_deep(path.from_world);
    // The line across the lens: thinner than a hair, and drawn a few pixels wide.
    let pixel = max(length(water_data.near_y.xyz) * water_data.size.w, 1e-6);
    let dry = under < -2.5 * pixel;
    let picture = textureSampleLevel(water_behind, water_sampler, uv, 0.0).rgb;
    let there = water_floor(uv);
    let eye = scene.camera_pos;
    let ray = there.xyz - eye;
    var far = select(length(ray), 1e4, there.w >= 1.0);
    let way = normalize(ray);
    // Past the surface it is not water: what is up there was seen through it.
    let climbs = dot(way, water_data.over.xyz);
    let deep = max(water_deep(eye), 0.0);
    var out_of_it = false;
    if (climbs > 1e-4) {
        let surface = deep / climbs;
        out_of_it = surface < far;
        far = min(far, surface);
    }
    let takes = water_takes();
    var seen = picture;

    var sun = vec3<f32>(0.0);
    var into = vec3<f32>(0.0, -1.0, 0.0);
    let shines = water_data.sun.w >= 0.0 && water_data.sun.y > 0.05;
    if (shines) {
        sun = light_radiance(lights[u32(water_data.sun.w)], eye) * water_data.sun.y / PI;
        into = refract(-water_data.sun.xyz, vec3<f32>(0.0, 1.0, 0.0), 1.0 / WATER_INDEX);
    }
    // What the water itself sends, step by step, each as it is lit down there.
    let sky = water_sky_down(eye);
    let least = min(takes.r, min(takes.g, takes.b));
    let reach = min(far, 7.0 / least);
    let all = 1.0 - exp(-least * reach);
    let sunwards = dot(way, -into);
    let forwards = 0.95 + 1.4 * pow(saturate(sunwards), 6.0) + 0.5 * pow(saturate(sunwards), 2.0);
    // With the sun behind one, what comes back went round in the water many times, and has
    // little of the shafts left. One looks along a single one there: straight down, all of
    // the picture would be as bright or as dark as that.
    let clear = mix(0.3, 1.0, smoothstep(-0.95, -0.3, sunwards));
    // Where a step asks for the shadows: each of four pixels elsewhere in it, and all four
    // have the mean. Four such fours beside each other share what is between those places. So
    // a shadow's edge is not seen once for each step, and what is left of it is finer than
    // one sees. All else changes gently, and is asked for in the middle.
    let corner = vec2<f32>(vec2<u32>(position.xy) & vec2<u32>(1u));
    let four = (vec2<u32>(position.xy) / 2u) & vec2<u32>(1u);
    let start = (corner.x + 2.0 * corner.y + (f32(four.x ^ four.y) * 2.0 + f32(four.y) + 0.5) / 4.0) / 4.0;
    let asks = below_asks();
    // How far a metre of the way goes across the shafts.
    let across = length((way + into * (climbs / max(-into.y, 0.2))).xz);
    var own = vec3<f32>(0.0);
    var left = vec3<f32>(1.0);
    var before = 0.0;
    let steps = below_steps();
    // Which cascade a place is in goes by how far ahead of the camera it is, as in `sun_cascades`.
    let casts = shines && shadow_data.sun_enabled != 0u && lights[u32(water_data.sun.w)].params.z > 0.5;
    let count = select(1u, shadow_data.cascade_count, shadow_data.cascade_count > 1u);
    let ends = select(vec4<f32>(1e9), shadow_data.cascade_splits, vec4<u32>(0u, 1u, 2u, 3u) < vec4<u32>(select(0u, count, count > 1u)));
    let ahead = dot(way, shadow_data.camera_forward.xyz);
    var map = below_sun(0u, eye, way);
    for (var i: u32 = select(0u, steps, dry); i < steps; i = i + 1u) {
        // As much comes from each of them: they are short near the eye.
        let end = below_metres((f32(i) + 1.0) / f32(steps), all, least);
        let middle = below_metres((f32(i) + 0.5) / f32(steps), all, least);
        let at = eye + way * middle;
        // With fewer steps the surface over them is level, and as high as over the eye: to ask each of them for its waves costs a lot
        // and moves nothing one sees.
        var down = deep - climbs * middle;
        if (WATER_DETAIL == 0u) {
            down = water_deep(at);
        }
        down = max(down, 0.0);
        var light = sky;
        if (shines) {
            let slant = down / max(-into.y, 0.2);
            var lit = 1.0;
            if (casts) {
                lit = 0.0;
                for (var j: u32 = 0u; j < asks; j = j + 1u) {
                    let metres = below_metres((f32(i) + (f32(j) + start) / f32(asks)) / f32(steps), all, least);
                    let index = below_cascade(metres * ahead, ends);
                    if (index >= count) {
                        // Past the last one all is lit.
                        lit = lit + 1.0;
                        continue;
                    }
                    if (index != map.index) {
                        map = below_sun(min(index, 3u), eye, way);
                    }
                    lit = lit + below_lit(map, metres, metres * ahead);
                }
                lit = lit / f32(asks);
            }
            // A cloud is far wider than a step.
            if (env.clouds_cover.w > 0.0) {
                lit = lit * env_cloud_shade(eye + way * below_metres((f32(i) + start) / f32(steps), all, least), water_data.sun.xyz);
            }
            light = light + sun * (lit * forwards * below_shaft(at - into * slant, across * (end - before), clear));
        }
        let after = exp(-takes * end);
        own = own + light * below_dims(takes, down, deep) * (left - after);
        left = after;
        before = end;
    }
    own = below_shared(own, select(all, -1.0, dry), corner);
    if (dry) {
        return vec4<f32>(0.0);
    }
    // What stands in the water has the pattern of the small waves on it.
    let down = max(water_deep(there.xyz), 0.0);
    // The surface itself has a depth in the picture, and is no floor.
    if (!dry && !out_of_it && there.w < 1.0 && down > 0.01) {
        var light = below_dims(takes, down, deep);
        if (shines && water_data.look.w > 0.0) {
            var lit = 1.0;
            if (casts) {
                let index = below_cascade(far * ahead, ends);
                if (index < count) {
                    if (index != map.index) {
                        map = below_sun(min(index, 3u), eye, way);
                    }
                    lit = below_lit(map, far, far * ahead);
                }
            }
            if (env.clouds_cover.w > 0.0) {
                lit = lit * env_cloud_shade(there.xyz, water_data.sun.xyz);
            }
            let came_in = there.xyz - into * (down / max(-into.y, 0.2));
            let bright = water_caustics(there.xz, down, into, far * 0.002) * water_rings_light(came_in, (1.0 - 1.0 / WATER_INDEX) * min(down, 1.5));
            light = light * max(1.0 + water_data.look.w * lit * exp(-down / (water_data.color.w + 0.5)) * (bright - 1.0), 0.3);
        }
        seen = seen * light;
    }

    var color = seen * exp(-takes * far) + own * water_data.color.rgb;
    // The water stands up a little where it meets the glass.
    let line = 1.0 - smoothstep(0.0, 2.5, abs(under / pixel));
    color = mix(color, color * 0.45 + sky * 0.12, line);
    return vec4<f32>(color, 1.0);
}

@fragment
fn fs_below(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let color = below_color(position);
    if (color.a == 0.0) {
        discard;
    }
    return vec4<f32>(air_smooth(pow(saturate(aces_filmic(color.rgb)), vec3<f32>(1.0 / 2.2)), position), 1.0);
}

@fragment
fn fs_below_hdr(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let color = below_color(position);
    if (color.a == 0.0) {
        discard;
    }
    return vec4<f32>(color.rgb, 1.0);
}
