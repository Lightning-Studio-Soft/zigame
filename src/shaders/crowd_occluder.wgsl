// The occluders' depth (docs/SCALE.md -> "Occlusion"): this frame's opaque
// non-crowd draws from the camera, depth only, with the arithmetic of the main
// pass's `standard_vs.wgsl` (the model matrix, then the scene's view-projection)
// so every occluder lands on the depth the main pass will give it.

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
    // .x packs receive-shadows with the occluder fade (gpu/occluder_fade.zig).
    @location(11) flags: vec4<f32>,
};

@vertex
fn vs_occluder(in: OccluderIn) -> @builtin(position) vec4<f32> {
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );
    let world_pos = model * vec4<f32>(in.position, 1.0);
    // A mesh the occluder fade draws through (docs/RENDERING.md -> "Fading
    // what is in the way") hides nothing behind it: past the far plane,
    // clipped. Bits 1-8 of flags.x are its fade; 0 for every other mesh.
    if (((u32(max(in.flags.x, 0.0) + 0.5) >> 1u) & 255u) != 0u) {
        return vec4<f32>(0.0, 0.0, 2.0, 1.0);
    }
    return occluder.view_proj * world_pos;
}
