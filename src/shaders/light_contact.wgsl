// The soft shade under what touches the ground (docs/RENDERING.md → "Bounced light"). The
// light probes stand a step apart: what is nearer to a surface than that keeps light away
// from it which they still have, and the thing seems to float. Here the picture's own depth
// says how closed in a surface is, and only the light that has bounced is lessened by it:
// every lit pixel has left in its alpha which part of its light that is (`probe_marked`).
//
// `fs_probe_open` finds for one of every four pixels how much of what it faces is free. It
// looks around on two ways across the picture and back, and ticks off in 32 equal parts of the
// light from there which of them something stands in, as thick as things are: under a chair
// light still comes in at the back (after Therrien and others 2023, "Screen Space Indirect
// Lighting with Visibility Bitmask", the parts by the light each brings as in Jiménez and
// others 2016, "Practical Realtime Strategies for Accurate Indirect Occlusion"). Four by four
// of them look on ways and at places of their own, and `fs_probe_spread` gives each what those
// sixteen found together, where they are on one surface. With light in it still the picture is
// then multiplied where it is, by its own alpha, in two draws: the first makes of the alpha
// what is left of the pixel, the second takes the pixel times that.

@group(0) @binding(0) var contact_depth: texture_depth_2d;
@group(0) @binding(1) var<uniform> contact: ContactFrame;
// How free one of every four pixels is, and how far away (`probe_open_line`).
@group(0) @binding(2) var probe_openness: texture_2d<f32>;
// The picture so far, where it is tone mapped already.
@group(0) @binding(3) var probe_picture: texture_2d<f32>;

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
// The largest number a half float holds.
const PROBE_OPEN_FARTHEST: f32 = 65504.0;

@vertex
fn vs_probe_contact(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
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
// is flat and misses the ball by little, yet by far more than a floor does. In x the next one,
// in y how far off, and in z how the surface curves, 0 where it ends within the three.
fn probe_open_off(pixel: vec2<i32>, by: vec2<i32>, line: f32) -> vec3<f32> {
    let first = probe_open_line_at(pixel + by);
    let second = probe_open_line_at(pixel + by * 2);
    let curves = line - 2.0 * first + second;
    let after = first - 2.0 * second + probe_open_line_at(pixel + by * 3);
    return vec3<f32>(first, abs(curves) / (abs(after) + PROBE_OPEN_FLAT * line), select(0.0, curves, curves * after > 0.0));
}

// How much `probe_open_line` changes from a pixel to the next, across and down, on the pixel's
// own surface, and in z and w how much more it does from each to the next.
fn probe_open_slope(pixel: vec2<i32>, line: f32) -> vec4<f32> {
    let right = probe_open_off(pixel, vec2<i32>(1, 0), line);
    let left = probe_open_off(pixel, vec2<i32>(-1, 0), line);
    let down = probe_open_off(pixel, vec2<i32>(0, 1), line);
    let up = probe_open_off(pixel, vec2<i32>(0, -1), line);
    let across = select(vec2<f32>(line - left.x, left.z), vec2<f32>(right.x - line, right.z), right.y <= left.y);
    let along = select(vec2<f32>(line - up.x, up.z), vec2<f32>(down.x - line, down.z), down.y <= up.y);
    return vec4<f32>(across.x, along.x, across.y, along.y);
}

// How much one that is at `there`, `by` pixels away, has to say to a surface at `line` with that
// `slope`, `metres` away: nothing where it is on another one. A ball falls back from the plane
// of a place on it, near its edge at once and then slower: anything between is still the ball.
fn probe_open_same(there: f32, line: f32, slope: vec4<f32>, by: vec2<f32>, metres: f32) -> f32 {
    let plane = line + dot(slope.xy, by);
    let falls = 0.5 * dot(slope.zw, by * by);
    let off = there - plane;
    let misses = abs(off - clamp(off, min(falls, 0.0), max(falls, 0.0)));
    let apart = select(misses / max(plane, 1.0e-6) * metres, misses, contact.eye.w > 0.5);
    return saturate(1.5 - 1.5 * apart / (PROBE_OPEN_APART * contact.depths.w + 0.001 * metres));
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

@fragment
fn fs_probe_open(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = vec2<i32>(position.xy);
    let pixel = texel * 2;
    let depth = contact_depth_at(pixel);
    let line = probe_open_line(depth);
    let flat = contact.eye.w > 0.5;
    let reach = contact.depths.w;
    let wide = probe_open_wide(contact_metres(depth));
    if (depth >= 1.0 || wide <= PROBE_OPEN_PIXELS.x) {
        return vec4<f32>(1.0, line, 0.0, 0.0);
    }
    // Its plane, a pixel to the right and one down.
    let slope = probe_open_slope(pixel, line);
    let place = probe_open_place(vec2<f32>(pixel), line);
    let facing = cross(probe_open_place(vec2<f32>(pixel) + vec2<f32>(1.0, 0.0), line + slope.x) - place, probe_open_place(vec2<f32>(pixel) + vec2<f32>(0.0, 1.0), line + slope.y) - place);
    if (dot(facing, facing) <= 0.0) {
        return vec4<f32>(1.0, line, 0.0, 0.0);
    }
    let towards = select(-normalize(place), -contact.forward.xyz, flat);
    var normal = normalize(facing);
    normal = select(-normal, normal, dot(normal, towards) > 0.0);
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
    open = mix(1.0, open, smoothstep(PROBE_OPEN_PIXELS.x, PROBE_OPEN_PIXELS.y, wide));
    return vec4<f32>(open, line, 0.0, 0.0);
}

// How much one that is at `there` belongs to what a surface at `line` touches, where its plane
// would be at `plane` there: it stands out from that, and is no farther off than half of
// the reach.
fn probe_open_meets(there: f32, line: f32, plane: f32, metres: f32) -> f32 {
    let flat = contact.eye.w > 0.5;
    let off = select(there / max(line, 1.0e-6) - 1.0, line - there, flat) * select(metres, 1.0, flat);
    let out = select(there / max(plane, 1.0e-6) - 1.0, plane - there, flat) * select(metres, 1.0, flat);
    return saturate(1.0 - 2.0 * abs(off) / contact.depths.w) * saturate(out / (PROBE_OPEN_APART * contact.depths.w));
}

// What the texels around one found together: each of the sixteen ways to look has the same say,
// whichever of up to four texels that look so is on its surface. At a thing's edge the others
// aren't there, and what is missing would be a streak. Where two things touch the lighter one is as
// closed in as the darker one is there: of a ball the picture shows the last of it from too far
// aside to tell, but the floor it stands on knows.
@fragment
fn fs_probe_spread(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = vec2<i32>(position.xy);
    let last = vec2<i32>(textureDimensions(probe_openness)) - 1;
    let own = textureLoad(probe_openness, texel, 0);
    let depth = contact_depth_at(texel * 2);
    let metres = contact_metres(depth);
    if (depth >= 1.0 || probe_open_wide(metres) <= PROBE_OPEN_PIXELS.x) {
        return own;
    }
    let line = probe_open_line(depth);
    let slope = probe_open_slope(texel * 2, line);
    var sum = vec2<f32>(own.x, 1.0) * 1.0e-3;
    var touched = vec3<f32>(0.0);
    for (var turn = 0; turn < 16; turn++) {
        let right = vec2<i32>(turn % 4, turn / 4);
        var found = vec2<f32>(0.0);
        var met = vec2<f32>(0.0);
        for (var other = 0; other < 4; other++) {
            let by = right - 4 * vec2<i32>(other % 2, other / 2);
            // The farther away the less, and nothing at four: all that look one way have 1
            // together where they are on one surface.
            let near = 1.0 - abs(vec2<f32>(by)) * 0.25;
            if (near.x * near.y > 0.0) {
                let there = textureLoad(probe_openness, clamp(texel + by, vec2<i32>(0), last), 0).xy;
                let share = near.x * near.y * probe_open_same(there.y, line, slope, vec2<f32>(by * 2), metres);
                found += vec2<f32>(there.x, 1.0) * share;
                met += vec2<f32>(there.x, 1.0) * (near.x * near.y * probe_open_meets(there.y, line, line + dot(slope.xy, vec2<f32>(by * 2)), metres));
            }
        }
        sum += found * (saturate(found.y * 8.0) / max(found.y, 1.0e-6));
        touched += vec3<f32>(met * (saturate(met.y * 8.0) / max(met.y, 1.0e-6)), met.y);
    }
    let free = sum.x / sum.y;
    let touching = touched.x / max(touched.y, 1.0e-6);
    // At the line itself half of the sixteen are the other thing's, and a few of those are near.
    return vec4<f32>(min(free, mix(free, touching, saturate(touched.z / 3.0))), line, 0.0, 0.0);
}

// How free what a pixel shows is, from the four texels around it that are on its surface.
fn probe_open_at(pixel: vec2<i32>, depth: f32) -> f32 {
    let metres = contact_metres(depth);
    if (probe_open_wide(metres) <= PROBE_OPEN_PIXELS.x) {
        return 1.0;
    }
    let line = probe_open_line(depth);
    let slope = probe_open_slope(pixel, line);
    let last = vec2<i32>(textureDimensions(probe_openness)) - 1;
    // Texel t knows of pixel 2t.
    let first = pixel / 2;
    let between = vec2<f32>(pixel % 2) * 0.5;
    var sum = vec2<f32>(0.0);
    for (var other = 0; other < 4; other++) {
        let by = vec2<i32>(other % 2, other / 2);
        let texel = min(first + by, last);
        let there = textureLoad(probe_openness, texel, 0).xy;
        let near = select(1.0 - between, between, by == vec2<i32>(1));
        // Where none is on its surface, as on a wire, the four say what they know.
        let same = probe_open_same(there.y, line, slope, vec2<f32>(texel * 2 - pixel), metres) + 1.0e-3;
        sum += vec2<f32>(there.x, 1.0) * (same * near.x * near.y);
    }
    return sum.x / max(sum.y, 1.0e-6);
}

// The first draw, into the alpha alone. What is there says which part of the light has not
// bounced, and becomes what is left of the light: that part, and of the rest as much as the
// surface is free (`free + there * (1 - free)`, which is how it is blended).
@fragment
fn fs_probe_left(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(position.xy);
    let depth = contact_depth_at(pixel);
    if (depth >= 1.0) {
        discard;
    }
    return vec4<f32>(0.0, 0.0, 0.0, probe_open_at(pixel, depth));
}

// The second: the picture times its alpha, and that is 1 again.
@fragment
fn fs_probe_lessens(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    if (contact_depth_at(vec2<i32>(position.xy)) >= 1.0) {
        discard;
    }
    return vec4<f32>(0.0, 0.0, 0.0, 1.0);
}

// The same for a picture that is tone mapped and gamma encoded already: the light is worked
// out of it, lessened and shown again.
@fragment
fn fs_probe_shown(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(position.xy);
    let picture = textureLoad(probe_picture, pixel, 0);
    let depth = contact_depth_at(pixel);
    if (depth >= 1.0) {
        return picture;
    }
    if (picture.a >= 1.0) {
        return picture;
    }
    let left = mix(probe_open_at(pixel, depth), 1.0, picture.a);
    let light = contact_light(pow(picture.rgb, vec3<f32>(2.2))) * left;
    return vec4<f32>(pow(aces_filmic(light), vec3<f32>(1.0 / 2.2)), 1.0);
}
