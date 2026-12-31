// How the light probes learn (docs/RENDERING.md -> "Bounced light"). A frame
// gives some probes rays: each lands on a surface and brings back the light that
// surface sends on, from the sun and the lamps by a shadow ray, and from all
// around by what the probes themselves knew before. So light bounces once more
// with every round, for the price of one bounce.
//
// Concatenated after `scene_uniforms.wgsl`, `environment.wgsl`,
// `trace_scene.wgsl` (bind group 1) and `light_probes.wgsl`; run by
// `gpu/light_probes.zig`, in the order of the entry points here. Probes learn in
// pairs, side by side, because two share a picture of distances.

struct ProbeFrame {
    // Groups of 64 rays each probe of this round gets.
    groups_each: u32,
    // 1 while nothing new is shown.
    waits: u32,
    // 1 until what is new all of a sudden has come in as well.
    rises: u32,
    spare_c: u32,
    // The number of each level's lowest probe a frame ago; .w 1 when there was none.
    before: array<vec4<f32>, 5>,
};

struct ProbePair {
    // The first probe's number in the endless grid. The second is the next in x.
    number: vec3<i32>,
    level: u32,
    // Rounds since something near it is another shape: see `low`.
    sights: f32,
    // Which rays: a new number is new directions.
    turn: u32,
    // PROBE_NEW, PROBE_MOVES, PROBE_STILL, PROBE_SURE, PROBE_QUIET.
    flags: u32,
    // Rounds of what it knows of light that still count, at most.
    rounds: f32,
    // Where that something is, in steps, as the probes are numbered. Of what a probe knows
    // in that direction no more than `sights` rounds still count.
    low: vec3<f32>,
    // The same of what was another shape before that, somewhere else: what is between the two is as it was.
    sights_before: f32,
    high: vec3<f32>,
    // Seconds of the scene since its last round.
    passed: f32,
    low_before: vec3<f32>,
    spare_low_before: u32,
    high_before: vec3<f32>,
    spare_high_before: u32,
};

// It knows nothing yet.
const PROBE_NEW: u32 = 1u;
// It may still look for a better place.
const PROBE_MOVES: u32 = 2u;
// Nothing changes while it learns: a picture that waits for its light.
const PROBE_STILL: u32 = 4u;
// Nothing has changed around it for so long that one round alone proves nothing.
const PROBE_SURE: u32 = 8u;
// Something changed around it a moment ago, and has come to a stop.
const PROBE_QUIET: u32 = 16u;
// What stands near is another shape: its rays begin at its own point of the grid, and it
// stands there again if that is free.
const PROBE_ASKS: u32 = 32u;
// Something near it has changed all of a sudden: it learns anew, and what it knew stays
// shown. Some rounds later it finds out whether its light is another one.
const PROBE_RENEWS: u32 = 64u;
const PROBE_DECIDES: u32 = 128u;
// It learns anew before it found out: what it knew before the first time still counts. And
// what is shown isn't yet what it knew: the new light is taken for another one.
const PROBE_AGAIN: u32 = 256u;
const PROBE_LOST: u32 = 512u;
// What it decides about is a sun or a sky that leapt: all light is another one.
const PROBE_LEAPT: u32 = 1024u;
// It moves because something near the pair is another shape, not because it is new.
const PROBE_ASKED: u32 = 2048u;
// Something large near the pair is another shape since a moment ago, a hole or a door: the light
// it lets in is there at once.
const PROBE_OPENS: u32 = 4096u;
// Nothing has changed around it since long ago: what it knows stays, whatever one round says.
const PROBE_KEEPS: u32 = 8192u;
// And it has had all its rounds since: there is nothing left to find out.
const PROBE_LATE: u32 = 16384u;
// Somebody has just stopped beside it or set off again, and it has heard of no other light since. For so long all that
// this changes comes slowly. Elsewhere, as in a room that is new, nobody would see it, and what is wrong has to go.
const PROBE_GENTLY: u32 = 32768u;
// It learns anew because a lamp, the sun or the sky is another one, not because of what set off or came to stand.
const PROBE_RELIT: u32 = 65536u;
// Something large came near the pair bit by bit and stands now, as a door does that has swung open or shut: how much
// they say changes bit by bit as well.
const PROBE_STOPS: u32 = 131072u;

struct ProbePlace {
    // Off its point of the grid, in steps.
    offset: vec3<f32>,
    // Rounds of distances that count, 0 when it knows nothing. Below 0 it stands
    // inside something.
    sights: f32,
    // The light from everywhere on average, and in `way` where more of it comes from.
    color: vec3<f32>,
    // Rounds of light that count, this one among them. Below 0 this one doesn't:
    // something passes over the probe.
    age: f32,
    way: vec3<f32>,
    // 1 when it is somewhere else from the next round on. Below zero: how much of what it sees somebody close by has
    // hidden of late (`PROBE_RECALL`).
    leaves: f32,
    // How far the last rounds have been off those two, all to the same side, over
    // how far one is off as a rule.
    drift_color: vec3<f32>,
    // Rounds it has had since it began anew, 100 at most, and from PROBE_COVERED on since
    // something that moves stood over it.
    began: f32,
    drift_way: vec3<f32>,
    // Its last rays began at its own point of the grid, where it can't stand.
    elsewhere: f32,
    // To which side the last dozens of rounds were off, from -1 to 1 for each colour.
    lean: vec3<f32>,
    // How much of what those around it know is shown by now, when it has just begun, or
    // how bright what they show is while nothing new is shown.
    part: f32,
    // How far one group's idea of the light is off, squared, on average: of each
    // colour, and in w of where more of it comes from.
    varies: vec4<f32>,
    // Its color, its way, its age and how far off a group was when it
    // began to learn anew.
    old_color: vec3<f32>,
    old_age: f32,
    old_way: vec3<f32>,
    // How much it says to surfaces beside others that see them: `PROBE_ROOM`.
    says: f32,
    old_varies: vec4<f32>,
    // Where surfaces take it to stand: on its way to `offset`, as its distances are on theirs.
    shown: vec3<f32>,
    // 1 where something on its way was over it in its last round. Below zero: it got out of the way of somebody who
    // stays (`PROBE_OUT_OF_WAY`).
    covered: f32,
};

// What a ray brought back.
struct ProbeRay {
    light: vec3<f32>,
    // How many evenly spread rays it stands for.
    weight: f32,
    // It asked something that glows for its light, and tells of nothing else.
    asks: bool,
    // Metres to where it landed: PROBE_SKY in the sky, below 0 on the back of
    // something closed.
    away: f32,
    along: vec3<f32>,
    // Which way the surface faces there.
    face: vec3<f32>,
    // It landed on something that moves.
    moves: bool,
    // Much of its light is what the thing there throws itself.
    glows: bool,
    // The thing there is on its way (`TRACE_GOES`).
    goes: bool,
};

// Farther than anything a ray lands on, and a number half as many bits hold.
const PROBE_SKY: f32 = 60000.0;

@group(0) @binding(20) var<uniform> probe_frame: ProbeFrame;
@group(0) @binding(21) var<storage, read> probe_work: array<ProbePair>;
@group(0) @binding(22) var<storage, read_write> probe_rays: array<vec4<u32>>;
// What the probes at work knew: a texture can't be read and written at once.
@group(0) @binding(23) var<storage, read_write> probe_memory: array<vec2<u32>>;
@group(0) @binding(24) var<storage, read_write> probe_places: array<ProbePlace>;
// Where each probe's light came from: 64 squares of all directions, two a word.
@group(0) @binding(25) var<storage, read_write> probe_guides: array<u32>;
@group(0) @binding(26) var probe_texture: texture_storage_2d<rgba16float, write>;
// The light as it was learned, before it is shown (`light_probe_show.wgsl`).
@group(0) @binding(17) var probe_known: texture_2d<f32>;
@group(0) @binding(27) var probe_learns: texture_storage_2d<rgba16float, write>;

const PROBE_PI: f32 = 3.14159265359;
const PROBE_GROUP: u32 = 64u;
const PROBE_SQUARES: u32 = 64u;
// Behind the squares of a probe in `probe_guides`, for each lamp by its number and first for the suns together: how much of its light gets to where
// the probe's rays end, on average, and how much would if nothing threw a shadow (`probe_arrives`). Two numbers of 16 bits, 1 for `PROBE_LAMPS_MOST`.
const PROBE_GUIDE_LAMPS: u32 = PROBE_SQUARES / 2u;
const PROBE_GUIDE: u32 = PROBE_GUIDE_LAMPS + LAMP_NUMBERS;
// `probe_memory` of a pair: two pictures of light, two of light in a narrow
// cone, then the one of distances.
const PROBE_MEMORY: u32 = 421u;
const PROBE_MEMORY_SHINE: u32 = 98u;
const PROBE_MEMORY_REACH: u32 = 196u;
// The share of the rays that go where light came from before.
const PROBE_LED: f32 = 0.5;
// The share of them that ask what glows for its light, where something does.
const PROBE_ASKING: f32 = 0.125;
// Rays in one of its squares after which half of what is known about that one is new: as many as the probe
// is old in rounds, and so many at least and at most.
const PROBE_GUIDED: vec2<f32> = vec2<f32>(4.0, 64.0);
// The nearest a surface counts, in steps of the grid.
const PROBE_NEAREST: f32 = 0.05;
// How narrow a cone of rays a texel of distance is made from.
const PROBE_CONE: f32 = 100.0;
// Three directions whose volume is no larger than this lie in one plane, and no wall goes through what they know. Of the 225 texels of a
// probe's distances those are number 6 and 8, counted from 0, of the first and of the last row, next to straight along z: there it is 0, and
// divided by it the spread was no number. Of all others it is 0.0058 at least.
const PROBE_SPANS: f32 = 0.001;
// How blurred the sky is a ray reads: one of a few dozen stands for a wide cone.
const PROBE_SKY_BLUR: f32 = 0.35;
// The most lamps a ray's end chooses between.
const PROBE_LAMPS: u32 = 24u;
// Nothing sends on more of the light it gets.
const PROBE_WHITEST: f32 = 0.95;
// What a surface's shine takes from its colour and what it sends on itself, on
// average over all directions. 0: surfaces have none.
override PROBE_SHINE: f32 = 1.0;
// The age of a probe in rounds: once its light has changed for sure and a lot,
// once it keeps changing a little, and at most.
const PROBE_LEAP: f32 = 0.7;
const PROBE_TURN: f32 = 40.0;
const PROBE_OLDEST: f32 = 240.0;
// The same of what it knows of distances, and what is left of that when things
// around it are others.
const PROBE_LONGEST: f32 = 127.0;
// But where nothing is another shape so many rounds count: only every third has a ray that looks along one texel, so of 127 a
// single ray was a fortieth. Beside the rim of a crate that was two centimetres, and the wall under it jumped.
const PROBE_LASTING: f32 = 511.0;
const PROBE_FEW: f32 = 1.0;
// From so many rounds on the ones of a probe that keeps all it knows count alike: the light got around
// long ago, and what is left is chance, least in a plain mean.
const PROBE_ALIKE: f32 = 105.0;
// The same of a still's, which learns until it is drawn once. By then the light has got around in it too.
const PROBE_ALIKE_STILL: f32 = 48.0;
// How far beside its middle a texel of distances still sees something, as a part of how
// far off that is.
const PROBE_ASIDE: f32 = 0.3;
// Rounds in which a probe that was nowhere before is shown as it is.
const PROBE_YOUNG: f32 = 3.0;
// Rounds until one that is new to the grid shows all it knows, where that is more than the next grid has there.
const PROBE_GROWN: f32 = 96.0;
// Or before that, once it is sure of it: how much what may be off of its light counts.
const PROBE_UNSURE: f32 = 3.0;
// And how many one of the next grid has had that counts for that, if it does not grow itself.
const PROBE_KNOWS: f32 = 48.0;
// How many rounds of a probe that began anew count at most when its light is what it was:
// what is a little off is soon mended.
const PROBE_KEPT: f32 = 30.0;
// How fast a probe notices that its rounds are off to one side, and how fast that
// this goes on and on.
const PROBE_DRIFT: f32 = 0.2;
const PROBE_LEAN: f32 = 0.0625;
// How far it leans when so many of a probe's rounds agree that its light is another one, though nobody told
// it so: where a white room was closed the last light goes from wall to wall for a second or two. One round
// is a sixteenth of that at most, whatever its rays met. And how many rounds then count at least.
const PROBE_AGREE: vec2<f32> = vec2<f32>(0.5, 0.85);
const PROBE_AGREED: f32 = 8.0;
// One that somebody stood on has the light from before they came, and one that is pushed off
// them, or goes back where it stood, that of another place. All at once the new would be a flash
// beside them: for so many rounds it takes up at most so much of it, and then ever more, twice as
// much after every eight. Were it let go at once, what is left by then would be the flash.
const PROBE_COVERED: f32 = 200.0;
const PROBE_EASES: f32 = 39.0;
const PROBE_FREE: f32 = 67.0;
const PROBE_EASILY: f32 = 0.09;
// And how much a distance may be off on its way there, for one that had to move, as a part of how near it is.
const PROBE_DOUBTS: f32 = 0.3;
// And how many times as near as before the leaf of a door that has stopped is after a round, at most.
const PROBE_NEARS: f32 = 1.12;
// The side of a door's frame lies right behind the leaf, and loses the light from outside as soon as the leaf is a little nearer
// to a probe than that side: within a picture. So a probe takes no more than so much of it a round for the first of so many
// rounds, unless the leaf is so many times as near as what was there. And it is as sure of the leaf as this, as a part of how
// near it is, or it would say less to all that lies there.
const PROBE_SHUTS: f32 = 0.02;
const PROBE_SHUTS_FOR: vec2<f32> = vec2<f32>(10.0, 17.0);
const PROBE_SHUTS_NEARER: vec2<f32> = vec2<f32>(1.5, 2.5);
const PROBE_LEAF_SURE: f32 = 0.06;
// Rounds a probe learns with much weight on the new, so that light gets around.
const PROBE_QUICK: f32 = 16.0;
// How near a surface a probe may stand, and how far from its point, in steps.
const PROBE_CLEAR: f32 = 0.2;
// For so many rounds it goes all the way clear of it. A later one moves only what is still half as near, for each
// time it moves it learns anew.
const PROBE_CLEARS: f32 = 5.0;
const PROBE_ROAM: f32 = 1.0;
// Rounds between two changes that a probe asks about together.
const PROBE_AT_ONCE: f32 = 5.0;
// How much of a distance that is another one the first rounds bring beside who has stopped. Few rays look out of a
// slot, and with a tenth one of them is seen as a flicker.
const PROBE_CALMLY: f32 = 0.05;
// And by how many steps one goes at most in a round, up to as far as a surface asks. What lies behind somebody is
// hidden from the first tenth of a step on: whatever share of the way it went, a probe right beside who has stopped
// was off for it from one round to the next.
const PROBE_PACE: f32 = 0.04;
const PROBE_ASKED_AT: f32 = 2.0;
// To how much of it the say of a probe goes with each round that somebody has come to rest on, and what is as good
// as nothing. By as large a part each time: where the others have next to no say one with a hundredth has all of it.
const PROBE_FADES: f32 = 0.92;
const PROBE_SILENT: f32 = 1.0e-5;
// It has got out of the way of somebody who stands there. When they go they are still over its place as it hears of
// it, and of one who moved a little it hears nothing: so in one of so many rounds it looks.
const PROBE_OUT_OF_WAY: f32 = -1.0;
const PROBE_LOOKS: u32 = 16u;
// For so many seconds a probe remembers the light behind somebody close by: all of it where they are no farther than
// the first of so many metres, none from the second on.
const PROBE_RECALL: f32 = 3.0;
const PROBE_THROUGH: vec2<f32> = vec2<f32>(1.0, 3.0);
// How many times its view they would have hidden of late where a lamp went out or another came: what it remembers is no
// light any more, and it is a few seconds until it counts again.
const PROBE_FORGETS: f32 = 4.0;
// How much farther than it is each step of room beyond it makes a side.
const PROBE_NICHE: f32 = 0.5;
// And how much more it says at most with each round that they have been gone.
const PROBE_RISES: f32 = 1.14;
// How near something has to change for one that found no way out to look for it again.
const PROBE_STUCK: f32 = 0.5;
// How far from its point one gets out of what it stands inside, and how far past
// the side it leaves it by: `PROBE_CLEAR` then moves it on, or to the middle of a gap.
// A surface asks from a quarter of a step in front of it, so of those behind it that is
// all that have a say.
const PROBE_OUT: f32 = 0.8;
const PROBE_SQUEEZE: f32 = 0.06;
// How much farther a way out counts that leads down, for what stands on a floor has
// only the probes in the floor under it, and one that leads back to where it came from. That one counts as no shorter than PROBE_CLEAR: with a
// face of a narrow gap just before it, back was the shortest way however often that was counted, and it never got out into the gap.
const PROBE_SINK: f32 = 0.6;
const PROBE_BACK: f32 = 3.0;
// How straight a ray has to go at what it met to say how far off the plane of that is (`probe_off`): the place before the probe lies
// on the thing then.
const PROBE_STRAIGHT: f32 = 0.7;
// Where one stands exactly on a face, as in a wall right at the height of the ceiling, rounding says which side of that it is on. What is less
// than this many metres away counts as PROBE_TOUCHED steps, two such faces the lower one first: what begins there it doesn't know.
const PROBE_TOUCHES: f32 = 1.0e-4;
const PROBE_TOUCHED: f32 = 0.15;
// Halfway through a wall both sides are as near. By so much sooner it leaves by the one that lies this way, and all of a row by the same:
// a ray's face and length are kept to within a hundredth.
const PROBE_EITHER: vec3<f32> = vec3<f32>(0.02, 0.07, 0.04);
// How much room a probe needs, in steps, from one side to the other, to speak for all it
// sees. In a narrower gap, as under a ball on the floor, it says less, down to PROBE_LEAST:
// a hand's breadth out of there it is not as dark. Where no other sees, it still counts.
const PROBE_ROOM: f32 = 0.4;
const PROBE_LEAST: f32 = 0.02;
// How much nearer to its own point of the grid a place has to be, in steps, for a probe
// that stands well to go there.
const PROBE_NEARER: f32 = 0.1;

// The place in the buffers of the probe kept in `slot`.
fn probe_index(slot: vec3<f32>, level: u32) -> u32 {
    let size = env.probe_size.xyz;
    return u32(slot.x + size.x * (slot.y + size.y * (slot.z + size.z * f32(level))) + 0.5);
}

// Lane by lane: Metal has no sum of a whole `vec3<i32>` that lies in a structure.
fn probe_number(pair: ProbePair, second: u32) -> vec3<f32> {
    return vec3<f32>(f32(pair.number.x + i32(second)), f32(pair.number.y), f32(pair.number.z));
}

// Three numbers from 0 to 1 that are a probe's own and spread evenly over its rounds.
fn probe_chances(number: vec3<f32>, level: u32, turn: u32) -> vec3<f32> {
    let whole = vec3<u32>(vec3<i32>(number));
    let own = probe_hash(whole.x + probe_hash(whole.y + probe_hash(whole.z + probe_hash(level))));
    let start = vec3<f32>(vec3<u32>(own, probe_hash(own), probe_hash(own + 1u)) >> vec3<u32>(8u)) / 16777216.0;
    return fract(start + f32(turn % 4096u) * vec3<f32>(0.8191725, 0.6710436, 0.5497005));
}

// ─── The probes the camera left behind ─────────────────────────────────────

@compute @workgroup_size(64)
fn forget_probes(@builtin(global_invocation_id) id: vec3<u32>) {
    let size = vec3<u32>(env.probe_size.xyz);
    let level = id.x / (size.x * size.y * size.z);
    if (level >= u32(env.probe_size.w)) {
        return;
    }
    let slot = vec3<f32>(vec3<u32>(id.x % size.x, id.x / size.x % size.y, id.x / (size.x * size.y) % size.z));
    let low = env.probe_levels[level].xyz;
    let number = low + probe_slot(slot - low);
    let before = probe_frame.before[level];
    if (before.w == 0.0 && all(number >= before.xyz) && all(number < before.xyz + env.probe_size.xyz)) {
        return;
    }
    probe_places[id.x] = ProbePlace(vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec4<f32>(0.0), vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec4<f32>(0.0), vec3<f32>(0.0), 0.0);
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, level)), vec4<f32>(0.0));
    textureStore(probe_learns, probe_known_mean(slot, level), vec4<f32>(0.0));
    // Its pictures too: rays read them before it has learned anything, and in a still they had its light of the still before.
    for (var texel = 0; texel < 98; texel++) {
        let below = vec2<i32>(texel % 7, texel / 7 % 7 + texel / 49 * i32(probe_shine_below()));
        textureStore(probe_learns, probe_known_corner(slot, level) + below, vec4<f32>(0.0));
    }
    for (var word = 0u; word < PROBE_GUIDE; word++) {
        probe_guides[id.x * PROBE_GUIDE + word] = 0u;
    }
}

// ─── What the probes at work knew ──────────────────────────────────────────

// How sure a probe that learned anew is that its light is another one than it was: how
// far off what it was it is, over how far off so few rays are by themselves. After a sun
// that leapt nothing is as it was, and it goes by which of the two is likely nearer.
fn probe_is_new(place: ProbePlace, leapt: bool) -> f32 {
    if (place.old_age <= 0.0) {
        return 1.0;
    }
    let more = max(max(place.color, place.old_color), vec3<f32>(1.0e-6));
    let brightest = max(max(more.r, more.g), more.b);
    let bright = max(max(probe_brightness(place.color), probe_brightness(place.old_color)), 1.0e-6);
    // Its rounds count 1, then four over their number and three more: how far off they are
    // together, over how far one is.
    let rounds = 0.6 + 0.4 / max(abs(place.age), 1.0);
    let usual = max(rounds * sqrt(max(place.varies, 0.5 * place.old_varies) / f32(probe_frame.groups_each)), 0.01 * vec4<f32>(max(more, vec3<f32>(0.1 * brightest)), bright));
    let off = vec4<f32>(abs(place.color - place.old_color), length(place.way - place.old_way)) / usual;
    let most = max(max(off.x, off.y), max(off.z, off.w));
    return select(smoothstep(1.0, 3.0, most), saturate(1.0 - 1.0 / max(most * most, 1.0e-6)), leapt);
}

// Where the first texel of a probe's light is in `probe_known`, and its mean.
fn probe_known_corner(slot: vec3<f32>, level: u32) -> vec2<i32> {
    return vec2<i32>(probe_light_corner(slot, level) - vec2<f32>(0.0, probe_light_top()));
}

fn probe_known_mean(slot: vec3<f32>, level: u32) -> vec2<i32> {
    return vec2<i32>(vec2<f32>(slot.x + env.probe_size.x * slot.y, 2.0 * probe_shine_below() + slot.z + env.probe_size.z * f32(level)));
}

// What the rays have for `probe_lit`.
fn probe_lit_known(at: vec2<f32>) -> vec4<f32> {
    let texel = at / env.probe_flags.yz - vec2<f32>(0.0, probe_light_top());
    return textureSampleLevel(probe_known, env_sampler, texel / vec2<f32>(textureDimensions(probe_known)), 0.0);
}

// What a probe knows of the light that comes along `along`.
fn probe_knew(slot: vec3<f32>, level: u32, along: vec3<f32>) -> vec3<f32> {
    let at = probe_light_corner(slot, level) + vec2<f32>(0.0, probe_shine_below()) + probe_inside(probe_fold(along), PROBE_LIGHT_TEXELS);
    return probe_lit_known(at * env.probe_flags.yz).rgb;
}

// A new probe's place in the pictures still holds what another knew: nothing of
// that may stay, not even as a last digit.
fn probe_kept(pair: ProbePair, known: vec4<f32>) -> vec2<u32> {
    let kept = select(known, vec4<f32>(0.0), (pair.flags & PROBE_NEW) != 0u);
    return vec2<u32>(pack2x16float(kept.xy), pack2x16float(kept.zw));
}

// How much of the light that the probes around number `number` know is shown by now: the
// nearest of them, along the grid's lines, that have been there for a while. While nothing
// new is shown, how bright what they show is: what they know is another light already.
fn probe_part(number: vec3<f32>, level: u32) -> f32 {
    let low = env.probe_levels[level].xyz;
    var shown = 0.0;
    var known = 0.0;
    var count = 0.0;
    for (var away = 1.0; away < 4.0 && count == 0.0; away += 1.0) {
        for (var way = 0u; way < 6u; way++) {
            let along = select(vec3<f32>(0.0), vec3<f32>(away), vec3<u32>(way % 3u) == vec3<u32>(0u, 1u, 2u));
            let there = number + select(-along, along, way < 3u);
            if (any(there < low) || any(there >= low + env.probe_size.xyz)) {
                continue;
            }
            let slot = probe_slot(there);
            let learned = textureLoad(probe_known, probe_known_mean(slot, level), 0);
            let stands = textureLoad(env_brdf_lut, vec2<i32>(probe_state_texel(slot, level)), 0).w;
            if (stands <= 0.0 || learned.a <= 0.0) {
                continue;
            }
            shown += probe_brightness(textureLoad(env_brdf_lut, vec2<i32>(probe_mean_texel(slot, level)), 0).rgb) + 1.0e-5;
            known += probe_brightness(learned.rgb) + 1.0e-5;
            count += 1.0;
        }
    }
    if (probe_frame.waits != 0u) {
        return shown / max(count, 1.0);
    }
    return select(1.0, clamp(shown / max(known, 1.0e-6), 0.0, 16.0), count > 0.0);
}

// How bright what the next grid shows around number `number` of `level` is. That one has long been there, or grows
// itself and shows little that is chance. Below 0 where it knows nothing.
fn probe_usual(number: vec3<f32>, level: u32) -> f32 {
    let next = level + 1u;
    if (next >= u32(env.probe_size.w)) {
        return -1.0;
    }
    let low = env.probe_levels[next].xyz;
    let asks = (number + PROBE_SHIFT) * 0.5 - PROBE_SHIFT;
    var sum = vec2<f32>(0.0);
    for (var corner = 0u; corner < 8u; corner++) {
        let there = floor(asks) + vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
        if (any(there < low) || any(there >= low + env.probe_size.xyz)) {
            continue;
        }
        let slot = probe_slot(there);
        let stands = textureLoad(env_brdf_lut, vec2<i32>(probe_state_texel(slot, next)), 0).w;
        let known = textureLoad(probe_known, probe_known_mean(slot, next), 0).a;
        if (stands <= 0.0 || (known <= PROBE_KNOWS && known > -32.0)) {
            continue;
        }
        let between = 1.0 - abs(there - asks);
        sum += vec2<f32>(probe_brightness(textureLoad(env_brdf_lut, vec2<i32>(probe_mean_texel(slot, next)), 0).rgb), 1.0) * (between.x * between.y * between.z);
    }
    return select(-1.0, sum.x / max(sum.y, 1.0e-6), sum.y > 0.1);
}

// So many rounds the light of the next grid counts for that a probe begins with.
const PROBE_BORROWS: f32 = 40.0;

// Whether one begins from nothing in this round, as `judge_probes` has it. One that has long been there and gets out of somebody's
// way goes on from its own light.
fn probe_begins(at: u32, pair: ProbePair) -> bool {
    return (pair.flags & PROBE_NEW) != 0u || probe_places[at].sights <= 0.0 || probe_places[at].says == PROBE_SILENT
        || (probe_places[at].leaves > 0.0 && probe_places[at].began < PROBE_COVERED);
}

// One of the next grid's eight probes around number `number` of `level`: where it is kept, and in w how much it counts there.
// One behind a wall has another room's light.
fn probe_lends(number: vec3<f32>, offset: vec3<f32>, level: u32, corner: u32) -> vec4<f32> {
    let next = level + 1u;
    let low = env.probe_levels[next].xyz;
    let asks = (number + offset + PROBE_SHIFT) * 0.5 - PROBE_SHIFT;
    let there = floor(asks) + vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
    if (any(there < low) || any(there >= low + env.probe_size.xyz)) {
        return vec4<f32>(0.0);
    }
    let slot = probe_slot(there);
    let known = textureLoad(probe_known, probe_known_mean(slot, next), 0).a;
    let one = probe_near(probe_slot(floor(asks)) + fract(asks), corner, f32(next));
    if (one.state.w <= 0.0 || (known <= PROBE_KNOWS && known > -32.0)) {
        return vec4<f32>(slot, 0.0);
    }
    let between = 1.0 - abs(one.aside);
    return vec4<f32>(slot, between.x * between.y * between.z * probe_near_sees(one, -(one.aside + one.state.xyz), env.probe_levels[next].w).y);
}

// How sure one is that is new to the grid: how far off all its rounds may be together, over what they say. Between lit
// walls its rays soon agree. One that met a lit room once is not sure of it. While new light comes in none is: it would
// show that before the others do.
fn probe_sure(place: ProbePlace) -> f32 {
    if (probe_frame.rises != 0u) {
        return 0.0;
    }
    let off = sqrt(place.varies.rgb / f32(probe_frame.groups_each) / max(abs(place.age), 1.0));
    return saturate(1.0 - PROBE_UNSURE * probe_brightness(off) / max(probe_brightness(place.color), 1.0e-6));
}

@compute @workgroup_size(7, 7)
fn remember_light(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    if (all(texel.xy < vec2<u32>(2u, 1u))) {
        let number = probe_number(pair, texel.x);
        let at = probe_index(probe_slot(number), pair.level);
        let grows = (pair.flags & PROBE_NEW) != 0u || (probe_places[at].part < 0.0 && pair.sights < PROBE_GROWN);
        let usual = select(-1.0, probe_usual(number, pair.level), grows);
        probe_places[at].part = select(probe_part(number, pair.level), -usual - 1.0e-6, usual >= 0.0);
    }
    // One that knows nothing begins with the light of the next grid: what a few rays find is chance for the most part, and somebody in
    // the middle of a room, where nothing was to light before they came, had its colour from one picture to the next.
    var lends: array<vec4<f32>, 16>;
    var lent = vec2<f32>(0.0);
    for (var second = 0u; second < 2u; second++) {
        let number = probe_number(pair, second);
        let at = probe_index(probe_slot(number), pair.level);
        if (pair.level + 1u >= u32(env.probe_size.w) || !probe_begins(at, pair)) {
            continue;
        }
        var counts = 0.0;
        for (var corner = 0u; corner < 8u; corner++) {
            let one = probe_lends(number, probe_places[at].offset, pair.level, corner);
            lends[second * 8u + corner] = one;
            counts += one.w;
        }
        counts = select(counts, 0.0, counts < 0.1);
        lent += select(vec2<f32>(counts, 0.0), vec2<f32>(0.0, counts), second != 0u);
        if (all(texel.xy == vec2<u32>(second, 0u))) {
            var color = vec3<f32>(0.0);
            var rounds = 0.0;
            // While light that is new all of a sudden comes in, the next grid may still have that before it.
            let most = select(PROBE_BORROWS, 1.0, probe_frame.rises != 0u);
            for (var corner = 0u; corner < 8u; corner++) {
                let one = lends[second * 8u + corner];
                if (one.w > 0.0) {
                    color += textureLoad(probe_known, probe_known_mean(one.xyz, pair.level + 1u), 0).rgb * one.w;
                    rounds += min(abs(probe_places[probe_index(one.xyz, pair.level + 1u)].age), most) * one.w;
                }
            }
            // `judge_probes` takes it from there, and that it is lent.
            probe_places[at].old_age = 0.0;
            if (counts > 0.0) {
                probe_places[at].color = color / counts;
                probe_places[at].old_age = -max(rounds, 1.0);
            }
        }
    }
    for (var picture = 0u; picture < 4u; picture++) {
        let slot = probe_slot(probe_number(pair, picture % 2u));
        let corner = probe_known_corner(slot, pair.level) + vec2<i32>(0, i32(picture / 2u) * i32(probe_shine_below()));
        var known = textureLoad(probe_known, corner + vec2<i32>(texel.xy), 0);
        if ((pair.flags & PROBE_DECIDES) != 0u) {
            // What it was is what is shown all the while.
            let shown = textureLoad(env_brdf_lut, corner + vec2<i32>(texel.xy) + vec2<i32>(0, i32(probe_light_top())), 0);
            known = mix(shown, known, probe_is_new(probe_places[probe_index(slot, pair.level)], (pair.flags & PROBE_LEAPT) != 0u));
        }
        var kept = probe_kept(pair, known);
        if (lent[picture % 2u] > 0.0) {
            var light = vec4<f32>(0.0);
            for (var corner = 0u; corner < 8u; corner++) {
                let one = lends[picture % 2u * 8u + corner];
                if (one.w > 0.0) {
                    let from_it = probe_known_corner(one.xyz, pair.level + 1u) + vec2<i32>(texel.xy) + vec2<i32>(0, i32(picture / 2u) * i32(probe_shine_below()));
                    light += textureLoad(probe_known, from_it, 0) * one.w;
                }
            }
            light /= lent[picture % 2u];
            kept = vec2<u32>(pack2x16float(light.xy), pack2x16float(light.zw));
        }
        probe_memory[group.x * PROBE_MEMORY + picture * 49u + texel.y * 7u + texel.x] = kept;
    }
}

@compute @workgroup_size(15, 15)
fn remember_reach(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    let corner = probe_reach_corner(probe_slot(probe_number(pair, 0u)), pair.level);
    let known = textureLoad(env_brdf_lut, vec2<i32>(corner) + vec2<i32>(texel.xy), 0);
    probe_memory[group.x * PROBE_MEMORY + PROBE_MEMORY_REACH + texel.y * 15u + texel.x] = probe_kept(pair, known);
}

// ─── The rays ──────────────────────────────────────────────────────────────

// Where a probe's rays begin, in steps off its own point of the grid.
fn probe_stands(probe: u32, asks: bool) -> vec3<f32> {
    return select(probe_places[probe].offset, vec3<f32>(0.0), asks);
}

// Whether the rays of this round begin at the probe's own point, to see whether it may stand there.
fn probe_asks(pair: ProbePair, probe: u32, number: vec3<f32>) -> bool {
    let place = probe_places[probe];
    let looks = place.covered == PROBE_OUT_OF_WAY && place.began < PROBE_COVERED && pair.turn % PROBE_LOOKS == 0u;
    return looks || ((pair.flags & PROBE_ASKS) != 0u && probe_is_concerned(pair, probe, number));
}

// Whether it is on its way out of somebody's way.
fn probe_gives_way(place: ProbePlace) -> bool {
    return place.covered < 0.0 && place.began >= PROBE_COVERED;
}

// Whether it stands beside somebody and learns only its light there. Its own place and how far the walls are from it
// were right before they came and are again when they have gone: with those of the place beside them it would be past
// the plane of a wall, and what no other one sees would be another light within a few rounds.
fn probe_looks_past(place: ProbePlace, pair: ProbePair) -> bool {
    return place.covered == PROBE_OUT_OF_WAY && (pair.flags & (PROBE_OPENS | PROBE_STILL)) == 0u;
}

// Whether what it says and its distances change at the slow pace.
fn probe_is_gentle(place: ProbePlace, pair: ProbePair) -> bool {
    return (pair.flags & PROBE_GENTLY) != 0u || place.covered < 0.0;
}

// Whether what is another shape may have pushed probe number `number` off its point, or may
// push it now. The others stay as they are, and so does what they light.
fn probe_is_concerned(pair: ProbePair, probe: u32, number: vec3<f32>) -> bool {
    let place = probe_places[probe];
    // Of the two that changed the earlier one was asked about, unless they came one right after the other.
    let before = length(max(max(pair.low_before - number, number - pair.high_before), vec3<f32>(0.0)));
    let now = length(max(max(pair.low - number, number - pair.high), vec3<f32>(0.0)));
    let apart = min(now, select(before, now, pair.sights_before > pair.sights + PROBE_AT_ONCE));
    let pushed = select(length(place.offset), PROBE_STUCK, place.sights < 0.0);
    return (pair.flags & PROBE_ASKED) == 0u || apart <= pushed + PROBE_CLEAR;
}

// How bright a square of directions was.
fn probe_guide(probe: u32, square: u32) -> f32 {
    return unpack2x16float(probe_guides[probe * PROBE_GUIDE + square / 2u])[square % 2u];
}

// How much of all directions one of the flat square around `flat` is, over the
// square's own size there.
fn probe_stretch(flat: vec2<f32>) -> f32 {
    let long = length(probe_unfold(flat));
    return 1.0 / (long * long * long);
}

fn probe_square(square: u32, inside: vec2<f32>) -> vec2<f32> {
    return (vec2<f32>(vec2<u32>(square % 8u, square / 8u)) + inside) * 0.25 - 1.0;
}

struct ProbeWay {
    along: vec3<f32>,
    weight: f32,
};

// How the rays of a probe are shared out: `led` of them where light came from before, and what the squares come to as they are
// and by how bright they were.
struct ProbeLed {
    led: f32,
    even: f32,
    bright: f32,
};

fn probe_led(probe: u32) -> ProbeLed {
    var even = 0.0;
    var bright = 0.0;
    for (var square = 0u; square < PROBE_SQUARES; square++) {
        let size = probe_stretch(probe_square(square, vec2<f32>(0.5)));
        even += size;
        bright += size * probe_guide(probe, square);
    }
    return ProbeLed(select(0.0, PROBE_LED, bright > 0.0), even, bright);
}

// How likely a ray goes to a square.
fn probe_led_to(probe: u32, shares: ProbeLed, square: u32) -> f32 {
    let size = probe_stretch(probe_square(square, vec2<f32>(0.5)));
    return size * ((1.0 - shares.led) / shares.even + shares.led * probe_guide(probe, square) / max(shares.bright, 1.0e-20));
}

// How many evenly spread rays one along `flat` stands for, in a square that is so likely. The flat square has an area of 4, a
// sixty-fourth of it 1/16, and all directions 4 pi.
fn probe_stands_for(flat: vec2<f32>, chance: f32) -> f32 {
    return probe_stretch(flat) / (64.0 * PROBE_PI * chance);
}

// Ray `ray` of `rays`: half of them evenly over all directions, half where light
// came from before (after Mueller and others, "Practical Path Guiding", 2017).
fn probe_way(probe: u32, shares: ProbeLed, ray: u32, rays: u32, chances: vec3<f32>) -> ProbeWay {
    let aims = (f32(ray) + chances.x) / f32(rays);
    var before = 0.0;
    var chance = 1.0;
    var chosen = PROBE_SQUARES - 1u;
    for (var square = 0u; square < PROBE_SQUARES; square++) {
        chance = probe_led_to(probe, shares, square);
        if (aims < before + chance) {
            chosen = square;
            break;
        }
        before += chance;
    }
    let inside = vec2<f32>(clamp((aims - before) / chance, 0.0, 0.9999), fract(f32(ray) * 0.6180339887 + chances.y));
    let flat = probe_square(chosen, inside);
    return ProbeWay(normalize(probe_unfold(flat)), probe_stands_for(flat, chance));
}

// ─── What glows ────────────────────────────────────────────────────────────

// Few rays meet a street lamp's head or a small panel by chance, and one that does counts for all that missed it. So a place
// asks what glows for its light, as it asks a lamp. A ray that meets it by chance has its light as well, and the two share it by
// how likely either was to find it (Veach's balance): right beside a panel chance counts, farther off the question.

// Of more things that glow every so manyth is asked, and the rays alone find the others.
const PROBE_GLOWS: u32 = 32u;

// So many triangles of one are told apart, by how large each is from there: of a panel one side is seen, and its frame hides
// the others. Of more any is asked.
const PROBE_GLOW_SIDES: u32 = 16u;

// A triangle and how likely it is asked.
struct ProbeGlowSide {
    triangle: u32,
    likely: f32,
};

// How much one of them could bring a place, about. 0 where all of it is behind the surface.
fn probe_glow_brings(index: u32, place: vec3<f32>, normal: vec3<f32>) -> f32 {
    let at = trace_frame.glows_at + index * TRACE_GLOW_WORDS;
    let head = bitcast<vec4<f32>>(trace_world[at]);
    let reach = bitcast<f32>(trace_world[at + 1u].z);
    let off = head.xyz - place;
    return select(0.0, head.w / (dot(off, off) + reach * reach), dot(off, normal) > -reach);
}

// Twice what a triangle has of surface, along its normal, in the world.
fn probe_glow_broad(record: u32, triangle: u32) -> vec3<f32> {
    let row_x = bitcast<vec4<f32>>(trace_world[record]).xyz;
    let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]).xyz;
    let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]).xyz;
    let at = trace_world[record + 3u].y + triangle * 3u;
    let face = cross(bitcast<vec3<f32>>(trace_geometry[at + 1u].xyz), bitcast<vec3<f32>>(trace_geometry[at + 2u].xyz));
    return (row_x * face.x + row_y * face.y + row_z * face.z) / dot(row_x, cross(row_y, row_z));
}

// How large the triangle whose corners begin at `at` is from `eye`, beside others of its mesh, in whose numbers `eye` is.
fn probe_glow_large(at: u32, eye: vec3<f32>, both: bool) -> f32 {
    let sees = dot(cross(bitcast<vec3<f32>>(trace_geometry[at + 1u].xyz), bitcast<vec3<f32>>(trace_geometry[at + 2u].xyz)), eye - bitcast<vec3<f32>>(trace_geometry[at].xyz));
    return select(max(sees, 0.0), abs(sees), both);
}

// One of the triangles of the thing with that record, `count` having it, for `pick`, and how likely that one is. Or how likely
// `wanted` is, if it isn't TRACE_NOTHING.
fn probe_glow_side(record: u32, count: u32, place: vec3<f32>, pick: f32, wanted: u32) -> ProbeGlowSide {
    var side = ProbeGlowSide(select(wanted, min(u32(pick * f32(count)), count - 1u), wanted == TRACE_NOTHING), 1.0 / f32(count));
    if (count <= PROBE_GLOW_SIDES) {
        let row_x = bitcast<vec4<f32>>(trace_world[record]);
        let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]);
        let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]);
        let mesh = trace_world[record + 3u];
        let eye = vec3<f32>(dot(row_x.xyz, place), dot(row_y.xyz, place), dot(row_z.xyz, place)) + vec3<f32>(row_x.w, row_y.w, row_z.w);
        var left = pick;
        var all = 0.0;
        side = ProbeGlowSide(0u, 0.0);
        for (var triangle = 0u; triangle < count; triangle++) {
            let large = probe_glow_large(mesh.y + triangle * 3u, eye, (mesh.w & TRACE_TWO_SIDED) != 0u);
            if (large <= 0.0) {
                continue;
            }
            all += large;
            let chance = large / all;
            let takes = select(triangle == wanted, left < chance, wanted == TRACE_NOTHING);
            left = select((left - chance) / max(1.0 - chance, 1.0e-6), left / chance, takes);
            if (takes) {
                side = ProbeGlowSide(triangle, large);
            }
        }
        side.likely /= max(all, 1.0e-20);
    }
    return side;
}

// Which of the things that glow a place could ask, and the one it asks: TRACE_NOTHING when none could bring it anything.
struct ProbeAsked {
    place: vec3<f32>,
    normal: vec3<f32>,
    // The first of them, how far apart they are on the list, and how much all of them could bring.
    first: u32,
    stride: u32,
    all: f32,
    chosen: u32,
    // A chance that is left, for where on it.
    pick: f32,
    light: vec3<f32>,
};

// How far apart those are on the list that are asked together.
fn probe_glow_stride() -> u32 {
    return max((trace_frame.glow_count + PROBE_GLOWS - 1u) / PROBE_GLOWS, 1u);
}

// One of those from number `first` on, by how much each could bring there, for `pick`.
fn probe_glow_ask(place: vec3<f32>, normal: vec3<f32>, pick: f32, first: u32, stride: u32) -> ProbeAsked {
    var asked = ProbeAsked(place, normal, first, stride, 0.0, TRACE_NOTHING, pick, vec3<f32>(0.0));
    for (var index = first; index < trace_frame.glow_count; index += stride) {
        let brings = probe_glow_brings(index, place, normal);
        if (brings <= 0.0) {
            continue;
        }
        asked.all += brings;
        let chance = brings / asked.all;
        let takes = asked.pick < chance;
        asked.pick = select((asked.pick - chance) / (1.0 - chance), asked.pick / chance, takes);
        asked.chosen = select(asked.chosen, index, takes);
    }
    return asked;
}

// Somewhere on that triangle, evenly.
fn probe_glow_spot(record: u32, triangle: u32, where_on: vec2<f32>) -> vec3<f32> {
    let at = trace_world[record + 3u].y + triangle * 3u;
    let along = sqrt(where_on.x);
    let row_x = bitcast<vec4<f32>>(trace_world[record]);
    let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]);
    let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]);
    let inside = bitcast<vec3<f32>>(trace_geometry[at].xyz) + bitcast<vec3<f32>>(trace_geometry[at + 1u].xyz) * (along * (1.0 - where_on.y)) + bitcast<vec3<f32>>(trace_geometry[at + 2u].xyz) * (along * where_on.y) - vec3<f32>(row_x.w, row_y.w, row_z.w);
    return (cross(row_y.xyz, row_z.xyz) * inside.x + cross(row_z.xyz, row_x.xyz) * inside.y + cross(row_x.xyz, row_y.xyz) * inside.z) / dot(row_x.xyz, cross(row_y.xyz, row_z.xyz));
}

// How likely `asked` was to look along `way`, a unit long, at that triangle `far` metres away, one that is `likely` asked.
fn probe_glow_likely(asked: ProbeAsked, index: u32, triangle: u32, likely: f32, way: vec3<f32>, far: f32) -> f32 {
    let entry = trace_world[trace_frame.glows_at + index * TRACE_GLOW_WORDS + 1u];
    let broad = abs(dot(way, probe_glow_broad(entry.x * TRACE_INSTANCE_WORDS, triangle))) * 0.5;
    return probe_glow_brings(index, asked.place, asked.normal) / max(asked.all, 1.0e-20) * likely * far * far / max(broad, 1.0e-20);
}

// The same of what a ray met by chance: 0 when it was not among those that could be asked.
fn probe_glow_met(asked: ProbeAsked, hit: TraceHit, way: vec3<f32>) -> f32 {
    let told = trace_world[hit.instance * TRACE_INSTANCE_WORDS + 7u].w;
    if (told <= asked.first || (told - 1u - asked.first) % asked.stride != 0u) {
        return 0.0;
    }
    let record = hit.instance * TRACE_INSTANCE_WORDS;
    let count = trace_world[trace_frame.glows_at + (told - 1u) * TRACE_GLOW_WORDS + 1u].y;
    let side = probe_glow_side(record, count, asked.place, 0.0, hit.triangle);
    return probe_glow_likely(asked, told - 1u, hit.triangle, side.likely, way, hit.at);
}

// Whether a ray that asked thing number `index` met what it asked, and may have its light.
fn probe_glow_found(index: u32, triangle: u32, hit: TraceHit) -> bool {
    let thing = trace_world[trace_frame.glows_at + index * TRACE_GLOW_WORDS + 1u].x;
    let sides = trace_world[thing * TRACE_INSTANCE_WORDS + 3u].w;
    return hit.instance == thing && hit.triangle == triangle && !(hit.behind && (sides & TRACE_TWO_SIDED) == 0u) && !trace_glass(hit.instance);
}

fn probe_sky(along: vec3<f32>) -> vec3<f32> {
    if (!env_active()) {
        return vec3<f32>(scene.ambient);
    }
    return env_specular_sample(along, PROBE_SKY_BLUR) * env.lighting.y;
}

fn probe_brightness(color: vec3<f32>) -> f32 {
    return dot(color, vec3<f32>(0.2126, 0.7152, 0.0722));
}

// One of the lights that `probe_straight` asked, by how much each would bring: twice its index, and 1 more where it gets through.
var<private> probe_asked: u32;
// How much that counts for `PROBE_GUIDE_LAMPS`. A place counts hardly by how bright a lamp makes it: a figure's own shadow lies on its brightest
// ground. And the more, the more seldom it is this lamp that is asked there: beside brighter ones it would be asked where it shines freely and
// not in the dark, and get round to a room with its door open better than alone.
var<private> probe_asked_counts: f32;
// So many times at most, or a few rays would tell all of it.
const PROBE_LAMP_SELDOM: f32 = 8.0;

// What the suns and one of the lamps bring straight to a surface, over what it
// sends on. The lamp is chosen by how much it would bring if nothing stood in
// its way.
fn probe_straight(surface: TraceSurface, leaving: vec3<f32>, chances: vec2<f32>) -> vec3<f32> {
    // Any more of them count as lamps.
    let suns = min(min(trace_frame.sun_count, trace_frame.light_count), 31u);
    // Of many lamps, every so manyth, and what it brings counts for those left out.
    let lamps = trace_frame.light_count - suns;
    let stride = (lamps + PROBE_LAMPS - 1u) / PROBE_LAMPS;
    var pick = chances.x;
    var chosen = TRACE_NOTHING;
    var brings = vec3<f32>(0.0);
    var weights = 0.0;
    for (var index = suns + u32(chances.y * f32(stride)); index < trace_frame.light_count; index += stride) {
        let light = trace_light(index, surface.position);
        let light_color = light.color * max(dot(surface.normal, light.toward), 0.0);
        let weight = probe_brightness(light_color);
        if (weight <= 0.0) {
            continue;
        }
        weights += weight;
        let chance = weight / weights;
        if (pick < chance) {
            pick = pick / chance;
            chosen = index;
            brings = light_color / weight;
        } else {
            pick = (pick - chance) / (1.0 - chance);
        }
    }
    // The suns and then that lamp send out their ray in the same line (`probe_far_path`). Of the suns only which of them get through is kept
    // meanwhile, a bit each: that is where the graphics card has the least room.
    var through = 0u;
    for (var turn = 0u; turn <= suns; turn++) {
        let is_lamp = turn == suns;
        if (is_lamp && chosen == TRACE_NOTHING) {
            break;
        }
        let light = trace_light(select(turn, chosen, is_lamp), surface.position);
        if ((is_lamp || dot(surface.normal, light.toward) > 0.0) && trace_lit(light, leaving, vec2<f32>(0.0))) {
            through |= 1u << turn;
        }
    }
    var total = vec3<f32>(0.0);
    probe_asked = 0u;
    var counts = 0.0;
    var own = 0.0;
    for (var turn = 0u; turn <= suns; turn++) {
        let is_lamp = turn == suns;
        if (is_lamp && chosen == TRACE_NOTHING) {
            break;
        }
        let light = trace_light(select(turn, chosen, is_lamp), surface.position);
        let lean = dot(surface.normal, light.toward);
        if (is_lamp || lean > 0.0) {
            var gets = light.color * (max(lean, 0.0) / PROBE_PI);
            let alone = probe_brightness(gets);
            if (is_lamp) {
                gets = brings * (weights * f32(stride) / PROBE_PI);
            }
            let lit = (through >> turn) & 1u;
            total += gets * f32(lit);
            let bright = probe_brightness(gets);
            counts += bright;
            let chance = bright / max(counts, 1.0e-20);
            if (pick < chance) {
                pick = pick / chance;
                probe_asked = 2u * select(turn, chosen, is_lamp) + lit;
                own = alone;
            } else {
                pick = (pick - chance) / (1.0 - chance);
            }
        }
    }
    probe_asked_counts = sqrt(sqrt(sqrt(own))) * min(counts / max(own, 1.0e-20), PROBE_LAMP_SELDOM);
    return total;
}

// What the probes said of the last place that `probe_around` was asked about, and in w how much of it they couldn't tell.
var<private> probe_said: vec4<f32>;

// What comes to a surface from all around, as far as the probes know. Past the
// last of them there is only the sky.
fn probe_around(surface: TraceSurface, back: vec3<f32>) -> vec3<f32> {
    let found = probe_light(surface.position, surface.normal, surface.normal, surface.normal, false, back, 0.0);
    probe_said = vec4<f32>(found.matte.rgb, found.share);
    let beyond = min(found.share, 1.0 - probe_within(env.probe_size.w - 1.0, surface.position));
    if (beyond <= 0.0) {
        return found.matte.rgb;
    }
    if (!env_active()) {
        return found.matte.rgb + scene.ambient * beyond;
    }
    return found.matte.rgb + sh_irradiance(surface.normal) * (env.lighting.y * beyond);
}

// Where the probe `probe` stands, of all the places that share its slot the one next to `position`.
fn probe_at(probe: u32, position: vec3<f32>) -> vec3<f32> {
    let size = vec3<u32>(env.probe_size.xyz + 0.5);
    let slot = vec3<f32>(vec3<u32>(probe, probe / size.x, probe / (size.x * size.y)) % size);
    let spacing = env.probe_levels[probe / (size.x * size.y * size.z)].w;
    let number = floor((position - env.probe_origin.xyz) / spacing - PROBE_SHIFT);
    let to = slot - probe_slot(number);
    // The looks nearer to the ray's probe go from three steps below a place to four above it, and at `low` a grid is only eight high.
    return (number + to - round((to - 0.5) / env.probe_size.xyz) * env.probe_size.xyz + PROBE_SHIFT + probe_stands(probe, false)) * spacing + env.probe_origin.xyz;
}

// From so many times as much light on as the probe has that a ray is from, a look finds out whether what a wide grid says of its end is so.
//
// A probe knows one distance for each way, the mean of what lies there. Where they stand four and eight metres apart that is too coarse for a
// wall as thick as a hand is long: in a closed corridor by day those outdoors were sure that they see its inside. So for the last probes in there
// the walls farther on were as light as the day, and a bluish ring lay around the corridor far ahead. A ray can look: when something hides
// the one the light is from (`probe_teller`), the place has the light of the probe that the ray is from, which surely sees it. In the
// open both have as much, and nobody looks.
const PROBE_DOUBTED: f32 = 1.5;

// How many of a round's `asking` rays ask those of the list from number `first` on, every `stride`th.
fn probe_asking(first: u32, stride: u32, asking: u32, turn: u32) -> u32 {
    let begins = (first + stride - turn % stride) % stride;
    return (asking + stride - 1u - begins) / stride;
}

// What a ray finds that asks: how much of the light of that thing gets here. It counts for itself: what a probe sees of all
// around it the other rays tell, so its weight is kept below zero.
fn probe_asks_glow(probe: u32, shares: ProbeLed, asked: ProbeAsked, others: f32, where_on: vec2<f32>) -> vec4<u32> {
    let entry = trace_world[trace_frame.glows_at + asked.chosen * TRACE_GLOW_WORDS + 1u];
    let record = entry.x * TRACE_INSTANCE_WORDS;
    let side = probe_glow_side(record, entry.y, asked.place, asked.pick, TRACE_NOTHING);
    var light = vec3<f32>(0.0);
    var weight = 0.0;
    var away = PROBE_SKY;
    var face = vec3<f32>(0.0, 1.0, 0.0);
    var way = vec3<f32>(0.0, 1.0, 0.0);
    if (side.likely > 0.0) {
        let there = probe_glow_spot(record, side.triangle, where_on) - asked.place;
        let far = max(length(there), 1.0e-4);
        way = there / far;
        let hit = trace_closest(asked.place, way, far * 1.001 + 1.0e-3);
        if (probe_glow_found(asked.chosen, side.triangle, hit)) {
            let surface = trace_surface(hit, asked.place, way);
            let flat = probe_fold(way);
            let at = vec2<u32>(clamp((flat + 1.0) * 4.0, vec2<f32>(0.0), vec2<f32>(7.0)));
            light = surface.glow;
            face = surface.face;
            away = min(hit.at, PROBE_SKY * 0.5);
            weight = 1.0 / (1.0 / probe_stands_for(flat, probe_led_to(probe, shares, at.y * 8u + at.x)) + others * probe_glow_likely(asked, asked.chosen, side.triangle, side.likely, way, far));
        }
    }
    return probe_ray(light, -weight - 1.0e-7, away, face, probe_ray_along(way), 2u);
}

// Which way a ray goes, as `probe_ray` stores it. The last bits of the direction are as good as none.
fn probe_ray_along(along: vec3<f32>) -> u32 {
    return pack2x16snorm(probe_fold(along)) & 0xfffffff8u;
}

fn probe_ray(light: vec3<f32>, weight: f32, away: f32, face: vec3<f32>, along: u32, tells: u32) -> vec4<u32> {
    // What isn't a number is below none: it brings nothing.
    let counts = select(vec3<f32>(0.0), min(light, vec3<f32>(60000.0)), light < vec3<f32>(1.0e30));
    return vec4<u32>(
        pack2x16float(counts.rg),
        pack2x16float(vec2<f32>(counts.b, weight)),
        (pack2x16float(vec2<f32>(away, 0.0)) & 0xffffu) | (pack4x8snorm(vec4<f32>(probe_fold(face), 0.0, 0.0)) << 16u),
        along | tells,
    );
}

// From so many metres on what a ray meets counts wholly for `PROBE_GUIDE_LAMPS`.
const PROBE_ARRIVES_FROM: f32 = 4.0;

// The most that a ray counts there, and the most that all of them do on average.
const PROBE_LAMP_MOST: f32 = 16.0;
const PROBE_LAMPS_MOST: f32 = 2.0;
// Where hardly any of the light around a probe is a lamp's, by chance its rays have hardly met that. For so large a part of all the light it has
// the share that all of them have together.
const PROBE_LAMP_AS_ALL: f32 = 0.01;

// What the rays of a group tell for `PROBE_GUIDE_LAMPS`, a word each. It is kept behind the rays.
var<workgroup> probe_tells: array<u32, PROBE_GROUP>;

// How much it counts, whether the light that it asked gets through, and which number that has.
fn probe_ray_tells(counts: f32) -> u32 {
    let light = trace_frame.lights_at + (probe_asked >> 1u) * TRACE_LIGHT_WORDS;
    let casts = bitcast<f32>(trace_world[light + 3u].z);
    return u32(saturate(counts / PROBE_LAMP_MOST) * 65535.0 + 0.5) | ((probe_asked & 1u) << 16u) | (lamp_number(casts) << 17u);
}

fn probe_ray_told(at: u32) -> u32 {
    return probe_rays[arrayLength(&probe_rays) / 5u * 4u + at / 4u][at % 4u];
}

fn probe_trace(group: vec3<u32>, local: u32) {
    let each = probe_frame.groups_each;
    let pair = probe_work[group.x / (2u * each)];
    let number = probe_number(pair, group.x / each % 2u);
    let probe = probe_index(probe_slot(number), pair.level);
    let spacing = env.probe_levels[pair.level].w;
    let from_here = (number + PROBE_SHIFT + probe_stands(probe, probe_asks(pair, probe, number))) * spacing + env.probe_origin.xyz;
    let ray = group.x % each * PROBE_GROUP + local;
    let chances = probe_chances(number, pair.level, pair.turn);
    let shares = probe_led(probe);
    // The last of them ask what glows, each one of its own part of the list, so that all of it is asked in a round.
    let asking = select(0u, u32(PROBE_ASKING * f32(each * PROBE_GROUP)), trace_frame.glow_count > 0u);
    let rays = each * PROBE_GROUP - asking;
    let stride = probe_glow_stride();
    if (ray >= rays) {
        let first = (ray - rays + pair.turn) % stride;
        let same = probe_asking(first, stride, asking, pair.turn);
        let asked = probe_glow_ask(from_here, vec3<f32>(0.0), min((f32((ray - rays) / stride) + chances.y) / f32(same), 0.9999), first, stride);
        // Not the chance that chose which: a lamp that is seldom asked would always be asked at the same edge.
        let where_on = fract(chances.xz + f32(ray) * vec2<f32>(0.7548776662, 0.5698402910));
        probe_rays[group.x * PROBE_GROUP + local] = probe_asks_glow(probe, shares, asked, 4.0 * PROBE_PI * f32(same) / f32(rays), where_on);
        return;
    }
    let way = probe_way(probe, shares, ray, rays, chances);

    let hit = trace_closest_within(from_here, way.along, TRACE_SUN_FAR);
    // Now and not at the end: it is one number instead of three from here on.
    let along = probe_ray_along(way.along);
    var light = vec3<f32>(0.0);
    var away = PROBE_SKY;
    var face = -way.along;
    var thing = 0u;
    var glows = false;
    // Written down as soon as it is known: kept until the end it is one register more.
    probe_tells[local] = 0u;
    // For both sides of a thing in one place: a compiler writes the whole of it out at each.
    var surface: TraceSurface;
    if (hit.instance != TRACE_NOTHING) {
        thing = trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w;
        surface = trace_surface(hit, from_here, way.along);
        face = surface.face;
    }
    // A picture that waits for its light is of this moment, whatever moves in it.
    let moves = (thing & TRACE_MOVES) != 0u && (pair.flags & PROBE_STILL) == 0u;
    if (hit.instance == TRACE_NOTHING) {
        light = probe_sky(way.along);
    } else if (hit.behind && (thing & TRACE_TWO_SIDED) == 0u) {
        away = -hit.at;
    } else {
        away = min(hit.at, PROBE_SKY * 0.5);
        // All of it goes everywhere: a shine is soon lost among so few rays.
        let matte = surface.base * (1.0 - 0.07 * PROBE_SHINE) + 0.05 * PROBE_SHINE;
        let color = min(mix(matte, surface.base, surface.metallic), vec3<f32>(PROBE_WHITEST));
        let picks = fract(chances.yz + f32(ray) * vec2<f32>(0.7548776662, 0.5698402910));
        var glow = select(surface.glow, vec3<f32>(0.0), trace_glass(hit.instance));
        let told = trace_world[hit.instance * TRACE_INSTANCE_WORDS + 7u].w;
        if (told > 0u && any(glow > vec3<f32>(0.0))) {
            // Its light is shared with the rays that ask it, by how likely either was to find it.
            let first = (told - 1u) % stride;
            let same = probe_asking(first, stride, asking, pair.turn);
            let asked = probe_glow_ask(from_here, vec3<f32>(0.0), 0.0, first, stride);
            glow /= 1.0 + way.weight * 4.0 * PROBE_PI * f32(same) / f32(rays) * probe_glow_met(asked, hit, way.along);
        }
        let straight = probe_straight(surface, trace_leave(surface), picks);
        // A figure's own shadow lies close by it, so a place counts for less the closer it is. Not the sky, which would count as a lamp's light
        // behind a house.
        probe_tells[local] = probe_ray_tells(probe_asked_counts * smoothstep(0.0, PROBE_ARRIVES_FROM, hit.at));
        // As little as can be is kept while the probes are asked: this shader fills its registers, and a few more would let a quarter fewer run at once.
        light = glow + color * straight;
        let glowing = probe_brightness(glow);
        probe_teller_pick = fract(chances.z + f32(local) * 0.6180339887 + f32(group.x % each) * 0.7548776662);
        light += color * probe_around(surface, from_here - surface.position);
        if (probe_teller > 0u) {
            let own_at = probe_light_corner(probe_slot(number), pair.level) + probe_inside(probe_fold(surface.normal), PROBE_LIGHT_TEXELS);
            let own = probe_lit_known(own_at * env.probe_flags.yz).rgb;
            if (probe_brightness(probe_said.rgb) > PROBE_DOUBTED * probe_brightness(own)) {
                // Last of all, when nothing else of the surface is needed any more.
                let hidden = max(light + color * (own * (1.0 - probe_said.w) - probe_said.rgb), vec3<f32>(0.0));
                let leaves = trace_leave(surface);
                let to = probe_at(probe_teller - 1u, surface.position) - leaves;
                if (trace_blocked(leaves, normalize(to), length(to))) {
                    light = hidden;
                }
            }
        }
        glows = glowing > 0.25 * probe_brightness(light);
    }
    probe_rays[group.x * PROBE_GROUP + local] = probe_ray(light, way.weight, away, face, along, select(0u, 1u, moves) | select(0u, 2u, glows) | select(0u, 4u, moves && (thing & TRACE_GOES) != 0u));
}

@compute @workgroup_size(64)
fn trace_probes(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    probe_trace(group, local);
    workgroupBarrier();
    // One ray writes for four: whoever writes one number of a vector may write back the others as they were.
    if (local % 4u == 0u) {
        let first = arrayLength(&probe_rays) / 5u * 4u;
        probe_rays[first + (group.x * PROBE_GROUP + local) / 4u] = vec4<u32>(probe_tells[local], probe_tells[local + 1u], probe_tells[local + 2u], probe_tells[local + 3u]);
    }
}

// What a probe knew of the light that comes along `along`, from the 49 texels that begin at `first`.
fn probe_recalls(first: u32, along: vec3<f32>) -> vec4<f32> {
    let spot = clamp((probe_fold(along) * 0.5 + 0.5) * (PROBE_LIGHT_TEXELS - 1.0), vec2<f32>(0.0), vec2<f32>(PROBE_LIGHT_TEXELS - 1.001));
    let corner = vec2<u32>(spot);
    let part = fract(spot);
    let at = first + corner.y * 7u + corner.x;
    let upper = mix(probe_known_there(probe_memory[at]), probe_known_there(probe_memory[at + 1u]), part.x);
    return mix(upper, mix(probe_known_there(probe_memory[at + 7u]), probe_known_there(probe_memory[at + 8u]), part.x), part.y);
}

fn probe_known_there(words: vec2<u32>) -> vec4<f32> {
    return vec4<f32>(unpack2x16float(words.x), unpack2x16float(words.y));
}

fn probe_told(at: u32) -> ProbeRay {
    let words = probe_rays[at];
    let first = unpack2x16float(words.x);
    let second = unpack2x16float(words.y);
    return ProbeRay(
        vec3<f32>(first, second.x),
        abs(second.y),
        second.y < 0.0,
        unpack2x16float(words.z).x,
        normalize(probe_unfold(unpack2x16snorm(words.w))),
        normalize(probe_unfold(unpack4x8snorm(words.z >> 16u).xy)),
        (words.w & 1u) != 0u,
        (words.w & 2u) != 0u,
        (words.w & 4u) != 0u,
    );
}

// Of a ray that met somebody close by: the light that came from there before them, and how much of it still counts.
// They take half of the light of a probe they touch, and next to none of what the walls around get by it. So that
// goes slowly. A lamp they carry is seen at once.
fn probe_recalled(told: ProbeRay, place: ProbePlace, pair: ProbePair, first: u32) -> vec4<f32> {
    if (!told.moves || told.glows || (pair.flags & PROBE_NEW) != 0u || place.covered < 0.0 || abs(told.away) >= PROBE_THROUGH.y) {
        return vec4<f32>(told.light, 0.0);
    }
    return vec4<f32>(probe_recalls(first, told.along).rgb, 1.0 - smoothstep(PROBE_THROUGH.x, PROBE_THROUGH.y, abs(told.away)));
}

// How much of what somebody hides of a probe's view now, `hides`, is new to it: from then on it is seen as it is.
fn probe_newly(hides: f32, leaves: f32) -> f32 {
    let long = saturate(max(-leaves, 0.0) / max(hides, 1.0e-3));
    return 1.0 - long * long;
}

// ─── Where a probe stands ──────────────────────────────────────────────────

fn probe_most(lanes: vec4<f32>) -> f32 {
    return max(max(lanes.x, lanes.y), max(lanes.z, lanes.w));
}

// How many of a probe's `age` rounds still count, in x, and in y how sure it is
// that its light is another one. In lanes, each colour and where more of the light
// comes from: a round was off by `share` of the whole, which is so many `sigmas`,
// and the last ones by `drift` of them to the same side. So few rays are always a
// little off: one round has to be off by a lot, and only where something changed
// (`alone`), or many of them to the same side. Then the more it is off, the less
// counts of what was. Beside a torch or a fan the light is always a bit another
// one, and should be calm all the same. But where it goes to one side and on
// (`follows`, from 0 to 1), little is enough: in a white room every round takes
// away only what one bounce does.
fn probe_age_now(age: f32, share: vec4<f32>, sigmas: vec4<f32>, drift: vec4<f32>, alone: bool, follows: f32) -> vec2<f32> {
    let much = smoothstep(vec4<f32>(0.25), vec4<f32>(0.6), share);
    let at_once = select(vec4<f32>(0.0), smoothstep(vec4<f32>(3.0), vec4<f32>(6.0), sigmas) * much, alone);
    let enough = smoothstep(vec4<f32>(mix(0.25, 0.03, follows)), vec4<f32>(mix(0.6, 0.15, follows)), share);
    let one_way = smoothstep(vec4<f32>(mix(1.15, 1.0, follows)), vec4<f32>(mix(1.9, 1.7, follows)), drift);
    let by_and_by = one_way * smoothstep(vec4<f32>(0.05), vec4<f32>(0.2), share);
    // Half sure is half way as ages go: from 200 rounds to 2 over 20.
    let known = vec4<f32>(log2(max(age, PROBE_LEAP)));
    let least = vec4<f32>(log2(PROBE_LEAP));
    let turned = min(mix(vec4<f32>(log2(PROBE_TURN)), least, enough), known);
    let left = min(mix(known, least, at_once), mix(known, turned, by_and_by));
    return vec2<f32>(exp2(-probe_most(-left)), probe_most(max(at_once, by_and_by)));
}

// How many rounds of distances count at most: all of them for one that keeps what it knows. A window that
// comes to rest would go on trembling at the foot of a door that stands ajar.
fn probe_longest(pair: ProbePair) -> f32 {
    return select(PROBE_LASTING, 1.0e6, (pair.flags & PROBE_KEEPS) != 0u);
}

// How much of what a probe knows after its round number `age` is that round's.
fn probe_share(age: f32) -> f32 {
    let before = age - 1.0;
    if (before < PROBE_QUICK) {
        return max(4.0 / (before + 4.0), 0.4);
    }
    return 4.0 / (before - PROBE_QUICK + 10.0);
}

// How much of it that is at most, for one that `began` anew somewhere else.
fn probe_eases(began: f32) -> f32 {
    if (began < PROBE_COVERED) {
        return 1.0;
    }
    return min(PROBE_EASILY * exp2(max(began - PROBE_COVERED - PROBE_EASES, 0.0) / 8.0), 1.0);
}

// The same of the probe itself. Who stops beside one that has long been there, or sets off again, takes half of its
// light or gives it back: that comes bit by bit too.
fn probe_takes(age: f32, began: f32, pair: ProbePair) -> f32 {
    let slowly = (pair.flags & PROBE_GENTLY) != 0u && began > PROBE_EASES;
    return min(probe_share(age), select(probe_eases(began), min(probe_eases(began), PROBE_EASILY), slowly));
}

// The way to what a ray met, and in `w` how many metres it is: straight on to the plane of that, which is the same whichever rays a round
// has. The shortest ray is not: it goes a little to one side, and out of the arm of a sofa it led one time up onto the seat and one time
// under it. One that goes there at a slant tells of itself alone. In the corner of two walls that touch there may be no other: those that go
// straight at the near side of one meet the other's end.
fn probe_off(told: ProbeRay) -> vec4<f32> {
    let straight = -dot(told.along, told.face);
    let plane = straight > PROBE_STRAIGHT || abs(told.away) * straight < PROBE_TOUCHES;
    return vec4<f32>(select(told.along, -told.face, plane), abs(told.away) * select(1.0, straight, plane));
}

// How many metres the thing it stands in goes on `along`, by the ray that goes most nearly there; more than there are when none does.
fn probe_goes_on(first: u32, rays: u32, along: vec3<f32>) -> f32 {
    var nearest = 0.8;
    var on = 2.0 * TRACE_SUN_FAR;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        let lean = dot(told.along, along);
        if (told.away < 0.0 && !told.asks && lean > nearest) {
            nearest = lean;
            on = -told.away * lean;
        }
    }
    return on;
}

// The way off a face it stands exactly on: all the backs its rays met lie on one side of it, and there are none on the other. Zero when it
// stands on none. In its own place it goes only where something else begins right there: through a floor it stands under it comes out on top.
// Elsewhere only when it came along that face, and what lies opposite is farther than the way out through the back counts (`out`): where two
// things overlap the backs lie on one side as well, and there it would go to and fro.
fn probe_off_face(first: u32, rays: u32, stood: vec3<f32>, out: f32) -> vec3<f32> {
    var off = vec3<f32>(0.0);
    var behind = 0.0;
    var free = 0.0;
    var all_of = 0.0;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        if (told.asks || told.moves) {
            continue;
        }
        all_of += 1.0;
        if (told.away < -PROBE_TOUCHES) {
            off -= told.along;
            behind += 1.0;
        } else if (told.away > PROBE_TOUCHES) {
            free += 1.0;
        }
    }
    let far = length(off);
    if (far == 0.0 || behind > 0.7 * all_of) {
        return vec3<f32>(0.0);
    }
    off /= far;
    let came = length(stood);
    if (select(abs(dot(off, stood)) > 0.3 * came, free > 0.1 * all_of, came == 0.0)) {
        return vec3<f32>(0.0);
    }
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        if (told.asks || told.moves) {
            continue;
        }
        let lean = dot(told.along, off);
        let opposite = came > 0.0 && told.away > PROBE_TOUCHES && dot(told.face, off) < -0.9 && -told.away * dot(told.along, told.face) < out;
        if (opposite || select(-lean, lean, told.away < -PROBE_TOUCHES) > 0.2) {
            return vec3<f32>(0.0);
        }
    }
    return off;
}

// Metres it is free to go `along`, as far as `rays` rays from number `first` on tell: up to
// something that moves as well, or `past` it.
fn probe_room(first: u32, rays: u32, along: vec3<f32>, past: bool) -> f32 {
    var room = TRACE_SUN_FAR;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        let lean = dot(told.along, along);
        if (lean > 0.7 && !told.asks && !(past && told.moves)) {
            let across = dot(told.face, along) < -0.9;
            room = min(room, abs(told.away) * select(lean, -dot(told.along, told.face), across));
        }
    }
    return room;
}

// How many steps it was to the next surface `along` from a pair's probe, as it knew before this round.
fn probe_had_room(group: u32, second: u32, along: vec3<f32>) -> f32 {
    let texel = vec2<u32>(round((probe_fold(along) * 0.5 + 0.5) * (PROBE_REACH_TEXELS - 1.0)));
    let known = probe_memory[group * PROBE_MEMORY + PROBE_MEMORY_REACH + texel.y * 15u + texel.x];
    return 1.0 / max(unpack2x16float(known[second]).x, 1.0e-3);
}

// How much one says that is `near` to what lies `along` from it (`PROBE_ROOM`).
fn probe_says(first: u32, rays: u32, near: f32, along: vec3<f32>, spacing: f32, past: bool) -> f32 {
    if (near >= PROBE_ROOM * spacing) {
        return 1.0;
    }
    let room = (near + probe_room(first, rays, -along, past)) / (PROBE_ROOM * spacing);
    return clamp(room * room, PROBE_LEAST, 1.0);
}

@compute @workgroup_size(2)
fn judge_probes(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) second: u32) {
    let pair = probe_work[group.x];
    let slot = probe_slot(probe_number(pair, second));
    let probe = probe_index(slot, pair.level);
    let spacing = env.probe_levels[pair.level].w;
    let rays = probe_frame.groups_each * PROBE_GROUP;
    let first = (group.x * 2u + second) * rays;
    var backs = 0.0;
    var covers = 0.0;
    var whole = 0.0;
    var away_from_backs = vec3<f32>(0.0);
    var near_back = TRACE_SUN_FAR;
    var back_counts = TRACE_SUN_FAR;
    let concerned = probe_is_concerned(pair, probe, probe_number(pair, second));
    let stood = probe_stands(probe, probe_asks(pair, probe, probe_number(pair, second)));
    var place = probe_places[probe];
    let gives_way = probe_gives_way(place) && place.began < PROBE_COVERED + PROBE_CLEARS;
    let lent = max(-place.old_age, 0.0);
    place.old_age = max(place.old_age, 0.0);
    // The rays began at its own point of the grid, and it stands elsewhere.
    let asks = any(stood != place.offset);
    // Who stays over it is in its way as a wall is, though they sway. Not while a door opens beside it, nor where it has
    // got out of their way already and looks whether they are gone.
    // Nor in the first round they are over one that was free, as a shoulder is of somebody who turns on the spot: all at
    // once inside a wall it would fall silent. One that knows nothing yet has nothing to keep, and gets out at once.
    let was_free = place.age >= 0.0 && place.sights > 0.0 && place.leaves <= 0.0 && (pair.flags & PROBE_NEW) == 0u;
    let passes = asks || was_free || (pair.flags & PROBE_OPENS) != 0u;
    var near_front = TRACE_SUN_FAR;
    // The same of everything, what moves as well.
    var nearest = TRACE_SUN_FAR;
    var nearest_way = vec3<f32>(0.0);
    var back_way = vec3<f32>(0.0);
    // The way out of it by its shortest ray.
    var ray_counts = TRACE_SUN_FAR;
    var ray_near = 0.0;
    var ray_way = vec3<f32>(0.0);
    // The way out of somebody who has come to rest over it: the side it is nearest to where it knew of no wall. Of
    // two that are as near it takes the one with less room: deep in a niche there is no other probe.
    var out_way = vec3<f32>(0.0);
    var out_near = 0.0;
    var out_counts = TRACE_SUN_FAR;
    var front_way = vec3<f32>(0.0);
    // Of the light and where it comes from: the sum, the same with squared weights,
    // and the squares'.
    var color = vec3<f32>(0.0);
    var way = vec3<f32>(0.0);
    var spread_color = vec3<f32>(0.0);
    var spread_way = vec3<f32>(0.0);
    var spread_one = 0.0;
    var spread_square = vec4<f32>(0.0);
    // How much of its view somebody close by hides, and what came from there before them.
    var hides = 0.0;
    var gone_color = vec3<f32>(0.0);
    var gone_way = vec3<f32>(0.0);
    // What the rays that ask brought, and the squares of that.
    var asking = 0.0;
    var asked = vec4<f32>(0.0);
    var asked_way = vec3<f32>(0.0);
    var asked_square = vec4<f32>(0.0);
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        if (told.asks) {
            let brings = vec4<f32>(told.light, probe_brightness(told.light)) * told.weight;
            asking += 1.0;
            asked += brings;
            asked_way += told.along * brings.w;
            asked_square += brings * brings;
            continue;
        }
        whole += told.weight;
        let before = probe_recalled(told, place, pair, group.x * PROBE_MEMORY + PROBE_MEMORY_SHINE + second * 49u);
        let part = told.weight * told.light;
        let bright = probe_brightness(part);
        color += part;
        way += told.along * bright;
        hides += told.weight * before.a;
        let gone = told.weight * before.a * (before.rgb - told.light);
        gone_color += gone;
        gone_way += told.along * (told.weight * before.a * (probe_brightness(before.rgb) - probe_brightness(told.light)));
        spread_color += part * told.weight;
        spread_way += told.along * (bright * told.weight);
        spread_one += told.weight * told.weight;
        spread_square += vec4<f32>(part * part, bright * bright);
        let off_it = probe_off(told);
        if (told.away >= 0.0 && off_it.w < nearest) {
            nearest = off_it.w;
            nearest_way = off_it.xyz;
        }
        if (told.moves && (told.away >= 0.0 || told.goes || passes)) {
            covers += select(0.0, told.weight, told.away < 0.0);
        } else if (told.away < 0.0) {
            backs += told.weight;
            away_from_backs -= told.along * told.weight;
            let goes_back = dot(off_it.xyz, stood) < -1.0e-3;
            var counts = off_it.w * (1.0 - dot(off_it.xyz, PROBE_EITHER) + select(0.0, PROBE_SINK, off_it.y < -0.5)) + select(0.0, PROBE_BACK * max(off_it.w, PROBE_CLEAR * spacing), goes_back);
            if (off_it.w < PROBE_TOUCHES) {
                counts = PROBE_TOUCHED * spacing * (1.0 + 0.1 * off_it.y);
            }
            if (counts < back_counts) {
                back_counts = counts;
                near_back = off_it.w;
                back_way = off_it.xyz;
            }
            let by_ray = -told.away * (1.0 + select(0.0, PROBE_SINK, told.along.y < -0.5)) + select(0.0, PROBE_BACK * max(-told.away, PROBE_CLEAR * spacing), dot(told.along, stood) < 0.0);
            if (by_ray < ray_counts) {
                ray_counts = by_ray;
                ray_near = -told.away;
                ray_way = told.along;
            }
            if (place.age < 0.0) {
                let room = probe_had_room(group.x, second, told.along);
                let out = by_ray * (1.0 + PROBE_NICHE * min(room, PROBE_ASKED_AT));
                if (out < out_counts && -told.away / spacing + PROBE_CLEAR < room) {
                    out_counts = out;
                    out_near = -told.away;
                    out_way = told.along;
                }
            }
        } else if (off_it.w < near_front) {
            near_front = off_it.w;
            front_way = off_it.xyz;
        }
    }
    // They were shared out evenly over what they could ask, so only what they are off from each other is chance.
    color += asked.rgb;
    way += asked_way;
    let was_inside = place.sights < 0.0;
    var knows = place.sights > 0.0 && place.leaves <= 0.0 && (pair.flags & PROBE_NEW) == 0u;
    let covered = covers > whole * 0.3;
    // Somebody has come to rest there. All at once half of the light in a corner beside them would go: it gets out of
    // their way through the side it is nearest to, and goes on from what it knows, as from any other place.
    let rests = (pair.flags & (PROBE_OPENS | PROBE_STILL)) == 0u && !asks && place.age < 0.0 && (knows || gives_way) && !covered && backs > whole * 0.3;
    let gets_out = stood + out_way * (out_near / spacing + PROBE_SQUEEZE);
    if (rests || (covered && (knows || asks))) {
        // Who only passes is soon gone, and what it knew is true then.
        if ((pair.flags & (PROBE_RENEWS | PROBE_AGAIN)) == PROBE_RENEWS) {
            place.old_age = 0.0;
        }
        place.age = -abs(place.age);
        place.began = select(place.began, PROBE_COVERED, place.began > PROBE_YOUNG && !(asks && place.covered < 0.0));
        place.elsewhere = select(0.0, 1.0, asks || rests);
        if (rests && !gives_way && place.covered > 0.0 && out_counts < TRACE_SUN_FAR && all(abs(gets_out) <= vec3<f32>(PROBE_OUT))) {
            place.offset = gets_out;
            place.leaves = 1.0;
            place.covered = PROBE_OUT_OF_WAY;
        } else if (rests) {
            // Where there is no way out it says less and less, then nothing, and more and more again when they have
            // gone. As fast at 240 pictures a second as at 60.
            let part = select(1.0, min(pair.passed * 60.0, 1.0), pair.passed > 0.0);
            place.says = max(place.says * pow(PROBE_FADES, part), PROBE_SILENT);
            textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, pair.level)), vec4<f32>(place.shown, select(-1.0, place.says, place.says > PROBE_SILENT)));
        }
        if (covered && !asks) {
            place.covered = 1.0;
            // Where the light around it is another one all of a sudden, so is what it still says.
            if ((pair.flags & PROBE_DECIDES) != 0u) {
                place.says = PROBE_SILENT;
                textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, pair.level)), vec4<f32>(place.shown, -1.0));
            }
        } else if (covered) {
            place.covered = PROBE_OUT_OF_WAY;
        }
        probe_places[probe] = place;
        return;
    }
    place.covered = select(min(place.covered, 0.0), PROBE_OUT_OF_WAY, place.covered > 0.0 && any(place.offset != vec3<f32>(0.0)));
    // One that said nothing begins as one that is new: a lamp may have gone out meanwhile. Nobody sees what it says
    // in its first rounds, so little it is.
    let silent = place.says == PROBE_SILENT;
    knows = knows && !silent;
    let inside = covered || backs > whole * select(0.3, 0.15, was_inside && !asks);
    var moved = false;
    let clears = gives_way && place.began < PROBE_COVERED + PROBE_CLEARS;
    if ((((pair.flags & PROBE_MOVES) != 0u && concerned) || clears || asks) && !covered) {
        // Off the side it stands in, out through the one it is nearest to, or off
        // what it is too near to.
        var wanted = stood;
        // In a stair the plane of the next step down may be the nearest, and the stair goes on where that would be. Out along a ray it
        // always gets.
        if (inside && probe_goes_on(first, rays, back_way) > near_back + PROBE_SQUEEZE * spacing) {
            near_back = ray_near;
            back_way = ray_way;
        }
        // Out of a thin wall as high as the ceiling is, it comes to stand on the face of that: into the room it goes, and not on up through the roof.
        if (inside && back_counts > PROBE_TOUCHED * spacing) {
            let off = probe_off_face(first, rays, stood, back_counts);
            if (any(off != vec3<f32>(0.0))) {
                near_back = 0.0;
                back_way = off;
            }
        }
        let through = stood + back_way * (near_back / spacing + PROBE_SQUEEZE);
        if (inside && all(abs(through) <= vec3<f32>(PROBE_OUT))) {
            wanted = through;
        } else if (inside && backs < whole * 0.7) {
            wanted += normalize(away_from_backs) * PROBE_CLEAR;
        } else if (inside) {
            wanted += back_way * (near_back / spacing + PROBE_CLEAR);
        } else if (near_front < PROBE_CLEAR * select(1.0, 0.5, pair.sights > PROBE_CLEARS) * spacing) {
            // To the middle at most, or it is soon through what stands across.
            let free = 0.5 * (probe_room(first, rays, -front_way, false) - near_front);
            wanted -= front_way * max(min(PROBE_CLEAR * spacing - near_front, free) / spacing, 0.0);
        } else if (clears && nearest < PROBE_CLEAR * 0.5 * spacing) {
            // Off who moves a little as well, or it is soon inside them again.
            let free = 0.5 * (probe_room(first, rays, -nearest_way, false) - nearest);
            wanted -= nearest_way * max(min(PROBE_CLEAR * spacing - nearest, free) / spacing, 0.0);
        }
        // What it was pushed off is gone when there is a place much nearer to its own.
        // There it begins anew, as one does that finds the world as it is now. Out of a
        // thing it goes in two steps, through its side and then clear of it: both count, or
        // it would take the first one for a nearer place every time it asks.
        let ends = wanted + back_way * select(0.0, PROBE_CLEAR - PROBE_SQUEEZE, inside);
        let nearer = length(ends) + PROBE_NEARER < length(place.offset);
        if (asks && (any(abs(wanted) > vec3<f32>(PROBE_ROAM)) || !(was_inside || nearer))) {
            place.age = -abs(place.age);
            place.elsewhere = 1.0;
            if (place.covered < 0.0 && place.began < PROBE_COVERED) {
                // Something stands there for good: it slides over to where it is, as any other one that was moved.
                place.covered = 0.0;
                place.began = PROBE_COVERED;
            }
            probe_places[probe] = place;
            return;
        }
        if (asks) {
            // What it knew it knew of another place.
            knows = false;
            place.old_age = 0.0;
            place.covered = 0.0;
        }
        if (all(abs(wanted) <= vec3<f32>(PROBE_ROAM))) {
            moved = length(wanted - stood) > 0.02;
            place.offset = wanted;
        }
    }
    place.elsewhere = 0.0;
    if ((pair.flags & PROBE_DECIDES) != 0u) {
        let is_new = probe_is_new(place, (pair.flags & PROBE_LEAPT) != 0u);
        place.color = mix(place.old_color, place.color, is_new);
        place.way = mix(place.old_way, place.way, is_new);
        place.age = exp2(mix(log2(clamp(place.old_age, 1.0, PROBE_KEPT)), log2(max(abs(place.age), 1.0)), is_new));
        place.old_age = 0.0;
    }
    if ((pair.flags & (PROBE_RENEWS | PROBE_AGAIN)) == PROBE_RENEWS) {
        place.old_color = place.color;
        place.old_way = place.way;
        place.old_varies = place.varies;
        place.old_age = select(0.0, abs(place.age), knows && (pair.flags & PROBE_LOST) == 0u);
    }
    hides /= max(whole, 1.0e-6);
    // However long ago its last round was: nobody stood there then. What they no longer hide it has soon seen again.
    let had = min(place.leaves, 0.0);
    let again = had >= -1.0 && -had > hides;
    let hidden = select(mix(had, -hides, min(pair.passed, 0.25) / select(PROBE_RECALL, 0.1 * PROBE_RECALL, again)), -PROBE_FORGETS, (pair.flags & PROBE_RELIT) != 0u);
    let newly = probe_newly(hides, hidden);
    // `gone_color` is nearly all of `color` where somebody hides it: rounded, that is less than nothing, and has no root.
    let mean = max((color + gone_color * newly) / max(whole, 1.0e-6), vec3<f32>(0.0));
    let mean_way = (way + gone_way * newly) / max(whole, 1.0e-6);
    let varies = spread_square - 2.0 * vec4<f32>(mean * spread_color, dot(mean_way, spread_way))
        + vec4<f32>(mean * mean, dot(mean_way, mean_way)) * spread_one
        + max(asked_square - asked * vec4<f32>(asked.rgb, asked.w) / max(asking, 1.0), vec4<f32>(0.0));
    let now = max(varies, vec4<f32>(0.0)) / max(whole * whole, 1.0e-12);
    // Where the light is another one the probe starts over: the bounces that
    // follow are news as well. Rays that all missed a small bright thing agree
    // with each other, so what they are off by as a rule counts too.
    let groups = f32(probe_frame.groups_each);
    let more = max(mean, place.color);
    let brightest = max(max(more.r, more.g), max(more.b, 1.0e-6));
    let bright = max(max(probe_brightness(mean), probe_brightness(place.color)), 1.0e-6);
    let usual = max(0.7 * sqrt(place.varies / groups), 0.01 * vec4<f32>(max(more, vec3<f32>(0.001 * brightest)), bright));
    let off = mean - place.color;
    let off_way = mean_way - place.way;
    // A round whose own rays disagree by as much as it is off met something bright by chance: it says no more than that it is
    // off to that side. One of them alone made a probe on a dark wall forget all it knew, and the wall had a pale patch.
    let sigmas = vec4<f32>(abs(off), length(off_way)) / max(sqrt(now), usual);
    let says_most = mix(vec4<f32>(1.0), vec4<f32>(4.0), smoothstep(vec4<f32>(1.0), vec4<f32>(3.0), sigmas));
    let drift_color = mix(place.drift_color, clamp(off / usual.xyz, -says_most.xyz, says_most.xyz), PROBE_DRIFT);
    let drift_way = mix(place.drift_way, off_way / max(usual.w, length(off_way) / says_most.w), PROBE_DRIFT);
    let lean = mix(place.lean, clamp(off / usual.xyz, vec3<f32>(-1.0), vec3<f32>(1.0)), PROBE_LEAN);
    let keeps = (pair.flags & PROBE_KEEPS) != 0u;
    let still = (pair.flags & PROBE_STILL) != 0u;
    let age = min(min(abs(place.age), pair.rounds), select(PROBE_OLDEST, abs(place.age), keeps || still));
    var before = vec2<f32>(age, 0.0);
    // Only a round that is off to the same side agrees with those before it: while the last light goes from a
    // dark room, one bright ray is none that says so.
    let leans = lean * sign(off);
    if (keeps) {
        let agree = probe_most(vec4<f32>(smoothstep(vec3<f32>(PROBE_AGREE.x), vec3<f32>(PROBE_AGREE.y), leans) * smoothstep(vec3<f32>(0.05), vec3<f32>(0.2), abs(off) / brightest), 0.0));
        // Half of what it knows goes each time: light that is gone is soon forgotten so, and where few rays meet
        // the bright thing, as on a door's leaf, and many miss it by chance, most of it stays.
        before = vec2<f32>(exp2(mix(log2(max(age, 1.0)), log2(clamp(age, 1.0, max(PROBE_AGREED, 0.5 * age))), agree)), agree);
    } else if (!still) {
        let quiet = (pair.flags & PROBE_QUIET) != 0u;
        let follows = select(smoothstep(0.4, 0.7, probe_most(vec4<f32>(abs(lean), 0.0))), 1.0, quiet);
        // The eye sees a tenth of the light as a third of it.
        let seen = 2.0 * abs(sqrt(mean) - sqrt(place.color)) / sqrt(brightest);
        before = probe_age_now(
            age,
            vec4<f32>(mix(abs(off) / brightest, seen, follows), length(off_way) / bright),
            sigmas,
            vec4<f32>(abs(drift_color), length(drift_way)),
            (pair.flags & PROBE_SURE) == 0u,
            follows,
        );
    }
    var sights = clamp(place.sights, PROBE_FEW, probe_longest(pair));
    if ((pair.flags & PROBE_RENEWS) != 0u) {
        before = vec2<f32>(0.0, 1.0);
    }
    if (!knows) {
        before = vec2<f32>(lent, 1.0);
        sights = 0.0;
    }
    place.drift_color = drift_color * (1.0 - before.y);
    place.drift_way = drift_way * (1.0 - before.y);
    place.lean = select(vec3<f32>(0.0), lean * (1.0 - select(0.0, before.y, keeps)), knows);
    // Of an age four times as great a round has a quarter of the share: they all count alike.
    place.age = before.x + select(1.0, 4.0, (keeps && before.x >= PROBE_ALIKE) || (still && before.x >= PROBE_ALIKE_STILL));
    // From another place it goes on from what is shown, out of a wall it can't.
    let elsewhere = (moved || asks) && place.began > PROBE_YOUNG;
    let began = select(place.began, PROBE_COVERED, elsewhere);
    let eases = began >= PROBE_COVERED && began < PROBE_COVERED + PROBE_FREE;
    place.began = select(min(began + 1.0, select(100.0, PROBE_COVERED + PROBE_FREE, eases)), 1.0, was_inside || silent || (pair.flags & PROBE_NEW) != 0u);
    let gently = probe_is_gentle(place, pair);
    let share = probe_takes(place.age, place.began, pair);
    place.varies = mix(place.varies, now * groups, select(share, 1.0, !knows));
    place.color = mix(place.color, mean, share);
    place.way = mix(place.way, mean_way, select(share, 1.0, !knows));
    place.sights = select(1.0, -1.0, inside) * (sights + 1.0);
    // From another place everything is at another distance.
    place.leaves = select(hidden, 1.0, moved);
    // Who walks past makes no gap, and may hide one: as long as they do it says what it did.
    // Where they stay they make one, and it says less bit by bit.
    let alone = probe_says(first, rays, near_front, front_way, spacing, true);
    let least = min(probe_says(first, rays, nearest, nearest_way, spacing, false), alone);
    let most = mix(least, alone, newly);
    // One in a narrow gap has the least there is, or a hair less.
    let quieter = place.says > 0.0 && place.says < 0.9 * PROBE_LEAST && !was_inside && (pair.flags & PROBE_NEW) == 0u;
    let says = mix(place.says, clamp(place.says, least, most), select(PROBE_EASILY, PROBE_CALMLY, gently));
    let bit_by_bit = gently || quieter || (pair.flags & PROBE_STOPS) != 0u;
    place.says = select(select(says, min(says, place.says * PROBE_RISES), bit_by_bit), most, place.began <= PROBE_YOUNG && !quieter);
    // All at once in another place it would see and light other surfaces from one picture to the
    // next, though the light in the room is what it was.
    let shown = mix(place.shown, place.offset, select(probe_eases(place.began), 1.0, (pair.flags & PROBE_OPENS) != 0u));
    // Beside somebody it stays where it was for the surfaces.
    place.shown = select(shown, place.shown, place.covered < 0.0 && (pair.flags & PROBE_STILL) == 0u);
    probe_places[probe] = place;
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, pair.level)), vec4<f32>(place.shown, select(-1.0, place.says, place.sights > 0.0)));
    // One that has just begun shows no more than those around it do.
    let grows = place.part < 0.0;
    let of_it = abs(place.part) / max(probe_brightness(place.color), 1.0e-6);
    let part = select(select(place.part, saturate(of_it), probe_frame.waits != 0u), saturate(mix(of_it, 1.0, max(pair.sights / PROBE_GROWN, probe_sure(place)))), grows);
    // And half a round more says that its light is another one than it was: that doesn't creep. A quarter says it
    // may be: that creeps faster, but not where it has had all its rounds and what they agree on is chance.
    let may_be = (pair.flags & PROBE_LATE) == 0u && probe_most(vec4<f32>(leans, 0.0)) > PROBE_AGREE.x;
    let anew = select(select(0.0, 0.25, may_be), 0.5, place.age <= PROBE_QUICK);
    textureStore(probe_learns, probe_known_mean(slot, pair.level), vec4<f32>(place.color, select(select(place.began + anew, -32.0 - 16.0 * part, grows), -1.0 - part, place.began <= PROBE_YOUNG)));
}

// ─── What it learned ───────────────────────────────────────────────────────

// The direction a texel stands for.
fn probe_texel_way(texel: vec2<u32>, texels: f32) -> vec3<f32> {
    return normalize(probe_unfold(vec2<f32>(texel) / (texels - 1.0) * 2.0 - 1.0));
}

// What a texel of light knew, once a round with `sum` in rays that weigh
// `weights`, evenly spread ones `even` all together on average, has been told to it.
// Where more of the rays went, more of what they say is kept.
fn probe_learned(at: u32, share: f32, sum: vec4<f32>, weights: f32, even: f32, dice: u32) -> vec4<f32> {
    let words = probe_memory[at];
    let known = vec4<f32>(unpack2x16float(words.x), unpack2x16float(words.y));
    return probe_rounded(mix(known, sum / max(weights, 1.0e-20), select(saturate(share * weights / even), 1.0, share >= 1.0)), dice);
}

// The 49 directions probes remember light for: the way, and how much of all around it stands for.
var<workgroup> probe_ways: array<vec4<f32>, 49>;
// What the two probes of the pair remember there: how bright it is and how far off in metres, of the one and of the other.
var<workgroup> probe_views: array<vec4<f32>, 49>;

fn probe_remembers(memory: u32, texel: vec2<u32>, toward: vec3<f32>, spacing: f32) {
    let own = texel.y * 7u + texel.x;
    // The edge of the map has each way twice, its corners the same one four times.
    let edge = select(vec2<f32>(1.0), vec2<f32>(0.5), (texel == vec2<u32>(0u)) | (texel == vec2<u32>(6u)));
    probe_ways[own] = vec4<f32>(toward, probe_stretch(vec2<f32>(texel) * (2.0 / (PROBE_LIGHT_TEXELS - 1.0)) - 1.0) * edge.x * edge.y);
    let reach = vec2<u32>(vec2<f32>(texel) * ((PROBE_REACH_TEXELS - 1.0) / (PROBE_LIGHT_TEXELS - 1.0)) + 0.5);
    let near = probe_memory[memory + PROBE_MEMORY_REACH + reach.y * 15u + reach.x];
    let first = probe_known_there(probe_memory[memory + PROBE_MEMORY_SHINE + own]).rgb;
    let second = probe_known_there(probe_memory[memory + PROBE_MEMORY_SHINE + 49u + own]).rgb;
    probe_views[own] = vec4<f32>(probe_brightness(first), spacing / max(unpack2x16float(near.x).x, 0.02), probe_brightness(second), spacing / max(unpack2x16float(near.y).x, 0.02));
}

// How many times as much light one place of the wall gets as a step of that wall does, `half_step` to each side of it. The wall is
// `off` behind the probe, towards `toward`. More than once where something bright is close by. It is made of what the rays brought and
// not of what the answer does to it, so it does not feed on itself. Which way a thing faces is left out on purpose: with that in, the
// sun on a window's sill counts too little. In `y` is how much less the rays weigh all together when what is close by is seen as a step
// of the wall sees it.
fn probe_crowds(second: u32, toward: vec3<f32>, off: f32, half_step: f32) -> vec2<f32> {
    var place = vec2<f32>(0.0);
    var wide = vec2<f32>(0.0);
    for (var texel = 0u; texel < 49u; texel++) {
        let way = probe_ways[texel];
        let views = probe_views[texel];
        let sight = select(views.xy, views.zw, second == 1u);
        let there = way.xyz * sight.y + toward * off;
        let square = max(dot(there, there), 1.0e-6);
        let lean = max(dot(there, toward), 0.0) * sight.y * sight.y;
        let soft = half_step * saturate(2.0 - sight.y / half_step);
        let softly = square + soft * soft;
        let told = vec2<f32>(sight.x, 1.0) * way.w;
        place += told * min(lean * inverseSqrt(square) / square, 4.0);
        wide += told * min(lean * inverseSqrt(softly) / softly, 4.0);
    }
    let lighter = wide.y / max(place.y, 1.0e-12);
    return vec2<f32>(place.x * lighter / max(wide.x, 1.0e-12), clamp(lighter, 0.1, 1.0));
}

@compute @workgroup_size(7, 7)
fn blend_light(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    let rays = probe_frame.groups_each * PROBE_GROUP;
    let spacing = env.probe_levels[pair.level].w;
    let toward = probe_texel_way(texel.xy, PROBE_LIGHT_TEXELS);
    // The texel of distances that looks the other way.
    let back = vec2<u32>((probe_fold(-toward) * 0.5 + 0.5) * (PROBE_REACH_TEXELS - 1.0) + 0.5);
    let behind = probe_memory[group.x * PROBE_MEMORY + PROBE_MEMORY_REACH + back.y * 15u + back.x];
    probe_remembers(group.x * PROBE_MEMORY, texel.xy, toward, spacing);
    workgroupBarrier();
    for (var second = 0u; second < 2u; second++) {
        let slot = probe_slot(probe_number(pair, second));
        let place = probe_places[probe_index(slot, pair.level)];
        if (place.age < 0.0) {
            continue;
        }
        let share = probe_takes(place.age, place.began, pair);
        // Who asks for the light around this direction is most likely the surface
        // close behind the probe: what the rays met is seen from there. But only as far as
        // it is surely that far off. Beside a window's edge half of the rays go on past it,
        // and from the middle of the two, in the wall, one looks right at the sunlit reveal.
        let wall = unpack2x16float(behind[second]);
        let surely = saturate(3.0 - 4.0 * sqrt(max(wall.y, 0.0)) / max(wall.x, 1.0));
        let off = select(0.0, spacing / wall.x, wall.x > 1.0) * surely;
        var sum = vec4<f32>(0.0);
        var weights = 0.0;
        var shine_sum = vec4<f32>(0.0);
        var shine_weights = 0.0;
        var recalls = 0.0;
        var seen = 0.0;
        var hides = 0.0;
        var covered = 0.0;
        var gone = vec3<f32>(0.0);
        var evenly = 0.0;
        // What lies a hand away from one place of that wall is farther from most of it: the sun on a window's sill lit a whole step.
        // So where one place would get much more than a step of it, what is close by is seen as from half a step farther off.
        let half_step = 0.5 * min(spacing, 0.75);
        var crowds = 0.0;
        // With less weight a round would count less (`probe_learned`), and the probe would keep what was before for longer: the light of a lamp
        // stayed behind on a wall it had been carried past. So it is held against as much less. Not by each round's own rays: one with
        // many that end close by would count more than the others, and bring back what the softening takes away.
        var lighter = 1.0;
        if (off > 0.0 && (pair.flags & PROBE_NEW) == 0u) {
            let gets_more = probe_crowds(second, toward, off, half_step);
            crowds = smoothstep(1.2, 1.6, gets_more.x);
            lighter = mix(1.0, gets_more.y, crowds);
        }
        for (var ray = 0u; ray < rays; ray++) {
            let told = probe_told((group.x * 2u + second) * rays + ray);
            // One that asked brings light and counts for no direction: the others tell how much of all around they are.
            let tells = select(1.0, 0.0, told.asks);
            evenly += tells;
            let light = vec4<f32>(told.light, select(0.0, 1.0, told.away >= PROBE_SKY));
            var weight = told.weight;
            var lean = dot(told.along, toward);
            let before = probe_recalled(told, place, pair, group.x * PROBE_MEMORY + PROBE_MEMORY_SHINE + second * 49u);
            let whole = weight * max(lean, 0.0);
            let shine_weight = weight * pow(max(lean, 0.0), PROBE_SHINE_CONE);
            recalls += shine_weight * before.a;
            seen += told.weight * tells;
            hides += told.weight * before.a;
            shine_sum += light * shine_weight;
            shine_weights += shine_weight * tells;
            if (told.away < PROBE_SKY && off > 0.0) {
                let away = abs(told.away);
                // The inside of a thing is dark whichever way it faces.
                let face = select(told.face, -told.along, told.away < 0.0);
                let there = told.along * away + toward * off;
                // As one place of that wall sees it, and as a step of it does. The two weights are mixed, not the two distances: so the
                // light always lies between the two.
                let near_by = half_step * saturate(2.0 - away / half_step);
                let far = max(sqrt(dot(there, there) + vec2<f32>(0.0, near_by * near_by)), vec2<f32>(1.0e-3));
                let ratio = away / far;
                let leans = max(vec2<f32>(dot(there, toward)) / far, vec2<f32>(0.0));
                let shows = max(vec2<f32>(-dot(there, face)) / far, vec2<f32>(0.0)) / max(-dot(told.along, face), 0.02);
                let gets = min(ratio * ratio * shows, vec2<f32>(4.0)) * leans;
                weight *= mix(gets.x, gets.y, crowds);
                lean = 1.0;
            }
            weight *= max(lean, 0.0);
            sum += light * weight;
            weights += weight * tells;
            // The surface sees less of somebody near the probe than the probe does, and their other sides instead.
            if (told.moves) {
                let hidden = max(whole - weight, 0.0);
                sum += light * hidden;
                weights += hidden;
                covered += hidden;
                gone += (before.rgb - told.light) * (before.a * (weight + hidden));
            }
        }
        sum += vec4<f32>(gone * probe_newly(hides / max(seen, 1.0e-6), place.leaves), 0.0);
        let known = group.x * PROBE_MEMORY + second * 49u + texel.y * 7u + texel.x;
        let dice = probe_hash(texel.y * 7u + texel.x + probe_hash(pair.turn + probe_hash(probe_index(slot, pair.level))));
        let corner = probe_known_corner(slot, pair.level) + vec2<i32>(texel.xy);
        // What somebody close by has got back of their weight is as much as ever.
        lighter /= mix(1.0, lighter, covered / max(weights, 1.0e-20));
        textureStore(probe_learns, corner, probe_learned(known, share, sum, weights, 0.25 * evenly * lighter, dice));
        // What somebody hides it forgets slowly, by the clock, whatever it learns beside them. Not where the light
        // itself is another one.
        let counts = saturate(PROBE_FORGETS + min(place.leaves, 0.0) / max(hides / max(seen, 1.0e-6), 1.0e-3));
        let slower = mix(1.0, saturate(min(pair.passed, 0.25) / (PROBE_RECALL * share)), counts * recalls / max(shine_weights, 1.0e-20));
        textureStore(probe_learns, corner + vec2<i32>(0, i32(probe_shine_below())), probe_learned(known + PROBE_MEMORY_SHINE, select(share * slower, share, share >= 1.0), shine_sum, shine_weights, 0.5 * evenly / (PROBE_SHINE_CONE + 1.0), probe_hash(dice)));
    }
}

// Whether a texel that looks `along` from `here` may have seen something of what lies between
// `low` and `high`, or see it now, all of it in steps. Not when all that it knows is nearer.
fn probe_is_changed(here: vec3<f32>, along: vec3<f32>, low: vec3<f32>, high: vec3<f32>, known: vec2<f32>) -> bool {
    let apart = length(max(max(low - here, here - high), vec3<f32>(0.0)));
    let wide = vec3<f32>(PROBE_ASIDE * apart + 0.05);
    let over = 1.0 / select(along, vec3<f32>(1.0e-6), abs(along) < vec3<f32>(1.0e-6));
    let one = (low - wide - here) * over;
    let other = (high + wide - here) * over;
    let nearer = min(one, other);
    let farther = max(one, other);
    let enters = max(max(nearer.x, nearer.y), max(nearer.z, 0.0));
    let leaves = min(farther.x, min(farther.y, farther.z));
    let farthest = 1.0 / max(known.x - 2.0 * sqrt(max(known.y, 0.0)), 1.0e-3);
    return enters <= leaves && farthest >= enters;
}

// What a probe beside who has stopped knows of a distance after one more round, the `since`th: all its rays `met` in
// that direction, with their `weights`, which are `part` of a round's worth, and how far they strayed off the wall. It
// divides for itself: where the usual way shares that with it, a compiler rounds the usual way otherwise.
fn probe_gently(known: vec2<f32>, met: vec2<f32>, strays: f32, weights: f32, part: f32, since: f32) -> vec2<f32> {
    let each = 1.0 / (weights + 1.0e-20);
    let mean = met * each;
    // Of those since then all count alike, and a ray that hardly looks this way next to nothing: in a slot half of
    // them meet the wall close by and the others what is far behind it.
    let kept = min(part / max(since + 1.0, 1.0 / PROBE_CALMLY), PROBE_CALMLY);
    // From far to near it goes by as large a part each round.
    let goes = exp2(-mix(log2(max(known.x, 1.0e-3)), log2(max(mean.x, 1.0e-3)), kept));
    let was = 1.0 / max(known.x, 1.0e-3);
    let steps = clamp(goes, min(was, PROBE_ASKED_AT) - PROBE_PACE, select(was + PROBE_PACE, 1.0e3, was >= PROBE_ASKED_AT));
    // How far the new is off the old is no doubt: with it the probe would be off after the first round.
    return vec2<f32>(1.0 / steps, mix(known.y, min(max(mean.y - mean.x * mean.x, 0.0), strays * each), kept));
}

@compute @workgroup_size(15, 15)
fn blend_reach(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    let rays = probe_frame.groups_each * PROBE_GROUP;
    let spacing = env.probe_levels[pair.level].w;
    let toward = probe_texel_way(texel.xy, PROBE_REACH_TEXELS);
    // This texel, the next one in x, and the next one to that in y. Their
    // directions span a flat wall, but for four texels (`PROBE_SPANS`).
    let next = select(texel.xy + 1u, texel.xy - 1u, texel.xy > vec2<u32>(6u));
    let here = group.x * PROBE_MEMORY + PROBE_MEMORY_REACH;
    let words = array<vec2<u32>, 3>(
        probe_memory[here + texel.y * 15u + texel.x],
        probe_memory[here + texel.y * 15u + next.x],
        probe_memory[here + next.y * 15u + next.x],
    );
    let scale = 2.0 / (PROBE_REACH_TEXELS - 1.0);
    let way_here = probe_unfold(vec2<f32>(texel.xy) * scale - 1.0);
    let way_beside = probe_unfold(vec2<f32>(vec2<u32>(next.x, texel.y)) * scale - 1.0);
    let way_across = probe_unfold(vec2<f32>(next) * scale - 1.0);
    let normal_here = cross(way_beside, way_across);
    let normal_beside = cross(way_across, way_here);
    let normal_across = cross(way_here, way_beside);
    let spans = dot(way_here, normal_here);
    let has_wall = abs(spans) > PROBE_SPANS;
    var learned = array<vec2<f32>, 2>(vec2<f32>(0.0), vec2<f32>(0.0));
    for (var second = 0u; second < 2u; second++) {
        let slot = probe_slot(probe_number(pair, second));
        let place = probe_places[probe_index(slot, pair.level)];
        let known = unpack2x16float(words[0][second]);
        // Every round counts as much as every other: it is the same things they see. But
        // where something is another shape only those since then do.
        let stands = probe_number(pair, second) + place.offset;
        let now = probe_is_changed(stands, toward, pair.low, pair.high, known);
        let changed = now || (pair.sights_before < PROBE_LONGEST && probe_is_changed(stands, toward, pair.low_before, pair.high_before, known));
        let since = select(pair.sights_before, pair.sights, now);
        // They slide over as well, from another place or when somebody has stopped before it: where they do so gently, for
        // as many rounds as the longest way takes at that pace.
        // And so does one that is at another place, or back at its own: a wardrobe right beside it would be all there at once.
        // But not one that was new when it moved, nor where a door sets off or has stopped: at that pace the light would
        // come late. That stays so for as long as it slides: at another pace half way it would doubt all it sees at once.
        let stops = (pair.flags & PROBE_STOPS) != 0u;
        let elsewhere = place.began >= PROBE_COVERED && (pair.flags & PROBE_STILL) == 0u;
        let gently = probe_is_gentle(place, pair) || (elsewhere && !stops && pair.sights > PROBE_EASES + place.began - PROBE_COVERED);
        let longest = select(PROBE_EASES, PROBE_FREE, gently);
        let slides = (pair.flags & PROBE_OPENS) == 0u && ((place.began >= PROBE_COVERED && place.began <= PROBE_COVERED + longest)
            || (changed && place.began > PROBE_YOUNG && since < longest));
        let rounds = min(abs(place.sights), select(probe_longest(pair) + 1.0, max(since, PROBE_FEW) + 1.0, changed));
        if (place.elsewhere != 0.0 || probe_looks_past(place, pair)) {
            learned[second] = known;
            continue;
        }
        // How near a flat wall is goes evenly with the direction: it is as near as
        // `wall` reaches along it. This one goes through what the three texels know.
        let wall = (normal_here * (known.x * length(way_here))
            + normal_beside * (unpack2x16float(words[1][second]).x * length(way_beside))
            + normal_across * (unpack2x16float(words[2][second]).x * length(way_across))) / select(1.0, spans, has_wall);
        var sum = vec2<f32>(0.0);
        var strays = 0.0;
        var weights = 0.0;
        var evenly = 0.0;
        for (var ray = 0u; ray < rays; ray++) {
            let told = probe_told((group.x * 2u + second) * rays + ray);
            evenly += select(1.0, 0.0, told.asks);
            let lean = max(dot(told.along, toward), 0.0);
            // What moves is soon somewhere else, and what is there now was not
            // what the surface around it looks at.
            let weight = select(pow(lean, PROBE_CONE) * told.weight, 0.0, told.moves || told.asks);
            // Behind a back there is nothing to light: the probe sees less than it does.
            let steps = select(told.away, told.away * -0.2, told.away < 0.0) / spacing;
            let nearness = 1.0 / max(steps, PROBE_NEAREST);
            sum += vec2<f32>(nearness, nearness * nearness) * weight;
            let stray = nearness - dot(wall, told.along);
            strays += stray * stray * weight;
            weights += weight;
        }
        let part = weights * 2.0 * (PROBE_CONE + 1.0) / evenly;
        let met = sum;
        sum /= max(weights, 1.0e-20);
        let easily = max(smoothstep(PROBE_SHUTS_FOR.x, PROBE_SHUTS_FOR.y, since), smoothstep(PROBE_SHUTS_NEARER.x, PROBE_SHUTS_NEARER.y, sum.x / max(known.x, 1.0e-3)));
        let a_round = select(PROBE_EASILY, mix(PROBE_SHUTS, PROBE_EASILY, easily), stops);
        let kept = select(select(saturate(part / rounds), 1.0, rounds <= 1.0), min(part, a_round), slides);
        // How near is one part of so many of what is met: a leaf that stands right there now would be close all at once.
        let near = min(mix(known.x, sum.x, kept), select(1.0e4, max(known.x, 0.25) * PROBE_NEARS, slides && stops));
        // How far off a ray is on average, squared: off what they all met, or off
        // the wall they are on. Only that is what a surface can't be sure of; that
        // a wall seen at a slant comes nearer to one side is not.
        var varies = max(mix(known.y + known.x * known.x, sum.y, kept) - near * near, 0.0);
        if (has_wall && (rounds > 2.0 || slides)) {
            varies = min(varies, mix(known.y, strays / max(weights, 1.0e-20), saturate(2.0 * part / (rounds + 1.0))));
        }
        if (slides && elsewhere) {
            // One that a leaf has pushed aside: no more than a part of how near it is by now. Beside the leaf it would be
            // many times as much as of the wall far behind, and the probe would doubt all it sees from one round to the next.
            varies = min(varies, PROBE_DOUBTS * PROBE_DOUBTS * near * near);
        }
        if (slides && stops) {
            varies = min(varies, max(known.y, PROBE_LEAF_SURE * PROBE_LEAF_SURE * near * near));
        }
        learned[second] = vec2<f32>(near, varies);
        if (slides && gently) {
            let slid = select(since, place.began - PROBE_COVERED, place.began >= PROBE_COVERED);
            learned[second] = probe_gently(known, met, select(met.y, strays, has_wall), weights, part, slid);
        }
    }
    let corner = probe_reach_corner(probe_slot(probe_number(pair, 0u)), pair.level);
    let dice = probe_hash(texel.y * 15u + texel.x + probe_hash(pair.turn + probe_hash(probe_index(probe_slot(probe_number(pair, 0u)), pair.level))));
    textureStore(probe_texture, vec2<i32>(corner) + vec2<i32>(texel.xy), probe_rounded(vec4<f32>(learned[0], learned[1]), dice));
}

// How much of each lamp's light gets round to a probe (`PROBE_GUIDE_LAMPS`), after a round of its rays, which begin at `first`.
fn probe_learn_lamps(probe: u32, second: u32, first: u32, rays: u32, pair: ProbePair) {
    var lamps: array<vec2<f32>, LAMP_NUMBERS>;
    var whole = 0.0;
    for (var ray = 0u; ray < rays; ray++) {
        // The weight of those that ask is negative (`probe_told`).
        let weight = max(unpack2x16float(probe_rays[first + ray].y).y, 0.0);
        let word = probe_ray_told(first + ray);
        lamps[word >> 17u] += weight * f32(word & 0xffffu) * vec2<f32>(f32((word >> 16u) & 1u), 1.0);
        whole += weight;
    }
    let part = PROBE_LAMP_MOST / PROBE_LAMPS_MOST / max(whole * 65535.0, 1.0e-6);
    let share = probe_takes(probe_places[probe].age, probe_places[probe].began, pair);
    var all = vec2<f32>(0.0);
    for (var lamp = 0u; lamp < LAMP_NUMBERS; lamp++) {
        let at = probe * PROBE_GUIDE + PROBE_GUIDE_LAMPS + lamp;
        let known = mix(unpack2x16unorm(probe_guides[at]), lamps[lamp] * part, share);
        probe_guides[at] = pack2x16unorm(known);
        lamps[lamp] = known;
        all += known;
    }
    let beside = probe_known_mean(probe_slot(probe_number(pair, second)), pair.level);
    // Where no lamp is known yet none gets there: when one goes on behind a wall, nothing may light up on this side for a moment.
    let little = all * PROBE_LAMP_AS_ALL + vec2<f32>(0.0, 1.0e-5);
    for (var texel = 0u; texel < LAMP_NUMBERS / 4u; texel++) {
        let one = lamps[4u * texel] + little;
        let two = lamps[4u * texel + 1u] + little;
        let three = lamps[4u * texel + 2u] + little;
        let four = lamps[4u * texel + 3u] + little;
        let shares = vec4<f32>(one.x, two.x, three.x, four.x) / vec4<f32>(one.y, two.y, three.y, four.y);
        textureStore(probe_learns, beside + vec2<i32>(i32((texel + 1u) * u32(env.probe_size.x * env.probe_size.y)), 0), shares);
    }
}

// Where the light came from, for the next round's rays, and how much of each lamp's gets round.
@compute @workgroup_size(32)
fn blend_guides(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) word: u32) {
    let pair = probe_work[group.x];
    let rays = probe_frame.groups_each * PROBE_GROUP;
    for (var second = 0u; second < 2u; second++) {
        let probe = probe_index(probe_slot(probe_number(pair, second)), pair.level);
        if (probe_places[probe].age < 0.0) {
            continue;
        }
        if (word == 0u) {
            probe_learn_lamps(probe, second, (group.x * 2u + second) * rays, rays, pair);
        }
        var sums = vec2<f32>(0.0);
        var counts = vec2<f32>(0.0);
        for (var ray = 0u; ray < rays; ray++) {
            let words = probe_rays[(group.x * 2u + second) * rays + ray];
            let at = vec2<u32>(clamp((unpack2x16snorm(words.w) + 1.0) * 4.0, vec2<f32>(0.0), vec2<f32>(7.0)));
            let square = at.y * 8u + at.x;
            // One that asked says nothing of where the others should go.
            if (square / 2u != word || unpack2x16float(words.y).y < 0.0) {
                continue;
            }
            let bright = probe_brightness(vec3<f32>(unpack2x16float(words.x), unpack2x16float(words.y).x));
            let which = select(vec2<f32>(1.0, 0.0), vec2<f32>(0.0, 1.0), square % 2u == 1u);
            sums += which * bright * bright;
            counts += which;
        }
        let at = probe * PROBE_GUIDE + word;
        let known = unpack2x16float(probe_guides[at]);
        // What counts is how bright a square is and how much that varies inside it. As long as the probe
        // knows its light it knows where that came from: were a small lamp forgotten after a few rays that
        // missed it, the next one to meet it by chance would count for all of those.
        let lasts = clamp(probe_places[probe].age, PROBE_GUIDED.x, PROBE_GUIDED.y);
        let learned = mix(known * known, sums / max(counts, vec2<f32>(1.0)), counts / (counts + lasts));
        probe_guides[at] = pack2x16float(sqrt(learned));
    }
}
