// `decal_surface.wgsl` for a surface that is more than its maps laid flat: what
// `see` finds at a pixel, which may lie behind the mesh. After it and
// `pbr_surface.wgsl`.

@vertex
fn vs_decal_surface_worn(in: VertexIn, @builtin(vertex_index) index: u32) -> VertexOut {
    var out = worn_vertex(in, index);
    out.receive_shadows = out.receive_shadows + 2.0 * floor(in.flags.x / 16384.0);
    return out;
}

@fragment
fn fs_decal_surface_deep(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec2<u32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    let seen = see(surf);
    if (seen.gone) {
        discard;
    }
    var behind = 0.0;
    if (SURFACE_DEPTH) {
        // Where the eye's ray lands: as far under the mesh as the heights say.
        let landed = seen.landing.over - seen.mesh_normal * seen.landing.depth * (1.0 - seen.landing.height);
        behind = dot(landed - surf.world_position, eye_direction(surf.world_position) * -1.0);
    }
    return decal_surface(surf, seen.normal, seen.roughness, behind);
}
