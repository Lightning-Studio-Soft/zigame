// Standard vertex shader: transforms vertices using instanced model matrix.

@vertex
fn vs_main(in: VertexIn) -> VertexOut {
    return lit_vertex(in);
}

/// A vertex where its instance puts it, for `vs_main` and whoever adds to it.
fn lit_vertex(in: VertexIn) -> VertexOut {
    // Reconstruct model matrix from instance columns
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );

    // Reconstruct normal matrix (3x3) from instance
    let normal_mat = mat3x3<f32>(
        in.normal_c0.xyz,
        in.normal_c1.xyz,
        in.normal_c2.xyz,
    );

    let world_pos = model * vec4<f32>(in.position, 1.0);
    let world_normal = normalize(normal_mat * in.normal);

    var out: VertexOut;
    out.clip_position = scene.view_proj * world_pos;
    out.world_position = world_pos.xyz;
    out.world_normal = world_normal;
    // The UV transform is applied here, once per vertex, rather than per
    // sample: every material map reads the same transformed coordinate.
    out.uv = vec4<f32>(in.uv.xy * in.uv_transform.xy + in.uv_transform.zw, in.uv.zw);
    out.material = in.material;
    // PBR params from normal matrix padding slots
    out.pbr = vec4<f32>(in.normal_c0.w, in.normal_c1.w, in.normal_c2.w, flags_second_uv(in.flags.x));
    // `flags.x` packs receive-shadows with the occluder fade (scene_uniforms.wgsl).
    out.receive_shadows = flags_receive_shadows(in.flags.x);
    out.fade = flags_fade(in.flags.x);
    out.emissive = in.emissive;
    out.unlit = in.flags.y;
    out.alpha_cutoff = in.flags.z;
    out.style = in.flags.w;
    // The main pipelines carry no vertex colours (every attribute slot is
    // taken); a custom material's own vertex stage (`custom_vs.wgsl`) does.
    out.color = vec4<f32>(1.0);
    return out;
}
