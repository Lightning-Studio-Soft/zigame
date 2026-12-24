// Decals drawn as they are: no light falls on them (docs/RENDERING.md →
// "Decals"). `decals_lit.wgsl` has those that are lit.
//
// One instance per `Decal`: its box — a unit cube through the entity's model
// matrix times `Decal.size` — is drawn with its BACK faces only (front faces
// culled), so every pixel the box covers on screen runs this once, the
// camera inside the box included. There is no depth attachment: each pixel
// reads the opaque pass's depth, rebuilds the world position it came from,
// takes it into the box's own frame and, when it lies inside, samples the
// picture at (x, z) — projected down the box's local -Y.
//
// Group 0 is the forward pipeline's scene group (the camera for the vertex
// stage, the Environment for fog); group 1 the material layout every mesh,
// sprite and particle uses (only the base-colour texture and its sampler are
// read); group 2 the decal pass's own (`decal_box.wgsl`).

struct DecalIn {
    @builtin(vertex_index) vertex_index: u32,
    @location(0) model_c0: vec4<f32>,
    @location(1) model_c1: vec4<f32>,
    @location(2) model_c2: vec4<f32>,
    @location(3) model_c3: vec4<f32>,
    @location(4) inverse_c0: vec4<f32>,
    @location(5) inverse_c1: vec4<f32>,
    @location(6) inverse_c2: vec4<f32>,
    @location(7) inverse_c3: vec4<f32>,
    @location(8) color: vec4<f32>,
    // .x normal fade (0..1); .y and .z whose surfaces it lies on (`lies_on`).
    @location(9) params: vec4<f32>,
};

struct DecalOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) @interpolate(flat) inverse_c0: vec4<f32>,
    @location(1) @interpolate(flat) inverse_c1: vec4<f32>,
    @location(2) @interpolate(flat) inverse_c2: vec4<f32>,
    @location(3) @interpolate(flat) inverse_c3: vec4<f32>,
    @location(4) @interpolate(flat) color: vec4<f32>,
    @location(5) @interpolate(flat) params: vec4<f32>,
    // The projection axis in the world: the box's local +Y.
    @location(6) @interpolate(flat) axis: vec3<f32>,
};

@group(1) @binding(0) var decal_texture: texture_2d<f32>;
@group(1) @binding(1) var decal_sampler: sampler;
// The map from above, as the lit shader reads it (`pbr.wgsl`, `gpu/downfall.zig`).
@group(0) @binding(17) var<storage, read> env_rain_map: array<f32>;

@vertex
fn vs_main(in: DecalIn) -> DecalOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    var out: DecalOut;
    out.clip_position = scene.view_proj * (model * vec4<f32>(box_corner(in.vertex_index), 1.0));
    out.inverse_c0 = in.inverse_c0;
    out.inverse_c1 = in.inverse_c1;
    out.inverse_c2 = in.inverse_c2;
    out.inverse_c3 = in.inverse_c3;
    out.color = in.color;
    out.params = in.params;
    out.axis = normalize(in.model_c1.xyz);
    return out;
}

/// What one decal puts on one pixel, before a blend mode reads it: its
/// colour (linear), how much of it (0 outside the box, faded on turned
/// surfaces), and how much fog the surface under it is in.
struct Projected {
    color: vec3<f32>,
    alpha: f32,
    fog: f32,
    world: vec3<f32>,
};

fn project(in: DecalOut) -> Projected {
    let pixel = vec2<i32>(in.clip_position.xy);
    let depth = textureLoad(scene_depth, pixel, 0);
    let mesh_at = world_at(in.clip_position.xy, depth);
    var world = mesh_at;
    var taken = in.params.y < 0.5;
    if (DECAL_SURFACES) {
        let under = under_at(pixel);
        taken = lies_on(under, in.params.yz);
        world = sunk(mesh_at, in.clip_position.xy, under);
    }
    let inverse = mat4x4<f32>(in.inverse_c0, in.inverse_c1, in.inverse_c2, in.inverse_c3);
    let local = (inverse * vec4<f32>(world, 1.0)).xyz;
    // The picture spans local X (width) and Z (height; its top row at -Z).
    let uv = vec2<f32>(local.x + 0.5, local.z + 0.5);

    // Every implicit-derivative read happens HERE, in uniform control flow,
    // before anything branches on a per-pixel value (WGSL's uniformity rule —
    // Tint, in every browser, refuses the module otherwise; `pbr.wgsl` says
    // the same). The surface's normal comes from how the rebuilt position
    // changes across the pixel quad: y runs down the screen, so dy x dx
    // points back at the camera.
    let texel = textureSampleBias(decal_texture, decal_sampler, uv, scene.mip_bias);
    let normal = normalize(cross(dpdy(mesh_at), dpdx(mesh_at)));

    // Nothing drew here (the clear), the surface is outside the box, or it is
    // not one of those the decal is for.
    let inside = depth < 1.0 && taken && all(abs(local) <= vec3<f32>(0.5));
    // A floor decal fades off the sides of what it lands on: 1 facing the
    // projection axis, 0 turned 90 degrees or more away from it.
    let facing = saturate(dot(normal, in.axis) * 2.0);
    let fade = mix(1.0, facing, in.params.x);
    let alpha = select(0.0, in.color.a * texel.a * fade * (1.0 - under_snow(world, normal)), inside);
    return Projected(in.color.rgb * texel.rgb, alpha, fog_factor(world), world);
}

// ─── alpha: painted over the surface, unlit ────────────────────────────────

@fragment
fn fs_alpha(in: DecalOut) -> @location(0) vec4<f32> {
    let projected = project(in);
    if (projected.alpha <= 0.0) {
        discard;
    }
    // Not tone-mapped (like a sprite or an unlit mesh): in fog it fades
    // toward the colour a lit surface in full fog shows.
    var rgb = projected.color;
    if (projected.fog > 0.0) {
        rgb = mix(rgb, aces_filmic(env.fog_color.rgb), projected.fog);
    }
    rgb = air_over_shown(rgb, projected.world);
    return vec4<f32>(pow(saturate(rgb), vec3<f32>(1.0 / 2.2)), projected.alpha);
}

@fragment
fn fs_alpha_hdr(in: DecalOut) -> @location(0) vec4<f32> {
    let projected = project(in);
    if (projected.alpha <= 0.0) {
        discard;
    }
    var rgb = projected.color;
    if (projected.fog > 0.0) {
        rgb = mix(rgb, env.fog_color.rgb, projected.fog);
    }
    return vec4<f32>(air_over(rgb, projected.world), projected.alpha);
}

// ─── multiply: darkens the lit surface ─────────────────────────────────────
//
// The blend state is `src * dst`: the output is the factor the surface is
// multiplied by — 1 (nothing) where the decal is transparent or out of the
// box, the decal's colour where it is opaque. The LDR target holds
// gamma-encoded values, so the factor is encoded the same way; fog fades it
// back toward 1.

fn multiply_factor(projected: Projected) -> vec3<f32> {
    let strength = projected.alpha * (1.0 - projected.fog) * air_through(projected.world);
    return mix(vec3<f32>(1.0), projected.color, strength);
}

@fragment
fn fs_multiply(in: DecalOut) -> @location(0) vec4<f32> {
    let projected = project(in);
    if (projected.alpha <= 0.0) {
        discard;
    }
    return vec4<f32>(pow(saturate(multiply_factor(projected)), vec3<f32>(1.0 / 2.2)), 1.0);
}

@fragment
fn fs_multiply_hdr(in: DecalOut) -> @location(0) vec4<f32> {
    let projected = project(in);
    if (projected.alpha <= 0.0) {
        discard;
    }
    return vec4<f32>(max(multiply_factor(projected), vec3<f32>(0.0)), 1.0);
}
