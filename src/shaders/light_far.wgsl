// The light of what is far away (docs/RENDERING.md → "Bounced light"). Where only the wide grids of probes reach, a metre
// and a half apart and soon four, none of them stands in an open shed, and past the last grid there is none at all. What
// they have is the light outdoors: by day the back wall of the shed was white, and at night a lit garage was black. In the
// open they are right, and past them the sky's light is.
//
// So a few rays find out for what is there whether something stands over or before it (`cs_probe_far_test`), and which of
// it needs more goes on a list (`cs_probe_far_pick` in light_picture.wgsl). For each of those texels a few rays go out and
// are followed on from what they meet, as in a traced picture (`cs_probe_far`). Eight by eight texels have rays of their
// own, evenly spread over all of them, `cs_probe_far_gather` gives each what those together found and what the pictures
// before found at the same place, and `cs_probe_far_show` makes it even: no grain, and nothing that crawls as one walks.
//
// Concatenated after light_probe_update.wgsl and contact_view.wgsl, with the scene for its rays in group 1.

@group(2) @binding(0) var<storage, read> probe_far_list: array<vec4<u32>>;
@group(2) @binding(1) var probe_far_made: texture_storage_2d<rgba16float, write>;
@group(2) @binding(2) var<uniform> contact: ContactFrame;
@group(2) @binding(3) var contact_depth: texture_depth_2d;
@group(2) @binding(4) var probe_far_raw: texture_2d<u32>;
@group(2) @binding(5) var probe_far_tested: texture_storage_2d<rg32uint, write>;
@group(2) @binding(6) var<uniform> probe_far_view: ProbeFarView;
@group(2) @binding(7) var<uniform> probe_far_part: ProbeFarPart;
// What a texel's rays have found in the steps before this one, to the last bit.
@group(2) @binding(8) var<storage, read_write> probe_far_sums: array<vec4<f32>>;

// So far off a roof or another wall still shelters a place, and so far up what stands over the way to who looks makes that indoors.
const PROBE_FAR_ROOF: f32 = 25.0;
const PROBE_FAR_UP: f32 = 60.0;
// So many metres towards the eye it is looked for at least whether the rays of a place begin inside of something.
const PROBE_FAR_LONG: f32 = 0.25;
// So wide is a twig or a bar at most, in metres, and what part of the way off a surface is left beside it (`probe_far_begins`).
const PROBE_FAR_SLIM: f32 = 0.15;
const PROBE_FAR_CLOSER: f32 = 0.25;
// Indoors, so far off its surface for each metre from the eye the rays of a place begin. A lamp hangs flat under a ceiling, and in the gap
// over it is so much light that a hand's breadth of the ceiling had half a metre of it: texels that far away share what they find.
const PROBE_FAR_OFF: f32 = 0.01;
// Of the eight probes around a place one that doesn't see it by its own distances counts at least this much: where all are such,
// one of them is asked all the same.
const PROBE_FAR_UNSEEN: f32 = 0.02;
// How unlike the light of the eight probes around a place is before it has some from rays, and before all of it: the logarithm of their mean over
// their geometric mean. Where four have ten times as much light as the others it is 0.55, and where they have half as much again 0.02.
const PROBE_FAR_UNLIKE: vec2<f32> = vec2<f32>(0.02, 0.1);
// How many things a ray meets one after the other at most. From the third on chance ends it, sooner the darker they are,
// and one that goes on counts for those that ended: a white room without a window has most of its light from later ones.
// In a film the eighth is the last: the longest way of all is what the pass waits for.
const PROBE_FAR_BOUNCES: vec2<u32> = vec2<u32>(8u, 16u);
// In the open the third has the light that the probes know there, if they know so much of it at least. What a ray finds from
// there on is little and mostly chance: a wall across from a lit garage was cloudy. The first two are what makes the light of a
// place its own, and under a roof those probes may stand in the next room.
const PROBE_FAR_KNOWN_FROM: u32 = 2u;
const PROBE_FAR_KNOWN: f32 = 0.5;
// Close to something that glows they do from the first on, where they stand no more than so many metres apart.
const PROBE_FAR_TRUSTED: f32 = 1.6;
// But for what is closer to it than so many steps of the finest: in the gap between two rocks and a roof none of them stands, and the
// one over the roof tells its daylight. 0: they are asked there too.
const PROBE_FAR_GAP: f32 = 1.0;

// Another way for all numbers in every picture, evenly spread over those one after another, and in every square of
// eight by eight texels: with the same ones all along a floor what they lack is a stripe there.
fn probe_far_turned(picture: u32, cell: vec2<u32>) -> vec2<f32> {
    let square = probe_far_chance((cell.x >> 3u) + (cell.y >> 3u) * 4099u);
    // In whole numbers: a fraction of the hundred thousandth picture has too few places left.
    let along = vec2<u32>(picture) * vec2<u32>(3242174889u, 2447445414u);
    return fract(vec2<f32>(along >> vec2<u32>(8u)) / 16777216.0 + square);
}

fn probe_far_chance(value: u32) -> vec2<f32> {
    let one = probe_hash(value);
    return vec2<f32>(vec2<u32>(one, probe_hash(one)) >> vec2<u32>(8u)) / 16777216.0;
}

// A direction around `normal`, by how much light comes from there to a matte surface.
fn probe_far_way(normal: vec3<f32>, chances: vec2<f32>) -> vec3<f32> {
    let sides = trace_sides(normal);
    let turn = chances.y * 2.0 * PROBE_PI;
    return normalize(sides * vec2<f32>(cos(turn), sin(turn)) * sqrt(chances.x) + normal * sqrt(max(1.0 - chances.x, 0.0)));
}

fn probe_far_normal(way: u32) -> vec3<f32> {
    let faced = vec2<f32>((vec2<u32>(way) >> vec2<u32>(0u, 12u)) & vec2<u32>(0xfffu)) * (2.0 / 4094.0) - 1.0;
    return normalize(probe_unfold(faced));
}

// From the eye to a texel's surface, at its first pixel, `line` as `ProbeTexel` has it.
fn probe_far_place(texel: vec2<i32>, line: f32) -> vec3<f32> {
    let at = (vec2<f32>(texel) * contact.depths.z + 0.5) / contact.screen.xy;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * (at.x * 2.0 - 1.0) + contact.ray_up.xyz * (1.0 - at.y * 2.0);
    if (contact.eye.w > 0.5) {
        return ray + contact.forward.xyz * line;
    }
    return ray / max(line, 1.0e-6);
}

// Where on that surface what the picture shows of it is, as `place` from the eye. A texel says where the surface is at its first
// pixel, and along the side of a post that is seen from its front one pixel is half a metre: that far beside the post its rays
// had the light of a garage behind it.
fn probe_far_shown(texel: vec2<i32>, place: vec3<f32>, normal: vec3<f32>) -> vec3<f32> {
    let width = i32(contact.depths.z);
    var shown = place;
    var nearest = 1.0e9;
    for (var turn = 0; turn < width * width; turn++) {
        let pixel = texel * width + vec2<i32>(turn % width, turn / width);
        let at = contact_place(pixel, contact_depth_at(pixel));
        let off = abs(dot(at - place, normal));
        if (off < nearest) {
            nearest = off;
            shown = at;
        }
    }
    return shown;
}

// Off a surface by more than a half float's distance from the eye can be wrong.
fn probe_far_leaves(place: vec3<f32>, normal: vec3<f32>) -> vec3<f32> {
    return contact.eye.xyz + place + normal * (0.01 + 0.0012 * length(place));
}

// ─── What needs more ───────────────────────────────────────────────────────

// One of the eight probes around a place: where it is from there in steps, how much it counts there and sees of it, how surely, and its slot.
struct ProbeFarCorner {
    way: vec3<f32>,
    says: f32,
    slot: vec3<f32>,
    sees: f32,
    surely: f32,
};

// `at` is the place in steps of its grid. One that is off or behind the surface says nothing.
fn probe_far_corner(at: vec3<f32>, normal: vec3<f32>, level: f32, spacing: f32, corner: u32) -> ProbeFarCorner {
    let texel = env.probe_flags.yz;
    let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
    let slot = probe_slot(floor(at) + upper);
    let state = textureLoad(env_brdf_lut, vec2<i32>(probe_state_texel(slot, u32(level))), 0);
    let aside = upper - fract(at);
    let probe = normal * PROBE_LIFT + aside + state.xyz;
    let before = dot(probe, normal);
    // Handed back in one place: with two fxc can give what nobody has set.
    var is = ProbeFarCorner(probe, 0.0, slot, 0.0, 0.0);
    if (state.w > 0.0 && before > 0.0) {
        let couple = floor(slot.x * 0.5);
        let reach_at = vec2<f32>(couple + env.probe_size.x * 0.5 * slot.y, slot.z + env.probe_size.z * level) * texel * PROBE_REACH_TEXELS;
        let reach_top = probe_light_top() + 2.0 * probe_shine_below();
        let pair = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + (vec2<f32>(0.0, reach_top) + probe_inside(probe_fold(-probe), PROBE_REACH_TEXELS)) * texel, 0.0);
        let nearness = select(pair.xy, pair.zw, slot.x > 2.0 * couple + 0.5);
        let past = max(nearness.x - inverseSqrt(max(dot(probe, probe), 1.0e-4)), 0.0);
        let varies = max(nearness.y, nearness.x * nearness.x * 4.0e-4) + 1.0e-12;
        let sees = varies / (varies + past * past);
        // How surely: through a door it sees a place past the frame, and has the light of its own room.
        let from_there = inverseSqrt(max(dot(probe, probe), 1.0e-4));
        let nearest = nearness.x + max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
        let hidden = PROBE_HIDDEN * min(1.0, 0.75 / spacing);
        let surely = 1.0 - smoothstep(hidden.x, hidden.y, max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there)));
        let between = 1.0 - abs(aside);
        is.says = between.x * between.y * between.z * saturate(before / PROBE_LIFT);
        is.sees = sees;
        is.surely = surely;
    }
    return is;
}

// Whether something hides a place from one of the eight probes around it, each of them asked as often as `probe_light` lets it count
// there: one that is off or behind the surface says nothing anyway, and a ray to it told of half a wide hall by day. They are those
// of the first wide grid that reaches the place, or past the last one the nearest it has.
fn probe_far_hidden(place: vec3<f32>, normal: vec3<f32>, leaves: vec3<f32>, chances: vec3<f32>) -> bool {
    let last = env.probe_size.w - 1.0;
    var level = min(probe_far_from(PROBE_FAR_WIDE_STEP), last);
    while (level < last && probe_within(level, place) <= chances.z) {
        level += 1.0;
    }
    let spacing = env.probe_levels[0].w * exp2(level);
    let asked = probe_last_place(level, place);
    let at = (asked - env.probe_origin.xyz) / spacing - PROBE_SHIFT + normal * PROBE_LIFT;
    var pick = chances.x;
    var all = 0.0;
    var way = vec3<f32>(0.0);
    for (var corner = 0u; corner < 8u; corner++) {
        let probe = probe_far_corner(at, normal, level, spacing, corner);
        let says = probe.says * max(probe.sees * probe.sees * probe.sees * probe.surely, PROBE_FAR_UNSEEN);
        if (says <= 0.0) {
            continue;
        }
        all += says;
        let chance = says / max(all, 1.0e-20);
        if (pick < chance) {
            pick = pick / chance;
            way = probe.way;
        } else {
            pick = (pick - chance) / max(1.0 - chance, 1.0e-6);
        }
    }
    let to = asked + way * spacing - leaves;
    return all <= 0.0 || trace_blocked_out(leaves, normalize(to), length(to));
}

// How unlike the light of the eight probes around a place is, 0 to 1. What lies between them has a mean of it: where some stand before a lit door
// and others beside it, or some on the other side of a wall, that is wrong. What one sees of the place counts once, not three times as for its
// light: right behind the wall of a lit garage only those inside it were left, all as light, and the lawn had flecks of that.
fn probe_far_unlike(place: vec3<f32>, normal: vec3<f32>) -> f32 {
    let texel = env.probe_flags.yz;
    let at_normal = (probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, probe_light_top())) * texel;
    let last = env.probe_size.w - 1.0;
    var left = 1.0;
    var unlike = 0.0;
    for (var level = 0.0; level <= last && left > 0.01; level += 1.0) {
        let share = left * select(probe_within(level, place), 1.0, level == last);
        if (share <= 0.0) {
            continue;
        }
        left -= share;
        let spacing = env.probe_levels[0].w * exp2(level);
        let at = (place - env.probe_origin.xyz) / spacing - PROBE_SHIFT + normal * PROBE_LIFT;
        var lights: array<vec2<f32>, 8>;
        var sum = vec2<f32>(0.0);
        for (var corner = 0u; corner < 8u; corner++) {
            let probe = probe_far_corner(at, normal, level, spacing, corner);
            let own_at = vec2<f32>(probe.slot.x + env.probe_size.x * probe.slot.y, probe.slot.z + env.probe_size.z * level) * PROBE_LIGHT_TEXELS * texel;
            lights[corner] = vec2<f32>(probe_far_bright(probe_lit(at_normal + own_at).rgb), probe.says * probe.sees);
            sum += vec2<f32>(lights[corner].x, 1.0) * lights[corner].y;
        }
        let mean = sum.x / max(sum.y, 1.0e-20);
        var middle = 0.0;
        for (var corner = 0u; corner < 8u && mean > 0.0; corner++) {
            // One that is black is as dark as a fiftieth of the mean.
            middle += lights[corner].y * log(max(lights[corner].x / mean, 0.02));
        }
        unlike += share * smoothstep(PROBE_FAR_UNLIKE.x, PROBE_FAR_UNLIKE.y, -middle / max(sum.y, 1.0e-20));
    }
    return unlike;
}

// How many steps of the probes from something that glows a place asks it itself: all of its light as far as the first, none from
// the second on.
const PROBE_FAR_BESIDE: vec2<f32> = vec2<f32>(1.0, 2.0);
// A square of eight by eight texels notes which things those are, a bit each. Where there are more of them than bits one stands for
// several.
const PROBE_FAR_BESIDES: u32 = 1024u;
// And so many of the list one of its rays looks through, or one from what a lamp lights nearby. Elsewhere it is `PROBE_GLOWS`.
const PROBE_FAR_BESIDE_GLOWS: u32 = 128u;
var<workgroup> probe_far_besides: array<atomic<u32>, PROBE_FAR_BESIDES / 32u>;

// The step of the widest grid whose places ask that way: past it every place has rays of its own anyway.
fn probe_far_beside_step() -> f32 {
    let first = probe_far_from(PROBE_FAR_WIDE_STEP);
    return select(env.probe_levels[0].w * exp2(min(first, env.probe_size.w - 1.0)), 0.0, first < 1.0);
}

// What glows close enough to anything one could see through the square of texels around `middle`. The whole list for every texel
// would be a hundred lamps for each of a hundred thousand. Each of its 64 texels goes through a part of the list: with one that went
// through all of it while the others waited a street with ninety lamps took a millisecond longer.
fn probe_far_beside_pick(middle: vec2<f32>, first: u32) {
    let texel = contact.depths.z * 2.0 / contact.screen.xy;
    let at = middle * texel - 1.0;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * at.x - contact.ray_up.xyz * at.y;
    let flat = contact.eye.w > 0.5;
    let begins = contact.eye.xyz + select(vec3<f32>(0.0), ray, flat);
    let way = normalize(select(ray, contact.forward.xyz, flat));
    // Every other texel of a row is twice as wide.
    let wide = 8.0 * length(vec2<f32>(length(contact.ray_across.xyz) * texel.x * 2.0, length(contact.ray_up.xyz) * texel.y)) / select(length(ray), 1.0, flat);
    let step = probe_far_beside_step();
    for (var index = first; index < trace_frame.glow_count && step > 0.0; index += 64u) {
        let entry = trace_frame.glows_at + index * TRACE_GLOW_WORDS;
        let middle_of = bitcast<vec3<f32>>(trace_world[entry].xyz);
        let reach = bitcast<f32>(trace_world[entry + 1u].z);
        let off = middle_of - begins;
        let along = dot(off, way);
        let far = reach + step * PROBE_FAR_BESIDE.y;
        if (along > -far && length(off - way * along) < far + wide * select(max(along + far, 0.0), 1.0, flat)) {
            atomicOr(&probe_far_besides[index % PROBE_FAR_BESIDES / 32u], 1u << (index & 31u));
        }
    }
}

// By how much a place is close to what glows (.x) and to what glows but is dark (.y), against a level's own steps.
fn probe_far_beside_near(nearest: vec2<f32>, level: f32) -> vec2<f32> {
    return 1.0 - smoothstep(vec2<f32>(PROBE_FAR_BESIDE.x), vec2<f32>(PROBE_FAR_BESIDE.y), nearest / (env.probe_levels[0].w * exp2(level)));
}

// Where two levels share a place close to something that glows, how much of what they say together stays when each of them loses its own part
// of it to the rays. Of the wider one's light nothing may be left, for it is several times too strong there, and the finer one keeps all of its.
fn probe_far_beside_keeps(place: vec3<f32>, normal: vec3<f32>, nearest: vec2<f32>, last: f32, close: f32) -> f32 {
    let texel = env.probe_flags.yz;
    let at_normal = (probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, probe_light_top())) * texel;
    var left = 1.0;
    var all = 0.0;
    var stays = 0.0;
    // And of what the rays should take and don't the finest that holds the place has the light.
    // ⚠ And how surely it sees the place: where next to none of its probes does, what it says is darker than the picture, which looks farther for one. The
    // end wall of a corridor was dark for a second after somebody had turned round, and then a third lighter at a stroke.
    var surely = 0.0;
    var finest = -1.0;
    var should = 0.0;
    for (var level = 0.0; level <= last && left > 0.01; level += 1.0) {
        let share = left * select(probe_within(level, place), 1.0, level == last);
        // ⚠ Not `<= 0.0`: Direct3D 12's old compiler may take it that a number held to 0 and 1 is never quite either.
        if (share < 1.0e-6) {
            continue;
        }
        left -= share;
        let spacing = env.probe_levels[0].w * exp2(level);
        let at = (place - env.probe_origin.xyz) / spacing - PROBE_SHIFT + normal * PROBE_LIFT;
        var sum = vec3<f32>(0.0);
        for (var corner = 0u; corner < 8u; corner++) {
            let probe = probe_far_corner(at, normal, level, spacing, corner);
            let own_at = vec2<f32>(probe.slot.x + env.probe_size.x * probe.slot.y, probe.slot.z + env.probe_size.z * level) * PROBE_LIGHT_TEXELS * texel;
            let sees = max(probe.sees * probe.sees * probe.sees * probe.surely, 1.0e-6);
            sum += vec3<f32>(vec2<f32>(probe_far_bright(probe_lit(at_normal + own_at).rgb), 1.0) * sees, 1.0) * probe.says;
        }
        let light = sum.x / max(sum.y, 1.0e-20);
        let near = probe_far_beside_near(nearest, level).x;
        all += share * light;
        stays += share * light * (1.0 - near);
        should += share * near;
        surely = select(surely, min(sum.y / max(PROBE_LEVEL_HEARD.x * sum.z, 1.0e-20), 1.0), finest < 0.0);
        finest = select(finest, light, finest < 0.0);
    }
    return mix(1.0, clamp((stays + (should - close) * finest) / max(all * (1.0 - close), 1.0e-20), 0.0, 1.0), surely);
}

// How close a place is to something that glows, against the steps of the probes that know it, 0 to 1. A probe beside a flame has
// its light as strong as it is there, and a wall a step away would take it for its own; the next probe has a fraction of it.
// .y is how much of the probes' light stays then (`probe_far_beside_keeps`).
fn probe_far_beside(place: vec3<f32>, normal: vec3<f32>) -> vec2<f32> {
    // And the nearest of those that are dark.
    var nearest = vec2<f32>(1.0e9);
    for (var word = 0u; word * 32u < min(trace_frame.glow_count, PROBE_FAR_BESIDES); word++) {
        for (var bits = atomicLoad(&probe_far_besides[word]); bits != 0u; bits &= bits - 1u) {
            for (var index = word * 32u + firstTrailingBit(bits); index < trace_frame.glow_count; index += PROBE_FAR_BESIDES) {
                let entry = trace_frame.glows_at + index * TRACE_GLOW_WORDS;
                let thing = trace_world[entry + 1u];
                let off = distance(bitcast<vec3<f32>>(trace_world[entry].xyz), place) - bitcast<f32>(thing.z);
                nearest = min(nearest, select(vec2<f32>(off, 1.0e9), vec2<f32>(1.0e9, off), thing.w != 0u));
            }
        }
    }
    // Most of a picture has none.
    var close = 0.0;
    var keeps = 1.0;
    if (min(nearest.x, nearest.y) < PROBE_FAR_BESIDE.y * probe_far_beside_step()) {
        // In steps as long as the levels that hold the place have them, each by how much it does. By the one that holds half of it the rays lost
        // their say all at once: for who walks up to a window the wall under its sill was 40 of 255 lighter from one picture to the next.
        let last = min(probe_far_from(PROBE_FAR_WIDE_STEP), env.probe_size.w - 1.0);
        var step = env.probe_levels[0].w * exp2(last);
        var between = false;
        for (var level = last - 1.0; level >= 0.0; level -= 1.0) {
            let within = probe_within(level, place);
            // ⚠ A wider one than the finest counts only where it holds more than half: the next one learns later of a light that comes on, and with fewer rays
            // the upper part of a wall across a street was too dark for two seconds after a sign had come on.
            let counts = select(max(2.0 * within - 1.0, 0.0), within, level < 1.0);
            step = mix(step, env.probe_levels[0].w * exp2(level), counts);
            between = between || (within > 0.002 && within < 0.998);
        }
        let near = 1.0 - smoothstep(vec2<f32>(PROBE_FAR_BESIDE.x), vec2<f32>(PROBE_FAR_BESIDE.y), nearest / step);
        if (between && nearest.x < PROBE_FAR_BESIDE.y * probe_far_beside_step()) {
            // ⚠ Also where the rays have no share any more by the mixed steps: the wider level still has a part of the place then, and its light is much
            // too strong so near to a flame. A pale band ran over the pillar beside a torch for who walked up to it, 15 of 255 within a tenth of a second.
            keeps = probe_far_beside_keeps(place, normal, nearest, last, near.x);
        }
        // One that is close to both has the lit one's, and says no number that means a dark one. What only loses something is close by the least
        // there is: who asks no ray isn't shown with less.
        close = select(min(near.y, PROBE_FAR_BESIDE_DARK), max(near.x, PROBE_FAR_BESIDE_DARK + 1.0 / 255.0), near.x > 0.0 || keeps < 0.996);
    }
    return vec2<f32>(close, keeps);
}

// One of four texels looks, another one in every picture: up or out from the place, and up from the way to who looks. For
// each texel that asks: how far only the wide grids know it, how far it is past the last, and then how often it has
// looked, how often something was in the way, and how often the way to who looks was outdoors. Beside it which way it faces.
// Where that way has a roof everything has something over it, and what counts is whether one of the probes sees the place.
@compute @workgroup_size(8, 8)
fn cs_probe_far_test(@builtin(global_invocation_id) id: vec3<u32>, @builtin(workgroup_id) square: vec3<u32>, @builtin(local_invocation_index) turn_of: u32) {
    let every_other = contact.screen.z > 0.5;
    probe_far_beside_pick((vec2<f32>(square.xy) * 8.0 + 4.0) * vec2<f32>(select(1.0, 2.0, every_other), 1.0), turn_of);
    workgroupBarrier();
    var texel = vec2<i32>(id.xy);
    if (every_other) {
        texel.x = 2 * texel.x + (texel.y & 1);
    }
    if (any(texel >= vec2<i32>(textureDimensions(probe_far_raw)))) {
        // Nobody looks there, but the last texel of an odd row may ask it: all of the probes' light stays.
        textureStore(probe_far_tested, vec2<i32>(id.xy), vec4<u32>(0u, 0xff000000u, 0u, 0u));
        return;
    }
    let raw = textureLoad(probe_far_raw, texel, 0);
    let line = unpack2x16float(raw.w).x;
    // Which way it faces fills three bytes of the word, the fourth has how much of the probes' light stays: all of it but beside a flame.
    var faces = raw.z | 0xff000000u;
    var says = 0u;
    if (line > 0.0) {
        let place = probe_far_place(texel, line);
        let share = probe_far_share(contact.eye.xyz + place);
        // Close to something that glows it tells how close, for the share it can be asked again.
        let glows = probe_far_beside(contact.eye.xyz + place, probe_far_normal(raw.z));
        let close = glows.x;
        faces = (raw.z & 0xffffffu) | (u32(glows.y * 255.0 + 0.5) << 24u);
        let tells = select(share.x, max(close, 1.0 / 255.0), close > 0.0);
        if (max(tells, share.y) > 0.0) {
            says = u32(tells * 255.0 + 0.5) | (u32(share.y * 255.0 + 0.5) << 8u) | select(0u, 1u << 31u, close > 0.0);
            let turn = probe_far_view.now.x;
            // A picture alone has no other one in which the rest of them look.
            let every = probe_far_view.now.z > 1u;
            // Nearer than the wide grids only what stands under something asks for rays.
            let wider = probe_far_past(PROBE_FAR_WIDE_STEP, contact.eye.xyz + place);
            let near = wider <= 0.0;
            // Nothing there is past the last grid, and in place of that it tells how unlike its probes are, of what a lamp lights. One that is taken
            // over has what rays found, dark where the probes would be wrong, and one beside it that asks goes by its word.
            if (wider < 0.4 && share.x > 0.0 && share.y <= 0.0 && (probe_taken_over(raw) || probe_far_brighter(vec3<f32>(unpack2x16float(raw.x & 0x7fff7fffu), unpack2x16float(raw.y & 0x7fff7fffu).x)) > 0.0)) {
                says |= u32(probe_far_unlike(contact.eye.xyz + place, probe_far_normal(raw.z)) * 255.0 + 0.5) << 8u;
            }
            if (every || (!probe_far_rests(id.xy, place) && ((id.x ^ turn) & 1u) == 0u && ((id.y ^ (turn >> 1u)) & 1u) == 0u)) {
                let normal = probe_far_normal(raw.z);
                let leaves = probe_far_leaves(place, normal);
                let looks = probe_far_view.now.z;
                let own = select(probe_far_number(id.xy >> vec2<u32>(1u)) >> 2u, probe_far_number(id.xy), every);
                let others = select(16u, 64u, every);
                let turned = probe_far_turned(turn, id.xy);
                for (var look = 0u; look < looks; look++) {
                    let number = look * others + own;
                    let chances = fract(vec2<f32>((f32(number) + 0.5) / f32(looks * others), f32(number) * 0.6180339887) + turned);
                    var way = probe_far_way(normal, chances);
                    way.y = abs(way.y);
                    let along = fract(f32(number) * 0.7548776662 + turned.x);
                    let aside = fract(vec2<f32>(f32(number) * 0.5698402910, f32(number) * 0.3819660113) + turned) - 0.5;
                    let there = contact.eye.xyz + place * (1.0 - mix(0.35, 0.95, along));
                    // And where nothing is over it, it doesn't matter from where that is seen.
                    var blocked = near && trace_blocked_out(leaves, way, PROBE_FAR_ROOF);
                    let covered = (blocked || !near) && trace_blocked(there, normalize(vec3<f32>(aside.x, 1.0, aside.y)), PROBE_FAR_UP);
                    if (near) {
                        blocked = blocked && !covered;
                    } else if (!covered) {
                        blocked = trace_blocked_out(leaves, way, PROBE_FAR_ROOF);
                    } else {
                        blocked = probe_far_hidden(contact.eye.xyz + place, normal, leaves + normal * (PROBE_FAR_OFF * length(place)), vec3<f32>(chances, along));
                    }
                    says += (1u << 16u) + select(0u, 1u << 21u, blocked) + select(1u << 26u, 0u, covered);
                }
            }
        }
    }
    textureStore(probe_far_tested, vec2<i32>(id.xy), vec4<u32>(says, faces, 0u, 0u));
}

// ─── And its light ─────────────────────────────────────────────────────────

// Whether the rays of a place begin inside of something that is closed: a ball around somebody's limb isn't, their skin
// is all that is there (`TRACE_OUT`). Far away they begin some centimetres off their surface
// (`probe_far_leaves`), and a house may stand less than that over its lawn: the last pixel before it looks under its edge.
// ⚠ It is asked in every picture, and not only of what is new or shows a lot of its surface: the others went on sending rays out of the next
// slat of a fence, and it had brown stripes for whoever stood before it.
fn probe_far_inside(place: vec3<f32>, normal: vec3<f32>, leaves: vec3<f32>) -> bool {
    let far = length(place);
    let texel = length(contact.ray_across.xyz) * 2.0 / contact.screen.x * contact.depths.z * far;
    let along = texel / max(abs(dot(place, normal)) / far, 0.02);
    return contact.eye.w <= 0.5 && trace_closest_out(leaves, -place / far, max(along, PROBE_FAR_LONG)).behind;
}

// Whether a thing gives light of its own, by its material and without the picture on it.
fn probe_far_glows(instance: u32) -> bool {
    let record = instance * TRACE_INSTANCE_WORDS;
    return (trace_world[record + 3u].w & TRACE_UNLIT) != 0u || any(bitcast<vec3<f32>>(trace_world[record + 5u].xyz) > vec3<f32>(0.0));
}

// Whether `inner` is in a twig or a bar: something slim along `normal` and to one side as well. A board, a deck or a lamp panel isn't,
// and nothing that glows is: a tube under a ceiling has the same gap over it as a panel.
fn probe_far_slim(inner: vec3<f32>, normal: vec3<f32>) -> bool {
    let over = trace_closest_out(inner, normal, PROBE_FAR_SLIM);
    if (!over.behind || probe_far_glows(over.instance)) {
        return false;
    }
    var side = normalize(cross(normal, select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), abs(normal.y) > 0.75)));
    for (var turn = 0u; turn < 2u; turn++) {
        let one = trace_closest_out(inner, side, PROBE_FAR_SLIM);
        if (one.behind && trace_closest_out(inner, -side, PROBE_FAR_SLIM - one.at).behind) {
            return true;
        }
        side = cross(normal, side);
    }
    return false;
}

// Where the rays of a place begin, and in .w whether they do. The next bar of a fence far away, or the next twig of a tree, is closer than the
// centimetres they begin off a surface, and its side had none of its light. So there they begin closer. ⚠ Not in a house or a deck over its
// lawn: there that is the gap under it. Nor in a lamp right under a ceiling: that gap has so much light that the ceiling around the lamp was
// white after a turn.
fn probe_far_begins(place: vec3<f32>, normal: vec3<f32>) -> vec4<f32> {
    let leaves = probe_far_leaves(place, normal);
    if (!probe_far_inside(place, normal, leaves)) {
        return vec4<f32>(leaves, 1.0);
    }
    if (!probe_far_slim(leaves, normal)) {
        return vec4<f32>(leaves, 0.0);
    }
    let closer = mix(contact.eye.xyz + place, leaves, PROBE_FAR_CLOSER);
    return vec4<f32>(closer, select(1.0, 0.0, probe_far_inside(place, normal, closer)));
}

// ─── What glows ────────────────────────────────────────────────────────────

// A place far away asks one of them as well (light_probe_update.wgsl): the wall that a small lamp panel lights had blotches that
// drifted.

fn probe_far_ask(place: vec3<f32>, normal: vec3<f32>, which: vec2<f32>, where_on: vec2<f32>, stride: u32) -> ProbeAsked {
    var asked = probe_glow_ask(place, normal, which.x, u32(which.y * f32(stride)), stride);
    if (asked.chosen != TRACE_NOTHING) {
        // Somewhere on one of its triangles.
        let entry = trace_world[trace_frame.glows_at + asked.chosen * TRACE_GLOW_WORDS + 1u];
        let record = entry.x * TRACE_INSTANCE_WORDS;
        let side = probe_glow_side(record, entry.y, place, asked.pick, TRACE_NOTHING);
        if (side.likely > 0.0) {
            let there = probe_glow_spot(record, side.triangle, where_on);
            let far = max(length(there - place), 1.0e-4);
            let way = (there - place) / far;
            let leans = dot(way, normal) / PROBE_PI;
            if (leans > 0.0) {
                let hit = trace_closest_out(place, way, far * 1.001 + 1.0e-3);
                if (probe_glow_found(asked.chosen, side.triangle, hit)) {
                    asked.light = trace_surface(hit, place, way).glow * (leans / (leans + probe_glow_likely(asked, asked.chosen, side.triangle, side.likely, way, far)));
                }
            }
        }
    }
    return asked;
}

// How much of its light a ray has that met `hit` by chance.
fn probe_far_met(asked: ProbeAsked, hit: TraceHit, way: vec3<f32>) -> f32 {
    let likely = probe_glow_met(asked, hit, way);
    let leans = max(dot(way, asked.normal), 0.0) / PROBE_PI;
    return select(leans / max(leans + likely, 1.0e-20), 1.0, likely <= 0.0);
}

// Chance `which` of a way, of those after its first ray. Each of them turns by itself from picture to picture. Turned together
// they met the same few of all ways in however many pictures, and a white garage was darker than in a still picture.
fn probe_far_drawn(number: u32, which: u32, turned: vec2<f32>) -> vec2<f32> {
    return fract(probe_far_chance(number * 128u + which) + probe_far_chance(bitcast<u32>(turned.x) + which));
}

// What comes back along a ray that leaves `begins` off a surface that faces `normal`, one of those ways by `chances`. Before that the
// surface asks something that glows, of every `stride`th, `which` of them by chance. From `known_from` on the probes tell.
// Close to something that glows (`is_close`) they only don't know that light, and tell the rest from the first surface on where they
// stand close together (`PROBE_FAR_TRUSTED`), but not what is right beside it (`PROBE_FAR_GAP`). Else a closed cave has daylight.
// Every surface on the way asks in the same line, before its next ray leaves: each line that sends out a ray has the whole walk
// through the scene in it, and Direct3D 12's old compiler takes its time for every one.
fn probe_far_path(begins: vec3<f32>, normal: vec3<f32>, which_first: vec2<f32>, chances: vec2<f32>, stride_first: u32, number: u32, turned: vec2<f32>, bounces: u32, known_from: u32, is_close: bool) -> vec3<f32> {
    var from_here = begins;
    var faces = normal;
    var way = probe_far_way(normal, chances);
    var which_one = which_first;
    var where_on = chances;
    var stride = stride_first;
    var light = vec3<f32>(0.0);
    var through = vec3<f32>(1.0);
    // What the surface has that the last ray met, but for what it asks.
    var glow = vec3<f32>(0.0);
    var color = vec3<f32>(1.0);
    var straight = vec3<f32>(0.0);
    for (var bounce = 0u; bounce <= bounces; bounce++) {
        let asked = probe_far_ask(from_here, faces, which_one, where_on, stride);
        light += through * (glow + color * (asked.light + straight));
        if (bounce == bounces) {
            break;
        }
        through *= color;
        let which = bounce * 5u;
        if (bounce > 2u) {
            let goes_on = min(max(through.x, max(through.y, through.z)), 0.95);
            if (probe_far_drawn(number, which - 3u, turned).x >= goes_on) {
                break;
            }
            through /= goes_on;
        }
        let hit = trace_closest_out(from_here, way, TRACE_SUN_FAR);
        if (hit.instance == TRACE_NOTHING) {
            light += through * probe_sky(way);
            break;
        }
        let thing = trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w;
        if (hit.behind && (thing & TRACE_TWO_SIDED) == 0u) {
            break;
        }
        let surface = trace_surface(hit, from_here, way);
        let matte = surface.base * (1.0 - 0.07 * PROBE_SHINE) + 0.05 * PROBE_SHINE;
        color = min(mix(matte, surface.base, surface.metallic), vec3<f32>(PROBE_WHITEST));
        glow = select(surface.glow * probe_far_met(asked, hit, way), vec3<f32>(0.0), trace_glass(hit.instance));
        let leaves = trace_leave(surface);
        straight = probe_straight(surface, leaves, probe_far_drawn(number, which, turned));
        let step = env.probe_levels[0].w;
        if (bounce >= known_from || (is_close && hit.at >= PROBE_FAR_GAP * step && probe_within(max(floor(log2(PROBE_FAR_TRUSTED / step)), 0.0), surface.position) >= 0.5)) {
            let known = probe_light(surface.position, surface.normal, surface.normal, surface.normal, false, -way, 0.0);
            if (known.seen >= PROBE_FAR_KNOWN) {
                let sky = min(known.share, 1.0 - probe_within(env.probe_size.w - 1.0, surface.position));
                light += through * (glow + color * (known.matte.rgb + straight + sh_irradiance(surface.normal) * (env.lighting.y * sky)));
                break;
            }
        }
        from_here = leaves;
        faces = surface.normal;
        way = probe_far_way(surface.normal, probe_far_drawn(number, which + 1u, turned));
        which_one = probe_far_drawn(number, which + 3u, turned);
        where_on = probe_far_drawn(number, which + 4u, turned);
        stride = probe_glow_stride();
    }
    return light;
}

// Of a part's texels each has one group of the list out of as many as they are shared among, and of the next as many another one.
// What lies beside each other in the picture lies beside each other in the list, and by that no part has all of a dear corner.
@compute @workgroup_size(64)
fn cs_probe_far(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) within_group: u32) {
    let head = probe_far_list[0];
    let cut = probe_far_cut(head, probe_far_part);
    let step = probe_far_part.which % cut.x;
    let share = probe_far_part.which / cut.x;
    let turned_by = (group.x * 40503u) >> 3u;
    let place_of = (group.x * cut.y + (share + turned_by) % cut.y) * 64u + within_group;
    if (share >= cut.y || place_of >= head.x) {
        return;
    }
    let first = probe_far_list[1u + place_of * 2u];
    // One that shares nothing of its own takes what the others have. And one in the open needs none.
    if ((first.x >> 31u) != 0u || (first.y & 0xffffu) == 0u) {
        return;
    }
    let texel = vec2<u32>(first.x, first.x >> 14u) & vec2<u32>(0x0fffu, 0x1fffu);
    let told = probe_far_list[2u + place_of * 2u];
    let line = unpack2x16float(told.w).x;
    let normal = probe_far_normal(told.z);
    let place = probe_far_shown(vec2<i32>(texel), probe_far_place(vec2<i32>(texel), line), normal);
    let cell = vec2<u32>(select(texel.x, texel.x >> 1u, contact.screen.z > 0.5), texel.y);
    let due = probe_far_due(cell, first, head.z, head.w);
    if (due.x == 0u) {
        return;
    }
    let starts = probe_far_begins(place, normal);
    if (starts.w == 0.0) {
        return;
    }
    let leaves = starts.xyz;
    let within = probe_far_within(first.x);
    var begins = leaves;
    if (within) {
        let off = PROBE_FAR_OFF * length(place);
        let over = trace_closest_out(leaves, normal, off);
        // Right behind a lamp nobody sees it, and the others have the light there.
        if (over.instance != TRACE_NOTHING && trace_world[over.instance * TRACE_INSTANCE_WORDS + 7u].w != 0u) {
            return;
        }
        begins += normal * select(0.5 * over.at, off, over.instance == TRACE_NOTHING);
    }
    let bounces = select(PROBE_FAR_BOUNCES.x, PROBE_FAR_BOUNCES.y, (head.w & PROBE_FAR_STILL) != 0u);
    let rays = probe_far_rays(first.x, head.y, head.w);
    // What has just come into view is held against the others and the probes below, and a still picture has rays enough.
    let whole = (first.x & PROBE_FAR_FIRST) != 0u || (head.w & PROBE_FAR_STILL) != 0u;
    let open = select(probe_far_open(unpack4x8unorm(first.y).z, normal), 0.0, whole || (first.x & PROBE_FAR_ITSELF) != 0u);
    // How far its place goes over the picture from one to the next. A ray that became due some pictures ago has the number of the texel that
    // showed the place then, as if every texel asked. With the number of now two texels sent the same one while somebody walked, and nobody
    // sent another: the glow before a lit garage was mottled.
    // ⚠ By where the texel's first pixel shows its surface, before and now. What it shows of it (`probe_far_shown`) is up to a texel aside,
    // and held against that everything went over the picture at rest too, sixteen times as far as it was aside.
    let seen = probe_far_seen(probe_far_place(vec2<i32>(texel), line) + probe_far_view.moved.xyz);
    let went = pack2x16float(select(vec2<f32>(0.0), seen.xy - vec2<f32>(texel), seen.z > 0.0 && all(abs(seen.xy - vec2<f32>(texel)) < vec2<f32>(64.0)) && !whole));
    // All that follows the first way of a ray goes by the texel it is now, and while somebody moves by this picture. ⚠ Who comes nearer has more
    // texels on a surface than before, so two of them go back to one, and sent the same ray in one picture or some pictures apart. Both got into
    // the gap over a lamp, and a lucky find is held down only as long as it is one (`cs_probe_far_gather`). With a chance of its own for each, not
    // spread over a square as these are, a dark corridor was less steady by a twentieth.
    let moves = dot(unpack2x16float(went), unpack2x16float(went)) > 1.0e-4;
    // How many rays it sends for each turn, for how many turns, how long ago the last one was and how far they lie apart: in one number,
    // for all of this waits while its rays are on their way, and how many texels a graphics card has side by side goes by that.
    let since_turn = probe_far_since_turn(cell, first, head.z, head.w);
    let sends = vec4<u32>(rays, due.x, since_turn);
    let waits = sends.x | (sends.y << 8u) | (sends.z << 16u) | (sends.w << 24u);
    var light = select(vec3<f32>(0.0), probe_far_sums[place_of].rgb, step > 0u);
    // Close to something that glows each ray looks through more of the list than others do: with a third of it two of three wouldn't
    // know of the thing beside them, and in a street with ninety lamps the glow of a sign was grainy. So does one that leaves what a lamp
    // lights, nearer than the wide grids. ⚠ The lamps it didn't look for it met by chance alone: a find so rare and so bright that hardly any
    // of it counts until hundreds of rays are known, and the upper edge of a wall was too dark for four seconds after a sign came on. Near is
    // what `cs_probe_far_pick` calls so, for it lists these places.
    let is_close = probe_far_is_close(first.x);
    let by_lamp = probe_far_past(PROBE_FAR_WIDE_STEP, contact.eye.xyz + place) < 0.45 && probe_far_brighter(vec3<f32>(unpack2x16float(told.x & 0x7fff7fffu), unpack2x16float(told.y & 0x7fff7fffu).x)) > 0.0;
    let stride = select(probe_glow_stride(), max((trace_frame.glow_count + PROBE_FAR_BESIDE_GLOWS - 1u) / PROBE_FAR_BESIDE_GLOWS, 1u), is_close || by_lamp);
    // The two that found most.
    var most = vec3<f32>(0.0);
    var second = vec3<f32>(0.0);
    let eyes = vec3<f32>(0.2126, 0.7152, 0.0722);
    let last = rays * due.x * (step + 1u) / cut.x;
    for (var ray = rays * due.x * step / cut.x; ray < last; ray++) {
        let each = waits & 0xffu;
        let then = vec2<i32>(round(vec2<f32>(texel) + unpack2x16float(went) * f32(((waits >> 16u) & 0xffu) + (waits >> 24u) * (ray / each))));
        let had = vec2<u32>(vec2<i32>(select(then.x, then.x >> 1u, contact.screen.z > 0.5), then.y));
        let turned = probe_far_turned(due.y - ray / each, had);
        let number = (ray % each) * 64u + probe_far_number(had);
        let chances = fract(vec2<f32>((f32(number) + 0.5) / f32(each * 64u), f32(number) * 0.6180339887) + turned);
        let which = fract(f32(number) * vec2<f32>(0.7548776662, 0.5698402910) + turned.yx);
        let after = (ray % each) * 64u + probe_far_number(cell);
        let after_turned = probe_far_turned(due.y - ray / each + select(0u, probe_far_view.now.x * 64u, moves), cell);
        let known_from = select(bounces, PROBE_FAR_KNOWN_FROM, probe_far_drawn(after, 126u, after_turned).x < open);
        let found = min(probe_far_path(begins, normal, which, chances, stride, after, after_turned, bounces, known_from, is_close), vec3<f32>(1000.0));
        light += found;
        if (dot(found, eyes) > dot(most, eyes)) {
            second = most;
            most = found;
        } else if (dot(found, eyes) > dot(second, eyes)) {
            second = found;
        }
    }
    if (step + 1u < cut.x) {
        probe_far_sums[place_of] = vec4<f32>(light, 0.0);
        return;
    }
    // What has just come into view may have nobody beside it to hold a lucky find against (`cs_probe_far_gather`): a post a pixel
    // wide was as bright as the garage beside it for a picture, for one or two of its eight rays. So it says beside its light how
    // much of that is left where those two count for no more than all the others and what the probes have.
    var left = 1.0;
    if ((first.x & PROBE_FAR_FIRST) != 0u && (head.w & PROBE_FAR_STILL) == 0u) {
        let two = dot(most + second, eyes);
        // ⚠ Without the signs, which say how old a texel's light is (`probe_aged`): below nothing it made every find a lucky one,
        // and a post was dark until its next rays.
        let guess = vec3<f32>(unpack2x16float(told.x & 0x7fff7fffu), unpack2x16float(told.y & 0x7fff7fffu).x);
        let others = dot(light - most - second + guess, eyes) + 1.0e-4;
        left = 1.0 - max(two - others, 0.0) / max(dot(light, eyes), 1.0e-20);
    }
    let sent = (waits & 0xffu) * ((waits >> 8u) & 0xffu);
    light /= f32(sent);
    // What isn't a number is below none: it brings nothing.
    light = select(vec3<f32>(0.0), light, light < vec3<f32>(1.0e30));
    textureStore(probe_far_made, vec2<i32>(cell), vec4<f32>(probe_far_with_left(light, left), probe_far_said(sent, 0u)));
}
