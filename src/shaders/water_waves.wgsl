// The engine's own surface of a water one sees into: the three large waves of the
// `Water` component, as `components/water.zig` has them for what floats and wades.

/// Metres the surface lies over its rest at `place` of the water, `world` in the
/// world, where a pixel is `wide`. Waves a pixel hides are none: far off it is a plane.
fn water_lifted(place: vec2<f32>, world: vec2<f32>, wide: f32) -> f32 {
    let shown = 1.0 - smoothstep(0.7, 1.4, wide / max(water_data.reach.w, 1e-4));
    if (shown <= 0.0) {
        return 0.0;
    }
    var high = 0.0;
    for (var i: u32 = 0u; i < 3u; i = i + 1u) {
        let wave = water_data.waves[i];
        high = high + wave.z * sin(dot(wave.xy, place) - wave.w);
    }
    return high * shown;
}

/// How it rises there along and across, and .z how uneven it is by the waves that
/// lie within a pixel `wide` metres.
fn water_leans(place: vec2<f32>, world: vec2<f32>, wide: f32) -> vec3<f32> {
    var leans = vec3<f32>(0.0);
    for (var i: u32 = 0u; i < 3u; i = i + 1u) {
        let wave = water_data.waves[i];
        let seen = 1.0 - smoothstep(0.9, 2.6, length(wave.xy) * wide);
        let steep = wave.xy * wave.z;
        leans = leans + vec3<f32>(steep * (seen * cos(dot(wave.xy, place) - wave.w)), 0.5 * dot(steep, steep) * (1.0 - seen * seen));
    }
    return leans;
}
