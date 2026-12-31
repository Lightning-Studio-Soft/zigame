// The world's light in a live box of smoke (docs/EFFECTS.md -> "Smoke and
// fire"): once a picture and once a cell, so that the look along each line of
// sight only adds up. Every light is stopped by the smoke that lies before the
// cell on its own way there.
//
// `scene_uniforms.wgsl`, `environment.wgsl`, `effects_world_light.wgsl` and
// `effects_air_box.wgsl` are in front.

@group(1) @binding(0) var<uniform> box: AirBox;
@group(1) @binding(1) var smoothly: sampler;
@group(1) @binding(2) var stuff: texture_3d<f32>;
@group(1) @binding(3) var lit_out: texture_storage_3d<rgba16float, write>;

fn smoke_at(here: vec3<f32>) -> f32 {
    return textureSampleLevel(stuff, smoothly, here, 0.0).x;
}

// How much smoke lies between `here` and where the light comes from, `far`
// cells off at most: strides that grow, since what is near matters most.
fn smoke_towards(here: vec3<f32>, way: vec3<f32>, far: f32, taps: i32) -> f32 {
    // One cell deep, it is a picture of smoke that has no depth to look into.
    let each = vec3<f32>(way.xy, way.z * (1.0 - box.turn.z)) / box.cells.xyz;
    var sum = 0.0;
    var gone = 0.0;
    var stride = 1.2;
    for (var tap = 0; tap < min(taps, 8); tap = tap + 1) {
        let long = min(stride, far - gone);
        if (long <= 0.0) {
            break;
        }
        let at = here + each * (gone + 0.5 * long);
        if (any(at < vec3<f32>(0.0)) || any(at > vec3<f32>(1.0))) {
            break;
        }
        sum = sum + smoke_at(at) * long;
        gone = gone + stride;
        stride = stride * 1.45;
    }
    return sum;
}

// Smoke sends most of the light on the way it was going (L. Henyey and
// J. Greenstein, 1941): the edge of a cloud before the sun shines.
fn thrown_on(along: f32) -> f32 {
    let lean = 0.35;
    let shared_by = 1.0 + lean * lean - 2.0 * lean * along;
    return 0.5 + 0.5 * (1.0 - lean * lean) / (shared_by * sqrt(shared_by));
}

@compute @workgroup_size(4, 4, 4)
fn cs_light_box(@builtin(global_invocation_id) cell: vec3<u32>) {
    let cells = vec3<u32>(box.cells.xyz);
    if (any(cell >= cells)) {
        return;
    }
    let here = (vec3<f32>(cell) + 0.5) / box.cells.xyz;
    let near = 0.75 / box.cells.xyz;
    let some = smoke_at(here + near * vec3<f32>(1.0, 1.0, 1.0)) + smoke_at(here + near * vec3<f32>(-1.0, 1.0, -1.0))
        + smoke_at(here + near * vec3<f32>(1.0, -1.0, -1.0)) + smoke_at(here + near * vec3<f32>(-1.0, -1.0, 1.0));
    if (some <= 0.0) {
        textureStore(lit_out, cell, vec4<f32>(0.0));
        return;
    }
    if (box.turn.w <= 0.0) {
        textureStore(lit_out, cell, vec4<f32>(1.0));
        return;
    }
    let place = world_of(here);
    let stops = box.color.w * box.size.w;
    let wide = 0.5 * box.size.w * box.place.w;
    let from_eye = select(place - scene.camera_pos, shadow_data.camera_forward.xyz, scene.orthographic == 1u);
    let onward = normalize(from_eye);

    // What comes from everywhere: from above through what lies above, from the
    // sides through half as much as that.
    let up = vec3<f32>(0.0, 1.0, 0.0);
    let over = smoke_towards(here, up, 1e3, 6) * stops;
    let known = known_around(place);
    let round_about = 0.25 * (ambient_from(vec3<f32>(1.0, 0.0, 0.0), known) + ambient_from(vec3<f32>(-1.0, 0.0, 0.0), known)
        + ambient_from(vec3<f32>(0.0, 0.0, 1.0), known) + ambient_from(vec3<f32>(0.0, 0.0, -1.0), known));
    var lit = (0.4 * ambient_from(up, known) + 0.15 * ambient_from(-up, known)) * arriving(over) + 0.45 * round_about * arriving(0.5 * over);

    let cluster = cluster_offsets[cluster_of(place)];
    var marched = 0;
    for (var index = 0u; index < min(cluster.count, arrayLength(&lights)); index = index + 1u) {
        let light_index = cluster_light_indices[cluster.offset + index];
        let arrives = light_at(light_index, place, vec3<f32>(wide, 0.0, 0.0), vec3<f32>(0.0, wide, 0.0));
        let most = max(arrives.bright.x, max(arrives.bright.y, arrives.bright.z));
        if (most <= 0.0) {
            continue;
        }
        var through = 1.0;
        if (most > 0.004 && marched < 6) {
            marched = marched + 1;
            let far = arrives.off_by / max(box.place.w * box.size.w, 1e-6);
            through = arriving(smoke_towards(here, into_box(arrives.way), far, 8) * stops);
        } else {
            through = arriving(0.5 * over);
        }
        lit = lit + arrives.bright * (through * thrown_on(dot(arrives.way, onward)));
    }
    lit = mix(vec3<f32>(1.0), lit, box.turn.w);
    textureStore(lit_out, cell, vec4<f32>(min(lit, vec3<f32>(60000.0)), 1.0));
}
