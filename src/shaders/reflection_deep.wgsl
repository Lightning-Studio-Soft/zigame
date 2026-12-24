// The surface a reflection falls on where that has depth: `see` says what it
// is at a pixel, as the main pass does. After `pbr_surface.wgsl` and
// `reflection_surface.wgsl` in a module of its own
// (`gpu/post_reflection_surface.zig`).

fn reflection_deep(in: VertexOut, translucent: bool) -> ReflectionSurface {
    let seen = see(in);
    if (seen.gone) {
        discard;
    }
    return reflection_of(in, seen.albedo, select(1.0, saturate(seen.alpha), translucent), seen.metallic, seen.roughness, seen.normal, seen.occlusion);
}

@fragment
fn fs_reflection_deep(in: VertexOut, @builtin(front_facing) is_front: bool) -> ReflectionSurface {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    return reflection_deep(surf, false);
}

@fragment
fn fs_reflection_deep_translucent(in: VertexOut, @builtin(front_facing) is_front: bool) -> ReflectionSurface {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    return reflection_deep(surf, true);
}
