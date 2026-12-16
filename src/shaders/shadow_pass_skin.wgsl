// Shadow depth pass, skinned variant (docs/RENDERING.md → "Animation"): the
// same skin blend as `standard_skin_vs.wgsl`, so a shadow follows the animated
// pose instead of the file's rest pose.
//
// Like `shadow_pass.wgsl`, two pipelines share this module: the plain one is
// vertex-only, the cutout one adds `fs_shadow_cutout`. The material group is
// **2** here, not 1, because group 1 already carries the joint matrices.

struct ShadowVertexInSkin {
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
    @location(14) joints: vec4<u32>,
    @location(15) weights: vec4<f32>,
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
// Group 1 (not 2 — the shadow pipeline layout has no material bind group in
// front of it): same shared joint storage buffer, same per-draw dynamic offset
// scheme as the main pass's group 2.
@group(1) @binding(0) var<storage, read> joint_matrices: array<mat4x4<f32>>;
// Group 2, only ever bound by the skinned cutout pipeline.
@group(2) @binding(0) var base_color_texture: texture_2d<f32>;
@group(2) @binding(1) var base_color_sampler: sampler;

fn skin_matrix(joints: vec4<u32>, weights: vec4<f32>) -> mat4x4<f32> {
    return joint_matrices[joints.x] * weights.x
        + joint_matrices[joints.y] * weights.y
        + joint_matrices[joints.z] * weights.z
        + joint_matrices[joints.w] * weights.w;
}

@vertex
fn vs_shadow(in: ShadowVertexInSkin) -> ShadowVertexOut {
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );
    let skin = skin_matrix(in.joints, in.weights);
    let skinned_pos = skin * vec4<f32>(in.position, 1.0);
    let world_pos = model * skinned_pos;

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
