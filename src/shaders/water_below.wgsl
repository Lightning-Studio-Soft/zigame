// From under water one sees into (docs/RENDERING.md -> "Under water"). After
// `water_surface.wgsl` in the same module, its pipeline made the first time a camera
// goes under (`gpu/water_below.zig`). One triangle over the picture once the
// surface is in it: what the water takes away of all one sees, what it scatters,
// the sun's shafts in it and the sun's light on what stands in it.

/// How bright the shafts of the sun are at `point` of the surface: soft patches
/// that drift, of which one sees the edges all the way down.
fn below_shaft(point: vec3<f32>) -> f32 {
    let drift = water_data.wind.xy * scene.time;
    let wide = water_patches(point.xz * 0.8 + drift * 0.22);
    let fine = water_patches(point.xz * 2.3 - drift * 0.31 + 11.0);
    let both = wide * 0.6 + fine * 0.4;
    return 0.25 + 2.6 * smoothstep(0.42, 0.85, both) * (0.4 + water_data.look.z);
}

const BELOW_STEPS: u32 = 12u;

fn below_color(position: vec4<f32>) -> vec4<f32> {
    let uv = position.xy * water_data.size.zw;
    let path = water_path(uv);
    let under = water_deep(path.from_world);
    // The line across the lens: thinner than a hair, and drawn a few pixels wide.
    let pixel = max(length(water_data.near_y.xyz) * water_data.size.w, 1e-6);
    if (under < -2.5 * pixel) {
        return vec4<f32>(0.0);
    }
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
    // What stands in the water is as dark and as blue as its light had to come down,
    // and has the pattern of the small waves on it.
    let down = max(water_deep(there.xyz), 0.0);
    // The surface itself has a depth in the picture, and is no floor.
    if (!out_of_it && there.w < 1.0 && down > 0.01) {
        var light = exp(-takes * down);
        if (shines && water_data.look.w > 0.0) {
            let lit = water_sun_at(there.xyz);
            let came_in = there.xyz - into * (down / max(-into.y, 0.2));
            let bright = water_caustics(there.xz, down, into, far * 0.002) * water_rings_light(came_in, (1.0 - 1.0 / WATER_INDEX) * min(down, 1.5));
            light = light * max(1.0 + water_data.look.w * lit * exp(-down / (water_data.color.w + 0.5)) * (bright - 1.0), 0.3);
        }
        seen = seen * light;
    }

    // What the water itself sends, step by step, each as it is lit down there.
    let sky = water_sky_down(eye);
    let reach = min(far, 14.0 / min(takes.r, min(takes.g, takes.b)));
    let forwards = 0.35 + 1.4 * pow(saturate(dot(way, -into)), 6.0) + 0.5 * pow(saturate(dot(way, -into)), 2.0);
    // Between the steps of the pixel beside it, so that no step has an edge.
    let start = fract(52.9829189 * fract(dot(floor(position.xy), vec2<f32>(0.06711056, 0.00583715))));
    var own = vec3<f32>(0.0);
    var left = vec3<f32>(1.0);
    for (var i: u32 = 0u; i < BELOW_STEPS; i = i + 1u) {
        // Finer near the eye, where most of it comes from.
        let end = (f32(i) + 1.0) / f32(BELOW_STEPS);
        let inside = (f32(i) + start) / f32(BELOW_STEPS);
        let at = eye + way * (reach * inside * inside);
        let down = max(water_deep(at), 0.0);
        var light = sky * exp(-takes * down);
        if (shines) {
            let slant = down / max(-into.y, 0.2);
            let lit = water_sun_at(at);
            light = light + sun * exp(-takes * slant) * (lit * forwards * below_shaft(at - into * slant));
        }
        let after = exp(-takes * (reach * end * end));
        own = own + light * (left - after);
        left = after;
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
