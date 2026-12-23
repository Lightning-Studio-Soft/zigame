// The kept draws' shadows (docs/RENDERING.md → "Kept shadow maps"; `gpu/shadow_cull.zig`): what
// `shadow_pass.wgsl` does, for instances that stay where every kept row is. A pass is handed the numbers
// of the rows it draws, one an instance.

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

// `gpu_types.InstanceData`, eleven rows each.
@group(1) @binding(0) var<storage, read> kept: array<vec4<f32>>;
const instance_rows = 11u;

// Only ever bound by the cutout pipeline: the main pass's material group.
@group(2) @binding(0) var base_color_texture: texture_2d<f32>;
@group(2) @binding(1) var base_color_sampler: sampler;

@vertex
fn vs_shadow_kept(
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) row: u32,
) -> ShadowVertexOut {
    let at = row * instance_rows;
    let model = mat4x4<f32>(kept[at], kept[at + 1u], kept[at + 2u], kept[at + 3u]);
    let world_pos = model * vec4<f32>(position, 1.0);
    let uv_transform = kept[at + 10u];

    var out: ShadowVertexOut;
    out.clip_position = shadow.light_view_proj * world_pos;
    out.uv = uv * uv_transform.xy + uv_transform.zw;
    out.alpha = kept[at + 7u].w;
    out.alpha_cutoff = kept[at + 8u].z;
    return out;
}

@fragment
fn fs_shadow_cutout(in: ShadowVertexOut) {
    let sampled = textureSample(base_color_texture, base_color_sampler, in.uv);
    if (sampled.a * in.alpha < in.alpha_cutoff) {
        discard;
    }
}

// ── Filling a part of a map before anything is drawn there ──

@vertex
fn vs_fill(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 1.0, 1.0);
}
