// Outlines as an inverted hull (docs/RENDERING.md -> "Outlines"): the mesh
// drawn again with its vertices pushed out along their normals by a width
// measured in SCREEN pixels, front faces culled, one flat colour. Only the
// hull's back faces survive the depth test, and only where they poke out past
// the mesh's own silhouette — the line.
//
// Two vertex stages share this module: `vs_outline` for a plain mesh (slots:
// 0 the mesh's position, 1 the instance, 2 the vertex colours, 3 the hull
// normals) and `vs_outline_skin` for a skinned one (slot 4 the skin
// influences, group 1 the joints). The hull is pushed along the HULL normals
// of slot 3 — the mesh's normals smoothed over every vertex that shares a
// position (`gpu/outline_normals.zig`) — never the shading normals: a
// flat-shaded box's face normals would split the hull at every edge and
// leave its sides edge-on, with no line. The instance rides `InstanceData`
// like every other draw, read differently: `material` is the line's colour,
// `flags.x` its width in pixels at 1080p, `flags.y` 1 when slot 2 holds real
// vertex colours, `flags.z` 1 when the width follows the vertex colour's
// alpha, `flags.w` the share of its pixels the occluder fade removes (its
// mesh's, docs/RENDERING.md -> "Fading what is in the way").
//
// Concatenated after `scene_uniforms.wgsl` (the camera and the screen size),
// `environment.wgsl` and `tonemap.wgsl` (the air).

struct OutlineIn {
    @location(0) position: vec3<f32>,
    // Slot 3: the smoothed hull normal.
    @location(1) normal: vec3<f32>,
    // Slot 2: the mesh's COLOR_0 as unorm8x4, or (flags.y = 0) any buffer at all.
    @location(2) vertex_color: vec4<f32>,
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
    @location(10) color: vec4<f32>,
    @location(11) flags: vec4<f32>,
};

struct OutlineSkinIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) vertex_color: vec4<f32>,
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
    @location(10) color: vec4<f32>,
    @location(11) flags: vec4<f32>,
    @location(14) joints: vec4<u32>,
    @location(15) weights: vec4<f32>,
};

struct OutlineOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
    @location(0) color: vec4<f32>,
    // The occluder fade: the hull drops the pixels its mesh drops.
    @location(1) @interpolate(flat) fade: f32,
    // Where the hull stands, for the air in front of it.
    @location(2) world_position: vec3<f32>,
};

// Group 1 (the skinned pipeline only): the shared joint storage buffer, bound
// with the draw's dynamic offset like the skinned shadow pass binds it.
@group(1) @binding(0) var<storage, read> joint_matrices: array<mat4x4<f32>>;

fn outline_skin_matrix(joints: vec4<u32>, weights: vec4<f32>) -> mat4x4<f32> {
    return joint_matrices[joints.x] * weights.x
        + joint_matrices[joints.y] * weights.y
        + joint_matrices[joints.z] * weights.z
        + joint_matrices[joints.w] * weights.w;
}

/// Push a clip-space position out along the projected normal by `width`
/// pixels of the current target — the same thickness at every distance.
fn push_outline(clip: vec4<f32>, world_normal: vec3<f32>, width: f32) -> vec4<f32> {
    let clip_normal = (scene.view_proj * vec4<f32>(world_normal, 0.0)).xy;
    let screen = vec2<f32>(scene.screen_width, scene.screen_height);
    // The direction in PIXELS, so a diagonal edge is as wide as a vertical one.
    let pixel_dir = clip_normal * screen;
    let len = length(pixel_dir);
    if (len < 1e-6) {
        return clip;
    }
    let offset_ndc = (pixel_dir / len) * width * 2.0 / screen;
    return vec4<f32>(clip.xy + offset_ndc * clip.w, clip.zw);
}

fn outline_width(flags: vec4<f32>, vertex_color: vec4<f32>) -> f32 {
    // The width is authored at 1080p and scales with the picture's height.
    var width = flags.x * (scene.screen_height / 1080.0);
    if (flags.z > 0.5 && flags.y > 0.5) {
        width = width * vertex_color.a;
    }
    return width;
}

@vertex
fn vs_outline(in: OutlineIn) -> OutlineOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    let normal_mat = mat3x3<f32>(in.model_c0.xyz, in.model_c1.xyz, in.model_c2.xyz);
    let world_pos = model * vec4<f32>(in.position, 1.0);
    let world_normal = normalize(normal_mat * in.normal);
    var out: OutlineOut;
    out.clip_position = push_outline(scene.view_proj * world_pos, world_normal, outline_width(in.flags, in.vertex_color));
    out.color = in.color;
    out.fade = in.flags.w;
    out.world_position = world_pos.xyz;
    return out;
}

@vertex
fn vs_outline_skin(in: OutlineSkinIn) -> OutlineOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    let normal_mat = mat3x3<f32>(in.model_c0.xyz, in.model_c1.xyz, in.model_c2.xyz);
    let skin = outline_skin_matrix(in.joints, in.weights);
    let skin_rotation = mat3x3<f32>(skin[0].xyz, skin[1].xyz, skin[2].xyz);
    let world_pos = model * (skin * vec4<f32>(in.position, 1.0));
    let world_normal = normalize(normal_mat * (skin_rotation * in.normal));
    var out: OutlineOut;
    out.clip_position = push_outline(scene.view_proj * world_pos, world_normal, outline_width(in.flags, in.vertex_color));
    out.color = in.color;
    out.fade = in.flags.w;
    out.world_position = world_pos.xyz;
    return out;
}

/// A faded mesh's hull drops the same pixels its mesh does (the same screen
/// door, `scene_uniforms.wgsl`), so no lone silhouette is left standing.
fn outline_fade(in: OutlineOut) {
    if (faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
}

/// The LDR target: the authored (linear) colour, gamma-encoded like an unlit
/// surface — never tone-mapped, so black ink is black.
@fragment
fn fs_outline(in: OutlineOut) -> @location(0) vec4<f32> {
    outline_fade(in);
    return vec4<f32>(pow(saturate(air_over_shown(in.color.rgb, in.world_position)), vec3<f32>(1.0 / 2.2)), 1.0);
}

/// The HDR intermediate: the colour as linear radiance for the composite.
@fragment
fn fs_outline_hdr(in: OutlineOut) -> @location(0) vec4<f32> {
    outline_fade(in);
    return vec4<f32>(air_over(saturate(in.color.rgb), in.world_position), 1.0);
}
