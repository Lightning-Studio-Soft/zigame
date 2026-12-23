// The occluders' depth (docs/RENDERING.md -> "What hides what"): the meshes
// `gpu/occluder_choice.zig` chose, from the camera, depth only, with the
// arithmetic of the main pass's `standard_vs.wgsl` (the model matrix, then the
// scene's view-projection) to the last bit, so that each covers the pixels it
// will cover there and is cut by the near plane where it is there. A little
// further back than there, by the pipeline's depth bias and not here: moved
// here, it would reach a little further towards the eye.

struct OccluderUniforms {
    view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> occluder: OccluderUniforms;

struct OccluderIn {
    @location(0) position: vec3<f32>,
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
};

struct OccluderOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
};

@vertex
fn vs_occluder(in: OccluderIn) -> OccluderOut {
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );
    let world_pos = model * vec4<f32>(in.position, 1.0);
    var out: OccluderOut;
    out.clip_position = occluder.view_proj * world_pos;
    return out;
}
