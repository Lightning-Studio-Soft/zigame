// What a decal has to know of the surface it lands on (docs/RENDERING.md →
// "Decals"): the meshes under the decals, drawn a second time against the depth
// the main pass left, into two whole numbers a pixel. `decal_box.wgsl` reads
// them (`Under`). After `pbr.wgsl`, behind the main pass's two vertex stages.

/// `lit_vertex` with whose the mesh is, from the instance's flags, on top of
/// whether shadows fall on it.
@vertex
fn vs_decal_surface(in: VertexIn) -> VertexOut {
    return owned(lit_vertex(in), in.flags.y);
}

/// `out` with whose it is (`InstanceData.setReceiver`) taken out of the lane it
/// shares with whether the mesh is lit.
fn owned(out: VertexOut, lane: f32) -> VertexOut {
    let whose = floor(lane * 0.5);
    var apart = out;
    apart.unlit = lane - 2.0 * whose;
    apart.receive_shadows = out.receive_shadows + 2.0 * whose;
    return apart;
}

/// `normal` on the eight sides of a pyramid laid flat (Cigolle et al. 2014), 12
/// bits each way.
fn folded_normal(normal: vec3<f32>) -> u32 {
    var folded = normal.xy / (abs(normal.x) + abs(normal.y) + abs(normal.z));
    if (normal.z < 0.0) {
        let side = select(vec2<f32>(-1.0), vec2<f32>(1.0), folded >= vec2<f32>(0.0));
        folded = (1.0 - abs(folded.yx)) * side;
    }
    let steps = vec2<u32>(round((folded + 1.0) * 2047.0));
    return steps.x | (steps.y << 12u);
}

/// `behind`: metres the surface lies behind the mesh along the eye's ray.
fn decal_surface(in: VertexOut, normal: vec3<f32>, roughness: f32, behind: f32) -> vec2<u32> {
    let flags = u32(in.receive_shadows + 0.5);
    return vec2<u32>(
        folded_normal(normal) | (u32(round(saturate(roughness) * 255.0)) << 24u),
        (flags >> 1u) | 1024u | select(0u, 2048u, in.unlit > 0.5) | select(4096u, 0u, (flags & 1u) == 1u) | (min(u32(max(behind, 0.0) * 10000.0 + 0.5), 524287u) << 13u),
    );
}

@fragment
fn fs_decal_surface(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec2<u32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    // `shade`'s first half: the same holes, the same normal and roughness.
    let maps = read_maps(surf);
    if ((surf.alpha_cutoff > 0.0 && surf.material.w * maps.base.a < surf.alpha_cutoff) || faded_out(surf.fade, surf.clip_position.xy)) {
        discard;
    }
    return decal_surface(surf, mapped_normal(surf, normalize(surf.world_normal), maps), max(surf.pbr.y * maps.surface.g, 0.04), 0.0);
}
