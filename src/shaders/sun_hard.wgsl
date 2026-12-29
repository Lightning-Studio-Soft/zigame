// **A hard sun and no other**: this stands in the place of sun_soft.wgsl in the shaders of a scene with such a sun, where the driver takes
// its time for whatever stands in a text, run or not (`sun_asks.hardOnly`, gpu/sun_asks.zig). They draw the same picture. If the sun
// turns soft in play they stand in for a second or two until the ones that have its rays are made, and its edges are hard.

/// (sun_soft.wgsl)
const SUN_GOES_SOFT: bool = false;

/// Never called.
fn sun_pcss(layer: i32, uv: vec2<f32>, compare_depth: f32, params: vec4<f32>, phi: f32) -> f32 {
    return 1.0;
}
