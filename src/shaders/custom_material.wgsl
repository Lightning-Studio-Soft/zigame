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
    /// The geometric normal, unit, of the side one sees: on the back of a
    /// `double_sided` surface it is turned.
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
    sun_normal_see(in.world_normal, in.world_position);
    sun_see(in.world_normal, in.world_position, in.clip_position.xy, SHADOW_TENT_PBR, in.receive_shadows > 0.5);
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
    // `ambient_image_based` doesn't ask where it is (`probe_ambient`).
    probe_own_nearer = probe_nearer(s.world_position, maps.dp_dx, maps.dp_dy);
    probe_own_position = s.world_position + probe_own_nearer;
    probe_own_face = s.normal;
    return s;
}

/// The packed flags of a surface that takes none of the weather
/// (`env_weather_share`).
const ZG_NO_WEATHER: f32 = 2032.0;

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
    // Turning all of the weather away: `zg_weather` lays it over what the
    // material makes of this.
    v.pbr = vec4<f32>(s.metallic, s.roughness, 0.0, ZG_NO_WEATHER);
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
    if (PROBE_LIT) {
        let found = probe_matte(probe_light_here(s.world_position + probe_own_nearer, s.normal, s.normal, s.normal, false), s.normal);
        if (probe_lacks() > 0.0) {
            return probe_comes(found, sh_irradiance(s.normal) * env.lighting.y);
        }
        return found;
    }
    if (env_active()) {
        return sh_irradiance(s.normal) * env.lighting.y;
    }
    return vec3<f32>(scene.ambient);
}

/// What the weather leaves on a custom material, over the colour its own
/// `surface` gave: darker where it soaks, a film of water that shines, snow.
/// A shader need know nothing of it. `Material.weather` is in `in`'s flags.
fn zg_weather(in: VertexOut, s: Surface, color: vec3<f32>) -> vec3<f32> {
    if (!LIT_WEATHER) {
        return color;
    }
    // What becomes of a middling grey says how much darker this gets.
    let dry = Weathered(vec3<f32>(0.4), s.metallic, s.roughness, s.occlusion, s.normal, 0.0, 0.0);
    let out = env_weathered(s.world_position, s.normal, env_weather_share(in.pbr.w), dry);
    let over = max(out.film, out.snow);
    if (over <= 0.0) {
        return color;
    }
    // The film and the snow lit as a surface of their own.
    var v: VertexOut;
    v.clip_position = s.clip_position;
    v.world_position = s.world_position;
    v.world_normal = out.normal;
    v.material = vec4<f32>(ENV_SNOW * (out.snow / over), 1.0);
    v.pbr = vec4<f32>(0.0, out.roughness, 0.0, ZG_NO_WEATHER);
    v.receive_shadows = s.receive_shadows;
    var maps: Maps;
    maps.base = vec4<f32>(1.0);
    maps.surface = vec3<f32>(1.0);
    maps.occlusion = out.occlusion;
    maps.tangent_normal = vec3<f32>(0.0, 0.0, 1.0);
    let left = max(out.albedo - ENV_SNOW * out.snow, vec3<f32>(0.0)) / 0.4;
    return color * left + shade_maps(v, maps).color * over;
}

/// The occluder fade (docs/RENDERING.md -> "Fading what is in the way"): a
/// custom material in front of the game camera's target drops pixels through
/// the same screen door `shade` does. After `zg_surface`, which samples.
fn zg_occluder_fade(in: VertexOut) {
    if (faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
}

/// The pixel as whoever looks at it: on the back of a `double_sided` surface its
/// normal is turned, as `fs_main` turns it, or its light comes from the other side.
fn zg_seen(in: VertexOut, is_front: bool) -> VertexOut {
    var seen = in;
    if (!is_front) {
        seen.world_normal = -seen.world_normal;
    }
    return seen;
}

/// The LDR target: the custom colour finished like a lit pixel.
@fragment
fn fs_custom(drawn: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    let in = zg_seen(drawn, is_front);
    let s = zg_surface(in);
    zg_occluder_fade(in);
    let out = surface(s);
    var color = zg_weather(in, s, out.rgb);
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        color = mix(color, env.fog_color.rgb, fog);
    }
    color = aces_filmic(air_over(color, in.world_position));
    color = pow(saturate(color), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(color, out.a);
}

/// The HDR intermediate: linear radiance for the composite pass.
@fragment
fn fs_custom_hdr(drawn: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    let in = zg_seen(drawn, is_front);
    let s = zg_surface(in);
    zg_occluder_fade(in);
    let out = surface(s);
    var color = zg_weather(in, s, out.rgb);
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        color = mix(color, env.fog_color.rgb, fog);
    }
    return vec4<f32>(air_over(color, in.world_position), out.a);
}
