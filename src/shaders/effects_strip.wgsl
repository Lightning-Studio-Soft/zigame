// Beams, lightning and the bands blades leave (docs/EFFECTS.md -> "Beams",
// "Ribbons"): strips of light or cloth, all of them in one draw. Two lines
// across a strip make a piece; a piece is an instance of four corners that
// reads its two lines from the list. `effects_veil.wgsl` with the scene it
// looks at (group 0), `effects_common.wgsl`, `effects_pixel.wgsl`,
// `effects_bell.wgsl` and `effects_through.wgsl` are in front.

// One line across a strip.
struct Line {
    left: vec3<f32>,
    soft: f32,
    right: vec3<f32>,
    // How far along its picture it is.
    along: f32,
    // Its light, `glow` in it, and how solid it is.
    color: vec4<f32>,
    // A picture and its `PICTURE_*`.
    picture: u32,
    // ROD, ADDS, BEYOND.
    kind: u32,
    // How far into a round end of the strip: 1 is where its light ends.
    past: f32,
    distort: f32,
};

// It turns to the camera, as a beam does, and stands for a round rod.
const ROD: u32 = 1u;
// It only adds light.
const ADDS: u32 = 2u;
// It lies off the end of its strip: the nearest place of that is the middle of
// the line it makes a piece with.
const BEYOND: u32 = 4u;
// Its picture is about the same all along.
const EVEN: u32 = 8u;

@group(1) @binding(0) var<uniform> look: Look;
@group(1) @binding(1) var<storage, read> lines: array<Line>;
@group(1) @binding(2) var<storage, read> pieces: array<u32>;
@group(1) @binding(3) var depth_map: texture_depth_2d;
@group(1) @binding(4) var small_pictures: texture_2d_array<f32>;
@group(1) @binding(5) var large_pictures: texture_2d_array<f32>;
@group(1) @binding(6) var picture_sampler: sampler;
@group(1) @binding(7) var facing_map: texture_2d<f32>;
@group(1) @binding(8) var<uniform> smoke: Smoke;
@group(1) @binding(9) var<storage, read> clouds: array<Cloud>;
@group(1) @binding(10) var slanted_sampler: sampler;

// The emitters whose clouds lie in the picture before the strips do.
struct Smoke {
    count: u32,
    spare_a: u32,
    spare_b: u32,
    spare_c: u32,
    list: array<vec4<u32>, 32>,
};

// What that smoke leaves of what is at `place`. (Asked at each pixel: a beam
// may be one piece from end to end.)
fn through_smoke(place: vec3<f32>) -> f32 {
    var thick = 0.0;
    for (var index = 0u; index < min(smoke.count, 128u); index = index + 1u) {
        let cloud = clouds[smoke.list[index >> 2u][index & 3u]];
        if (cloud.middle.w > 0.0) {
            thick = thick + thick_before(cloud, place);
        }
    }
    return exp(-thick);
}

struct Edge {
    @builtin(position) at: vec4<f32>,
    // How far along its picture; how far into a round end.
    @location(0) run: vec2<f32>,
    @location(1) depth: f32,
    @location(2) color: vec4<f32>,
    // How softly it meets things, whether it only adds light.
    @location(3) more: vec2<f32>,
    @location(4) @interpolate(flat) picture: u32,
    @location(5) place: vec3<f32>,
    // Which way this piece looks, as the camera names it; 1 where a round end
    // reaches into it, and 2 more where its picture is EVEN.
    @location(6) @interpolate(flat) way: vec4<f32>,
    // Where the middle of the strip is beside this place, as the camera names
    // it, and its radius when it stands for a round rod (`ball_before`).
    @location(7) middle: vec4<f32>,
    // Metres to the camera's right and up.
    @location(8) aside: vec2<f32>,
    // How much of its middle is seen.
    @location(9) share: f32,
    // Metres across the strip from its middle, and half its width: the one is
    // taken by the other at each pixel, for where a strip gets narrower its two
    // triangles would each stretch a picture their own way.
    @location(10) wide: vec2<f32>,
};

fn way_of(first: Line, next: Line) -> vec3<f32> {
    return flat_way(first.right - first.left, next.left + next.right - first.left - first.right);
}

// How much of the middle of the strip is seen where this line lies across it.
fn line_seen(line: Line) -> f32 {
    let across = 0.5 * as_seen(line.right - line.left);
    return middle_seen(as_seen(0.5 * (line.left + line.right) - look.eye.xyz), across, vec3<f32>(-across.y, across.x, 0.0), line.soft);
}

// How far off the nearer end of a line is.
fn nearest_of(line: Line) -> f32 {
    return min(dot(line.left - look.eye.xyz, look.forward.xyz), dot(line.right - look.eye.xyz, look.forward.xyz));
}

@vertex
fn vs_strip(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Edge {
    let line = lines[pieces[instance] + (vertex & 1u)];
    let next = lines[pieces[instance] + 1u - (vertex & 1u)];
    let side = f32(vertex >> 1u);
    var axis = line;
    if ((line.kind & BEYOND) != 0u) {
        axis = next;
    }
    let middle = 0.5 * (axis.left + axis.right);
    let half = 0.5 * length(line.right - line.left);
    let place = mix(line.left, line.right, side);
    let from_eye = place - look.eye.xyz;
    let to_middle = middle - look.eye.xyz;
    var out: Edge;
    out.at = look.view_proj * vec4<f32>(place, 1.0);
    out.run = vec2<f32>(line.along, line.past);
    out.wide = vec2<f32>((side * 2.0 - 1.0) * half, half);
    out.depth = dot(from_eye, look.forward.xyz);
    out.middle = vec4<f32>(dot(to_middle, look.right.xyz), dot(to_middle, look.up.xyz), dot(to_middle, look.forward.xyz), 0.0);
    out.aside = vec2<f32>(dot(from_eye, look.right.xyz), dot(from_eye, look.up.xyz));
    if ((line.kind & ROD) != 0u && line.soft < 0.0) {
        out.share = line_seen(axis);
        out.middle.w = 0.5 * length(axis.right - axis.left);
        // (Hidden at one end only, it is let by all the same.)
        if (out.share > 0.0 || ((next.kind & BEYOND) == 0u && line_seen(next) > 0.0)) {
            let radius = max(out.middle.w, 0.5 * length(next.right - next.left));
            out.at = let_by(out.at, out.depth, radius, min(nearest_of(line), nearest_of(next)));
        }
    }
    out.color = line.color;
    out.more = vec2<f32>(line.soft, select(0.0, 1.0, (line.kind & ADDS) != 0u));
    out.picture = line.picture;
    out.place = place;
    out.way = vec4<f32>(way_of(lines[pieces[instance]], lines[pieces[instance] + 1u]), select(0.0, 1.0, max(line.past, next.past) > 0.0) + select(0.0, 2.0, (line.kind & EVEN) != 0u));
    return out;
}

@fragment
fn fs_strip(in: Edge) -> @location(0) vec4<f32> {
    let across = in.wide.x / max(in.wide.y, 1e-9);
    // In a round end it is as light as beside the middle, as far off that.
    let off = length(vec2<f32>(across, in.run.y));
    // (Seen shorter than it is wide, its picture would be read from a small copy
    // by how fast it runs along, and lie as a dull bar between its ends.)
    let even = in.way.w > 1.5;
    let along_x = dpdx(in.run.x);
    let along_y = dpdy(in.run.x);
    let slope_x = vec2<f32>(select(along_x, 0.0, even), 0.5 * dpdx(across));
    let slope_y = vec2<f32>(select(along_y, 0.0, even), 0.5 * dpdy(across));
    let round_x = vec2<f32>(slope_x.x, 0.5 * dpdx(off));
    let round_y = vec2<f32>(slope_y.x, 0.5 * dpdy(off));
    let layer = in.picture & PICTURE_PLACE;
    let flags = (in.picture >> 16u) & 255u;
    // It runs on past its picture's end, but not past its sides.
    let along = fract(in.run.x);
    var one: vec4<f32>;
    if (in.way.w == 1.0 || in.way.w == 3.0) {
        // Both its sides, each the more the nearer it is.
        let far_side = texel(in.picture, layer, vec2<f32>(along, min(0.5 + 0.5 * off, 0.996)), round_x, round_y);
        let near_side = texel(in.picture, layer, vec2<f32>(along, max(0.5 - 0.5 * off, 0.004)), round_x, round_y);
        one = mix(near_side, far_side, 0.5 + 0.5 * across / max(off, 1e-6));
    } else {
        one = texel(in.picture, layer, vec2<f32>(along, clamp(0.5 + 0.5 * across, 0.004, 0.996)), slope_x, slope_y);
    }
    if ((flags & PICTURE_SHOWN) != 0u) {
        one = vec4<f32>(pow(one.rgb, vec3<f32>(2.2)), one.a);
    }
    let solid = one.a * in.color.a * left_of(in.depth, in.at.xy, in.more.x, in.way.xyz, in.aside, in.middle, vec3<f32>(0.0), in.share);
    // (`let_by` keeps what is nearer than the camera sees.)
    if (solid < 0.0001 || off >= 1.0 || in.depth < look.reach.z) {
        discard;
    }
    let covers = 1.0 - in.more.y;
    // A beam is long: the haze lies before one end of it and not the other.
    let veil = veil_before(in.place);
    let light = in.color.rgb * one.rgb * (solid * veil.kept) + veil.light * (solid * covers);
    let left = through_smoke(in.place);
    if (look.written.w > 0.5) {
        return vec4<f32>(light, solid * covers) * left;
    }
    return vec4<f32>(shown_through(light / solid, veil.light, covers) * solid, solid * covers) * left;
}
