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
    spare_a: u32,
    spare_b: u32,
    spare_c: u32,
    // The number of each level's lowest probe a frame ago; .w 1 when there was none.
    before: array<vec4<f32>, 5>,
};

struct ProbePair {
    // The first probe's number in the endless grid. The second is the next in x.
    number: vec3<i32>,
    level: u32,
    // Rounds of what it knows of distances that still count, at most.
    sights: f32,
    // Which rays: a new number is new directions.
    turn: u32,
    // PROBE_NEW, PROBE_MOVES, PROBE_STILL, PROBE_SURE.
    flags: u32,
    spare: u32,
};

// It knows nothing yet.
const PROBE_NEW: u32 = 1u;
// It may still look for a better place.
const PROBE_MOVES: u32 = 2u;
// Nothing changes while it learns: a picture that waits for its light.
const PROBE_STILL: u32 = 4u;
// Nothing has changed around it for so long that its light is the same.
const PROBE_SURE: u32 = 8u;

struct ProbePlace {
    // Off its point of the grid, in steps.
    offset: vec3<f32>,
    // Rounds of distances that count, 0 when it knows nothing. Below 0 it stands
    // inside something.
    sights: f32,
    // The light from everywhere on average, in w, and in xyz where more of it
    // comes from.
    light: vec4<f32>,
    // How far the last rounds have been off that, all to the same side, over how
    // far one is off as a rule.
    drift: vec4<f32>,
    // Rounds of light that count, this one among them. Below 0 this one doesn't:
    // something passes over the probe.
    age: f32,
    // 1 when it is somewhere else from the next round on.
    leaves: f32,
    // How far one group's idea of the light is off, squared, on average: in x of
    // where more of it comes from, in y of how much it is.
    varies: vec2<f32>,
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
// How fast a probe notices that its rounds are off to one side.
const PROBE_DRIFT: f32 = 0.2;
// Rounds a probe learns with much weight on the new, so that light gets around.
const PROBE_QUICK: f32 = 16.0;
// How near a surface a probe may stand, and how far from its point, in steps.
const PROBE_CLEAR: f32 = 0.2;
const PROBE_ROAM: f32 = 0.45;

// The place in the buffers of the probe kept in `slot`.
fn probe_index(slot: vec3<f32>, level: u32) -> u32 {
    let size = env.probe_size.xyz;
    return u32(slot.x + size.x * (slot.y + size.y * (slot.z + size.z * f32(level))) + 0.5);
}

fn probe_number(pair: ProbePair, second: u32) -> vec3<f32> {
    return vec3<f32>(pair.number + vec3<i32>(i32(second), 0, 0));
}

fn probe_hash(value: u32) -> u32 {
    var mixed = value * 747796405u + 2891336453u;
    mixed = ((mixed >> ((mixed >> 28u) + 4u)) ^ mixed) * 277803737u;
    return (mixed >> 22u) ^ mixed;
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
    probe_places[id.x] = ProbePlace(vec3<f32>(0.0), 0.0, vec4<f32>(0.0), vec4<f32>(0.0), 0.0, 0.0, vec2<f32>(0.0));
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, level)), vec4<f32>(0.0));
    for (var word = 0u; word < PROBE_SQUARES / 2u; word++) {
        probe_guides[id.x * (PROBE_SQUARES / 2u) + word] = 0u;
    }
}

// ─── What the probes at work knew ──────────────────────────────────────────

// A new probe's place in the pictures still holds what another knew: nothing of
// that may stay, not even as a last digit.
fn probe_kept(pair: ProbePair, known: vec4<f32>) -> vec2<u32> {
    let kept = select(known, vec4<f32>(0.0), (pair.flags & PROBE_NEW) != 0u);
    return vec2<u32>(pack2x16float(kept.xy), pack2x16float(kept.zw));
}

@compute @workgroup_size(7, 7)
fn remember_light(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_id) texel: vec3<u32>) {
    let pair = probe_work[group.x];
    for (var picture = 0u; picture < 4u; picture++) {
        let corner = probe_light_corner(probe_slot(probe_number(pair, picture % 2u)), pair.level) + vec2<f32>(0.0, f32(picture / 2u) * probe_shine_below());
        let known = textureLoad(env_brdf_lut, vec2<i32>(corner) + vec2<i32>(texel.xy), 0);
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
fn probe_around(surface: TraceSurface) -> vec3<f32> {
    let found = probe_light(surface.position, surface.normal, surface.normal, surface.normal, false);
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
    let from_here = (number + PROBE_SHIFT + probe_places[probe].offset) * spacing + env.probe_origin.xyz;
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
        light = surface.glow + color * (probe_straight(surface, trace_leave(surface), picks) + probe_around(surface));
    }
    light = min(light, vec3<f32>(60000.0));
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

// Of light and of what it is off by: where more of it comes from, and how much
// it is on average.
fn probe_parts(light: vec4<f32>) -> vec2<f32> {
    return vec2<f32>(length(light.xyz), abs(light.w));
}

// How many of a probe's `age` rounds still count, in x, when one was off by
// `apart` of `whole`, give or take `noise`, and the last ones by `drift`; and in y
// how sure it is that the light is another one. So few rays are always a little
// off: one round has to be off by a lot, or many of them to the same side. Then
// the more it is off, the less counts of what was: beside a torch or a fan the
// light is always a bit another one, and should be calm all the same.
fn probe_age_now(age: f32, apart: vec2<f32>, whole: f32, noise: vec2<f32>, drift: vec2<f32>) -> vec2<f32> {
    let share = apart / whole;
    let much = smoothstep(vec2<f32>(0.25), vec2<f32>(0.6), share);
    let at_once = smoothstep(vec2<f32>(3.0), vec2<f32>(6.0), apart / noise) * much;
    let by_and_by = smoothstep(vec2<f32>(1.0), vec2<f32>(1.7), drift) * smoothstep(vec2<f32>(0.05), vec2<f32>(0.2), share);
    // Half sure is half way as ages go: from 200 rounds to 2 over 20.
    let known = vec2<f32>(log2(max(age, PROBE_LEAP)));
    let least = vec2<f32>(log2(PROBE_LEAP));
    let turned = min(mix(vec2<f32>(log2(PROBE_TURN)), least, much), known);
    let left = min(mix(known, least, at_once), mix(known, turned, by_and_by));
    let sure = max(at_once, by_and_by);
    return vec2<f32>(exp2(min(left.x, left.y)), max(sure.x, sure.y));
}

// How much of what a probe knows after its round number `age` is that round's.
fn probe_share(age: f32) -> f32 {
    let before = age - 1.0;
    if (before < PROBE_QUICK) {
        return max(4.0 / (before + 4.0), 0.4);
    }
    return 4.0 / (before - PROBE_QUICK + 10.0);
}

// Metres it is free to go `along`, as far as `rays` rays from number `first` on tell.
fn probe_room(first: u32, rays: u32, along: vec3<f32>) -> f32 {
    var room = TRACE_SUN_FAR;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        let lean = dot(told.along, along);
        if (lean > 0.7) {
            room = min(room, abs(told.away) * lean);
        }
    }
    return room;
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
    var near_front = TRACE_SUN_FAR;
    var back_way = vec3<f32>(0.0);
    var front_way = vec3<f32>(0.0);
    // Of the light: its sum, and the same with squared weights, and of its square.
    var light = vec4<f32>(0.0);
    var spread = vec4<f32>(0.0);
    var spread_one = 0.0;
    var spread_square = 0.0;
    for (var ray = 0u; ray < rays; ray++) {
        let told = probe_told(first + ray);
        whole += told.weight;
        let bright = probe_brightness(told.light);
        let part = told.weight * vec4<f32>(told.along, 1.0) * bright;
        light += part;
        spread += part * told.weight;
        spread_one += told.weight * told.weight;
        spread_square += part.w * part.w;
        if (told.moves) {
            covers += select(0.0, told.weight, told.away < 0.0);
        } else if (told.away < 0.0) {
            backs += told.weight;
            away_from_backs -= told.along * told.weight;
            if (-told.away < near_back) {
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
    let knows = place.sights > 0.0 && place.leaves == 0.0 && (pair.flags & PROBE_NEW) == 0u;
    let covered = covers > whole * 0.3;
    if (covered && knows) {
        // It will soon be out again, and what it knew is true then.
        place.age = -abs(place.age);
        probe_places[probe] = place;
        return;
    }
    let inside = covered || backs > whole * select(0.3, 0.15, was_inside);
    var moved = false;
    if ((pair.flags & PROBE_MOVES) != 0u && !covered) {
        // Off the side it stands in, out through the one it is nearest to, or off
        // what it is too near to.
        var wanted = place.offset;
        if (inside && backs < whole * 0.7) {
            wanted += normalize(away_from_backs) * PROBE_CLEAR;
        } else if (inside) {
            wanted += back_way * (near_back / spacing + PROBE_CLEAR);
        } else if (near_front < PROBE_CLEAR * spacing) {
            // To the middle at most, or it is soon through what stands across.
            let free = 0.5 * (probe_room(first, rays, -front_way) - near_front);
            wanted -= front_way * max(min(PROBE_CLEAR * spacing - near_front, free) / spacing, 0.0);
        }
        if (all(abs(wanted) <= vec3<f32>(PROBE_ROAM))) {
            moved = length(wanted - place.offset) > 0.02;
            place.offset = wanted;
        }
    }
    let mean = light / max(whole, 1.0e-6);
    let varies = vec2<f32>(
        spread_square - 2.0 * dot(mean.xyz, spread.xyz) + dot(mean.xyz, mean.xyz) * spread_one,
        spread_square - 2.0 * mean.w * spread.w + mean.w * mean.w * spread_one,
    );
    let now = max(varies, vec2<f32>(0.0)) / max(whole * whole, 1.0e-12);
    // Where the light is another one the probe starts over: the bounces that
    // follow are news as well. Rays that all missed a small bright thing agree
    // with each other, so what they are off by as a rule counts too.
    let groups = f32(probe_frame.groups_each);
    let brightest = max(max(mean.w, place.light.w), 1.0e-6);
    let usual = max(0.7 * sqrt(place.varies / groups), vec2<f32>(0.01 * brightest));
    let off = mean - place.light;
    let drift = mix(place.drift, clamp(off / usual.xxxy, vec4<f32>(-4.0), vec4<f32>(4.0)), PROBE_DRIFT);
    let age = min(abs(place.age), PROBE_OLDEST);
    var before = vec2<f32>(age, 0.0);
    if ((pair.flags & PROBE_SURE) == 0u) {
        before = probe_age_now(age, probe_parts(off), brightest, max(sqrt(now), usual), probe_parts(drift));
    }
    var sights = clamp(min(place.sights, pair.sights), PROBE_FEW, PROBE_LONGEST);
    if (!knows) {
        before = vec2<f32>(0.0, 1.0);
        sights = 0.0;
    }
    place.drift = drift * (1.0 - before.y);
    place.age = before.x + 1.0;
    let share = probe_share(place.age);
    place.varies = mix(place.varies, now * groups, share);
    place.light = mix(place.light, mean, share);
    place.sights = select(1.0, -1.0, inside) * (sights + 1.0);
    // From another place everything is at another distance.
    place.leaves = select(0.0, 1.0, moved);
    probe_places[probe] = place;
    textureStore(probe_texture, vec2<i32>(probe_state_texel(slot, pair.level)), vec4<f32>(place.offset, sign(place.sights)));
}

// ─── What it learned ───────────────────────────────────────────────────────

// The direction a texel stands for.
fn probe_texel_way(texel: vec2<u32>, texels: f32) -> vec3<f32> {
    return normalize(probe_unfold(vec2<f32>(texel) / (texels - 1.0) * 2.0 - 1.0));
}

// What a texel of light knew, once a round with `sum` in rays that weigh
// `weights`, evenly spread ones `even` each on average, has been told to it.
// Where more of the rays went, more of what they say is kept.
fn probe_learned(at: u32, share: f32, sum: vec4<f32>, weights: f32, even: f32) -> vec4<f32> {
    let words = probe_memory[at];
    let known = vec4<f32>(unpack2x16float(words.x), unpack2x16float(words.y));
    let rays = f32(probe_frame.groups_each * PROBE_GROUP);
    return mix(known, sum / max(weights, 1.0e-20), select(saturate(share * weights / (even * rays)), 1.0, share >= 1.0));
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
        let age = probe_places[probe_index(slot, pair.level)].age;
        if (age < 0.0) {
            continue;
        }
        let share = probe_share(age);
        // Who asks for the light around this direction is most likely the surface
        // close behind the probe: what the rays met is seen from there.
        let nearness = unpack2x16float(behind[second]).x;
        let off = select(0.0, spacing / nearness, nearness > 1.0);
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
        let corner = vec2<i32>(probe_light_corner(slot, pair.level)) + vec2<i32>(texel.xy);
        textureStore(probe_texture, corner, probe_learned(known, share, sum, weights, 0.25));
        textureStore(probe_texture, corner + vec2<i32>(0, i32(probe_shine_below())), probe_learned(known + PROBE_MEMORY_SHINE, share, shine_sum, shine_weights, 0.5 / (PROBE_SHINE_CONE + 1.0)));
    }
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
        // Every round counts as much as every other: it is the same things they see.
        let rounds = abs(probe_places[probe_index(slot, pair.level)].sights);
        let known = unpack2x16float(words[0][second]);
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
        let kept = select(saturate(part / rounds), 1.0, rounds <= 1.0);
        sum /= max(weights, 1.0e-20);
        let near = mix(known.x, sum.x, kept);
        // How far off a ray is on average, squared: off what they all met, or off
        // the wall they are on. Only that is what a surface can't be sure of; that
        // a wall seen at a slant comes nearer to one side is not.
        var varies = max(mix(known.y + known.x * known.x, sum.y, kept) - near * near, 0.0);
        if (rounds > 2.0) {
            varies = min(varies, mix(known.y, strays / max(weights, 1.0e-20), saturate(2.0 * part / (rounds + 1.0))));
        }
        learned[second] = vec2<f32>(near, varies);
    }
    let corner = probe_reach_corner(probe_slot(probe_number(pair, 0u)), pair.level);
    textureStore(probe_texture, vec2<i32>(corner) + vec2<i32>(texel.xy), vec4<f32>(learned[0], learned[1]));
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
        // What counts is how bright a square is and how much that varies inside it.
        let learned = mix(known * known, sums / max(counts, vec2<f32>(1.0)), counts / (counts + 4.0));
        probe_guides[at] = pack2x16float(sqrt(learned));
    }
}
