// The two passes of the full sky (docs/RENDERING.md → "The full sky"), run each
// frame before the main pass: the sky all around the camera, and the haze in
// front of far things, both into the atlas the scene's shaders read
// (`environment.wgsl` says where they stand in it). Concatenated after
// `scene_uniforms.wgsl`, `environment.wgsl` and `tonemap.wgsl`; the tables'
// own texture is bound where those find the atlas.

@group(1) @binding(0) var sky_atlas: texture_storage_2d<rgba16float, write>;

fn sky_write(texel: vec2<u32>, value: vec4<f32>) {
    // Half floats end at 65504: an endless sun must not become an infinity.
    textureStore(sky_atlas, vec2<i32>(texel) + vec2<i32>(0, i32(env.sky_model.y)), clamp(value, vec4<f32>(0.0), vec4<f32>(60000.0)));
}

@compute @workgroup_size(8, 8, 1)
fn cs_sky_view(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= u32(SKY_VIEW.x) || id.y >= u32(SKY_VIEW.y)) {
        return;
    }
    if (sky_from_space()) {
        return;
    }
    sky_write(id.xy, vec4<f32>(sky_walk_all(sky_view_direction(vec2<f32>(id.xy) + 0.5)), 1.0));
}

@compute @workgroup_size(8, 8, 1)
fn cs_sky_haze(@builtin(global_invocation_id) id: vec3<u32>) {
    let side = u32(SKY_HAZE_SIDE);
    if (id.x >= side || id.y >= side || sky_from_space()) {
        return;
    }
    let uv = (vec2<f32>(id.xy) + 0.5) / SKY_HAZE_SIDE;
    let ndc = vec2<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    let near = env.inv_view_proj * vec4<f32>(ndc, 0.0, 1.0);
    let far = env.inv_view_proj * vec4<f32>(ndc, 1.0, 1.0);
    let direction = normalize(far.xyz / far.w - near.xyz / near.w);
    let camera = env.atmosphere_camera.xyz;
    let sun = vec4<f32>(env.sun.xyz, (env.atmosphere_shape.y * env.sky_disc.w));
    let sun_phases = sky_phases(dot(direction, sun.xyz));
    let moon_phases = sky_phases(dot(direction, env.sky_moon.xyz));
    let strength = env.sky_model.w;
    var light = vec3<f32>(0.0);
    var through = vec3<f32>(1.0);
    var before = 0.0;
    for (var slice = 0u; slice < side; slice = slice + 1u) {
        let share_end = f32(slice + 1u) / SKY_HAZE_SIDE;
        let end = env.sky_model.z * share_end * share_end;
        let step = end - before;
        let point = camera + direction * (before + step * 0.5);
        before = end;
        let radius = length(point);
        // Under the ground's edge a far hill still stands in the lowest air.
        let height = max(radius - env.atmosphere_camera.w, 0.0);
        var medium = sky_medium(height);
        medium.rayleigh = medium.rayleigh * strength;
        medium.mie = medium.mie * strength;
        medium.extinction = medium.extinction * strength;
        let up = point / radius;
        let source = sky_source(sun, sun_phases, up, height, medium) + sky_source(env.sky_moon, moon_phases, up, height, medium);
        let stays = exp(-medium.extinction * step);
        light = light + through * source * (1.0 - stays) / max(medium.extinction, vec3<f32>(1e-12));
        through = through * stays;
        let tile = vec2<u32>(slice % 8u, slice / 8u) * side;
        sky_write(vec2<u32>(u32(SKY_VIEW.x), u32(SKY_TRANSMITTANCE.y)) + tile + id.xy, vec4<f32>(light, dot(through, vec3<f32>(1.0 / 3.0))));
    }
}
