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
// The way each pixel's surface faces, smoothly and as its triangle does (light_depth.wgsl).
@group(1) @binding(2) var contact_faces: texture_2d<u32>;
// The same depth coarser and coarser (`cs_probe_coarse`): each level has the farthest of two by two of the one before it.
@group(1) @binding(3) var contact_coarse: texture_2d<f32>;

const PROBE_OPEN_PI: f32 = 3.14159265359;
// Ways across the picture through a pixel, and places on each side of one.
const PROBE_OPEN_WAYS: u32 = 2u;
// So many looks along a way at most, each at least so many times as far off as the one before it. They
// end where the reach does, so far away, where that is a few pixels wide, there are two or three. ⚠ With
// each three times as far off many texels miss what stands a few pixels away, and a ball seems to float.
const PROBE_OPEN_STEPS: u32 = 6u;
const PROBE_OPEN_FARTHER: f32 = 2.0;
// From how many pixels of reach on one that looks all around itself does so on all its ways.
const PROBE_OPEN_ALL: f32 = 48.0;
// Less than so many pixels around it nothing is looked for, and from so many on for all of it.
const PROBE_OPEN_PIXELS: vec2<f32> = vec2<f32>(2.0, 6.0);
// The coarsest level of the depth, and how many times wider than its texel the way to a place is that
// takes one. A place far off stands for all around it: by the finest depth a table's leg is there for one
// of sixteen texels and not for the next, which are blots. The farthest of a block has no leg, but the table's top.
const PROBE_COARSEST: i32 = 4;
const PROBE_COARSE_OFF: f32 = 3.0;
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
// What the next look out sees past, to something so many times as far behind it as it is to the side, is a
// leg or a post, and at most so many times as deep as it is to the side. ⚠ Without it a table's leg is a slab
// a third of a metre deep, and the floor behind it gets a dark smudge. By the looks' own distances instead,
// which are farther apart in a large picture, there are streaks beside the leg.
const PROBE_OPEN_SLIM: vec2<f32> = vec2<f32>(1.5, 3.0);
// So near is what no look saw, and so far behind everything the sky.
const PROBE_OPEN_UNSEEN: f32 = 1.0e9;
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
// How far the middle of what is free leans for how far aside it is on average: beside a wall,
// where half is hidden, by 32 degrees.
const PROBE_OPEN_LEANS: f32 = 2.0;
// How far to each side of its middle a surface that is half rough shows something, in radians, and
// up to how far away that is looked for, in metres: farther than the shade reaches, for probes that
// stand a step or two away see past the edge of a wall that this surface has right before it.
const PROBE_OPEN_CONE: f32 = 0.45;
const PROBE_OPEN_SHOWS: f32 = 1.5;
// How far off a pixel's plane another has nothing to say to it, as a share of the reach.
const PROBE_OPEN_APART: f32 = 0.06;
// The largest number a half float holds.
const PROBE_OPEN_FARTHEST: f32 = 65504.0;

// How many of the picture's pixels a texel is wide and high.
fn probe_texel_pixels() -> i32 {
    return i32(contact.depths.z);
}

// Whether only every other texel asks, like the black squares of a chessboard, and those between them
// have the light of the four beside them.
fn probe_every_other() -> bool {
    return contact.screen.z > 0.5;
}

// Which of sixteen a texel that asks is: four by four next to each other have all of them once, or four
// rows of eight where every other one asks. Those in a row or a column are far apart.
fn probe_ask_place(texel: vec2<i32>) -> vec2<i32> {
    return vec2<i32>(select(texel.x, texel.x >> 1u, probe_every_other()), texel.y) & vec2<i32>(3);
}

// How far a texel's ways are turned, and where on them it begins to look, from 0 to 1.
fn probe_open_turn(texel: vec2<i32>) -> vec2<f32> {
    let place = probe_ask_place(texel);
    return vec2<f32>(f32(4 * (place.x ^ place.y) + place.y) + 0.5, 4.0 * f32((place.x + place.y) & 3) + 2.0) / 16.0;
}

// How far a texel's ways are turned when it asks, and where on the first of them it begins to look, from 0
// to 1, and how much farther on every other. Each of those sixteen has another turn and begins somewhere
// else, and so do any of them whose turns are side by side (Hammersley's points): with one beginning for
// all that look the same way, what stands there is in the way of all or none of them. ⚠ With eight, a step
// of what stands farther off shows as a hard edge on the floor under it.
fn probe_ask_turn(texel: vec2<i32>) -> vec3<f32> {
    let place = probe_ask_place(texel);
    let number = u32(4 * (place.x ^ place.y) + place.y);
    return vec3<f32>(f32(number) + 0.5, f32(reverseBits(number) >> 28u) + 0.25, 0.5) / 16.0;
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

// Where in `contact_coarse` a texel of a level, 1 to 4, is: the first above, the others side by side below it.
fn probe_coarse_texel(level: i32, at: vec2<i32>) -> vec2<i32> {
    let first = (vec2<i32>(contact.screen.xy) + 1) / 2;
    if (level <= 1) {
        return at;
    }
    let second = (first + 1) / 2;
    let third = (second.x + 1) / 2;
    return at + vec2<i32>(select(0, second.x, level > 2) + select(0, third, level > 3), first.y);
}

fn probe_coarse_depth(pixel: vec2<i32>, level: i32) -> f32 {
    if (level <= 0) {
        return contact_depth_at(pixel);
    }
    return textureLoad(contact_coarse, probe_coarse_texel(level, pixel / (1 << u32(level))), 0).x;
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

// How deep a thing is `off` from a surface, `beside` it by so much: from the share `fades` of
// `reach` on ever less, and none as far away as that.
fn probe_open_thick(off: vec3<f32>, normal: vec3<f32>, beside: f32, reach: f32, fades: f32) -> f32 {
    let away = max(length(off), 1.0e-5);
    // What hangs low over a surface goes on over it, as the bottom of a boat.
    let deep = mix(PROBE_OPEN_DEEP, PROBE_OPEN_THICK, smoothstep(PROBE_OPEN_LOW.x, PROBE_OPEN_LOW.y, dot(off, normal) / away));
    return min(deep, PROBE_OPEN_EDGE.x + PROBE_OPEN_EDGE.y * beside) * (1.0 - smoothstep(fades, 1.0, away / reach));
}

// What one look along a way finds.
struct ProbeOpenLook {
    // The parts of the light it keeps from the surface.
    hidden: u32,
    // How much nearer to the camera than the surface it is, in metres.
    near: f32,
};

// What the picture shows at `pixel`, and the parts of the light it keeps from `place`, on the `side` (1 or
// -1) of the way it lies on. What is as far away as `reach` keeps none. `outer` is how near the next look
// out found something.
fn probe_open_look(pixel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>, towards: vec3<f32>, way: ProbeOpenWay, side: f32, reach: f32, turn: f32, level: i32, outer: f32) -> ProbeOpenLook {
    var look = ProbeOpenLook(0u, PROBE_OPEN_UNSEEN);
    if (all(pixel >= vec2<i32>(0)) && all(pixel < vec2<i32>(contact.screen.xy))) {
        let depth = probe_coarse_depth(pixel, level);
        look.near = -PROBE_OPEN_UNSEEN;
        if (depth < 1.0) {
            let off = contact_place(pixel, depth) - place;
            let beside = max(dot(off, way.aside) * side, 1.0e-5);
            let near = dot(off, towards);
            let deepest = select(PROBE_OPEN_UNSEEN, PROBE_OPEN_SLIM.y * beside, near - outer > PROBE_OPEN_SLIM.x * beside);
            let thick = min(probe_open_thick(off, normal, beside, reach, PROBE_OPEN_FADES), deepest);
            let across = beside * side;
            let first = probe_open_part(way, atan2(across, near));
            let last = probe_open_part(way, atan2(across, near - thick));
            let low = u32(min(first, last) * PROBE_OPEN_PARTS + turn);
            let high = min(u32(max(first, last) * PROBE_OPEN_PARTS + turn), 32u);
            let count = high - min(low, high);
            look = ProbeOpenLook(select((0xffffffffu >> (32u - count)) << low, 0u, count == 0u), near);
        }
    }
    return look;
}

// How far to one side of the middle the hidden parts of a way lie, all together: each from -1
// to 1, as the sine of how far it leans from the normal.
fn probe_open_aside(hidden: u32) -> f32 {
    // The sum of their numbers, bit by bit of those.
    let numbers = countOneBits(hidden & 0xaaaaaaaau) + 2u * countOneBits(hidden & 0xccccccccu) + 4u * countOneBits(hidden & 0xf0f0f0f0u)
        + 8u * countOneBits(hidden & 0xff00ff00u) + 16u * countOneBits(hidden & 0xffff0000u);
    let count = f32(countOneBits(hidden));
    return (2.0 * f32(numbers) + count) / PROBE_OPEN_PARTS - count;
}

// How much of what the surface at `place` faces is free, in w, for the texel that shows it, and
// which way that lies on average: a fold gets its light from where it opens, not from what the
// next one hides.
fn probe_open_at(texel: vec2<i32>, pixel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>, around: vec3<f32>, towards: vec3<f32>, metres: f32, whole: bool) -> vec4<f32> {
    let reach = contact.depths.w;
    let wide = probe_open_wide(metres);
    if (wide <= PROBE_OPEN_PIXELS.x) {
        return vec4<f32>(around, 1.0);
    }
    let right = normalize(contact.ray_across.xyz);
    let up = normalize(contact.ray_up.xyz);
    // One that has nobody to share with looks all around itself.
    let ways = select(PROBE_OPEN_WAYS, clamp(u32(contact.screen.w * wide / PROBE_OPEN_ALL), PROBE_OPEN_WAYS, u32(contact.screen.w)), whole);
    let farther = max(PROBE_OPEN_FARTHER, pow(wide / 1.5, 1.0 / f32(PROBE_OPEN_STEPS)));
    let within_reach = log(wide / 1.5) / log(farther);
    let turns = select(probe_ask_turn(texel), vec3<f32>(0.5), whole);
    let turn = turns.x;
    var open = 0.0;
    var all = 0.0;
    var leaning = vec3<f32>(0.0);
    for (var way = 0u; way < ways; way++) {
        let angle = (f32(way) + turn) * (PROBE_OPEN_PI / f32(ways));
        // Each looks at places of its own, or all would find a ring around the pixel.
        let start = select(turns.y + f32(way) * turns.z, (f32((way * 5u) & 7u) + 0.5) / 8.0, whole);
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
        // From the farthest look inwards: each has to know what the next one out saw. ⚠ The loop ends after as many as there are
        // at most, whatever `within_reach` is: counted down from there, a software card's compiler (LLVM 21) made one of it that
        // runs for minutes or for good.
        var ahead = PROBE_OPEN_UNSEEN;
        var behind = PROBE_OPEN_UNSEEN;
        let looks = min(i32(ceil(within_reach - start)), i32(PROBE_OPEN_STEPS));
        for (var number = 1; number <= i32(PROBE_OPEN_STEPS); number++) {
            let i = looks - number;
            if (i < 0) {
                break;
            }
            // Closer together near the surface: that is where things touch. Each is so many times
            // as far off as the one before it, or in a large picture the first would miss a ball
            // that stands a few pixels away.
            let by = along * (1.5 * pow(farther, f32(i) + start));
            // Each a little beside the way, or what stands out against the sky throws
            // a streak for every way there is.
            let beside = vec2<f32>(-by.y, by.x) * ((fract(f32(i) * 0.618) - 0.5) * PROBE_OPEN_PI / (16.0 * f32(PROBE_OPEN_WAYS)));
            let level = clamp(i32(floor(log2(length(by) / PROBE_COARSE_OFF))), 0, PROBE_COARSEST);
            // And each somewhere else in as wide a block as its level's texels are, or their steps show.
            let within = (fract(turns.yx * vec2<f32>(3.0, 5.0) + turns.xy + f32(i) * vec2<f32>(0.618, 0.382)) - 0.5) * f32((1 << u32(level)) - 1);
            let one = probe_open_look(pixel + vec2<i32>(round(by + beside + within)), place, normal, towards, seen, 1.0, reach, start, level, ahead);
            let other = probe_open_look(pixel - vec2<i32>(round(by - beside + within)), place, normal, towards, seen, -1.0, reach, start, level, behind);
            hidden |= one.hidden | other.hidden;
            ahead = one.near;
            behind = other.near;
        }
        // A floor seen from low down has more of one way than of another.
        open += long * both * (1.0 - f32(countOneBits(hidden)) / PROBE_OPEN_PARTS);
        all += long * both;
        leaning -= (aside * cos(lean) - towards * sin(lean)) * (long * both * probe_open_aside(hidden) / PROBE_OPEN_PARTS);
    }
    let known = smoothstep(PROBE_OPEN_PIXELS.x, PROBE_OPEN_PIXELS.y, wide);
    let free = normalize(around + leaning * (PROBE_OPEN_LEANS * known / max(open, 0.05 * all)));
    open = saturate(open / all);
    open = (1.0 - pow(1.0 - open, PROBE_OPEN_SENDS)) * open * (1.0 + PROBE_OPEN_SHUT) / (open + PROBE_OPEN_SHUT);
    return vec4<f32>(free, mix(1.0, open, known));
}


// How much of what the surface at `place` shows around `mirror` is free: a floor beside a wall
// shows the foot of it, where a probe over that floor sees the window.
fn probe_open_mirror(texel: vec2<i32>, pixel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>, towards: vec3<f32>, mirror: vec3<f32>, metres: f32) -> f32 {
    let wide = probe_open_wide(metres) * PROBE_OPEN_SHOWS / contact.depths.w;
    let across = mirror - towards * dot(mirror, towards);
    let long = length(across);
    // Seen from straight above it shows what is over it.
    if (wide <= PROBE_OPEN_PIXELS.x || long < 0.05) {
        return 1.0;
    }
    let aside = across / long;
    let along = normalize(vec2<f32>(dot(aside, normalize(contact.ray_across.xyz)), -dot(aside, normalize(contact.ray_up.xyz))));
    let to_part = PROBE_OPEN_PARTS / (2.0 * PROBE_OPEN_CONE);
    let begins = atan2(long, dot(mirror, towards)) - PROBE_OPEN_CONE;
    // Below its own plane there is nothing it could show.
    let plane = atan2(dot(normal, aside), dot(normal, towards)) + 0.5 * PROBE_OPEN_PI;
    let parts = clamp((plane - begins) * to_part, 1.0, PROBE_OPEN_PARTS);
    // Each look is so many times as far off as the one before it. What stands up there goes on, as
    // far as anybody knows, halfway to the next.
    let farther = max(PROBE_OPEN_FARTHER, pow(wide / 1.5, 1.0 / f32(PROBE_OPEN_STEPS)));
    let halfway = 0.5 + 0.5 * farther;
    let start = probe_ask_turn(texel).y;
    var hidden = 0u;
    for (var i = 0u; i < PROBE_OPEN_STEPS; i++) {
        let far = 1.5 * pow(farther, f32(i) + start);
        if (far >= wide) {
            break;
        }
        let by = along * far;
        let at = pixel + vec2<i32>(round(by));
        if (any(at < vec2<i32>(0)) || any(at >= vec2<i32>(contact.screen.xy))) {
            break;
        }
        let depth = contact_depth_at(at);
        if (depth >= 1.0) {
            continue;
        }
        let off = contact_place(at, depth) - place;
        let beside = max(dot(off, aside), 1.0e-5);
        let near = dot(off, towards);
        let rises = smoothstep(0.02, 0.2, dot(off, normal) / max(length(off), 1.0e-5));
        let ends = mix(off, contact_place(pixel + vec2<i32>(round(by * halfway)), depth) - place, rises);
        let first = atan2(max(dot(ends, aside), 1.0e-5), dot(ends, towards));
        let last = atan2(beside, near - probe_open_thick(off, normal, beside, PROBE_OPEN_SHOWS, 0.5));
        let low = u32(clamp((min(first, last) - begins) * to_part + 0.5, 0.0, parts));
        let high = u32(clamp((max(first, last) - begins) * to_part + 0.5, 0.0, parts));
        if (high > low) {
            hidden |= (0xffffffffu >> (32u - (high - low))) << low;
        }
    }
    return mix(1.0, saturate(1.0 - f32(countOneBits(hidden)) / parts), smoothstep(PROBE_OPEN_PIXELS.x, PROBE_OPEN_PIXELS.y, wide) * smoothstep(0.05, 0.3, long));
}
