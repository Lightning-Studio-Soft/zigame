// Only a material that defines fn mirror(Surface) -> Mirror gets this stage.
// Its answers are in the linear units surface() returns, before weather and air.
struct Mirror {
    normal: vec3<f32>,
    roughness: f32,
    weight: vec3<f32>,
    replaced: vec3<f32>,
};

@fragment
fn fs_custom_mirror(drawn: VertexOut, @builtin(front_facing) is_front: bool) -> ReflectionSurface {
    let in = zg_seen(drawn, is_front);
    let s = zg_surface(in);
    zg_occluder_fade(in);
    let m = mirror(s);
    // A dry pixel can leave even its normal unset.
    if (m.roughness <= 0.0) {
        return ReflectionSurface();
    }

    // Only the part of zg_weather that multiplies surface() applies to the
    // swap. Light added by snow, the film of water, fog and air stays put.
    var left = vec3<f32>(1.0);
    if (LIT_WEATHER) {
        let dry = Weathered(vec3<f32>(0.4), s.metallic, s.roughness, s.occlusion, s.normal, 0.0, 0.0);
        let out = env_weathered(s.world_position, s.normal, env_weather_share(in.pbr.w), dry);
        if (max(out.film, out.snow) > 0.0) {
            left = max(out.albedo - ENV_SNOW * out.snow, vec3<f32>(0.0)) / 0.4;
        }
    }
    let share = left * (1.0 - fog_factor(s.world_position)) * air_through(s.world_position);
    return reflection_output(in.clip_position.z, m.normal, m.roughness, m.weight * share, m.replaced * share);
}
