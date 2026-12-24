// The vertex stage of an UNSKINNED custom material (docs/RENDERING.md ->
// "Custom materials"): `standard_vs.wgsl` plus the mesh's COLOR_0 from a third
// vertex buffer (slot 2, unorm8x4), so `Surface.color` is the painted colour.
// A skinned custom material keeps `standard_skin_vs.wgsl` (its attribute slots
// are full) and reads white.

struct CustomVertexIn {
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
    @location(11) flags: vec4<f32>,
    @location(12) emissive: vec4<f32>,
    @location(13) uv_transform: vec4<f32>,
    // Slot 2: COLOR_0 as unorm8x4 (flags.w says whether it is real: 1) —
    // reused here as "has vertex colours", since a custom material has no style.
    @location(14) vertex_color: vec4<f32>,
};

@vertex
fn vs_custom(in: CustomVertexIn) -> VertexOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    let normal_mat = mat3x3<f32>(in.normal_c0.xyz, in.normal_c1.xyz, in.normal_c2.xyz);
    let world_pos = model * vec4<f32>(in.position, 1.0);
    var out: VertexOut;
    out.clip_position = scene.view_proj * world_pos;
    out.world_position = world_pos.xyz;
    out.world_normal = normalize(normal_mat * in.normal);
    out.uv = vec4<f32>(in.uv * in.uv_transform.xy + in.uv_transform.zw, 0.0, 0.0);
    out.material = in.material;
    out.pbr = vec4<f32>(in.normal_c0.w, in.normal_c1.w, in.normal_c2.w, flags_second_uv(in.flags.x));
    // `flags.x` packs receive-shadows with the occluder fade (scene_uniforms.wgsl).
    out.receive_shadows = flags_receive_shadows(in.flags.x);
    out.fade = flags_fade(in.flags.x);
    out.emissive = in.emissive;
    out.unlit = in.flags.y;
    out.alpha_cutoff = in.flags.z;
    out.style = 0.0;
    out.color = select(vec4<f32>(1.0), in.vertex_color, in.flags.w > 0.5);
    return out;
}
