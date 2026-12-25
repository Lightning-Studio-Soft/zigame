// Small particles, onto the whole picture (docs/EFFECTS.md -> "Fewer pixels"):
// where the scene is drawn smaller than it is shown, a spark two pixels wide
// is a single drawn one, and somewhere else on the next picture. So the scene
// draws the large ones (`vs_large`), and those are drawn once the picture is
// whole (`vs_small`): as large as they are on the screen, hidden by what
// stands before them in the scene's depth and by the smoke they lie in, which
// the scene has drawn.
//
// `effects_draw.wgsl`, `effects_bell.wgsl` and `effects_through.wgsl` are in
// front.

struct Small {
    // The scene's pixels to one of the picture's, across and down; how far the
    // frame's jitter moved the scene, in its pixels.
    scene: vec4<f32>,
    // The same jitter in clip space.
    jitter: vec2<f32>,
    // How many there are of `smoke`: the emitters whose clouds hide something.
    count: u32,
    // 1: `vs_within` leaves the small ones to the whole picture.
    left_out: u32,
    smoke: array<vec4<u32>, 32>,
};

@group(0) @binding(11) var<uniform> small: Small;
@group(0) @binding(12) var<storage, read> clouds: array<Cloud>;

// In pixels of the scene: a particle this narrow or less is small, one this
// wide or more is large, and between the two a part of it is drawn with each
// (`particles_small.wgsl` has the same two).
const SMALL_TO: f32 = 6.0;
const LARGE_FROM: f32 = 10.0;

// How small what is `across` metres wide at `place` is: 1 for what only the
// whole picture shows.
fn smallness(place: vec3<f32>, across: f32) -> f32 {
    let off_by = select(1.0, max(dot(place - look.eye.xyz, look.forward.xyz), 1e-3), look.eye.w > 0.5);
    return 1.0 - smoothstep(SMALL_TO, LARGE_FROM, across / (look.right.w * off_by));
}

// (Of what is drawn at half the scene's size none is: `is_elsewhere`.)
fn smallness_of(slot: u32) -> f32 {
    return smallness(drawn[slot].middle, 2.0 * min(length(drawn[slot].right), length(drawn[slot].up)));
}

// What the smoke the scene has drawn leaves of what is at `place`.
fn through_smoke(place: vec3<f32>) -> f32 {
    var thick = 0.0;
    for (var index = 0u; index < min(small.count, 128u); index = index + 1u) {
        let cloud = clouds[small.smoke[index >> 2u][index & 3u]];
        if (cloud.middle.w > 0.0) {
            thick = thick + (1.0 - smallness(cloud.middle.xyz, cloud.mixed.w)) * thick_before(cloud, place);
        }
    }
    return exp(-thick);
}

@vertex
fn vs_large(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Corner {
    let slot = entries[instance] & PLACE_MASK;
    let share = 1.0 - smallness_of(slot);
    if (is_elsewhere(slot) || share <= 0.0) {
        return nowhere();
    }
    var out = corner_of(slot, vertex);
    out.more.z = share;
    return out;
}

@vertex
fn vs_small(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Corner {
    let slot = entries[instance] & PLACE_MASK;
    let share = smallness_of(slot);
    if (is_elsewhere(slot) || share <= 0.0) {
        return nowhere();
    }
    var out = corner_of(slot, vertex);
    out.at = vec4<f32>(out.at.xy - small.jitter * out.at.w, out.at.zw);
    out.more.z = share;
    out.more.w = through_smoke(drawn[slot].middle);
    return out;
}

// Where large soft clouds were drawn at half the resolution they lie in the
// picture before all others do, so each of those is hidden by what of the
// clouds is before it, not by the order they are drawn in. (`smoke` has those
// clouds alone: the others lie in the order as ever.)
@vertex
fn vs_within(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Corner {
    let slot = entries[instance] & PLACE_MASK;
    let share = select(1.0, 1.0 - smallness_of(slot), small.left_out == 1u);
    if (is_elsewhere(slot) || share <= 0.0) {
        return nowhere();
    }
    var out = corner_of(slot, vertex);
    out.more.z = share;
    out.more.w = through_smoke(drawn[slot].middle);
    return out;
}

// The share of a particle that this draw has: two parts, one over the other,
// hide as much as the whole does.
fn part_of(whole: Shaded, share: f32) -> Shaded {
    let hides = 1.0 - pow(max(1.0 - whole.solid, 1e-4), share);
    let part = select(share, hides / max(whole.solid, 1e-3), whole.solid > 1e-3);
    return Shaded(whole.light * part, whole.solid * part, whole.cover * part);
}

@fragment
fn fs_large(in: Corner) -> @location(0) vec4<f32> {
    let slope_x = dpdx(in.uv);
    let slope_y = dpdy(in.uv);
    let one = part_of(shade(in, slope_x, slope_y), in.more.z);
    if (one.cover < 0.0001) {
        discard;
    }
    return as_written(one, in.veil.rgb);
}

@fragment
fn fs_within(in: Corner) -> @location(0) vec4<f32> {
    let slope_x = dpdx(in.uv);
    let slope_y = dpdy(in.uv);
    let one = part_of(shade(in, slope_x, slope_y), in.more.z);
    if (one.cover * in.more.w < 0.0001) {
        discard;
    }
    return as_written(one, in.veil.rgb) * in.more.w;
}

@fragment
fn fs_small(in: Corner) -> @location(0) vec4<f32> {
    let slope_x = dpdx(in.uv);
    let slope_y = dpdy(in.uv);
    // The pixel of the scene that lies here: what is around it was drawn there.
    var there = in;
    there.at = vec4<f32>(clamp(in.at.xy * small.scene.xy + small.scene.zw, vec2<f32>(0.0), look.size.xy - 1.0), in.at.zw);
    let one = part_of(shade(there, slope_x, slope_y), in.more.z);
    let hidden = in.at.z >= textureLoad(depth_map, vec2<i32>(there.at.xy), 0);
    if (hidden || one.cover * in.more.w < 0.0001) {
        discard;
    }
    return as_written(one, in.veil.rgb) * in.more.w;
}
