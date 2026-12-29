/// How much of a hard sun comes to `place` on the surface of `normal`, if it `asks`: `sun_see` of sun_soft.wgsl without the rays.
fn sun_see(normal: vec3<f32>, place: vec3<f32>, pixel: vec2<f32>, tent: i32, asks: bool) {
    if (shadow_data.sun_enabled == 0u || !sun_shadow_meets()) {
        return;
    }
    let own = normalize(normal);
    // One cascade is read whatever the depth, as in `sample_sun_shadow_tent`.
    var cascades = SunCascades(0u, 1u, 0.0);
    if (shadow_data.cascade_count > 1u) {
        cascades = sun_cascades(place);
    }
    var here: f32 = 1.0;
    var next: f32 = 1.0;
    for (var i: u32 = 0u; asks && i < cascades.layers; i = i + 1u) {
        let at = sun_meets_at(cascades.index + i, place, own);
        var lit: f32 = 1.0;
        if (at.inside) {
            lit = max(sun_meets_hard(cascades.index + i, place, own, at, tent, env.lighting.w > 0.5), 0.0);
        }
        if (i == 0u) {
            here = lit;
        } else {
            next = lit;
        }
    }
    sun_seen = mix(here, next, cascades.fade);
}
