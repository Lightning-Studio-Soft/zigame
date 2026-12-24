// Skinned vertex shader (docs/RENDERING.md → "Animation"): blends the joint
// matrices at the vertex's REST pose, then places the result exactly like
// `standard_vs.wgsl` places an unskinned vertex — skin first (mesh/file
// space), the instance's model matrix second (entity placement in the scene).
//
// Group 2: the shared joint storage buffer this draw was given a slice of
// (gpu/forward_pipeline.zig binds it with a dynamic offset — 16 KiB per draw,
// 256 joints — so `joint_matrices` below always starts at THIS draw's joint
// 0, never needing a per-vertex base-index add).
@group(2) @binding(0) var<storage, read> joint_matrices: array<mat4x4<f32>>;

/// The blended skin matrix for one vertex: `Σ weights[i] * joint_matrices[joints[i]]`.
fn skin_matrix(joints: vec4<u32>, weights: vec4<f32>) -> mat4x4<f32> {
    return joint_matrices[joints.x] * weights.x
        + joint_matrices[joints.y] * weights.y
        + joint_matrices[joints.z] * weights.z
        + joint_matrices[joints.w] * weights.w;
}

@vertex
fn vs_main(in: VertexIn) -> VertexOut {
    return lit_vertex(in);
}

/// A vertex where its joints and its instance put it, for `vs_main` and whoever
/// adds to it.
fn lit_vertex(in: VertexIn) -> VertexOut {
    let model = mat4x4<f32>(
        in.model_c0,
        in.model_c1,
        in.model_c2,
        in.model_c3,
    );
    let normal_mat = mat3x3<f32>(
        in.normal_c0.xyz,
        in.normal_c1.xyz,
        in.normal_c2.xyz,
    );

    let skin = skin_matrix(in.joints, in.weights);
    // `skin[i]` is CPU row i of the uploaded joint matrix (matToColMajor's
    // memory-layout trick — see math/vec.zig's file comment), so this 3x3
    // reads the joint blend's rotational part the same way `normal_mat` above
    // reads the instance's — the standard "skin the normal with the same
    // matrix as the position, ignore non-uniform-scale artifacts" shortcut
    // every real-time skinning implementation takes.
    let skin_rotation = mat3x3<f32>(skin[0].xyz, skin[1].xyz, skin[2].xyz);

    let skinned_pos = skin * vec4<f32>(in.position, 1.0);
    let skinned_normal = skin_rotation * in.normal;

    let world_pos = model * skinned_pos;
    let world_normal = normalize(normal_mat * skinned_normal);

    var out: VertexOut;
    out.clip_position = scene.view_proj * world_pos;
    out.world_position = world_pos.xyz;
    out.world_normal = world_normal;
    out.uv = vec4<f32>(in.uv.xy * in.uv_transform.xy + in.uv_transform.zw, in.uv.zw);
    out.material = in.material;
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
