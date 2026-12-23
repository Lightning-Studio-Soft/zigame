// The sky pass (docs/RENDERING.md → "Environment"): one full-screen triangle
// drawn FIRST in the main pass — depth compare Always, no depth write — so
// every mesh lands on top of it. Only a scene with an `Environment` draws it;
// without one the main pass keeps its plain clear.
//
// Concatenated after `scene_uniforms.wgsl`, `environment.wgsl` and
// `tonemap.wgsl`. `fs_sky` is the LDR picture (ACES + gamma, exactly what
// `pbr.wgsl`'s `fs_main` does to a lit pixel, so the sky and its reflection
// in a metal crate agree); `fs_sky_hdr` feeds the post-processing
// intermediate linear, like `fs_main_hdr`.

struct SkyOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) ndc: vec2<f32>,
};

@vertex
fn vs_sky(@builtin(vertex_index) index: u32) -> SkyOut {
    // (-1, -1), (3, -1), (-1, 3): one triangle covering the screen.
    let x = f32((index << 1u) & 2u) * 2.0 - 1.0;
    let y = f32(index & 2u) * 2.0 - 1.0;
    var out: SkyOut;
    out.clip_position = vec4<f32>(x, y, 1.0, 1.0);
    out.ndc = vec2<f32>(x, y);
    return out;
}

/// The world direction a pixel looks along: the camera ray between the near
/// and the far plane, which is right for an orthographic camera too.
fn sky_direction(ndc: vec2<f32>) -> vec3<f32> {
    let near_point = env.inv_view_proj * vec4<f32>(ndc, 0.0, 1.0);
    let far_point = env.inv_view_proj * vec4<f32>(ndc, 1.0, 1.0);
    return normalize(far_point.xyz / far_point.w - near_point.xyz / near_point.w);
}

@fragment
fn fs_sky(in: SkyOut) -> @location(0) vec4<f32> {
    let direction = sky_direction(in.ndc);
    let color = aces_filmic(env_haze_over(sky_radiance(direction), direction, 1.0));
    return vec4<f32>(pow(saturate(color), vec3<f32>(1.0 / 2.2)), 1.0);
}

@fragment
fn fs_sky_hdr(in: SkyOut) -> @location(0) vec4<f32> {
    let direction = sky_direction(in.ndc);
    return vec4<f32>(env_haze_over(sky_radiance(direction), direction, 1.0), 1.0);
}
