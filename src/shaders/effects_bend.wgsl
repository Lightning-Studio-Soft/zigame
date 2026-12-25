// What an effect bends (docs/EFFECTS.md -> "Heat and shock waves"): how far
// the picture is moved at each place, added up from every particle and band
// that has `distort`, half as large as the picture. `effects_screen.wgsl` then
// moves the picture. `effects_common.wgsl` and `effects_pixel.wgsl` are in
// front.
//
// How solid a particle's picture is stands for how thick the hot air is: light
// leans towards where it is thicker, so the picture moves along its slope.

struct Line {
    left: vec3<f32>,
    soft: f32,
    right: vec3<f32>,
    along: f32,
    color: vec4<f32>,
    picture: u32,
    kind: u32,
    past: f32,
    distort: f32,
};

@group(0) @binding(0) var<uniform> look: Look;
@group(0) @binding(1) var<storage, read> drawn: array<Drawn>;
@group(0) @binding(2) var<storage, read> lines: array<Line>;
@group(0) @binding(3) var<storage, read> pieces: array<u32>;
@group(0) @binding(4) var depth_map: texture_depth_2d;
@group(0) @binding(5) var small_pictures: texture_2d_array<f32>;
@group(0) @binding(6) var large_pictures: texture_2d_array<f32>;
@group(0) @binding(7) var picture_sampler: sampler;
@group(0) @binding(8) var facing_map: texture_2d<f32>;
@group(0) @binding(9) var slanted_sampler: sampler;

struct Bent {
    @builtin(position) at: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) depth: f32,
    // Half its width and half its height on the screen, as shares of the
    // picture: to its right, and up.
    @location(2) @interpolate(flat) sides: vec4<f32>,
    // How much it bends, its frame, how softly it meets things.
    @location(3) more: vec3<f32>,
    @location(4) @interpolate(flat) picture: u32,
    // Which way it looks, as the camera names it.
    @location(5) @interpolate(flat) way: vec3<f32>,
    // From its middle to its side, and half its width (`effects_strip.wgsl`).
    @location(6) wide: vec2<f32>,
};

// Nowhere: a particle that is not there.
fn nowhere() -> Bent {
    return Bent(vec4<f32>(2.0, 2.0, 2.0, 1.0), vec2<f32>(0.0), 0.0, vec4<f32>(0.0), vec3<f32>(0.0), 0u, vec3<f32>(0.0), vec2<f32>(0.0));
}

// From `clip`'s place on the screen to `place`'s, in shares of the picture.
fn seen_side(clip: vec4<f32>, place: vec3<f32>) -> vec2<f32> {
    let end = look.view_proj * vec4<f32>(place, 1.0);
    return (end.xy / max(end.w, 1e-4) - clip.xy / clip.w) * vec2<f32>(0.5, -0.5);
}

@vertex
fn vs_bend(@builtin(vertex_index) vertex: u32, @builtin(instance_index) slot: u32) -> Bent {
    let solid = drawn[slot].color.a;
    if (solid <= 0.0) {
        return nowhere();
    }
    let way = flat_way(drawn[slot].right, drawn[slot].up);
    let middle = drawn[slot].middle;
    let clip = look.view_proj * vec4<f32>(middle, 1.0);
    if (clip.w <= 1e-4) {
        return nowhere();
    }
    let across = vec2<f32>(f32(vertex & 1u) * 2.0 - 1.0, f32(vertex >> 1u) * 2.0 - 1.0);
    let place = middle + drawn[slot].right * across.x + drawn[slot].up * across.y;
    var out: Bent;
    out.at = look.view_proj * vec4<f32>(place, 1.0);
    out.uv = vec2<f32>(across.x * 0.5 + 0.5, 0.5 - across.y * 0.5);
    out.depth = dot(place - look.eye.xyz, look.forward.xyz);
    out.sides = vec4<f32>(seen_side(clip, middle + drawn[slot].right), seen_side(clip, middle + drawn[slot].up));
    let bends = unpack2x16float(drawn[slot].light[2].y).x;
    out.more = vec3<f32>(bends * solid, drawn[slot].frame, drawn[slot].soft);
    out.picture = drawn[slot].picture;
    out.way = way;
    out.wide = vec2<f32>(-across.y, 1.0);
    return out;
}

@vertex
fn vs_bend_strip(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Bent {
    let line = lines[pieces[instance] + (vertex & 1u)];
    let side = f32(vertex >> 1u);
    let middle = 0.5 * (line.left + line.right);
    let clip = look.view_proj * vec4<f32>(middle, 1.0);
    if (clip.w <= 1e-4) {
        return nowhere();
    }
    let place = mix(line.left, line.right, side);
    var out: Bent;
    out.at = look.view_proj * vec4<f32>(place, 1.0);
    out.uv = vec2<f32>(line.along, side);
    let half = 0.5 * length(line.right - line.left);
    out.wide = vec2<f32>((side * 2.0 - 1.0) * half, half);
    out.depth = dot(place - look.eye.xyz, look.forward.xyz);
    out.sides = vec4<f32>(0.0, 0.0, seen_side(clip, line.left));
    out.more = vec3<f32>(line.distort * line.color.a, 0.0, line.soft);
    out.picture = line.picture;
    let first = lines[pieces[instance]];
    let next = lines[pieces[instance] + 1u];
    out.way = flat_way(first.right - first.left, next.left + next.right - first.left - first.right);
    return out;
}

const REACH: f32 = 0.05;

@fragment
fn fs_bend(in: Bent) -> @location(0) vec4<f32> {
    let uv = vec2<f32>(in.uv.x, 0.5 + 0.5 * in.wide.x / max(in.wide.y, 1e-9));
    let slope_x = dpdx(uv);
    let slope_y = dpdy(uv);
    let layer = in.picture & PICTURE_PLACE;
    // The depth is twice as fine as this picture.
    let pixel = min(in.at.xy * 2.0, look.size.xy - 1.0);
    // (Read at every pixel, hidden or not: `shade` in effects_draw.wgsl.)
    let more_x = cut_texel(in.picture, layer, cut_of(in.picture, uv + vec2<f32>(REACH, 0.0), in.more.y, slope_x, slope_y)).a;
    let less_x = cut_texel(in.picture, layer, cut_of(in.picture, uv - vec2<f32>(REACH, 0.0), in.more.y, slope_x, slope_y)).a;
    let more_y = cut_texel(in.picture, layer, cut_of(in.picture, uv - vec2<f32>(0.0, REACH), in.more.y, slope_x, slope_y)).a;
    let less_y = cut_texel(in.picture, layer, cut_of(in.picture, uv + vec2<f32>(0.0, REACH), in.more.y, slope_x, slope_y)).a;
    let slope = vec2<f32>(more_x - less_x, more_y - less_y) / (4.0 * REACH);
    // (`softness` of 0 cuts nothing away.)
    let before = select(0.0, softness(in.depth, pixel, in.more.z, in.way), seen_depth(pixel) > in.depth);
    let push = (in.sides.xy * slope.x + in.sides.zw * slope.y) * (0.25 * in.more.x * before);
    // How far off what bends is, weighed by how much it does. (Nothing, where
    // something stands before it: one place throws a pixel away, never two,
    // docs/RENDERING.md -> "Traps".)
    let weight = min(length(push) * 64.0, 1.0);
    if (weight < 1e-4) {
        discard;
    }
    return vec4<f32>(push, in.depth * weight, weight);
}
