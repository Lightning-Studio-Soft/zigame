// An effect's particles on the screen (docs/EFFECTS.md -> "How it runs"): one
// draw for all of them, the farthest first, each a picture that covers what is
// behind it, adds light to it, or does some of both. `effects_common.wgsl` is
// in front.
//
// What is written is already multiplied by how solid it is: blending is
// `one, one minus alpha`, and a particle that only adds light has an alpha of
// nothing. So smoke and sparks stand in one line, sorted among each other.

@group(0) @binding(0) var<uniform> look: Look;
@group(0) @binding(1) var<storage, read> drawn: array<Drawn>;
@group(0) @binding(2) var<storage, read> entries: array<u32>;
@group(0) @binding(3) var<storage, read> emitters: array<Emitter>;
@group(0) @binding(4) var<storage, read> tables: array<vec4<f32>>;
@group(0) @binding(5) var depth_map: texture_depth_2d;
@group(0) @binding(6) var small_pictures: texture_2d_array<f32>;
@group(0) @binding(7) var large_pictures: texture_2d_array<f32>;
@group(0) @binding(8) var picture_sampler: sampler;
@group(0) @binding(9) var facing_map: texture_2d<f32>;
@group(0) @binding(10) var slanted_sampler: sampler;

struct Corner {
    @builtin(position) at: vec4<f32>,
    @location(0) uv: vec2<f32>,
    // Metres in front of the camera.
    @location(1) depth: f32,
    @location(2) @interpolate(flat) color: vec4<f32>,
    // Its frame, how softly it meets things. For `effects_small.wgsl`: the
    // share of it that is drawn, and what the smoke before it leaves.
    @location(3) @interpolate(flat) more: vec4<f32>,
    // Its picture, the first number of its heat's colours.
    @location(4) @interpolate(flat) ids: vec2<u32>,
    @location(5) @interpolate(flat) light_a: vec4<u32>,
    @location(6) @interpolate(flat) light_b: vec4<u32>,
    @location(7) @interpolate(flat) light_c: vec4<u32>,
    @location(8) @interpolate(flat) veil: vec4<f32>,
    // Which way it looks, as the camera names it.
    @location(9) @interpolate(flat) way: vec3<f32>,
    // Where its middle is, as the camera names it, and the radius of the ball
    // it stands for (`ball_before`).
    @location(10) @interpolate(flat) middle: vec4<f32>,
    // Metres to the camera's right and up.
    @location(11) aside: vec2<f32>,
    // How far that ball is drawn out, to either side of the middle; and how
    // much of the middle is seen, 0 for what stands for nothing round.
    @location(12) @interpolate(flat) rod: vec4<f32>,
};

fn corner_of(slot: u32, vertex: u32) -> Corner {
    let across = vec2<f32>(f32(vertex & 1u) * 2.0 - 1.0, f32(vertex >> 1u) * 2.0 - 1.0);
    let way = flat_way(drawn[slot].right, drawn[slot].up);
    let round = drawn[slot].soft < 0.0 && (drawn[slot].picture & PICTURE_SLANTED) == 0u;
    let middle = drawn[slot].middle;
    let place = middle + drawn[slot].right * across.x + drawn[slot].up * across.y;
    let from_eye = place - look.eye.xyz;
    let to_middle = middle - look.eye.xyz;
    let which = drawn[slot].light[2].w & EMITTER_MASK;
    var out: Corner;
    out.at = look.view_proj * vec4<f32>(place, 1.0);
    out.uv = vec2<f32>(across.x * 0.5 + 0.5, 0.5 - across.y * 0.5);
    out.depth = dot(from_eye, look.forward.xyz);
    out.aside = vec2<f32>(dot(from_eye, look.right.xyz), dot(from_eye, look.up.xyz));
    out.middle = vec4<f32>(dot(to_middle, look.right.xyz), dot(to_middle, look.up.xyz), dot(to_middle, look.forward.xyz), 0.0);
    if (round) {
        let right = as_seen(drawn[slot].right);
        let up = as_seen(drawn[slot].up);
        let share = middle_seen(out.middle.xyz, right, up, drawn[slot].soft);
        // What hides its middle hides it as it hides anything flat: by the
        // picture's depth, and no pixel behind a wall is worked out.
        if (share > 0.0) {
            let radius = min(length(right), length(up));
            let long = select(up, right, length(right) > length(up));
            out.middle.w = radius;
            out.rod = vec4<f32>(long * (1.0 - radius / max(length(long), 1e-6)), share);
            out.at = let_by(out.at, out.depth, radius, out.middle.z - abs(right.z) - abs(up.z));
        }
    }
    out.color = drawn[slot].color;
    out.more = vec4<f32>(drawn[slot].frame, drawn[slot].soft, 1.0, 1.0);
    out.ids = vec2<u32>(drawn[slot].picture, (emitters[which].refer.x + ROW_HEAT) * 32u);
    out.light_a = drawn[slot].light[0];
    out.light_b = drawn[slot].light[1];
    out.light_c = drawn[slot].light[2];
    out.veil = drawn[slot].veil;
    out.way = way;
    return out;
}

// Whether it is drawn on the other picture (`effects_half.zig`), or in another
// layer.
fn is_elsewhere(slot: u32) -> bool {
    let coarse = ((drawn[slot].picture >> 16u) & PICTURE_COARSE) != 0u;
    let on_another = look.up.w > 0.5 && coarse == (look.up.w > 1.5);
    let in_another = look.forward.w > 0.5 && (drawn[slot].light[2].w >> LAYER_SHIFT) + 1u != u32(look.forward.w);
    return on_another || in_another;
}

// A corner no triangle covers a pixel from.
fn nowhere() -> Corner {
    var out: Corner;
    out.at = vec4<f32>(2.0, 2.0, 2.0, 1.0);
    return out;
}

@vertex
fn vs_particle(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Corner {
    let slot = entries[instance] & PLACE_MASK;
    if (is_elsewhere(slot)) {
        return nowhere();
    }
    return corner_of(slot, vertex);
}

fn heat_color(first: u32, heat: f32) -> vec4<f32> {
    let place = clamp(heat, 0.0, 1.0) * 31.0;
    let low = min(u32(place), 30u);
    let cooler = tables[first + low];
    return cooler + (tables[first + low + 1u] - cooler) * (place - f32(low));
}

struct Shaded {
    // Light, times how solid it is.
    light: vec3<f32>,
    solid: f32,
    // Where anything of it is: what both are a share of.
    cover: f32,
};

fn shade(in: Corner, slope_x: vec2<f32>, slope_y: vec2<f32>) -> Shaded {
    // (Where nothing is left of it, it goes on all the same: beside a pixel that
    // has ended early a Mac reads the picture wrongly, docs/RENDERING.md ->
    // "Traps".)
    let meets = left_of(in.depth, in.at.xy, in.more.y, in.way, in.aside, in.middle, in.rod.xyz, in.rod.w);
    let picture = in.ids.x;
    let flags = (picture >> 16u) & 255u;
    let layer = picture & PICTURE_PLACE;
    let cut = cut_of(picture, in.uv, in.more.x, slope_x, slope_y);
    var first = cut_texel(picture, layer, cut);
    let heat_look = unpack2x16float(in.light_c.y);
    let adds = unpack2x16float(in.light_c.z).x;
    var solid = first.a;
    var heat = 0.0;
    var own = in.color.rgb;
    if ((flags & PICTURE_SIX) != 0u) {
        let second = cut_texel(picture, layer + 1u, cut);
        heat = second.a;
        let from_right = vec3<f32>(unpack2x16float(in.light_a.x), unpack2x16float(in.light_a.y).x);
        let from_left = vec3<f32>(unpack2x16float(in.light_a.y).y, unpack2x16float(in.light_a.z));
        let from_above = vec3<f32>(unpack2x16float(in.light_a.w), unpack2x16float(in.light_b.x).x);
        let from_below = vec3<f32>(unpack2x16float(in.light_b.x).y, unpack2x16float(in.light_b.y));
        let from_front = vec3<f32>(unpack2x16float(in.light_b.z), unpack2x16float(in.light_b.w).x);
        let from_back = vec3<f32>(unpack2x16float(in.light_b.w).y, unpack2x16float(in.light_c.x));
        own = own * (from_right * first.r + from_above * first.g + from_back * first.b
            + from_left * second.r + from_below * second.g + from_front * second.b);
    } else {
        if ((flags & PICTURE_SHOWN) != 0u) {
            first = vec4<f32>(pow(first.rgb, vec3<f32>(2.2)), first.a);
        }
        if ((flags & PICTURE_HOT) != 0u) {
            heat = first.r;
        } else {
            own = own * first.rgb;
        }
        if (in.light_a.x != 0x3c003c00u || in.light_b.x != 0x3c003c00u || in.light_b.z != 0x3c003c00u) {
            // As if it were a ball, or as its normal map says.
            var normal = vec3<f32>(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0, 0.0);
            if ((flags & PICTURE_NORMAL) != 0u) {
                normal = cut_texel(picture, layer + 1u, cut).xyz * 2.0 - 1.0;
            } else {
                normal = normal * 0.8;
                normal.z = sqrt(max(1.0 - dot(normal, normal), 0.04));
            }
            normal = normalize(normal);
            let share = normal * normal;
            let side = select(
                vec3<f32>(unpack2x16float(in.light_a.y).y, unpack2x16float(in.light_a.z)),
                vec3<f32>(unpack2x16float(in.light_a.x), unpack2x16float(in.light_a.y).x),
                normal.x > 0.0,
            );
            let level = select(
                vec3<f32>(unpack2x16float(in.light_b.x).y, unpack2x16float(in.light_b.y)),
                vec3<f32>(unpack2x16float(in.light_a.w), unpack2x16float(in.light_b.x).x),
                normal.y > 0.0,
            );
            let front = vec3<f32>(unpack2x16float(in.light_b.z), unpack2x16float(in.light_b.w).x);
            own = own * (side * share.x + level * share.y + front * share.z);
        }
    }
    var glowing = vec3<f32>(0.0);
    if ((flags & (PICTURE_HOT | PICTURE_SIX)) != 0u && heat > 0.0) {
        if ((flags & PICTURE_PLAIN_HEAT) != 0u) {
            glowing = in.color.rgb * heat;
        } else {
            let burning = heat_color(in.ids.y, heat * heat_look.y);
            glowing = burning.rgb * (burning.a * heat_look.x);
        }
    }
    let there = in.color.a * meets;
    var out: Shaded;
    // What shines is far brighter than what is lit: to the eye it fades only
    // when its light goes faster than its shape.
    out.light = (own * solid + glowing * meets) * there;
    out.solid = solid * there;
    out.cover = max(solid, min(heat, 1.0)) * there;
    out.solid = out.solid * (1.0 - adds);
    // The air before it takes some of its light and puts its own there.
    out.light = out.light * in.veil.w + in.veil.rgb * out.solid;
    return out;
}

// Light, or what the screen shows, whichever the picture holds. `air`: the
// light that lies before it.
fn as_written(one: Shaded, air: vec3<f32>) -> vec4<f32> {
    if (look.written.w > 0.5) {
        return vec4<f32>(one.light, one.solid);
    }
    return vec4<f32>(shown_through(one.light / one.cover, air, one.solid / one.cover) * one.cover, one.solid);
}

@fragment
fn fs_particle(in: Corner) -> @location(0) vec4<f32> {
    let slope_x = dpdx(in.uv);
    let slope_y = dpdy(in.uv);
    let one = shade(in, slope_x, slope_y);
    // A light twelve times white is seen to a ten-thousandth of it.
    if (one.cover < 0.0001) {
        discard;
    }
    return as_written(one, in.veil.rgb);
}
