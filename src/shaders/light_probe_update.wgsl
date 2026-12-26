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
    spare_b: u32,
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
    spare_low: u32,
    high: vec3<f32>,
    spare_high: u32,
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
    // 1 when it is somewhere else from the next round on.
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
};

// What a ray brought back.
struct ProbeRay {
    light: vec3<f32>,
    // How many evenly spread rays it stands for.
    weight: f32,
    // Metres to where it landed: PROBE_SKY in the sky, below 0 on the back of
    // something closed.
    away: f32,
    along: vec3<f32>,
    // Which way the surface faces there.
    face: vec3<f32>,
    // It landed on something that moves.
    moves: bool,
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
// `probe_memory` of a pair: two pictures of light, two of light in a narrow
// cone, then the one of distances.
const PROBE_MEMORY: u32 = 421u;
const PROBE_MEMORY_SHINE: u32 = 98u;
const PROBE_MEMORY_REACH: u32 = 196u;
// The share of the rays that go where light came from before.
const PROBE_LED: f32 = 0.5;
// Rays in one of its squares after which half of what is known about that one is new: as many as the probe
// is old in rounds, and so many at least and at most.
const PROBE_GUIDED: vec2<f32> = vec2<f32>(4.0, 64.0);
// The nearest a surface counts, in steps of the grid.
const PROBE_NEAREST: f32 = 0.05;
// How narrow a cone of rays a texel of distance is made from.
const PROBE_CONE: f32 = 100.0;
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
// Rounds a probe learns with much weight on the new, so that light gets around.
const PROBE_QUICK: f32 = 16.0;
// How near a surface a probe may stand, and how far from its point, in steps.
const PROBE_CLEAR: f32 = 0.2;
// For so many rounds it goes all the way clear of it. A later one moves only what is still half as near, for each
// time it moves it learns anew.
const PROBE_CLEARS: f32 = 5.0;
const PROBE_ROAM: f32 = 1.0;
// How near something has to change for one that found no way out to look for it again.
const PROBE_STUCK: f32 = 0.5;
// How far from its point one gets out of what it stands inside, and how far past
// the side it leaves it by: `PROBE_CLEAR` then moves it on, or to the middle of a gap.
// A surface asks from a quarter of a step in front of it, so of those behind it that is
// all that have a say.
const PROBE_OUT: f32 = 0.8;
const PROBE_SQUEEZE: f32 = 0.06;
// How much farther a way out counts that leads down, for what stands on a floor has
// only the probes in the floor under it, and one that leads back to where it came from.
const PROBE_SINK: f32 = 0.6;
const PROBE_BACK: f32 = 3.0;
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
    probe_places[id.x] = ProbePlace(vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec4<f32>(0.0), vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0.0, vec4<f32>(0.0), vec3<f32>(0.0));
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, level)), vec4<f32>(0.0));
    textureStore(probe_learns, probe_known_mean(slot, level), vec4<f32>(0.0));
    for (var word = 0u; word < PROBE_SQUARES / 2u; word++) {
        probe_guides[id.x * (PROBE_SQUARES / 2u) + word] = 0u;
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

@compute @workgroup_size(7, 7)
fn remember_light(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    if (all(texel.xy < vec2<u32>(2u, 1u))) {
        let number = probe_number(pair, texel.x);
        probe_places[probe_index(probe_slot(number), pair.level)].part = probe_part(number, pair.level);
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
        probe_memory[group.x * PROBE_MEMORY + picture * 49u + texel.y * 7u + texel.x] = probe_kept(pair, known);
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

// Whether what is another shape may have pushed probe number `number` off its point, or may
// push it now. The others stay as they are, and so does what they light.
fn probe_is_concerned(pair: ProbePair, probe: u32, number: vec3<f32>) -> bool {
    let place = probe_places[probe];
    let low = pair.low;
    let high = pair.high;
    let apart = length(max(max(low - number, number - high), vec3<f32>(0.0)));
    let pushed = select(length(place.offset), PROBE_STUCK, place.sights < 0.0);
    return (pair.flags & PROBE_ASKED) == 0u || apart <= pushed + PROBE_CLEAR;
}

// How bright a square of directions was.
fn probe_guide(probe: u32, square: u32) -> f32 {
    return unpack2x16float(probe_guides[probe * (PROBE_SQUARES / 2u) + square / 2u])[square % 2u];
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

// Ray `ray` of `rays`: half of them evenly over all directions, half where light
// came from before (after Mueller and others, "Practical Path Guiding", 2017).
fn probe_way(probe: u32, ray: u32, rays: u32, chances: vec3<f32>) -> ProbeWay {
    var even = 0.0;
    var bright = 0.0;
    for (var square = 0u; square < PROBE_SQUARES; square++) {
        let size = probe_stretch(probe_square(square, vec2<f32>(0.5)));
        even += size;
        bright += size * probe_guide(probe, square);
    }
    let led = select(0.0, PROBE_LED, bright > 0.0);
    let aims = (f32(ray) + chances.x) / f32(rays);
    var before = 0.0;
    var chance = 1.0;
    var chosen = PROBE_SQUARES - 1u;
    for (var square = 0u; square < PROBE_SQUARES; square++) {
        let size = probe_stretch(probe_square(square, vec2<f32>(0.5)));
        chance = size * ((1.0 - led) / even + led * probe_guide(probe, square) / max(bright, 1.0e-20));
        if (aims < before + chance) {
            chosen = square;
            break;
        }
        before += chance;
    }
    let inside = vec2<f32>(clamp((aims - before) / chance, 0.0, 0.9999), fract(f32(ray) * 0.6180339887 + chances.y));
    let flat = probe_square(chosen, inside);
    // The flat square has an area of 4, a sixty-fourth of it 1/16, and all directions 4 pi.
    return ProbeWay(normalize(probe_unfold(flat)), probe_stretch(flat) / (64.0 * PROBE_PI * chance));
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

// What the suns and one of the lamps bring straight to a surface, over what it
// sends on. The lamp is chosen by how much it would bring if nothing stood in
// its way.
fn probe_straight(surface: TraceSurface, leaving: vec3<f32>, chances: vec2<f32>) -> vec3<f32> {
    var total = vec3<f32>(0.0);
    let suns = min(trace_frame.sun_count, trace_frame.light_count);
    for (var index = 0u; index < suns; index++) {
        let light = trace_light(index, surface.position);
        let lean = dot(surface.normal, light.toward);
        if (lean > 0.0 && trace_lit(light, leaving, vec2<f32>(0.0))) {
            total += light.color * (lean / PROBE_PI);
        }
    }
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
    if (chosen != TRACE_NOTHING && trace_lit(trace_light(chosen, surface.position), leaving, vec2<f32>(0.0))) {
        total += brings * (weights * f32(stride) / PROBE_PI);
    }
    return total;
}

// What comes to a surface from all around, as far as the probes know. Past the
// last of them there is only the sky.
fn probe_around(surface: TraceSurface, back: vec3<f32>) -> vec3<f32> {
    let found = probe_light(surface.position, surface.normal, surface.normal, surface.normal, false, back, 0.0);
    let beyond = min(found.share, 1.0 - probe_within(env.probe_size.w - 1.0, surface.position));
    if (beyond <= 0.0) {
        return found.matte.rgb;
    }
    if (!env_active()) {
        return found.matte.rgb + scene.ambient * beyond;
    }
    return found.matte.rgb + sh_irradiance(surface.normal) * (env.lighting.y * beyond);
}

@compute @workgroup_size(64)
fn trace_probes(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let each = probe_frame.groups_each;
    let pair = probe_work[group.x / (2u * each)];
    let number = probe_number(pair, group.x / each % 2u);
    let probe = probe_index(probe_slot(number), pair.level);
    let spacing = env.probe_levels[pair.level].w;
    let asks = (pair.flags & PROBE_ASKS) != 0u && probe_is_concerned(pair, probe, number);
    let from_here = (number + PROBE_SHIFT + probe_stands(probe, asks)) * spacing + env.probe_origin.xyz;
    let ray = group.x % each * PROBE_GROUP + local;
    let chances = probe_chances(number, pair.level, pair.turn);
    let way = probe_way(probe, ray, each * PROBE_GROUP, chances);

    let hit = trace_closest(from_here, way.along, TRACE_SUN_FAR);
    var light = vec3<f32>(0.0);
    var away = PROBE_SKY;
    var face = -way.along;
    var thing = 0u;
    if (hit.instance != TRACE_NOTHING) {
        thing = trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w;
    }
    // A picture that waits for its light is of this moment, whatever moves in it.
    let moves = (thing & TRACE_MOVES) != 0u && (pair.flags & PROBE_STILL) == 0u;
    if (hit.instance == TRACE_NOTHING) {
        light = probe_sky(way.along);
    } else if (hit.behind && (thing & TRACE_TWO_SIDED) == 0u) {
        away = -hit.at;
    } else {
        let surface = trace_surface(hit, from_here, way.along);
        away = min(hit.at, PROBE_SKY * 0.5);
        face = surface.face;
        // All of it goes everywhere: a shine is soon lost among so few rays.
        let matte = surface.base * (1.0 - 0.07 * PROBE_SHINE) + 0.05 * PROBE_SHINE;
        let color = min(mix(matte, surface.base, surface.metallic), vec3<f32>(PROBE_WHITEST));
        let picks = fract(chances.yz + f32(ray) * vec2<f32>(0.7548776662, 0.5698402910));
        let glow = select(surface.glow, vec3<f32>(0.0), trace_glass(hit.instance));
        light = glow + color * (probe_straight(surface, trace_leave(surface), picks) + probe_around(surface, from_here - surface.position));
    }
    // What isn't a number is below none: it brings nothing.
    light = select(vec3<f32>(0.0), min(light, vec3<f32>(60000.0)), light < vec3<f32>(1.0e30));
    // Somebody who walks past takes half of the light of a probe they touch, and next to none
    // of what the walls around get by it. So the nearer they are the more they are looked
    // through, to what came from there before them. A lamp somebody carries is seen.
    if (moves && (pair.flags & PROBE_NEW) == 0u) {
        let past = mix(probe_knew(probe_slot(number), pair.level, way.along), light, smoothstep(0.0, spacing, away));
        light = select(light, past, probe_brightness(past) > probe_brightness(light));
    }
    probe_rays[group.x * PROBE_GROUP + local] = vec4<u32>(
        pack2x16float(light.rg),
        pack2x16float(vec2<f32>(light.b, way.weight)),
        (pack2x16float(vec2<f32>(away, 0.0)) & 0xffffu) | (pack4x8snorm(vec4<f32>(probe_fold(face), 0.0, 0.0)) << 16u),
        // The last bit of the direction is as good as none.
        (pack2x16snorm(probe_fold(way.along)) & 0xfffffffeu) | select(0u, 1u, moves),
    );
}

fn probe_told(at: u32) -> ProbeRay {
    let words = probe_rays[at];
    let first = unpack2x16float(words.x);
    let second = unpack2x16float(words.y);
    return ProbeRay(
        vec3<f32>(first, second.x),
        second.y,
        unpack2x16float(words.z).x,
        normalize(probe_unfold(unpack2x16snorm(words.w))),
        normalize(probe_unfold(unpack4x8snorm(words.z >> 16u).xy)),
        (words.w & 1u) != 0u,
    );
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
    return select(PROBE_LONGEST, 1.0e6, (pair.flags & PROBE_KEEPS) != 0u);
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

// The same of the probe itself.
fn probe_takes(age: f32, began: f32) -> f32 {
    return min(probe_share(age), probe_eases(began));
}

// Metres it is free to go `along`, as far as `rays` rays from number `first` on tell: up to
// something that moves as well, or `past` it.
fn probe_room(first: u32, rays: u32, along: vec3<f32>, past: bool) -> f32 {
    var room = TRACE_SUN_FAR;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        let lean = dot(told.along, along);
        if (lean > 0.7 && !(past && told.moves)) {
            room = min(room, abs(told.away) * lean);
        }
    }
    return room;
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
    let stood = probe_stands(probe, concerned && (pair.flags & PROBE_ASKS) != 0u);
    var near_front = TRACE_SUN_FAR;
    // The same of everything, what moves as well.
    var nearest = TRACE_SUN_FAR;
    var nearest_way = vec3<f32>(0.0);
    var back_way = vec3<f32>(0.0);
    var front_way = vec3<f32>(0.0);
    // Of the light and where it comes from: the sum, the same with squared weights,
    // and the squares'.
    var color = vec3<f32>(0.0);
    var way = vec3<f32>(0.0);
    var spread_color = vec3<f32>(0.0);
    var spread_way = vec3<f32>(0.0);
    var spread_one = 0.0;
    var spread_square = vec4<f32>(0.0);
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        whole += told.weight;
        let part = told.weight * told.light;
        let bright = probe_brightness(part);
        color += part;
        way += told.along * bright;
        spread_color += part * told.weight;
        spread_way += told.along * (bright * told.weight);
        spread_one += told.weight * told.weight;
        spread_square += vec4<f32>(part * part, bright * bright);
        if (told.away >= 0.0 && told.away < nearest) {
            nearest = told.away;
            nearest_way = told.along;
        }
        if (told.moves) {
            covers += select(0.0, told.weight, told.away < 0.0);
        } else if (told.away < 0.0) {
            backs += told.weight;
            away_from_backs -= told.along * told.weight;
            let counts = -told.away * (1.0 + select(0.0, PROBE_SINK, told.along.y < -0.5) + select(0.0, PROBE_BACK, dot(told.along, stood) < 0.0));
            if (counts < back_counts) {
                back_counts = counts;
                near_back = -told.away;
                back_way = told.along;
            }
        } else if (told.away < near_front) {
            near_front = told.away;
            front_way = told.along;
        }
    }
    var place = probe_places[probe];
    let was_inside = place.sights < 0.0;
    // The rays began at its own point of the grid, and it stands elsewhere.
    let asks = any(stood != place.offset);
    var knows = place.sights > 0.0 && place.leaves == 0.0 && (pair.flags & PROBE_NEW) == 0u;
    let covered = covers > whole * 0.3;
    if (covered && (knows || asks)) {
        // It will soon be out again, and what it knew is true then.
        if ((pair.flags & (PROBE_RENEWS | PROBE_AGAIN)) == PROBE_RENEWS) {
            place.old_age = 0.0;
        }
        place.age = -abs(place.age);
        place.began = select(place.began, PROBE_COVERED, place.began > PROBE_YOUNG);
        place.elsewhere = select(0.0, 1.0, asks);
        probe_places[probe] = place;
        return;
    }
    let inside = covered || backs > whole * select(0.3, 0.15, was_inside && !asks);
    var moved = false;
    if ((pair.flags & PROBE_MOVES) != 0u && concerned && !covered) {
        // Off the side it stands in, out through the one it is nearest to, or off
        // what it is too near to.
        var wanted = stood;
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
            probe_places[probe] = place;
            return;
        }
        if (asks) {
            // What it knew it knew of another place.
            knows = false;
            place.old_age = 0.0;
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
    let mean = color / max(whole, 1.0e-6);
    let mean_way = way / max(whole, 1.0e-6);
    let varies = spread_square - 2.0 * vec4<f32>(mean * spread_color, dot(mean_way, spread_way))
        + vec4<f32>(mean * mean, dot(mean_way, mean_way)) * spread_one;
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
    let drift_color = mix(place.drift_color, clamp(off / usual.xyz, vec3<f32>(-4.0), vec3<f32>(4.0)), PROBE_DRIFT);
    let drift_way = mix(place.drift_way, clamp(off_way / usual.w, vec3<f32>(-4.0), vec3<f32>(4.0)), PROBE_DRIFT);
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
            vec4<f32>(abs(off), length(off_way)) / max(sqrt(now), usual),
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
        before = vec2<f32>(0.0, 1.0);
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
    place.began = select(min(began + 1.0, select(100.0, PROBE_COVERED + PROBE_FREE, eases)), 1.0, was_inside || (pair.flags & PROBE_NEW) != 0u);
    let share = probe_takes(place.age, place.began);
    place.varies = mix(place.varies, now * groups, share);
    place.color = mix(place.color, mean, share);
    place.way = mix(place.way, mean_way, share);
    place.sights = select(1.0, -1.0, inside) * (sights + 1.0);
    // From another place everything is at another distance.
    place.leaves = select(0.0, 1.0, moved);
    // Who walks past makes no gap, and may hide one: as long as they do it says what it did.
    // Where they stop they make one, and it says less bit by bit.
    let most = probe_says(first, rays, near_front, front_way, spacing, true);
    let least = min(probe_says(first, rays, nearest, nearest_way, spacing, false), most);
    place.says = select(mix(place.says, clamp(place.says, least, most), PROBE_EASILY), most, place.began <= PROBE_YOUNG);
    // All at once in another place it would see and light other surfaces from one picture to the
    // next, though the light in the room is what it was.
    place.shown = mix(place.shown, place.offset, select(probe_eases(place.began), 1.0, (pair.flags & PROBE_OPENS) != 0u));
    probe_places[probe] = place;
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, pair.level)), vec4<f32>(place.shown, select(-1.0, place.says, place.sights > 0.0)));
    // One that has just begun shows no more than those around it do.
    let part = select(place.part, saturate(place.part / max(probe_brightness(place.color), 1.0e-6)), probe_frame.waits != 0u);
    // And half a round more says that its light is another one than it was: that doesn't creep. A quarter says it
    // may be: that creeps faster, but not where it has had all its rounds and what they agree on is chance.
    let may_be = (pair.flags & PROBE_LATE) == 0u && probe_most(vec4<f32>(leans, 0.0)) > PROBE_AGREE.x;
    let anew = select(select(0.0, 0.25, may_be), 0.5, place.age <= PROBE_QUICK);
    textureStore(probe_learns, probe_known_mean(slot, pair.level), vec4<f32>(place.color, select(place.began + anew, -1.0 - part, place.began <= PROBE_YOUNG)));
}

// ─── What it learned ───────────────────────────────────────────────────────

// The direction a texel stands for.
fn probe_texel_way(texel: vec2<u32>, texels: f32) -> vec3<f32> {
    return normalize(probe_unfold(vec2<f32>(texel) / (texels - 1.0) * 2.0 - 1.0));
}

// What a texel of light knew, once a round with `sum` in rays that weigh
// `weights`, evenly spread ones `even` each on average, has been told to it.
// Where more of the rays went, more of what they say is kept.
fn probe_learned(at: u32, share: f32, sum: vec4<f32>, weights: f32, even: f32, dice: u32) -> vec4<f32> {
    let words = probe_memory[at];
    let known = vec4<f32>(unpack2x16float(words.x), unpack2x16float(words.y));
    let rays = f32(probe_frame.groups_each * PROBE_GROUP);
    return probe_rounded(mix(known, sum / max(weights, 1.0e-20), select(saturate(share * weights / (even * rays)), 1.0, share >= 1.0)), dice);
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
    for (var second = 0u; second < 2u; second++) {
        let slot = probe_slot(probe_number(pair, second));
        let place = probe_places[probe_index(slot, pair.level)];
        if (place.age < 0.0) {
            continue;
        }
        let share = probe_takes(place.age, place.began);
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
        for (var ray = 0u; ray < rays; ray++) {
            let told = probe_told((group.x * 2u + second) * rays + ray);
            let light = vec4<f32>(told.light, select(0.0, 1.0, told.away >= PROBE_SKY));
            var weight = told.weight;
            var lean = dot(told.along, toward);
            let shine_weight = weight * pow(max(lean, 0.0), PROBE_SHINE_CONE);
            shine_sum += light * shine_weight;
            shine_weights += shine_weight;
            if (told.away < PROBE_SKY && off > 0.0) {
                let there = told.along * abs(told.away) + toward * off;
                let far = max(length(there), 1.0e-3);
                let ratio = abs(told.away) / far;
                lean = dot(there, toward) / far;
                weight *= min(ratio * ratio * max(-dot(there, told.face) / far, 0.0) / max(-dot(told.along, told.face), 0.02), 4.0);
            }
            weight *= max(lean, 0.0);
            sum += light * weight;
            weights += weight;
        }
        let known = group.x * PROBE_MEMORY + second * 49u + texel.y * 7u + texel.x;
        let dice = probe_hash(texel.y * 7u + texel.x + probe_hash(pair.turn + probe_hash(probe_index(slot, pair.level))));
        let corner = probe_known_corner(slot, pair.level) + vec2<i32>(texel.xy);
        textureStore(probe_learns, corner, probe_learned(known, share, sum, weights, 0.25, dice));
        textureStore(probe_learns, corner + vec2<i32>(0, i32(probe_shine_below())), probe_learned(known + PROBE_MEMORY_SHINE, share, shine_sum, shine_weights, 0.5 / (PROBE_SHINE_CONE + 1.0), probe_hash(dice)));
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

@compute @workgroup_size(15, 15)
fn blend_reach(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    let rays = probe_frame.groups_each * PROBE_GROUP;
    let spacing = env.probe_levels[pair.level].w;
    let toward = probe_texel_way(texel.xy, PROBE_REACH_TEXELS);
    // This texel, the next one in x, and the next one to that in y. Their
    // directions never lie in one plane, folded or not, and span always as much.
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
    var learned = array<vec2<f32>, 2>(vec2<f32>(0.0), vec2<f32>(0.0));
    for (var second = 0u; second < 2u; second++) {
        let slot = probe_slot(probe_number(pair, second));
        let place = probe_places[probe_index(slot, pair.level)];
        let known = unpack2x16float(words[0][second]);
        // Every round counts as much as every other: it is the same things they see. But
        // where something is another shape only those since then do.
        let changed = probe_is_changed(probe_number(pair, second) + place.offset, toward, pair.low, pair.high, known);
        // They slide over as well, from another place or when somebody has stopped before it.
        let slides = (pair.flags & PROBE_OPENS) == 0u && ((place.began >= PROBE_COVERED && place.began <= PROBE_COVERED + PROBE_EASES)
            || (changed && place.began > PROBE_YOUNG && pair.sights < PROBE_EASES));
        let rounds = min(abs(place.sights), select(probe_longest(pair) + 1.0, max(pair.sights, PROBE_FEW) + 1.0, changed));
        if (place.elsewhere != 0.0) {
            learned[second] = known;
            continue;
        }
        // How near a flat wall is goes evenly with the direction: it is as near as
        // `wall` reaches along it. This one goes through what the three texels know.
        let wall = (normal_here * (known.x * length(way_here))
            + normal_beside * (unpack2x16float(words[1][second]).x * length(way_beside))
            + normal_across * (unpack2x16float(words[2][second]).x * length(way_across))) / spans;
        var sum = vec2<f32>(0.0);
        var strays = 0.0;
        var weights = 0.0;
        for (var ray = 0u; ray < rays; ray++) {
            let told = probe_told((group.x * 2u + second) * rays + ray);
            let lean = max(dot(told.along, toward), 0.0);
            // What moves is soon somewhere else, and what is there now was not
            // what the surface around it looks at.
            let weight = select(pow(lean, PROBE_CONE) * told.weight, 0.0, told.moves);
            // Behind a back there is nothing to light: the probe sees less than it does.
            let steps = select(told.away, told.away * -0.2, told.away < 0.0) / spacing;
            let nearness = 1.0 / max(steps, PROBE_NEAREST);
            sum += vec2<f32>(nearness, nearness * nearness) * weight;
            let stray = nearness - dot(wall, told.along);
            strays += stray * stray * weight;
            weights += weight;
        }
        let part = weights * 2.0 * (PROBE_CONE + 1.0) / f32(rays);
        let kept = select(select(saturate(part / rounds), 1.0, rounds <= 1.0), min(part, PROBE_EASILY), slides);
        sum /= max(weights, 1.0e-20);
        let near = mix(known.x, sum.x, kept);
        // How far off a ray is on average, squared: off what they all met, or off
        // the wall they are on. Only that is what a surface can't be sure of; that
        // a wall seen at a slant comes nearer to one side is not.
        var varies = max(mix(known.y + known.x * known.x, sum.y, kept) - near * near, 0.0);
        if (rounds > 2.0 || slides) {
            varies = min(varies, mix(known.y, strays / max(weights, 1.0e-20), saturate(2.0 * part / (rounds + 1.0))));
        }
        learned[second] = vec2<f32>(near, varies);
    }
    let corner = probe_reach_corner(probe_slot(probe_number(pair, 0u)), pair.level);
    let dice = probe_hash(texel.y * 15u + texel.x + probe_hash(pair.turn + probe_hash(probe_index(probe_slot(probe_number(pair, 0u)), pair.level))));
    textureStore(probe_texture, vec2<i32>(corner) + vec2<i32>(texel.xy), probe_rounded(vec4<f32>(learned[0], learned[1]), dice));
}

// Where the light came from, for the next round's rays.
@compute @workgroup_size(32)
fn blend_guides(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) word: u32) {
    let pair = probe_work[group.x];
    let rays = probe_frame.groups_each * PROBE_GROUP;
    for (var second = 0u; second < 2u; second++) {
        let probe = probe_index(probe_slot(probe_number(pair, second)), pair.level);
        if (probe_places[probe].age < 0.0) {
            continue;
        }
        var sums = vec2<f32>(0.0);
        var counts = vec2<f32>(0.0);
        for (var ray = 0u; ray < rays; ray++) {
            let words = probe_rays[(group.x * 2u + second) * rays + ray];
            let at = vec2<u32>(clamp((unpack2x16snorm(words.w) + 1.0) * 4.0, vec2<f32>(0.0), vec2<f32>(7.0)));
            let square = at.y * 8u + at.x;
            if (square / 2u != word) {
                continue;
            }
            let bright = probe_brightness(vec3<f32>(unpack2x16float(words.x), unpack2x16float(words.y).x));
            let which = select(vec2<f32>(1.0, 0.0), vec2<f32>(0.0, 1.0), square % 2u == 1u);
            sums += which * bright * bright;
            counts += which;
        }
        let at = probe * (PROBE_SQUARES / 2u) + word;
        let known = unpack2x16float(probe_guides[at]);
        // What counts is how bright a square is and how much that varies inside it. As long as the probe
        // knows its light it knows where that came from: were a small lamp forgotten after a few rays that
        // missed it, the next one to meet it by chance would count for all of those.
        let lasts = clamp(probe_places[probe].age, PROBE_GUIDED.x, PROBE_GUIDED.y);
        let learned = mix(known * known, sums / max(counts, vec2<f32>(1.0)), counts / (counts + lasts));
        probe_guides[at] = pack2x16float(sqrt(learned));
    }
}
