// Shared tone-mapping curves. Concatenated (like `scene_uniforms.wgsl`) into
// every shader module that needs to compress HDR radiance into 0..1: the
// forward pipeline's LDR entry point (`pbr.wgsl`'s `fs_main`, always ACES —
// the one curve baked into the picture today) and the post-processing
// composite pass (`postprocess.wgsl`, where the camera's `PostProcess.tonemap`
// picks one of these at runtime). Kept in one file so the two never drift.

/// ACES filmic tone mapping curve (Narkowicz 2015 approximation). Saturates
/// its own output to 0..1.
fn aces_filmic(x: vec3<f32>) -> vec3<f32> {
    let a: f32 = 2.51;
    let b: f32 = 0.03;
    let c: f32 = 2.43;
    let d: f32 = 0.59;
    let e: f32 = 0.14;
    return saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

/// Reinhard: `x / (1 + x)`, applied per channel. A softer roll-off than ACES
/// with less desaturation at the top of the range; also saturates its output.
fn reinhard_tonemap(x: vec3<f32>) -> vec3<f32> {
    return saturate(x / (vec3<f32>(1.0) + x));
}
