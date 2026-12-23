// What is hidden (docs/RENDERING.md -> "What hides what"): group 1 is the
// pyramid `depth_pyramid.wgsl` built from this frame's occluders, and its
// parameters. With no pyramid (`hiz.screen.w` 0) nothing is hidden. Joined to
// the shaders that test: `crowd_cull.wgsl` and `kept_hide.wgsl`.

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

// The most texels of a level that are read each way.
const FOOTPRINT: u32 = 8u;

// True when every pixel a box could cover is nearer to an occluder than the
// box's nearest point. The box is its centre and its three half axes, in the
// world and at any angle. Its eight corners are projected (one behind the
// camera, or past the near plane, keeps it), and the level of the pyramid whose
// texels cover the rectangle they span in at most `FOOTPRINT` each way is read
// for the farthest depth. A mesh is drawn where it covers the middle of a pixel,
// so every pixel it covers is one the rectangle touches, with half a pixel to
// spare: more than the motion vectors' look is beside this one
// (`gpu/depth_pyramid.zig`'s `Beside`).
// `summed` is how large the numbers were that a vertex's place in the world is a
// sum of.
fn hidden(center: vec3<f32>, across: vec3<f32>, upward: vec3<f32>, along: vec3<f32>, summed: vec3<f32>) -> bool {
    if (hiz.screen.w == 0u) {
        return false;
    }
    // The projection is linear before the divide: the centre's clip position
    // once, and each corner adds or takes the three half axes'.
    let clip_center = hiz.view_proj * vec4<f32>(center, 1.0);
    let clip_across = hiz.view_proj * vec4<f32>(across, 0.0);
    let clip_upward = hiz.view_proj * vec4<f32>(upward, 0.0);
    let clip_along = hiz.view_proj * vec4<f32>(along, 0.0);
    // How far rounding can have moved a corner here, or a vertex of the mesh in
    // the main pass: a few parts in ten million of the numbers that were
    // summed, which far from the world's origin is more than a pixel up close.
    let slack = 1e-6 * (abs(hiz.view_proj[0]) * summed.x + abs(hiz.view_proj[1]) * summed.y + abs(hiz.view_proj[2]) * summed.z + abs(hiz.view_proj[3]));
    let wide = slack.xyz + slack.w;
    var low = vec2<f32>(1e30, 1e30);
    var high = vec2<f32>(-1e30, -1e30);
    var nearest = 1e30;
    for (var corner: u32 = 0u; corner < 8u; corner = corner + 1u) {
        let clip = clip_center + select(-clip_across, clip_across, (corner & 1u) != 0u) + select(-clip_upward, clip_upward, (corner & 2u) != 0u) + select(-clip_along, clip_along, (corner & 4u) != 0u);
        if (!(clip.w > 1e-4 + 4.0 * slack.w)) {
            return false;
        }
        low = min(low, (clip.xy - wide.xy) / clip.w);
        high = max(high, (clip.xy + wide.xy) / clip.w);
        nearest = min(nearest, (clip.z - wide.z) / clip.w);
    }
    let size = vec2<f32>(f32(hiz.screen.x), f32(hiz.screen.y));
    let top_left = vec2<f32>(low.x * 0.5 + 0.5, 0.5 - high.y * 0.5) * size;
    let bottom_right = vec2<f32>(high.x * 0.5 + 0.5, 0.5 - low.y * 0.5) * size;
    let first = vec2<u32>(clamp(floor(top_left), vec2<f32>(0.0), size - 1.0));
    let last = vec2<u32>(clamp(floor(bottom_right), vec2<f32>(0.0), size - 1.0));
    // The finest level whose texels (2^(L + 1) pixels across at level L)
    // cover the rectangle in at most that many each way: a coarser texel
    // reaches further past the box, over the edge of the wall in front of it,
    // to farther depths, and keeps more than it must (down a street, two thirds
    // more with four each way).
    var level: u32 = 0u;
    while (level + 1u < hiz.screen.z && ((last.x >> (level + 1u)) - (first.x >> (level + 1u)) >= FOOTPRINT || (last.y >> (level + 1u)) - (first.y >> (level + 1u)) >= FOOTPRINT)) {
        level = level + 1u;
    }
    let shape = hiz.levels[level];
    let shift = level + 1u;
    let texel_first = min(first >> vec2<u32>(shift), vec2<u32>(shape.y - 1u, shape.z - 1u));
    let texel_last = min(last >> vec2<u32>(shift), vec2<u32>(shape.y - 1u, shape.z - 1u));
    // A depth is never below 0, so with a corner past the near plane it is not
    // hidden.
    var farthest = 0.0;
    for (var row = texel_first.y; row <= texel_last.y; row = row + 1u) {
        for (var column = texel_first.x; column <= texel_last.x; column = column + 1u) {
            farthest = max(farthest, pyramid[shape.x + row * shape.y + column]);
        }
    }
    return nearest > farthest;
}

// The same for a sphere: by the box around it.
fn occluded(center: vec3<f32>, radius: f32) -> bool {
    return hidden(center, vec3<f32>(radius, 0.0, 0.0), vec3<f32>(0.0, radius, 0.0), vec3<f32>(0.0, 0.0, radius), abs(center) + radius);
}
