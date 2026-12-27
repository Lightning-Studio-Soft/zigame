// What has no surface to follow — particles, glass and every other blended layer
// but the sprites — and changed since the last frame (docs/RENDERING.md ->
// "Motion vectors", `gpu/layer_change.zig`), at half size. A layer leaves
// neither a depth nor a motion vector, so its pixels follow whatever is behind
// them, and what the last frames kept there may be a spark that has since
// flown on. This says where: the light the layers added to the picture, texel
// by texel, against what they added there on the last frame. A still window
// adds the same every frame and stays trusted.

struct LayerUniforms {
    // This frame's clip space to the last frame's, for a point that stood still.
    reproject: mat4x4<f32>,
    // .xy the picture's size, .z 1 with motion vectors bound, .w 1 with the
    // last frame's layers bound.
    frame: vec4<f32>,
    // .x how many of `moved` there are.
    counts: vec4<f32>,
    // Where a see-through thing moved by itself: left, top, right and bottom, from 0
    // to 1 (`gpu/moved_panes.zig`).
    moved: array<vec4<f32>, 16>,
};

@group(0) @binding(0) var<uniform> layer: LayerUniforms;
@group(0) @binding(1) var layer_picture: texture_2d<f32>;
@group(0) @binding(2) var layer_depth: texture_depth_2d;
// The luma of the picture before any layer was drawn over it.
@group(0) @binding(3) var layer_surfaces: texture_2d<f32>;
// The last frame's answer: what the layers added is in .r.
@group(0) @binding(4) var layer_last: texture_2d<f32>;
@group(0) @binding(5) var layer_motion: texture_2d<f32>;
@group(0) @binding(6) var layer_sampler: sampler;
// The luma before the first sprite and after the last: they are followed by
// motion vectors of their own, so what they add is no layer's. Whatever a frame
// has no use for is black.
@group(0) @binding(7) var layer_before_sprites: texture_2d<f32>;
@group(0) @binding(8) var layer_after_sprites: texture_2d<f32>;

@vertex
fn vs_layer(@builtin(vertex_index) vertex_index: u32) -> @builtin(position) vec4<f32> {
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    return vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
}

// The luma of the four pixels under a half-size texel: read at the corner they
// share, so the sampler averages them.
fn luma_under(texel: vec2<i32>) -> f32 {
    let uv = (vec2<f32>(texel) * 2.0 + 1.0) / layer.frame.xy;
    return dot(textureSampleLevel(layer_picture, layer_sampler, uv, 0.0).rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
}

@fragment
fn fs_surfaces(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(luma_under(vec2<i32>(position.xy)), 0.0, 0.0, 0.0);
}

// `fx_motion` of `post_effects.wgsl`.
fn motion_at(pixel: vec2<i32>) -> vec2<f32> {
    if (layer.frame.z > 0.5) {
        let stored = textureLoad(layer_motion, pixel, 0).xy;
        if (stored.x < 8.0) {
            return read_motion(stored);
        }
    }
    let uv = (vec2<f32>(pixel) + 0.5) / layer.frame.xy;
    let clip = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, textureLoad(layer_depth, pixel, 0), 1.0);
    let previous = layer.reproject * clip;
    return uv - vec2<f32>(previous.x / previous.w * 0.5 + 0.5, 0.5 - previous.y / previous.w * 0.5);
}

// A still thing keeps most of its light in place, however its edges and the grain
// of its picture jump with the frame's jitter, and so does one that fades, glows up
// or slides a pattern over itself: whatever is around says what its past may look
// like, as for a surface. Of a spark nothing stays where it was, and nothing
// around says that it has gone. So the past is doubted where nearly all that the
// layers had around here is there on only one of the two frames (`GONE`), and the
// texel itself changed enough for anybody to see it (`SEEN`): where the spark is
// and where it was, no more. Where a pane of glass is known to have moved, that it
// changed is enough: the pane beside it, or the rest of it, is still there.
const GONE_BEGINS: f32 = 0.65;
const GONE_COMPLETE: f32 = 0.95;
const SEEN_BEGINS: f32 = 0.04;
const SEEN_COMPLETE: f32 = 0.15;
// Light too dim to tell apart.
const DARK: f32 = 0.02;
// How much of this frame goes into what is kept to compare with. A still edge
// jumps by a pixel with the jitter, and its average does not; where something
// did change the average starts again.
const KEEP: f32 = 0.25;

fn a_pane_moved_at(uv: vec2<f32>) -> bool {
    let count = i32(layer.counts.x);
    for (var index: i32 = 0; index < count; index = index + 1) {
        let place = layer.moved[index];
        if (all(uv >= place.xy) && all(uv <= place.zw)) {
            return true;
        }
    }
    return false;
}

// .r what the layers add here, averaged over the last frames, .g how much of
// what is around is news. A spark's texel is marked alone, and read between
// texels it would count for half: so it says 4, and whoever reads .g stops at 1.
@fragment
fn fs_layers(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = vec2<i32>(position.xy);
    let last = vec2<i32>((layer.frame.xy + 1.0) * 0.5) - 1;
    let motion = motion_at(min(texel * 2, vec2<i32>(layer.frame.xy) - 1));
    var here: f32 = 0.0;
    var here_before: f32 = 0.0;
    var changed: f32 = 0.0;
    var had: f32 = 0.0;
    var own: f32 = 0.0;
    for (var y: i32 = -1; y <= 1; y = y + 1) {
        for (var x: i32 = -1; x <= 1; x = x + 1) {
            let tap = clamp(texel + vec2<i32>(x, y), vec2<i32>(0), last);
            let whole = luma_under(tap);
            let surface = textureLoad(layer_surfaces, tap, 0).r + textureLoad(layer_after_sprites, tap, 0).r - textureLoad(layer_before_sprites, tap, 0).r;
            let added = whole - surface;
            var before: f32 = 0.0;
            if (layer.frame.w > 0.5) {
                let uv = (vec2<f32>(tap) * 2.0 + 1.0) / layer.frame.xy - motion;
                before = textureSampleLevel(layer_last, layer_sampler, uv, 0.0).r;
            }
            if (x == 0 && y == 0) {
                here = added;
                here_before = before;
                own = abs(added - before) / (max(whole, surface) + DARK);
            }
            changed = changed + abs(added - before);
            had = had + max(abs(added), abs(before));
        }
    }
    var gone = smoothstep(GONE_BEGINS, GONE_COMPLETE, changed / max(had, 1.0e-4));
    if (a_pane_moved_at((vec2<f32>(texel) * 2.0 + 1.0) / layer.frame.xy)) {
        gone = 1.0;
    }
    let news = gone * smoothstep(SEEN_BEGINS, SEEN_COMPLETE, own);
    let share = select(1.0, clamp(4.0 * news, KEEP, 1.0), layer.frame.w > 0.5);
    return vec4<f32>(mix(here_before, here, share), 4.0 * news, 0.0, 0.0);
}
