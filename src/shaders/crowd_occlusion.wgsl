// The cull pass's occlusion test (docs/SCALE.md -> "Occlusion"): group 1 is
// the pyramid `crowd_hiz.wgsl` built from this frame's opaque non-crowd draws,
// and its parameters. With no pyramid (`hiz.screen.w` 0) nothing is occluded.
// Units never occlude each other here: only the occluders' depth is in it.

const HIZ_LEVELS: u32 = 16u;

struct HizParams {
    // The scene's view-projection, the very matrix the main pass draws with.
    view_proj: mat4x4<f32>,
    // x, y the screen in pixels, z the levels, w 1 when there is a pyramid.
    screen: vec4<u32>,
    // Per level: x where it starts in `pyramid`, y its width, z its height.
    levels: array<vec4<u32>, 16>,
};

@group(1) @binding(0) var<storage, read> pyramid: array<f32>;
@group(1) @binding(1) var<uniform> hiz: HizParams;

// True when every pixel a sphere could cover is nearer to an occluder than
// the sphere's nearest point: its box's eight corners projected (any behind
// the camera plane, or past the near plane, keep it), the rectangle they span
// widened by a pixel each way, and the level whose texels cover that
// rectangle in at most four by four read for their farthest depth.
fn occluded(center: vec3<f32>, radius: f32) -> bool {
    if (hiz.screen.w == 0u) {
        return false;
    }
    var low = vec2<f32>(1e30, 1e30);
    var high = vec2<f32>(-1e30, -1e30);
    var nearest = 1.0;
    // The projection is linear before the divide: the centre's clip position
    // once, and each corner adds or takes the box's three half axes'.
    let middle = hiz.view_proj * vec4<f32>(center, 1.0);
    let across = hiz.view_proj[0] * radius;
    let upward = hiz.view_proj[1] * radius;
    let along = hiz.view_proj[2] * radius;
    for (var corner: u32 = 0u; corner < 8u; corner = corner + 1u) {
        let clip = middle + select(-across, across, (corner & 1u) != 0u) + select(-upward, upward, (corner & 2u) != 0u) + select(-along, along, (corner & 4u) != 0u);
        if (clip.w <= 1e-4) {
            return false;
        }
        let ndc = clip.xyz / clip.w;
        low = min(low, ndc.xy);
        high = max(high, ndc.xy);
        nearest = min(nearest, ndc.z);
    }
    if (nearest <= 0.0) {
        return false;
    }
    let size = vec2<f32>(f32(hiz.screen.x), f32(hiz.screen.y));
    let top_left = vec2<f32>(low.x * 0.5 + 0.5, 0.5 - high.y * 0.5) * size;
    let bottom_right = vec2<f32>(high.x * 0.5 + 0.5, 0.5 - low.y * 0.5) * size;
    let first = vec2<u32>(clamp(floor(top_left) - 1.0, vec2<f32>(0.0), size - 1.0));
    let last = vec2<u32>(clamp(floor(bottom_right) + 1.0, vec2<f32>(0.0), size - 1.0));
    // The finest level whose texels (2^(L + 1) pixels across at level L)
    // cover the rectangle in at most four by four: a coarser texel reaches
    // further past the unit — over the edge of the wall in front of it, to
    // farther depths — and keeps more units than it must.
    var level: u32 = 0u;
    while (level + 1u < hiz.screen.z && ((last.x >> (level + 1u)) - (first.x >> (level + 1u)) >= 4u || (last.y >> (level + 1u)) - (first.y >> (level + 1u)) >= 4u)) {
        level = level + 1u;
    }
    let shape = hiz.levels[level];
    let shift = level + 1u;
    let texel_first = min(first >> vec2<u32>(shift), vec2<u32>(shape.y - 1u, shape.z - 1u));
    let texel_last = min(last >> vec2<u32>(shift), vec2<u32>(shape.y - 1u, shape.z - 1u));
    var farthest = 0.0;
    for (var row = texel_first.y; row <= texel_last.y; row = row + 1u) {
        for (var column = texel_first.x; column <= texel_last.x; column = column + 1u) {
            farthest = max(farthest, pyramid[shape.x + row * shape.y + column]);
        }
    }
    // A margin for the depth an occluder gets in the main pass against the
    // depth pass (the same arithmetic, compiled apart).
    return nearest > farthest + 1e-6;
}
