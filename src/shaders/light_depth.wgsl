// The depth of what is about to be drawn, for the picture of the light that has bounced
// (docs/RENDERING.md → "The picture of the light", `gpu/light_depth.zig`): of the very pixels
// the scene's own pass will draw. What that throws away, by its alpha or because it fades, isn't
// in it either, or what is seen through there would have the light of what isn't.
//
// Concatenated after scene_uniforms.wgsl, for how a thing fades.

struct SeenIn {
    @location(0) position: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
    @location(10) material: vec4<f32>,
    @location(11) flags: vec4<f32>,     // .x = the fade among others, .z = alpha cutoff
    @location(13) uv_transform: vec4<f32>,
};

struct SeenOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) @interpolate(flat) alpha: f32,
    @location(2) @interpolate(flat) alpha_cutoff: f32,
    @location(3) @interpolate(flat) fade: f32,
};

struct SeenCamera {
    view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> seen_camera: SeenCamera;
@group(1) @binding(0) var<storage, read> seen_joints: array<mat4x4<f32>>;
@group(2) @binding(0) var seen_color: texture_2d<f32>;
@group(2) @binding(1) var seen_sampler: sampler;

fn seen_vertex(in: SeenIn, place: vec4<f32>) -> SeenOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    var out: SeenOut;
    out.clip_position = seen_camera.view_proj * (model * place);
    out.uv = in.uv * in.uv_transform.xy + in.uv_transform.zw;
    out.alpha = in.material.w;
    out.alpha_cutoff = in.flags.z;
    out.fade = flags_fade(in.flags.x);
    return out;
}

@vertex
fn vs_light_depth(in: SeenIn) -> SeenOut {
    return seen_vertex(in, vec4<f32>(in.position, 1.0));
}

@vertex
fn vs_light_depth_skin(in: SeenIn, @location(14) joints: vec4<u32>, @location(15) weights: vec4<f32>) -> SeenOut {
    let skin = seen_joints[joints.x] * weights.x + seen_joints[joints.y] * weights.y + seen_joints[joints.z] * weights.z + seen_joints[joints.w] * weights.w;
    return seen_vertex(in, skin * vec4<f32>(in.position, 1.0));
}

// Of what only fades.
@fragment
fn fs_light_depth_fades(in: SeenOut) {
    if (faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
}

// Of what has an alpha test as well.
@fragment
fn fs_light_depth_cuts(in: SeenOut) {
    let alpha = textureSample(seen_color, seen_sampler, in.uv).a * in.alpha;
    if ((in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff) || faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
}
