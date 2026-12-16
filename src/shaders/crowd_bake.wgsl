// The impostor atlas bake (docs/SCALE.md -> "Impostors"): the unit's mesh
// drawn once per atlas cell (one instance per cell), orthographic, framed by
// the unit's sphere, from the cell's view (`cell_basis`, shared with the
// card). Each texel holds the unit's own normal in its frame, and alpha 1
// where the unit covers it — the card is lit at draw time, so one atlas
// serves every light. With the model's own look (`Crowd.look` = model) the
// card wears it too: two more targets hold each texel's albedo + metal and
// glow + roughness, premultiplied by coverage (they clear to zero), so the
// card divides the blend of its four cells by the blended coverage and no
// silhouette takes on the clear colour.

@group(0) @binding(0) var<storage, read> placed_records: array<vec4<f32>>;
@group(0) @binding(1) var<uniform> crowd: CrowdParams;
@group(0) @binding(3) var<storage, read> vat_frames: array<vec4<f32>>;

struct BakeIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @builtin(instance_index) cell: u32,
    @builtin(vertex_index) vertex: u32,
};

struct BakeOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) normal: vec3<f32>,
    // albedo + metal, glow + roughness.
    @location(1) albedo: vec4<f32>,
    @location(2) glow: vec4<f32>,
};

struct BakeTargets {
    @location(0) normal: vec4<f32>,
    @location(1) albedo: vec4<f32>,
    @location(2) glow: vec4<f32>,
};

@vertex
fn vs_bake(in: BakeIn) -> BakeOut {
    let yaw_cells = u32(crowd.atlas.x);
    let pitch_cells = u32(crowd.atlas.y);
    let view = cell_basis(in.cell % yaw_cells, in.cell / yaw_cells);
    var local_pos: vec3<f32>;
    var local_normal: vec3<f32>;
    var out: BakeOut;
    // The crowd's one material, unless the model's own look is worn.
    out.albedo = vec4<f32>(crowd.albedo.rgb, crowd.pbr.x);
    out.glow = vec4<f32>(crowd.emissive.rgb, crowd.pbr.y);
    if (crowd.vat.x > 0u) {
        // The walk clip's first frame stands for the unit.
        let base = (crowd.vat.y * crowd.vat.x + in.vertex) * 2u;
        local_pos = vat_frames[base].xyz * crowd.size.x + vec3<f32>(0.0, crowd.inverse.w, 0.0);
        local_normal = vat_frames[base + 1u].xyz;
        if (crowd.look.x == 1u) {
            let at = crowd.look.y + in.vertex * 2u;
            out.albedo = vat_frames[at];
            out.glow = vat_frames[at + 1u];
        }
    } else {
        local_pos = vec3<f32>(in.position.x * crowd.size.x, in.position.y * crowd.size.y + crowd.inverse.w, in.position.z * crowd.size.x);
        local_normal = vec3<f32>(in.normal.x * crowd.inverse.x, in.normal.y * crowd.inverse.y, in.normal.z * crowd.inverse.x);
    }
    let relative = local_pos - vec3<f32>(0.0, crowd.atlas.w, 0.0);
    let half = crowd.atlas.z;
    let across = vec2<f32>(dot(relative, view.right), dot(relative, view.up)) / half;
    let cell_size = vec2<f32>(1.0 / f32(yaw_cells), 1.0 / f32(pitch_cells));
    let uv = (vec2<f32>(view.cell) + 0.5) * cell_size + vec2<f32>(across.x, -across.y) * 0.5 * cell_size;
    out.clip_position = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.5 - dot(relative, view.forward) / (2.0 * half), 1.0);
    out.normal = local_normal;
    return out;
}

@fragment
fn fs_bake(in: BakeOut) -> BakeTargets {
    var targets: BakeTargets;
    targets.normal = vec4<f32>(normalize(in.normal) * 0.5 + 0.5, 1.0);
    // Coverage is 1 wherever the unit is drawn: premultiplied, as it stands.
    targets.albedo = in.albedo;
    // The glow compressed to [0, 1) (g / (1 + g)): a card blends texels and
    // cells, and blending radiance past 1 before the tone mapper lit a pixel
    // that a quarter of a glowing seam covers as brightly as the seam itself
    // (2.7 times the meshes' glowing pixels). Blended compressed, then
    // expanded (`impostor_surface`), a part-glowing pixel glows in part.
    targets.glow = vec4<f32>(in.glow.rgb / (vec3<f32>(1.0) + in.glow.rgb), in.glow.a);
    return targets;
}
