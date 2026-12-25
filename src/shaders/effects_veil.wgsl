// What lies in the air before a place (docs/EFFECTS.md -> "Lit smoke"): the
// scene's fog, its haze and light shafts, and the sky's own air, as they lie
// before every surface there. For whatever an effect draws: a particle asks
// once, a pixel of a beam or of live smoke for itself.
//
// `scene_uniforms.wgsl`, `environment.wgsl` and `tonemap.wgsl` are in front.

struct Veil {
    // The light it puts before what is there.
    light: vec3<f32>,
    // How much of what is there still comes through.
    kept: f32,
};

fn veil_before(place: vec3<f32>) -> Veil {
    let fog = fog_factor(place);
    let light = env.fog_color.rgb * fog;
    if (air_none()) {
        return Veil(light, 1.0 - fog);
    }
    let air = air_before(place);
    return Veil(light * air.through + air.light, (1.0 - fog) * air.through);
}
