// The engine's half of a custom material (docs/RENDERING.md -> "Custom
// materials"). A project's `assets/shaders/<name>.wgsl` is concatenated
// ahead of this file, after `pbr.wgsl`, and defines ONE function:
//
//     fn surface(in: Surface) -> vec4<f32>
//
// receiving the surface data below and returning linear radiance (rgb) and
// alpha. The entry points here build the `Surface`, call it, and finish the
// pixel the way the engine finishes every lit one (fog, ACES, gamma on the LDR
// path; linear on the HDR path). Everything `pbr.wgsl` defines is in scope for
// the file — `light_radiance`, `light_shadow`, `sample_sun_shadow`, the
// environment functions — and so are the three helpers here.

/// What a custom material is handed for one pixel.
struct Surface {
    /// World-space position (metres).
    world_position: vec3<f32>,
    /// The geometric normal, unit.
    normal: vec3<f32>,
    /// Unit vector from the surface toward the camera.
    view_dir: vec3<f32>,
    /// The material's UV (its uv_scale/uv_offset applied).
    uv: vec2<f32>,
    /// The mesh's COLOR_0 vertex colour; white when the mesh has none.
    color: vec4<f32>,
    /// The material's base colour with its base-colour map multiplied in.
    base_color: vec3<f32>,
    /// The base colour without the map (what `pbr_lighting` re-samples with).
    base_factor: vec3<f32>,
    alpha: f32,
    metallic: f32,
    roughness: f32,
    /// The material's emission with its map multiplied in (linear radiance).
    emissive: vec3<f32>,
    emissive_factor: vec3<f32>,
    /// How much of the light from around reaches this pixel (the material's
    /// occlusion map; 1 without one). `pbr_lighting` applies it.
    occlusion: f32,
    /// Seconds since the scene started.
    time: f32,
    /// This pixel's position in the picture, 0..1 from the top left.
    screen_uv: vec2<f32>,
    /// The fragment's clip position (the light cluster is looked up by it).
    clip_position: vec4<f32>,
    /// 1 when the mesh receives shadows.
    receive_shadows: f32,
};

/// Build the surface: every implicit-derivative texture read happens here, in
/// uniform control flow (the same rule `shade` follows).
fn zg_surface(in: VertexOut) -> Surface {
    let maps = read_maps(in);
    var s: Surface;
    s.world_position = in.world_position;
    s.normal = normalize(in.world_normal);
    s.view_dir = normalize(scene.camera_pos - in.world_position);
    s.uv = in.uv.xy;
    s.color = in.color;
    s.base_factor = in.material.xyz;
    s.base_color = in.material.xyz * maps.base.rgb;
    s.alpha = in.material.w;
    s.metallic = clamp(in.pbr.x * maps.surface.b, 0.0, 1.0);
    s.roughness = max(in.pbr.y * maps.surface.g, 0.04);
    s.emissive_factor = in.emissive.xyz;
    s.emissive = in.emissive.xyz * maps.emissive;
    s.occlusion = maps.occlusion;
    s.time = scene.time;
    s.screen_uv = in.clip_position.xy / vec2<f32>(scene.screen_width, scene.screen_height);
    s.clip_position = in.clip_position;
    s.receive_shadows = in.receive_shadows;
    return s;
}

/// The engine's own PBR lighting of `s` (linear radiance, emission included),
/// so a custom material can start from the standard look and change it. Call
/// it once and unconditionally: it samples the material maps.
fn pbr_lighting(s: Surface) -> vec3<f32> {
    var v: VertexOut;
    v.clip_position = s.clip_position;
    v.world_position = s.world_position;
    v.world_normal = s.normal;
    v.uv = vec4<f32>(s.uv, 0.0, 0.0);
    v.material = vec4<f32>(s.base_factor, s.alpha);
    v.pbr = vec4<f32>(s.metallic, s.roughness, 0.0, 0.0);
    v.receive_shadows = s.receive_shadows;
    v.emissive = vec4<f32>(s.emissive_factor, 0.0);
    v.unlit = 0.0;
    v.alpha_cutoff = 0.0;
    v.style = 0.0;
    v.color = s.color;
    // `s` holds the metal, the roughness and the occlusion with their maps in.
    var maps = read_maps(v);
    maps.surface = vec3<f32>(1.0);
    maps.occlusion = s.occlusion;
    return shade_maps(v, maps).color;
}

/// The lights reaching `s`: each one's radiance times its N.L and its shadow,
/// summed — the diffuse light a stylized material steps or tints itself.
fn direct_light(s: Surface) -> vec3<f32> {
    var total = vec3<f32>(0.0);
    let cluster = cluster_offsets[get_cluster_index(s.clip_position)];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        let dir = light_direction(light, s.world_position);
        let n_dot_l = max(dot(s.normal, dir), 0.0);
        let shadow = light_shadow(light, light_idx, s.world_position, s.normal, s.receive_shadows > 0.5);
        total = total + light_radiance(light, s.world_position) * n_dot_l * shadow;
    }
    return total;
}

/// The ambient light at `s`: the sky's irradiance with an Environment, the
/// scene's flat ambient without one, and what really arrives there from all
/// around with bounced light on.
fn ambient_light(s: Surface) -> vec3<f32> {
    if (LIT_PROBES) {
        return probe_matte(probe_light(s.world_position, s.normal, s.normal, s.normal, false), s.normal);
    }
    if (env_active()) {
        return sh_irradiance(s.normal) * env.lighting.y;
    }
    return vec3<f32>(scene.ambient);
}

/// The occluder fade (docs/RENDERING.md -> "Fading what is in the way"): a
/// custom material in front of the game camera's target drops pixels through
/// the same screen door `shade` does. After `zg_surface`, which samples.
fn zg_occluder_fade(in: VertexOut) {
    if (faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
}

/// The LDR target: the custom colour finished like a lit pixel.
@fragment
fn fs_custom(in: VertexOut) -> @location(0) vec4<f32> {
    let s = zg_surface(in);
    zg_occluder_fade(in);
    let out = surface(s);
    var color = out.rgb;
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        color = mix(color, env.fog_color.rgb, fog);
    }
    color = aces_filmic(color);
    color = pow(saturate(color), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(color, out.a);
}

/// The HDR intermediate: linear radiance for the composite pass.
@fragment
fn fs_custom_hdr(in: VertexOut) -> @location(0) vec4<f32> {
    let s = zg_surface(in);
    zg_occluder_fade(in);
    let out = surface(s);
    var color = out.rgb;
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        color = mix(color, env.fog_color.rgb, fog);
    }
    return vec4<f32>(color, out.a);
}
