// How a picture finds the light of what is far away (light_far.wgsl, light_picture.wgsl): after contact_view.wgsl.

// What the pictures before this one found stays with the place it was found at (`probe_far_before`).
struct ProbeFarView {
    // The picture before, and what is added to a place seen from here to have it from there. .w how much of what is
    // known is of this picture at least: one where there was none.
    before: ContactFrame,
    moved: vec4<f32>,
    // .x the pictures so far, .y the rays of a texel at most, .z how often one that looks around itself does, more than once
    // in a picture alone, in which all of them do, .w how many rays there are for all.
    now: vec4<u32>,
    // As `moved.w`, for the light: .x where it changes, .y where one has just become another, and .z where nothing does. And .w after
    // how many pictures a texel asks again.
    ages: vec4<f32>,
    // Where that is, from the eye, and how far from there. 0 past the last.
    leaps: array<vec4<f32>, 8>,
    // And where something moves or a lamp grows dim.
    stirs: array<vec4<f32>, 8>,
};

// Which of how many parts of the list's rays goes out now, each in work of its own (gpu/far_parts.zig).
struct ProbeFarPart {
    which: u32,
    parts: u32,
    // How many rays one has at most, and in a window how many texels.
    most: u32,
    // 1 in a still picture, whose texels send their rays in steps and keep what they have found in between.
    in_steps: u32,
};

// How the rays of a list that begins with `head` are cut: .x how many steps those of each texel are sent in, .y among how many the
// texels are shared out. ⚠ A still picture's go in steps first: each texel sends its rays one after the other, and a few hundred
// texels took a card as long as a hundred thousand. In a window no texel has more than eight, and it is seldom that one part of
// them isn't enough.
fn probe_far_cut(head: vec4<u32>, part: ProbeFarPart) -> vec2<u32> {
    // ⚠ Not by `PROBE_FAR_STILL`: a window's first picture has that too, and no room for what they have found.
    if (part.in_steps == 0u) {
        return vec2<u32>(1u, clamp((head.x + part.most - 1u) / part.most, 1u, part.parts));
    }
    let rays = max(head.y & 0xffffu, 1u);
    let steps = min(rays, part.parts);
    return vec2<u32>(steps, clamp((head.x * rays / steps + part.most - 1u) / part.most, 1u, part.parts / steps));
}

// One of the list that wasn't in the picture before, in its first word.
const PROBE_FAR_FIRST: u32 = 1u << 29u;
// Something that glows is close to it: it asks that itself, and has the rest of its light from the probes.
const PROBE_FAR_LIT_CLOSE: u32 = 1u << 27u;
// And one that only looks aside: nothing stands over it.
const PROBE_FAR_ASIDE: u32 = 1u << 28u;
// And one whose rays go on by themselves in the open too: the probes there have too little light yet.
const PROBE_FAR_ITSELF: u32 = 1u << 30u;
// And one that isn't known for long: half a second after a fast turn the lawn before a lit garage was still mottled.
const PROBE_FAR_YOUNG: u32 = 1u << 12u;
// How much a place shows of what it finds close to a thing that went dark: next to nothing, but it goes on asking. A sign that blinks
// would find all around it beginning anew each time it comes back, and at `low` the wall had red flecks.
const PROBE_FAR_BESIDE_DARK: f32 = 3.0 / 255.0;
// And one that is seen from indoors.
const PROBE_FAR_WITHIN: u32 = 1u << 13u;
// Beside the number of a picture: there is none before it.
const PROBE_FAR_STILL: u32 = 1u << 31u;

// From this step on, in metres, probes stand too far apart to know one side of a wall from the other: a lit garage had dark smears in its
// corners, and its light lay on the lawn behind its wall. The nearest thing they are asked of is some eight metres away at `low` and
// `medium`, and twelve at `high`.
const PROBE_FAR_STEP: f32 = 1.4;
// And from this one on for what is as large as a room.
const PROBE_FAR_WIDE_STEP: f32 = 2.9;

// The finest grid with such a step. Where none has it is one past the last.
fn probe_far_from(step: f32) -> f32 {
    return clamp(ceil(log2(step / env.probe_levels[0].w)), 0.0, env.probe_size.w);
}

// How much of a place no probes know that stand closer together than that.
fn probe_far_past(step: f32, place: vec3<f32>) -> f32 {
    let first = probe_far_from(step);
    return 1.0 - select(probe_within(first - 1.0, place), 0.0, first < 1.0);
}

// Where somebody who walks up to it isn't yet, and nobody asks any more: a room is a few texels.
const PROBE_FAR_ENDS: vec2<f32> = vec2<f32>(250.0, 300.0);
// From this part of the way on that a finer grid gives way to a wide one rays have all the say. Between the two the probes' light
// is part the wide one's: one four metres off saw into a lit garage past its corner, and the end of the next house, which
// doesn't, had a patch of that light.
const PROBE_FAR_SOON: f32 = 0.25;

// How much of the light of a place rays have, in x: all of it where only the wide grids know the place, up to where nobody asks
// any more. And in y how far it is past the last of them, to any distance: there the sky has the open ground.
fn probe_far_share(place: vec3<f32>) -> vec2<f32> {
    let ends = 1.0 - smoothstep(PROBE_FAR_ENDS.x, PROBE_FAR_ENDS.y, length(place - contact.eye.xyz));
    return vec2<f32>(probe_far_past(PROBE_FAR_STEP, place) * ends, probe_past(place));
}

// What rays say of the light so many metres away, where the wide grids have `share` of it. What has just come into view has few
// and those held down (`PROBE_FAR_ALONE`): in place of all that the probes know there a post was half as light as a moment later.
fn probe_far_say(share: f32, away: f32, is_new: bool) -> f32 {
    return select(min(share / PROBE_FAR_SOON, 1.0), share, is_new || away > PROBE_FAR_ENDS.x);
}

// Up to the first share of what is over it a place stands in the open, and from the second on it doesn't. The front of a house
// in a street has the houses across over a third of it, a hall with a wide door has its roof over nearly all.
const PROBE_FAR_COVERED: vec2<f32> = vec2<f32>(0.5, 0.75);

fn probe_far_bright(light: vec3<f32>) -> f32 {
    return dot(light, vec3<f32>(0.2126, 0.7152, 0.0722));
}

// A lit window or garage gives a place most of its light where the probes have more than the open sky could give, so many times: not
// at all at the first, wholly from the second on. By day light comes from everywhere, and a few rays know better than they do.
const PROBE_FAR_LIT: vec2<f32> = vec2<f32>(2.0, 6.0);

// A sky is held to give no less than this. Under a black one all light is endless times as bright, and what is too dark to be seen
// asked for rays: seven times as many places on a lawn, with as many rays for all of them.
const PROBE_FAR_SKY_LEAST: f32 = 0.002;

// How much that is so with this light.
fn probe_far_brighter(light: vec3<f32>) -> f32 {
    let sky = probe_far_bright(sh_irradiance(vec3<f32>(0.0, 1.0, 0.0))) * env.lighting.y;
    return smoothstep(PROBE_FAR_LIT.x, PROBE_FAR_LIT.y, probe_far_bright(light) / max(sky, PROBE_FAR_SKY_LEAST));
}

// How much the light of a place, `place` from the eye, is one that rays seldom find, where the first of the wide grids knows of it.
// The wider ones are wrong too often to be believed for long.
fn probe_far_lit_by_few(light: vec3<f32>, place: vec3<f32>) -> f32 {
    return probe_far_brighter(light) * probe_within(min(probe_far_from(PROBE_FAR_WIDE_STEP), env.probe_size.w - 1.0), contact.eye.xyz + place);
}

// So many metres in the time that light is kept (two seconds) is walking, and from the second on it is running.
const PROBE_FAR_RUNS: vec2<f32> = vec2<f32>(6.0, 12.0);

// How much who looks runs, by `ProbeFarView.moved` and `.ages.x`. The probes ahead are new then and have too little light yet.
fn probe_far_runs(moved: vec3<f32>, age: f32) -> f32 {
    return smoothstep(PROBE_FAR_RUNS.x, PROBE_FAR_RUNS.y, length(moved) / age);
}

// How much a place stands in the open that sees so much of the sky (the third of the shares it is listed with).
fn probe_far_open(sky: f32, faces: vec3<f32>) -> f32 {
    let covered = 1.0 - sky / max(0.5 + 0.5 * faces.y, 1.0e-3);
    return 1.0 - smoothstep(PROBE_FAR_COVERED.x, PROBE_FAR_COVERED.y, covered);
}

// The age of a texel (`probe_aged` in light_picture.wgsl).
fn probe_age(texel: vec4<u32>) -> u32 {
    return ((texel.x >> 15u) & 1u) | ((texel.x >> 30u) & 2u) | ((texel.y >> 13u) & 4u) | ((texel.y >> 28u) & 8u);
}

// Beside its age: it has what the picture before had, and with it the light of what is far away.
const PROBE_TAKEN_OVER: u32 = 8u;

fn probe_taken_over(texel: vec4<u32>) -> bool {
    return (probe_age(texel) & PROBE_TAKEN_OVER) != 0u;
}

// Whether the rule for those seen from indoors holds for one, by its first word.
fn probe_far_within(first: u32) -> bool {
    return (first & PROBE_FAR_WITHIN) != 0u;
}

// Whether something that glows is close to one, by the same.
fn probe_far_is_close(first: u32) -> bool {
    return (first & PROBE_FAR_LIT_CLOSE) != 0u;
}

// How many rays it gets, `most` having those of such a one and above them those of the others, in the picture `turn` tells.
// Seen from indoors it is one: the pass took as long as the place that sent eight, each after the other, however few places there were.
// Close to something that glows it is one too, once it has any: it asks the glow with each of them.
fn probe_far_rays(first: u32, most: u32, turn: u32) -> u32 {
    let known = select(most >> 16u, 1u, probe_far_is_close(first));
    let rays = select(known, most & 0xffffu, (first & PROBE_FAR_FIRST) != 0u);
    return select(rays, 1u, probe_far_within(first) && (turn & PROBE_FAR_STILL) == 0u);
}

// What a texel's rays have found has beside it how many they were, and for how many pictures it is known, fewer than this: no turn is
// longer (`probe_far_share_of`).
const PROBE_FAR_AGES: u32 = 32u;

// As one number that a half float holds whole, up to 2,048. A window's texel sends at most eight rays for each of the four pictures since it
// last asked, and one in a still picture sixty-four at once, which nobody keeps.
fn probe_far_said(rays: u32, age: u32) -> f32 {
    return f32(rays * PROBE_FAR_AGES + min(age, PROBE_FAR_AGES - 1u));
}

// The same a picture later. ⚠ What is older than an age can tell is no find any more: one that had just come into view took what was found
// minutes ago, by a lamp that had gone out since.
fn probe_far_later(said: u32) -> f32 {
    let age = said % PROBE_FAR_AGES + 1u;
    return probe_far_said(select(0u, said / PROBE_FAR_AGES, age < PROBE_FAR_AGES), age);
}

// How many pictures ago one on the list has sent its last ones, up to sixteen: as the signs of the light of its mirror, in its last
// two words, which is never less than nothing.
fn probe_far_since(first: vec4<u32>) -> u32 {
    return (((first.z >> 15u) & 1u) | ((first.z >> 30u) & 2u) | ((first.w >> 13u) & 4u) | ((first.w >> 28u) & 8u)) + 1u;
}

fn probe_far_with_since(mirror: vec2<u32>, since: u32) -> vec2<u32> {
    let age = clamp(since, 1u, 16u) - 1u;
    return (mirror & vec2<u32>(0x7fff7fffu)) | vec2<u32>(((age & 1u) << 15u) | ((age & 2u) << 30u), ((age & 4u) << 13u) | ((age & 8u) << 28u));
}

// Which of the sixty-four a texel is, so that those beside each other have numbers far apart.
fn probe_far_number(cell: vec2<u32>) -> u32 {
    let x = cell.x & 7u;
    let y = (cell.x ^ cell.y) & 7u;
    // Its bits by turns, the last first.
    return ((y & 1u) << 5u) | ((x & 1u) << 4u) | ((y & 2u) << 2u) | ((x & 2u) << 1u) | ((y & 4u) >> 1u) | ((x & 4u) >> 2u);
}

// In one of how many pictures it has its turn, if the others have theirs in one of `share`. Seen from indoors half as often, and
// close to something that glows in every other one at most: each of its rays finds it, and such places are much of the picture. In
// the upper half of `share` it is said for those that aren't known for long, and in the byte above the first after how many pictures a
// texel asks again.
fn probe_far_share_of(first: u32, share: u32, turn: u32) -> u32 {
    let known = select(share & 0xffu, share >> 16u, (first & PROBE_FAR_YOUNG) != 0u);
    if ((turn & PROBE_FAR_STILL) != 0u) {
        return known;
    }
    return select(known << u32(probe_far_within(first)), max(known, 2u), probe_far_is_close(first));
}

// For how many pictures one on the list has rays to send now, in x, and the number of the last of them in y. If every texel asked
// in every picture each would have its turn in one of `share`, those of a block of sixteen by sixteen together: what eight by
// eight of them find then is gathered at once, and in the other pictures nothing is. One that nobody has seen yet has nothing to
// show until then, and has its rays at once.
// ⚠ One that asks sends those that have become due since it last did, the very same, and none of them twice. A chimney far away
// whose light still changed asked in three pictures of four, had the same ray each time and counted it three times: it had found
// nothing, and the chimney went black.
fn probe_far_due(cell: vec2<u32>, first: vec4<u32>, shares: u32, turn: u32) -> vec2<u32> {
    let share = probe_far_share_of(first.x, shares, turn);
    let now = turn & ~PROBE_FAR_STILL;
    if ((first.x & PROBE_FAR_FIRST) != 0u) {
        return vec2<u32>(1u, now / share);
    }
    let own = i32(now) - i32(probe_far_number(cell >> vec2<u32>(4u)) & (share - 1u));
    // It may not have been on the list for a while.
    let since = i32(min(probe_far_since(first), max((shares >> 8u) & 0xffu, share)));
    let turns = firstTrailingBit(share);
    let last = own >> turns;
    return vec2<u32>(u32(last - max((own - since) >> turns, -1)), u32(max(last, 0)));
}

// Light is never below nothing: its three signs say how much of it is left without a lucky find, by how many halvings.
fn probe_far_with_left(light: vec3<f32>, left: f32) -> vec3<f32> {
    let halvings = u32(clamp(0.5 - log2(max(left, 1.0e-6)), 0.0, 7.0));
    // Nothing has no sign that is sure to come through.
    return select(light, -max(light, vec3<f32>(6.2e-5)), (vec3<u32>(halvings) & vec3<u32>(1u, 2u, 4u)) != vec3<u32>(0u));
}

fn probe_far_left(light: vec3<f32>) -> f32 {
    return exp2(-dot(select(vec3<f32>(0.0), vec3<f32>(1.0, 2.0, 4.0), light < vec3<f32>(0.0)), vec3<f32>(1.0)));
}

// Where in the picture before that is, `there` from its eye, in texels. .z is 0 where it wasn't in it.
fn probe_far_seen(there: vec3<f32>) -> vec3<f32> {
    let seen = probe_far_view.before.view_proj * vec4<f32>(there, 1.0);
    if (probe_far_view.moved.w >= 1.0 || seen.w <= 0.0 || any(abs(seen.xy) > vec2<f32>(seen.w * 1.02))) {
        return vec3<f32>(0.0);
    }
    let screen = probe_far_view.before.screen;
    return vec3<f32>(((seen.xy / seen.w * vec2<f32>(0.5, -0.5) + 0.5) * screen.xy - 0.5) / probe_far_view.before.depths.z, 1.0);
}

// Who comes so many metres in one picture has leapt.
const PROBE_FAR_LEAPT: f32 = 2.0;

// Whether nothing looks around itself in this picture near `cell`, whose place is so far from the eye: nearer than the wide grids one of
// four groups of eight by eight does, and the others rest. A graphics card waits for a whole group as long as for the one in it that
// sends a ray. Not where nothing is known yet: at the edge of a picture that turns, or after a leap.
fn probe_far_rests(cell: vec2<u32>, place: vec3<f32>) -> bool {
    // A picture alone has no other one in which the rest of them look.
    if (probe_far_view.now.z > 1u || probe_far_past(PROBE_FAR_WIDE_STEP, contact.eye.xyz + place) > 0.0) {
        return false;
    }
    let way = probe_far_view.moved.xyz;
    if (dot(way, way) > PROBE_FAR_LEAPT * PROBE_FAR_LEAPT || probe_far_seen(place + way).z == 0.0) {
        return false;
    }
    let turn = probe_far_view.now.x;
    return ((turn ^ (turn >> 2u) ^ (cell.x >> 3u)) & 1u) != 0u || (((turn >> 1u) ^ (turn >> 3u) ^ (cell.y >> 3u)) & 1u) != 0u;
}

// How many pictures ago it had its last turn (`probe_far_due`), and after how many it has one.
fn probe_far_since_turn(cell: vec2<u32>, first: vec4<u32>, shares: u32, turn: u32) -> vec2<u32> {
    let share = probe_far_share_of(first.x, shares, turn);
    let own = (turn & ~PROBE_FAR_STILL) - (probe_far_number(cell >> vec2<u32>(4u)) & (share - 1u));
    return select(vec2<u32>(own & (share - 1u), share), vec2<u32>(0u), (first.x & PROBE_FAR_FIRST) != 0u);
}
