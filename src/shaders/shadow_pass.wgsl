// Shadow depth pass — light-space depth rendering.
//
// Two pipelines share this module (docs/RENDERING.md → "Shadows"):
//
// - the plain one uses `vs_shadow` alone, with **no fragment stage at all**, so
//   an ordinary shadow draw costs one vertex shader and the depth write;
// - the cutout one adds `fs_shadow_cutout`, which samples the base-colour map
//   and `discard`s below the instance's alpha cutoff, so a leaf card casts the
//   shadow of the leaf and not of the quad. It is a separate pipeline on
//   purpose: adding a fragment stage to every shadow draw would make the whole
//   pass pay for a feature two materials use.
//
// `vs_shadow` returns the transformed UV whether or not anything reads it —
// one interpolant, and it is what lets both pipelines share one vertex entry.

struct ShadowVertexIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
    @location(7) normal_c0: vec4<f32>,
    @location(8) normal_c1: vec4<f32>,
    @location(9) normal_c2: vec4<f32>,
    @location(10) material: vec4<f32>,
    @location(11) flags: vec4<f32>,     // .z = alpha cutoff
    @location(12) emissive: vec4<f32>,
    @location(13) uv_transform: vec4<f32>,
};

struct ShadowVertexOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) alpha: f32,
    @location(2) alpha_cutoff: f32,
};

struct ShadowUniforms {
    light_view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> shadow: ShadowUniforms;

// Group 1, only ever bound by the cutout pipeline. The layout is the main
// pass's material group, so the very same bind group serves both passes.
@group(1) @binding(0) var base_color_texture: texture_2d<f32>;
@group(1) @binding(1) var base_color_sampler: sampler;

@vertex
fn vs_shadow(in: ShadowVertexIn) -> ShadowVertexOut {
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );
    let world_pos = model * vec4<f32>(in.position, 1.0);

    var out: ShadowVertexOut;
    out.clip_position = shadow.light_view_proj * world_pos;
    out.uv = in.uv * in.uv_transform.xy + in.uv_transform.zw;
    out.alpha = in.material.w;
    out.alpha_cutoff = in.flags.z;
    return out;
}

@fragment
fn fs_shadow_cutout(in: ShadowVertexOut) {
    let sampled = textureSample(base_color_texture, base_color_sampler, in.uv);
    if (sampled.a * in.alpha < in.alpha_cutoff) {
        discard;
    }
}
