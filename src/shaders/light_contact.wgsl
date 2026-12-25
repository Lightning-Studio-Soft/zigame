// The soft shade under what touches the ground (docs/RENDERING.md → "Bounced light"). The
// light probes stand a step apart: what is nearer to a surface than that keeps light away
// from it which they still have, and the thing seems to float. Here the picture's own depth
// says how closed in a surface is, and only the light that has bounced is lessened by it
// (light_picture.wgsl).
//
// `probe_open_at` finds for each texel of the picture of the light how much of what it faces is
// free. It looks around on two ways across the picture and back, and ticks off in 32 equal parts of the
// light from there which of them something stands in, as thick as things are: under a chair
// light still comes in at the back (after Therrien and others 2023, "Screen Space Indirect
// Lighting with Visibility Bitmask", the parts by the light each brings as in Jiménez and
// others 2016, "Practical Realtime Strategies for Accurate Indirect Occlusion"). Four by four
// of them look on ways and at places of their own, and `cs_probe_show` gives each what those
// sixteen found together, where they are on one surface.

@group(1) @binding(0) var contact_depth: texture_depth_2d;
@group(1) @binding(1) var<uniform> contact: ContactFrame;

const PROBE_OPEN_PI: f32 = 3.14159265359;
// Ways across the picture through a pixel, and places on each side of one.
const PROBE_OPEN_WAYS: u32 = 2u;
const PROBE_OPEN_STEPS: u32 = 6u;
// Less than so many pixels around it nothing is looked for, and from so many on for all of it.
const PROBE_OPEN_PIXELS: vec2<f32> = vec2<f32>(2.0, 6.0);
// How deep a thing is behind what the picture shows of it, in metres. More darkens what is
// free behind a chair's edge, less leaves a light ring around where a ball touches the floor.
const PROBE_OPEN_THICK: f32 = 0.35;
// The same of what hangs low over the surface, as the bottom of a boat: it goes on over it.
// And how high over the surface, as a share of how far away, a thing is one and the other.
const PROBE_OPEN_DEEP: f32 = 0.6;
const PROBE_OPEN_LOW: vec2<f32> = vec2<f32>(0.1, 0.4);
// But a round thing is thin at its rim: how deep one is at most right beside the surface, and
// how much more for every metre to the side.
const PROBE_OPEN_EDGE: vec2<f32> = vec2<f32>(0.1, 4.0);
// Parts of the light around a surface on one way, a bit each.
const PROBE_OPEN_PARTS: f32 = 32.0;
// From this share of its reach on a thing counts the less the farther away it is: the probes
// know of it themselves.
const PROBE_OPEN_FADES: f32 = 0.1;
// What stands in the way is lit as well and sends light on: what is half closed in has more
// than half. The part that is hidden, to this power. But where things touch, what is in the way
// is dark as well: from about this part on less is free than the pass finds.
const PROBE_OPEN_SENDS: f32 = 4.0;
const PROBE_OPEN_SHUT: f32 = 0.02;
// How far off a pixel's plane another has nothing to say to it, as a share of the reach.
const PROBE_OPEN_APART: f32 = 0.06;
// How far off a line the depth of a flat surface is, from its own last digits, as a share.
const PROBE_OPEN_FLAT: f32 = 3.0e-5;
// From how much nearer or farther on the next pixel is that of another thing, as a share.
const PROBE_OPEN_JUMP: f32 = 0.03;
// From how far along its surface a texel takes what others found, as a share of the reach: on a
// floor seen from low down the next one but two is far away, and its shade another.
const PROBE_OPEN_NEAR: f32 = 0.2;
// The largest number a half float holds.
const PROBE_OPEN_FARTHEST: f32 = 65504.0;

// How many of the picture's pixels a texel is wide and high.
fn probe_texel_pixels() -> i32 {
    return i32(contact.depths.z);
}

// How far a texel's ways are turned, and where on them it begins to look, from 0 to 1: every
// four by four have all sixteen turns once, and those in a row or a column are far apart.
fn probe_open_turn(texel: vec2<i32>) -> vec2<f32> {
    let column = texel.x & 3;
    let row = texel.y & 3;
    return vec2<f32>(f32(4 * (column ^ row) + row) + 0.5, 4.0 * f32((column + row) & 3) + 2.0) / 16.0;
}

// How far away what a pixel shows is, as a number that goes evenly across the picture on a
// flat surface: one over the distance, or the distance itself where all rays go one way.
fn probe_open_line(depth: f32) -> f32 {
    if (contact.eye.w > 0.5) {
        return min(contact_metres(depth), PROBE_OPEN_FARTHEST);
    }
    return 1.0 / contact_metres(depth);
}

fn probe_open_line_at(pixel: vec2<i32>) -> f32 {
    return probe_open_line(contact_depth_at(pixel));
}

// How far a pixel at `line` is off the surface of the next three to one side of it, as they go
// on: against how curved that surface is itself. Beside a ball that touches the floor the floor
// is flat and misses the ball by little, yet by far more than a floor does. In x how much more the
// next one is, and in y how far off.
fn probe_open_off(pixel: vec2<i32>, by: vec2<i32>, line: f32) -> vec2<f32> {
    let first = probe_open_line_at(pixel + by);
    let second = probe_open_line_at(pixel + by * 2);
    let curves = line - 2.0 * first + second;
    let after = first - 2.0 * second + probe_open_line_at(pixel + by * 3);
    return vec2<f32>(first - line, abs(curves) / (abs(after) + PROBE_OPEN_FLAT * line));
}

// The change to the next pixel, from the ones on both sides: the one that is less off. But a strip of
// something two pixels wide goes on to neither side for three, so beside another thing the nearer one
// has more of a say. What is one pixel wide with something far away on either side faces the camera.
fn probe_open_change(next: vec2<f32>, last: vec2<f32>, line: f32) -> f32 {
    let far = vec2<f32>(abs(next.x), abs(last.x));
    let jumps = max(far.x, far.y) > PROBE_OPEN_JUMP * line;
    let off = vec2<f32>(next.y, last.y) * select(vec2<f32>(1.0), far, jumps);
    let one = select(vec2<f32>(-last.x, last.y), next, off.x <= off.y);
    return select(one.x, 0.0, one.y > 0.5 && abs(one.x) > PROBE_OPEN_JUMP * line);
}

// How much `probe_open_line` changes from a pixel to the next, across and down, on the pixel's
// own surface.
fn probe_open_slope(pixel: vec2<i32>, line: f32) -> vec2<f32> {
    let across = probe_open_change(probe_open_off(pixel, vec2<i32>(1, 0), line), probe_open_off(pixel, vec2<i32>(-1, 0), line), line);
    let along = probe_open_change(probe_open_off(pixel, vec2<i32>(0, 1), line), probe_open_off(pixel, vec2<i32>(0, -1), line), line);
    return vec2<f32>(across, along);
}

// How many pixels the reach is wide `metres` away.
fn probe_open_wide(metres: f32) -> f32 {
    return contact.depths.w * contact.screen.y * 0.5 / (length(contact.ray_up.xyz) * select(metres, 1.0, contact.eye.w > 0.5));
}

// From the camera to the place at `line` on the ray through a pixel.
fn probe_open_place(pixel: vec2<f32>, line: f32) -> vec3<f32> {
    let at = (pixel + 0.5) / contact.screen.xy;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * (at.x * 2.0 - 1.0) + contact.ray_up.xyz * (1.0 - at.y * 2.0);
    if (contact.eye.w > 0.5) {
        return ray + contact.forward.xyz * line;
    }
    return ray / max(line, 1.0e-6);
}

// What a surface that leans by `lean` gets from between the way to the camera and `rise`.
fn probe_open_arc(rise: f32, lean: f32) -> f32 {
    return 0.25 * (cos(lean) + 2.0 * rise * sin(lean) - cos(2.0 * rise - lean));
}

// One way across the picture through a surface, in the plane of that way and the camera.
struct ProbeOpenWay {
    // The way itself, at a right angle to the one to the camera.
    aside: vec3<f32>,
    // How far the surface leans to that side.
    lean: f32,
    // What it gets from the other side of the way to the camera, and from both.
    before: f32,
    all: f32,
};

// Which part of the light from all along a way comes from this side of `angle`, counted from
// the way to the camera.
fn probe_open_part(way: ProbeOpenWay, angle: f32) -> f32 {
    let within = clamp(angle, way.lean - PROBE_OPEN_PI * 0.5, way.lean + PROBE_OPEN_PI * 0.5);
    let arc = probe_open_arc(within, way.lean);
    return saturate((way.before + select(arc, -arc, within < 0.0)) / way.all);
}

// The parts of the light that what the picture shows at `pixel` keeps from `place`, on the
// `side` (1 or -1) of the way it lies on. What is as far away as `reach` keeps none.
fn probe_open_hidden(pixel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>, towards: vec3<f32>, way: ProbeOpenWay, side: f32, reach: f32, turn: f32) -> u32 {
    if (any(pixel < vec2<i32>(0)) || any(pixel >= vec2<i32>(contact.screen.xy))) {
        return 0u;
    }
    let depth = contact_depth_at(pixel);
    if (depth >= 1.0) {
        return 0u;
    }
    let off = contact_place(pixel, depth) - place;
    let away = max(length(off), 1.0e-5);
    // What hangs low over a surface goes on over it, as the bottom of a boat.
    let deep = mix(PROBE_OPEN_DEEP, PROBE_OPEN_THICK, smoothstep(PROBE_OPEN_LOW.x, PROBE_OPEN_LOW.y, dot(off, normal) / away));
    let beside = max(dot(off, way.aside) * side, 1.0e-5);
    let thick = min(deep, PROBE_OPEN_EDGE.x + PROBE_OPEN_EDGE.y * beside) * (1.0 - smoothstep(PROBE_OPEN_FADES, 1.0, away / reach));
    let across = beside * side;
    let near = dot(off, towards);
    let first = probe_open_part(way, atan2(across, near));
    let last = probe_open_part(way, atan2(across, near - thick));
    let low = u32(min(first, last) * PROBE_OPEN_PARTS + turn);
    let high = min(u32(max(first, last) * PROBE_OPEN_PARTS + turn), 32u);
    let count = high - min(low, high);
    return select((0xffffffffu >> (32u - count)) << low, 0u, count == 0u);
}

// How much of what the surface at `place` faces is free, for the texel that shows it.
fn probe_open_at(texel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>, towards: vec3<f32>, metres: f32) -> f32 {
    let pixel = texel * probe_texel_pixels();
    let reach = contact.depths.w;
    let wide = probe_open_wide(metres);
    if (wide <= PROBE_OPEN_PIXELS.x) {
        return 1.0;
    }
    let right = normalize(contact.ray_across.xyz);
    let up = normalize(contact.ray_up.xyz);
    let turns = probe_open_turn(texel);
    let turn = turns.x;
    let start = turns.y;
    var open = 0.0;
    var all = 0.0;
    for (var way = 0u; way < PROBE_OPEN_WAYS; way++) {
        let angle = (f32(way) + turn) * (PROBE_OPEN_PI / f32(PROBE_OPEN_WAYS));
        let along = vec2<f32>(cos(angle), sin(angle));
        let straight = right * along.x - up * along.y;
        let aside = normalize(straight - towards * dot(straight, towards));
        let axis = normalize(cross(aside, towards));
        // The surface's normal in the plane of this way and the camera's.
        let upright = normal - axis * dot(normal, axis);
        let long = max(length(upright), 1.0e-4);
        let leans = acos(clamp(dot(upright, towards) / long, 0.0, 1.0));
        let lean = select(-leans, leans, dot(aside, upright) >= 0.0);
        // Free down to its own plane, on either side.
        let before = probe_open_arc(lean - PROBE_OPEN_PI * 0.5, lean);
        let both = before + probe_open_arc(lean + PROBE_OPEN_PI * 0.5, lean);
        let seen = ProbeOpenWay(aside, lean, before, both);
        var hidden = 0u;
        for (var i = 0u; i < PROBE_OPEN_STEPS; i++) {
            // Closer together near the surface: that is where things touch. Each is so many times
            // as far off as the one before it, or in a large picture the first would miss a ball
            // that stands a few pixels away.
            let far = (f32(i) + start) / f32(PROBE_OPEN_STEPS);
            let by = along * max(1.5 * pow(wide / 1.5, far), f32(i) + 1.5);
            // Each a little beside the way, or what stands out against the sky throws
            // a streak for every way there is.
            let beside = vec2<f32>(-by.y, by.x) * ((fract(f32(i) * 0.618) - 0.5) * PROBE_OPEN_PI / (16.0 * f32(PROBE_OPEN_WAYS)));
            hidden |= probe_open_hidden(pixel + vec2<i32>(round(by + beside)), place, normal, towards, seen, 1.0, reach, start);
            hidden |= probe_open_hidden(pixel - vec2<i32>(round(by - beside)), place, normal, towards, seen, -1.0, reach, start);
        }
        // A floor seen from low down has more of one way than of another.
        open += long * both * (1.0 - f32(countOneBits(hidden)) / PROBE_OPEN_PARTS);
        all += long * both;
    }
    open = saturate(open / all);
    open = (1.0 - pow(1.0 - open, PROBE_OPEN_SENDS)) * open * (1.0 + PROBE_OPEN_SHUT) / (open + PROBE_OPEN_SHUT);
    return mix(1.0, open, smoothstep(PROBE_OPEN_PIXELS.x, PROBE_OPEN_PIXELS.y, wide));
}

