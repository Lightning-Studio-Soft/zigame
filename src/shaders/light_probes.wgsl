// Light that has bounced, from probes the engine places by itself
// (docs/RENDERING.md -> "Bounced light"): grids of them around the camera, each
// with its probes twice as far apart as the one inside it. A probe keeps, for
// every direction, the light that arrives there and how far away things are, so
// that a surface takes light only from probes it can see. The probes learn in
// `light_probe_update.wgsl` (`gpu/light_probes.zig`), whose rays ask here for
// the light where they land, as every lit surface does.
//
// Concatenated after `environment.wgsl`. The probes are pictures in one texture,
// `env_brdf_lut`: it stands where the ambient's table otherwise does, with the
// table in its corner, because a lit shader has no slot left for another.
//
//   from the top  the table, and beside it one texel a probe: where it stands
//                 off its point of the grid, and how much it knows. Then one
//                 more: the light from everywhere, on average
//   below that    7 x 7 texels a probe: the light around a direction, over pi,
//                 and in alpha how much of what lies there is open sky
//   below that    the same again of a narrow cone, for what shines
//   below that    15 x 15 texels for two probes side by side: how near things
//                 are, and how far the rays were off that, squared, in red and
//                 green for the first and in blue and alpha for the second.
//                 Nearness is one over the distance in steps of the grid: over a
//                 flat wall it changes evenly with the direction. So how far a
//                 ray is off is measured from the plane it is on, and a wall is
//                 as sure seen at a slant as straight on
//
// A picture of all directions is an octahedron folded flat. The outer texels lie
// on the fold itself, so it can be read smoothly without a border, and straight
// up, straight down and the four sides are texels of their own: most floors and
// walls face one of them. A probe's place in the texture is its number in the
// endless grid, wrapped around: when the camera moves, the probes that stay near
// stay where they are.

// Texels along a probe's pictures.
const PROBE_LIGHT_TEXELS: f32 = 7.0;
const PROBE_REACH_TEXELS: f32 = 15.0;
// How narrow the cone is that shining surfaces read, as the power of a cosine,
// and the roughness of a surface that shows as much.
const PROBE_SHINE_CONE: f32 = 10.0;
const PROBE_SHINE_ROUGH: f32 = 0.5;
// From this roughness on a surface shows only what a matte one does.
const PROBE_DULL: f32 = 0.94;
// How far off its surface a point stands between the probes, in steps of the
// grid, and how far off a probe has to see it: more than the pictures of the
// distance are wrong, less than a thin floor is thick.
const PROBE_LIFT: f32 = 0.25;
const PROBE_SIGHT: f32 = 0.1;
// How far behind what hides it from a probe a surface still gets half of the
// probe's light, in steps: a hand's breadth in under a ball on the floor. And
// what it gets of it however far in it is, as under a car: a gap that somebody
// looks into is open to light as well.
const PROBE_GAP: f32 = 0.12;
const PROBE_DIM: f32 = 0.2;
// How far behind a surface a probe may stand and still say what light it gets, in
// steps, where none in front does: at the lower side of a ball on the floor are
// only those beside it. Probes keep this far off a wall, so none of them is on the
// wall's other side.
const PROBE_BESIDE: f32 = 0.2;
// How far behind what hides it from a probe a surface is, in steps, where the light
// that probe has begins to count as that of the wall's other side, and where it does.
const PROBE_HIDDEN: vec2<f32> = vec2<f32>(0.1, 0.2);
// Over how many steps from its edge a level gives way to the next.
const PROBE_FADE: f32 = 1.0;
// A surface that none of the eight surely sees asks again from nearer to who looks at it, so
// many steps on the way there, and the last of them only where the others find nothing sure.
// That way is free, or it wouldn't be seen, so no wall lies between them. What the first
// eight say still counts by how well they see it, and the others for so much less.
const PROBE_AGAIN_AT: vec3<f32> = vec3<f32>(0.6, 1.4, 2.8);
const PROBE_AGAIN_COUNTS: f32 = 1.0e-3;
const PROBE_AGAIN_ENOUGH: f32 = 0.3;
// How much of the light a surface has that they see and the eight don't, where no shade follows.
const PROBE_UNSHADED: f32 = 0.5;
// And how high over the surface such a probe stands, as a share of how far off it is, where the
// least of its light is left, and from where on all is: what lies in a gap, under a stage, is
// only seen from low down, by those that stand before it in the light.
const PROBE_LOW: vec2<f32> = vec2<f32>(0.05, 0.28);
const PROBE_AGAIN_LEAST: f32 = 0.4;
// How well one of the eight has to see it for that to be enough. The less well it does, the
// larger is the share of the light that the others have.
const PROBE_KNOWN: f32 = 0.95;
// How many times the light of those that surely see it one brings at most that may not. At
// the far edge of what is under a stage they are those out in the light behind it, and the
// others stand in the dark.
const PROBE_DOUBTFUL: f32 = 3.0;
// How well one sees it at most that stands in a gap itself.
const PROBE_SQUEEZED: f32 = 0.88;
// Probes stand far apart, and see the edge of what hides a surface from them in only so many
// directions: an edge they draw is their own. Where they aren't sure of a place, four more on its
// own plane are asked, so many steps beside it, and the mean is taken: how soon they count as much
// as itself. And which part of those that see the place has to see the other one for it to count at
// all, and for all it is worth: behind a wall they are others. The less of the eight see the place
// at all the less they say about that (`PROBE_DIMLY`), and a place that none sees counts too, less
// and less from the first on that does (`PROBE_NOBODY`): it lies in a gap, and no light is there
// that could come through a wall.
const PROBE_SPREADS: f32 = 0.33;
const PROBE_UNSURE: f32 = 8.0;
const PROBE_SAME: vec2<f32> = vec2<f32>(0.2, 0.9);
const PROBE_DIMLY: f32 = 0.2;
const PROBE_NOBODY: f32 = 3.0;
// How far in from half its size a level's edge is, in steps: half a step to its
// last probe, and `PROBE_LIFT`. And how much farther once it has drawn in, which
// is how far off its middle the levels' may be (`sway` in `light_probes.zig`).
const PROBE_EDGE: f32 = 0.75;
const PROBE_SWAY: vec3<f32> = vec3<f32>(1.1, 0.6, 0.6);
// Where probe 0 stands, in steps: floors and walls are built on whole and half
// metres, and a probe in the plane of one sees both of its sides.
const PROBE_SHIFT: vec3<f32> = vec3<f32>(0.38, 0.4, 0.38);

// A direction as a point of the flat square from -1 to 1, up in its middle.
fn probe_fold(direction: vec3<f32>) -> vec2<f32> {
    let flat = direction.xz / (abs(direction.x) + abs(direction.y) + abs(direction.z));
    if (direction.y >= 0.0) {
        return flat;
    }
    return (1.0 - abs(flat.yx)) * select(vec2<f32>(-1.0), vec2<f32>(1.0), flat >= vec2<f32>(0.0));
}

// The way back. Its length isn't 1.
fn probe_unfold(flat: vec2<f32>) -> vec3<f32> {
    let up = 1.0 - abs(flat.x) - abs(flat.y);
    let folded = max(-up, 0.0);
    let side = flat - select(vec2<f32>(-folded), vec2<f32>(folded), flat >= vec2<f32>(0.0));
    return vec3<f32>(side.x, up, side.y);
}

// Where a probe of the endless grid is kept. Half a step keeps the division from
// landing just under a whole number.
fn probe_slot(number: vec3<f32>) -> vec3<f32> {
    return number - floor((number + 0.5) / env.probe_size.xyz) * env.probe_size.xyz;
}

// The row the probes' light begins at.
fn probe_light_top() -> f32 {
    return max(PROBE_TABLE, env.probe_size.z * env.probe_size.w);
}

// The corner of a probe's light, and of the picture of distances it shares.
fn probe_light_corner(slot: vec3<f32>, level: u32) -> vec2<f32> {
    let row = slot.z + env.probe_size.z * f32(level);
    return vec2<f32>((slot.x + env.probe_size.x * slot.y) * PROBE_LIGHT_TEXELS, probe_light_top() + row * PROBE_LIGHT_TEXELS);
}

// From a probe's light to its light in a narrow cone, in rows.
fn probe_shine_below() -> f32 {
    return env.probe_size.z * env.probe_size.w * PROBE_LIGHT_TEXELS;
}

fn probe_reach_corner(slot: vec3<f32>, level: u32) -> vec2<f32> {
    let row = slot.z + env.probe_size.z * f32(level);
    let top = probe_light_top() + 2.0 * probe_shine_below();
    return vec2<f32>((floor(slot.x * 0.5) + env.probe_size.x * 0.5 * slot.y) * PROBE_REACH_TEXELS, top + row * PROBE_REACH_TEXELS);
}

fn probe_state_texel(slot: vec3<f32>, level: u32) -> vec2<f32> {
    return vec2<f32>(PROBE_TABLE + slot.x + env.probe_size.x * slot.y, slot.z + env.probe_size.z * f32(level));
}

fn probe_mean_texel(slot: vec3<f32>, level: u32) -> vec2<f32> {
    return probe_state_texel(slot, level) + vec2<f32>(env.probe_size.x * env.probe_size.y, 0.0);
}

// Where in a picture `texels` wide a folded direction is, in texels from its corner.
fn probe_inside(fold: vec2<f32>, texels: f32) -> vec2<f32> {
    return (fold * 0.5 + 0.5) * (texels - 1.0) + 0.5;
}

// How far inside the part of a level that surfaces ask a point is: 1 well
// inside, 0 at its edge and past it.
fn probe_within(level: f32, position: vec3<f32>) -> f32 {
    let band = env.probe_bands[u32(level)];
    let away = abs(position - band.xyz) / (env.probe_levels[0].w * exp2(level));
    let left = env.probe_size.xyz * 0.5 - PROBE_EDGE - PROBE_SWAY * band.w - away;
    return saturate(min(min(left.x, left.y), left.z) / PROBE_FADE);
}

// The probes' light at `at`, a share of the texture's sides: what is shown. The rays by
// which the probes learn have what is known instead (`light_probes.zig`).
fn probe_lit(at: vec2<f32>) -> vec4<f32> {
    return textureSampleLevel(env_brdf_lut, env_sampler, at, 0.0);
}

struct ProbeLight {
    // The light around the surface's normal, over pi: what a white matte surface
    // sends on. In w, how much of what the surface faces is open sky.
    matte: vec4<f32>,
    // The light from a narrow cone around the direction a mirror would look in,
    // and how much of the cone is open sky.
    mirror: vec4<f32>,
    // How much of it the probes can't tell: 1 when nothing.
    share: f32,
    // How well the surface is seen, 0 to 1: the less, the more is the light above a guess.
    seen: f32,
};

// The light the probes have for a surface at `position`; without `shiny`,
// nothing around `mirror`. `face` is the normal of the surface itself, which says
// where it has room: by a normal map's, light would end in jags along the grain.
// `back` goes from there to who looks at it: an eye, or where a ray began.
// Every lit pixel comes through here, and what it holds at once decides how many
// pixels a graphics card shades side by side: hence one sum over all levels, and
// nothing kept that can be had again for less.
fn probe_light(position: vec3<f32>, face: vec3<f32>, normal: vec3<f32>, mirror: vec3<f32>, shiny: bool, back: vec3<f32>) -> ProbeLight {
    let texel = env.probe_flags.yz;
    let light_step = texel * PROBE_LIGHT_TEXELS;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let light_top = probe_light_top();
    let reach_top = light_top + 2.0 * probe_shine_below();
    let at_normal = (probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top)) * texel;
    let at_mirror = (probe_inside(probe_fold(mirror), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below())) * texel;
    // What the places asked say together, and how many they are.
    var mean = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 0.0, 0.0);
    var places = 0.0;
    // How little the eight are sure of the pixel's own place.
    var unsure = 0.0;
    // How well each of the eight sees the pixel's own place, a byte for each, of two levels.
    var watched = vec4<u32>(0u);
    var of_all = 0.0;
    // How bright another place is at most, and whether anything is known about that.
    var most = vec2<f32>(0.0);
    let sideways = normalize(cross(face, select(vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(1.0, 0.0, 0.0), abs(face.x) < 0.5)));
    // Turned a little, so that the five lie evenly along a wall and across it.
    let across = 0.894 * sideways + 0.447 * cross(face, sideways);
    let along = cross(face, across);
    for (var spot = 0u; spot < select(1u, 5u, PROBE_MARKS); spot++) {
        if (spot == 1u && unsure <= 0.0) {
            break;
        }
        let slide = select(along, across, spot < 3u) * select(select(-PROBE_SPREADS, PROBE_SPREADS, (spot & 1u) == 1u), 0.0, spot == 0u);
        // How well this one is seen by those that see the pixel's own place, and by any.
        var same = 0.0;
        var by_any = 0.0;
        var layer = 0xffffffffu;
        var total = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 0.0);
        var weights = 0.0;
        // How bright what they have is, and how much it counts: of those that see the point past
        // the edge of something, of those that surely see it, and of the same asked nearer.
        var doubtful = vec2<f32>(0.0);
        var certain = vec2<f32>(0.0);
        var again = vec2<f32>(0.0);
        for (var level = 0.0; level < env.probe_size.w; level += 1.0) {
            let there = probe_within(level, position) * total.share;
            if (there <= 0.0) {
                continue;
            }
            // Where among the eight probes around it the point asks: the slot of the
            // first, and how far from there to the others.
            let spacing = env.probe_levels[0].w * exp2(level);
            let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT);
            let at_own = asks + face * PROBE_LIFT;
            let at_surface = at_own + slide;
            layer += 1u;
            var first = probe_slot(floor(at_surface)) + fract(at_surface);
            var known = 0.0;
            var clear = 0.0;
            var plain = 0.0;
            // What a probe asked nearer counts for against the eight, and what those did in all.
            var share = 0.0;
            let sofar = weights;
            // And of the last look, by how little the ones before it found that is sure.
            var last = 1.0;
            // How far nearer to who looks it asks, as a part of `back`.
            var ahead = 0.0;
            for (var corner = 0u; corner < 32u; corner++) {
                let nearer = corner >= 8u;
                if (nearer && (corner & 7u) == 0u) {
                    // One that isn't sure and is brighter than those that are wants to be checked.
                    let doubts = doubtful.x * certain.y - certain.x * doubtful.y;
                    if (corner == 8u) {
                        let seen = min(plain / PROBE_KNOWN, 1.0);
                        unsure += select(0.0, there * known * (1.0 - seen), spot == 0u);
                        share = (1.0 - seen) * max((weights - sofar) / max(seen, 1.0e-3), PROBE_AGAIN_COUNTS);
                    }
                    if (corner == 24u) {
                        last = saturate(1.0 - again.y / PROBE_AGAIN_ENOUGH);
                    }
                    if ((share <= 0.0 && doubts <= 0.01 * (doubtful.x + certain.x) * certain.y) || dot(back, back) == 0.0 || last <= 0.0) {
                        break;
                    }
                    // Not all the way, or it would be in the eye.
                    let long = length(back) / spacing;
                    let farther = select(select(PROBE_AGAIN_AT.z, PROBE_AGAIN_AT.y, corner == 16u), PROBE_AGAIN_AT.x, corner == 8u);
                    ahead = min(farther, long * 0.9) / (long * spacing);
                    let from_there = asks + back * ahead;
                    first = probe_slot(floor(from_there)) + fract(from_there);
                }
                let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
                let after = floor(first) + upper;
                let place = select(after, vec3<f32>(0.0), after + 0.5 >= env.probe_size.xyz);
                let column = place.x + env.probe_size.x * place.y;
                let row = place.z + env.probe_size.z * level;
                let state = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(PROBE_TABLE + column, row)), 0);
                let aside = upper - fract(first);
                let between = 1.0 - abs(aside);
                // One that stands in a gap has its say evenly over where it stands: straight up and
                // down again it would be a dash across a floor that somebody sees from low down.
                let evenly = mix(between * (3.0 - 2.0 * between), vec3<f32>(1.0), saturate(state.w));
                let near = between.x * between.y * between.z;
                if (!nearer) {
                    known += near * select(0.0, 1.0, state.w != 0.0);
                }
                // From the surface to the probe. One behind the surface has light from
                // in front of it that the surface itself keeps away: it counts where
                // no other does. In the air nothing is behind anything.
                let probe = select(face, vec3<f32>(0.0), nearer) * PROBE_LIFT + aside + state.xyz;
                let before = select(dot(probe, face), 1.0, nearer);
                if (state.w <= 0.0 || before <= -PROBE_BESIDE) {
                    continue;
                }

                // How likely the probe sees the point, from how far it sees that way
                // and how much that varies (Donnelly and Lauritzen 2006, Majercik and
                // others 2019).
                let away = select(face, vec3<f32>(0.0), nearer) * PROBE_SIGHT - probe;
                let couple = floor(place.x * 0.5);
                let at_reach = vec2<f32>(couple + env.probe_size.x * 0.5 * place.y, row) * reach_step
                    + (probe_inside(probe_fold(away), PROBE_REACH_TEXELS) + vec2<f32>(0.0, reach_top)) * texel;
                let pair = textureSampleLevel(env_brdf_lut, env_sampler, at_reach, 0.0);
                let nearness = select(pair.xy, pair.zw, place.x > 2.0 * couple + 0.5);
                let from_there = inverseSqrt(max(dot(away, away), 1.0e-4));
                let past = max(nearness.x - from_there, 0.0);
                let varies = max(nearness.y, nearness.x * nearness.x * 4.0e-4) + 1.0e-12;
                let sees = varies / (varies + past * past);
                let faces = saturate(before / PROBE_LIFT);
                // Where none of them sees the surface it lies in a gap: under a ball on the
                // floor, or a car. How much light finds its way in there says the one that
                // is least hidden, by how far behind what is in its way the surface lies.
                let behind = past / (from_there * max(nearness.x, from_there));
                let around = max(PROBE_GAP * PROBE_GAP / (PROBE_GAP * PROBE_GAP + behind * behind), PROBE_DIM);
                // It has a say bit by bit as it becomes one of the eight, and as it comes
                // out from behind the surface: no edge shows where it does.
                let joins = saturate(min((before + PROBE_BESIDE) * 3.0, 8.0 * min(min(between.x, between.y), between.z)));
                let plainly = joins * smoothstep(0.05, 0.5, sees);
                let hidden = PROBE_HIDDEN * min(1.0, 0.75 / spacing);
                let shown = 1.0 - smoothstep(hidden.x, hidden.y, behind);
                // Which of the eight see the pixel's own place, and how many of those another one:
                // behind a wall they are not the same.
                if (!nearer) {
                    let which = floor(at_surface) + upper - floor(at_own);
                    let among = all(which == clamp(which, vec3<f32>(0.0), vec3<f32>(1.0))) && layer < 2u;
                    let bits = 8u * (u32(which.x) + 2u * (u32(which.y) & 1u));
                    let lane = vec4<u32>(2u * layer + u32(which.z)) == vec4<u32>(0u, 1u, 2u, 3u);
                    let sight = joins * sees * shown;
                    by_any += there * sight;
                    if (spot == 0u) {
                        watched += select(vec4<u32>(0u), vec4<u32>(u32(sight * 255.0) << bits), lane);
                        of_all += there * sight;
                    } else if (among) {
                        let kept = dot(select(vec4<u32>(0u), watched, lane), vec4<u32>(1u));
                        same += there * sight * f32((kept >> bits) & 255u) / 255.0;
                    }
                }
                // One squeezed into a gap knows the gap, and the floor beside it less well.
                plain = max(plain, plainly * shown * mix(PROBE_SQUEEZED, 1.0, smoothstep(0.5, 1.0, state.w)));
                // At the edge of a thing a texel holds the thing and what lies beyond it: the
                // surface may be behind the nearer of the two.
                let nearest = nearness.x + max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
                let at_most = max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there));
                let surely = 1.0 - smoothstep(hidden.x, hidden.y, at_most);
                // A picture that is shaded where things touch (light_contact.wgsl) needs no guess
                // of how closed in the surface is where the air before it is seen. Where nothing
                // shades it, a ray's end for one, half of the light is a fair one.
                var comes = 1.0;
                if (!nearer) {
                    clear = max(clear, max(plainly, joins * around));
                } else {
                    clear = max(clear, plainly * last * select(PROBE_UNSHADED, 1.0, PROBE_MARKS && env.probe_origin.w > 0.5));
                    // One in the gap itself knows how dark it is there.
                    let whole_way = probe + back * ahead;
                    let high = dot(whole_way, face) * inverseSqrt(max(dot(whole_way, whole_way), 1.0e-6));
                    comes = mix(PROBE_AGAIN_LEAST, 1.0, max(smoothstep(PROBE_LOW.x, PROBE_LOW.y, high), 1.0 - state.w));
                }
                var weight = sees * sees * sees;
                // A little of the light behind a wall can be more than all there is here.
                weight *= saturate(weight * weight * 25.0) * faces;
                let corner_at = vec2<f32>(column, row) * light_step;
                let light = probe_lit(at_normal + corner_at);
                // And where none sees the surface well, those with the most light are the
                // most likely to stand behind that wall. So is one that sees past the edge
                // of a roof, and by how far what it sees varies might see what is under it.
                let bright = dot(light.rgb, vec3<f32>(50.0));
                let sure = saturate(weight * 20.0) * shown;
                weight = max(weight, 1.0e-6 * joins * around * around) * mix(1.0 / (1.0 + bright * bright), 1.0, sure) * (near + 1.0e-4 * joins) * there * state.w;
                // The last look has a say where the ones before have almost none.
                weight *= select(1.0, 0.02 * last, corner >= 24u);
                let says = vec2<f32>(bright, 1.0) * weight;
                certain += says * select(surely, 0.0, nearer);
                again += says * select(0.0, surely, nearer);
                // It is heard as one that is sure even where it has next to no say.
                let even = evenly.x * evenly.y * evenly.z;
                doubtful += says * (even * select(1.0 - surely, 0.0, nearer));
                weight *= even * select(1.0, share, nearer);
                total.matte += light * (weight * comes);
                if (shiny) {
                    total.mirror += probe_lit(at_mirror + corner_at) * (weight * comes);
                }
                weights += weight;
            }
            // Where all eight are inside something or behind the surface, as under what is
            // larger than a step, it is dark: the next level's stand in there as well.
            total.seen += there * known * clear;
            total.share -= there * known;
            if (total.share < 0.004) {
                break;
            }
        }
        // Those that see the point past the edge of something may stand behind a wall: they bring
        // no more than a few times the light that one of the others has, here or nearer to who
        // looks: none in the dark. Where there is no other they are believed.
        let others = max(certain.x / (certain.y + 1.0e-4 * weights + 1.0e-20), again.x / (again.y + 1.0e-5 * weights + 1.0e-20));
        let heard = saturate(100.0 * (certain.y + again.y) / max(weights, 1.0e-20));
        let too_much = heard * max(doubtful.x - doubtful.y * others * PROBE_DOUBTFUL, 0.0) / max(dot(total.matte.rgb, vec3<f32>(50.0)), 1.0e-20);
        var reached = total.seen * saturate(1.0 - too_much) / max(weights, 1.0e-20);
        // Of another place no more than one that isn't sure may bring to this one.
        if (spot == 0u) {
            most = vec2<f32>(others * PROBE_DOUBTFUL, heard);
        } else {
            reached *= mix(1.0, saturate(most.x / max(dot(total.matte.rgb, vec3<f32>(50.0)) * reached, 1.0e-20)), most.y);
        }
        total.seen /= max(1.0 - total.share, 1.0e-4);
        total.matte *= reached;
        total.mirror *= reached;
        let vouched = smoothstep(PROBE_SAME.x, PROBE_SAME.y, same / (of_all + PROBE_DIMLY));
        let counts = select(saturate(unsure * PROBE_UNSURE) * max(vouched, 1.0 - saturate(PROBE_NOBODY * by_any)), 1.0, spot == 0u);
        mean.matte += total.matte * counts;
        mean.mirror += total.mirror * counts;
        mean.share += total.share * counts;
        mean.seen += total.seen * counts;
        places += counts;
    }
    return ProbeLight(mean.matte / places, mean.mirror / places, mean.share / places, mean.seen / places);
}

// ─── What the air asks ─────────────────────────────────────────────────────

// The light from everywhere around a place in the air, on average, and in w how
// much of it the probes can't tell. Fog has no side that it faces: a probe counts
// by how near it is and whether it sees the place. Where none does it is dark,
// since most such places are inside something.
fn probe_mean(position: vec3<f32>) -> vec4<f32> {
    let texel = env.probe_flags.yz;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let reach_top = probe_light_top() + 2.0 * probe_shine_below();
    let means = PROBE_TABLE + env.probe_size.x * env.probe_size.y;
    var total = vec4<f32>(0.0, 0.0, 0.0, 1.0);
    for (var level = 0.0; level < env.probe_size.w; level += 1.0) {
        let there = probe_within(level, position) * total.w;
        if (there <= 0.0) {
            continue;
        }
        let spacing = env.probe_levels[0].w * exp2(level);
        let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT);
        let first = probe_slot(floor(asks)) + fract(asks);
        var light = vec3<f32>(0.0);
        var weights = 0.0;
        var known = 0.0;
        var clear = 0.0;
        for (var corner = 0u; corner < 8u; corner++) {
            let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
            let after = floor(first) + upper;
            let place = select(after, vec3<f32>(0.0), after + 0.5 >= env.probe_size.xyz);
            let column = place.x + env.probe_size.x * place.y;
            let row = place.z + env.probe_size.z * level;
            let state = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(PROBE_TABLE + column, row)), 0);
            let aside = upper - fract(first);
            let between = 1.0 - abs(aside);
            let near = between.x * between.y * between.z;
            known += near * select(0.0, 1.0, state.w != 0.0);
            if (state.w <= 0.0) {
                continue;
            }
            // As `probe_light` finds out whether a probe sees a surface.
            let away = -(aside + state.xyz);
            let couple = floor(place.x * 0.5);
            let at_reach = vec2<f32>(couple + env.probe_size.x * 0.5 * place.y, row) * reach_step
                + (probe_inside(probe_fold(away), PROBE_REACH_TEXELS) + vec2<f32>(0.0, reach_top)) * texel;
            let pair = textureSampleLevel(env_brdf_lut, env_sampler, at_reach, 0.0);
            let nearness = select(pair.xy, pair.zw, place.x > 2.0 * couple + 0.5);
            let from_there = inverseSqrt(max(dot(away, away), 1.0e-4));
            let past = max(nearness.x - from_there, 0.0);
            let varies = max(nearness.y, nearness.x * nearness.x * 4.0e-4) + 1.0e-12;
            let sees = varies / (varies + past * past);
            clear = max(clear, saturate(8.0 * min(min(between.x, between.y), between.z)) * smoothstep(0.05, 0.5, sees));
            var weight = sees * sees * sees;
            weight *= saturate(weight * weight * 25.0) * (near + 1.0e-4);
            light += textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(means + column, row)), 0).rgb * weight;
            weights += weight;
        }
        // Where none sees it, the next level is asked, and after the last it is dark.
        if (level + 1.5 < env.probe_size.w) {
            known *= saturate(clear / PROBE_DIM);
        }
        let share = there * known;
        total += vec4<f32>(light * (share * clear / max(weights, 1.0e-20)), -share);
        if (total.w < 0.004) {
            break;
        }
    }
    return total;
}

// ─── What a lit surface asks ───────────────────────────────────────────────

// The light around the surface's normal, over pi. Where no probe knows, the
// sky's, as without probes. A flash of lightning is over before they could learn it,
// so it lights whatever sees the open sky.
fn probe_matte(found: ProbeLight, normal: vec3<f32>) -> vec3<f32> {
    let flash = vec3<f32>(0.74, 0.84, 1.0) * env.probe_flags.w;
    return found.matte.rgb + flash * found.matte.w + sh_irradiance(normal) * (env.lighting.y * found.share);
}

// The same of the light that arrives at a surface's back and shines through it,
// when `front` is what its front gets. Inside something solid no probe sees:
// there what is around it on this side has to do.
fn probe_behind(position: vec3<f32>, normal: vec3<f32>, front: vec3<f32>) -> vec3<f32> {
    let found = probe_light(position, -normal, -normal, -normal, false, vec3<f32>(0.0));
    return probe_matte(found, -normal) + front * ((1.0 - found.share) * (1.0 - found.seen));
}

// The middle of what a surface `roughness` rough shows, when `mirror` is where a
// smooth one looks: seen from low down it keeps the lower part of it to itself,
// and what is left leans up.
fn probe_lean(mirror: vec3<f32>, normal: vec3<f32>, roughness: f32) -> vec3<f32> {
    let low = 1.0 - saturate(dot(mirror, normal));
    return normalize(mirror + normal * (0.65 * smoothstep(0.1, 0.7, roughness) * low * sqrt(low)));
}

// The narrow cone is as wide as what a surface half rough shows. A rougher one shows some of
// what a matte one does as well: so much.
fn probe_dull(roughness: f32) -> f32 {
    return saturate((roughness - 0.4) / (PROBE_DULL - 0.4));
}

// What a surface `roughness` rough shows of its surroundings around `mirror`,
// from light asked for around `probe_lean` of it.
fn probe_mirror(found: ProbeLight, mirror: vec3<f32>, normal: vec3<f32>, roughness: f32) -> vec3<f32> {
    if (env.probe_flags.x > 0.5) {
        // A reflection probe's: it was taken in here.
        return env_specular_sample(mirror, roughness) * env.lighting.z;
    }
    let wide = probe_dull(roughness);
    let seen = mix(found.mirror, found.matte, wide);
    let bare = seen.a * abs(env.lighting.z - env.lighting.y) + found.share * env.lighting.z;
    if (roughness >= PROBE_SHINE_ROUGH && bare < 0.002) {
        return seen.rgb;
    }
    let sky = mix(env_specular_sample(probe_lean(mirror, normal, roughness), PROBE_SHINE_ROUGH), sh_irradiance(normal), wide);
    let rough = seen.rgb + sky * (seen.a * (env.lighting.z - env.lighting.y) + found.share * env.lighting.z);
    if (roughness >= PROBE_SHINE_ROUGH) {
        return rough;
    }
    // A smoother one shows less than a cone: past the middle of an edge it has
    // all of the sky, from the sky's own picture, and before it none.
    let open = saturate(seen.a + found.share);
    let half_edge = mix(0.12, 0.5, roughness / PROBE_SHINE_ROUGH);
    let sharp = smoothstep(0.5 - half_edge, 0.5 + half_edge, open);
    let things = max(seen.rgb - sky * (seen.a * env.lighting.y), vec3<f32>(0.0));
    let clear = env_specular_sample(mirror, roughness) * (sharp * env.lighting.z)
        + things * min((1.0 - sharp) / max(1.0 - open, 1.0e-3), 1.0)
        + sky * (max(open - sharp, 0.0) * env.lighting.z);
    return mix(clear, rough, smoothstep(0.35, PROBE_SHINE_ROUGH, roughness));
}
