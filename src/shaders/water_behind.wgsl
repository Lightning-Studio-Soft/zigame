// What lies behind water one sees into (docs/RENDERING.md -> "Water one sees
// into"): the picture so far as light, and how far off each of its pixels is.
// One triangle over both (`gpu/water_pipeline.zig`).

@group(0) @binding(0) var kept_picture: texture_2d<f32>;
@group(0) @binding(1) var kept_depth: texture_depth_2d;

struct Kept {
    @location(0) light: vec4<f32>,
    @location(1) depth: vec4<f32>,
};

@vertex
fn vs_kept(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

fn kept_depth_at(at: vec2<i32>) -> vec4<f32> {
    return vec4<f32>(textureLoad(kept_depth, at, 0), 0.0, 0.0, 1.0);
}

@fragment
fn fs_kept(@builtin(position) at: vec4<f32>) -> Kept {
    let pixel = vec2<i32>(at.xy);
    return Kept(vec4<f32>(textureLoad(kept_picture, pixel, 0).rgb, 1.0), kept_depth_at(pixel));
}

/// A frame with no post-processing is drawn as the screen shows it: back to the
/// light it was, as `fs_behind_decode` (scene_behind.wgsl) has it.
@fragment
fn fs_kept_shown(@builtin(position) at: vec4<f32>) -> Kept {
    let pixel = vec2<i32>(at.xy);
    let shown = pow(saturate(textureLoad(kept_picture, pixel, 0).rgb), vec3<f32>(2.2));
    let a = 2.51 - 2.43 * shown;
    let b = 0.03 - 0.59 * shown;
    return Kept(vec4<f32>((sqrt(b * b + 0.56 * a * shown) - b) / (2.0 * a), 1.0), kept_depth_at(pixel));
}
