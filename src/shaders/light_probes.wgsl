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
//                 off its point of the grid, and how much it knows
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
// How much of a probe's light finds its way to where it doesn't see, when the
// probe is as near as can be and what is between lies close to the surface.
const PROBE_GAP: f32 = 1.2;
// Over how many steps from its edge a level gives way to the next.
const PROBE_FADE: f32 = 1.0;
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
    return max(ENV_TABLE, env.probe_size.z * env.probe_size.w);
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
    return vec2<f32>(ENV_TABLE + slot.x + env.probe_size.x * slot.y, slot.z + env.probe_size.z * f32(level));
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

struct ProbeLight {
    // The light around the surface's normal, over pi: what a white matte surface
    // sends on. In w, how much of what the surface faces is open sky.
    matte: vec4<f32>,
    // The light from a narrow cone around the direction a mirror would look in,
    // and how much of the cone is open sky.
    mirror: vec4<f32>,
    // How much of it the probes can't tell: 1 when nothing.
    share: f32,
    // Whether any of them sees the surface, 0 to 1: with 0 the light above is a guess.
    seen: f32,
};

// The light the probes have for a surface at `position`; without `shiny`,
// nothing around `mirror`. `face` is the normal of the surface itself, which says
// where it has room: by a normal map's, light would end in jags along the grain.
// Every lit pixel comes through here, and what it holds at once decides how many
// pixels a graphics card shades side by side: hence one sum over all levels, and
// nothing kept that can be had again for less.
fn probe_light(position: vec3<f32>, face: vec3<f32>, normal: vec3<f32>, mirror: vec3<f32>, shiny: bool) -> ProbeLight {
    let texel = env.probe_flags.yz;
    let light_step = texel * PROBE_LIGHT_TEXELS;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let light_top = probe_light_top();
    let reach_top = light_top + 2.0 * probe_shine_below();
    let at_normal = (probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top)) * texel;
    let at_mirror = (probe_inside(probe_fold(mirror), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below())) * texel;
    var total = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 0.0);
    var weights = 0.0;
    for (var level = 0.0; level < env.probe_size.w; level += 1.0) {
        let there = probe_within(level, position) * total.share;
        if (there <= 0.0) {
            continue;
        }
        // Where among the eight probes around it the point asks: the slot of the
        // first, and how far from there to the others.
        let spacing = env.probe_levels[0].w * exp2(level);
        let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT) + face * PROBE_LIFT;
        let first = probe_slot(floor(asks)) + fract(asks);
        var known = 0.0;
        var clear = 0.0;
        for (var corner = 0u; corner < 8u; corner++) {
            let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
            let after = floor(first) + upper;
            let place = select(after, vec3<f32>(0.0), after + 0.5 >= env.probe_size.xyz);
            let column = place.x + env.probe_size.x * place.y;
            let row = place.z + env.probe_size.z * level;
            let state = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(ENV_TABLE + column, row)), 0);
            let aside = upper - fract(first);
            let between = 1.0 - abs(aside);
            let near = between.x * between.y * between.z;
            known += near * abs(state.w);
            // From the surface to the probe. One behind the surface has light from
            // in front of it that the surface itself keeps away.
            let probe = face * PROBE_LIFT + aside + state.xyz;
            let before = dot(probe, face);
            if (state.w <= 0.0 || before <= 0.0) {
                continue;
            }

            // How likely the probe sees the point, from how far it sees that way
            // and how much that varies (Donnelly and Lauritzen 2006, Majercik and
            // others 2019).
            let away = face * PROBE_SIGHT - probe;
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
            // Where none of them sees the surface it lies in a gap, and little light
            // finds its way in: more past what is close to it (a ball on the floor)
            // than past what is not (a wall). One hardly in front of it sees it too.
            var close = from_there / max(nearness.x, from_there);
            close *= close;
            clear = max(clear, saturate(before * 12.0) * max(saturate(near * 50.0) * smoothstep(0.05, 0.5, sees), PROBE_GAP * near * close));
            var weight = sees * sees * sees;
            // A little of the light behind a wall can be more than all there is here.
            weight *= saturate(weight * weight * 25.0) * faces;
            let corner_at = vec2<f32>(column, row) * light_step;
            let light = textureSampleLevel(env_brdf_lut, env_sampler, at_normal + corner_at, 0.0);
            // And where none sees the surface well, those with the most light are the
            // most likely to stand behind that wall.
            let bright = dot(light.rgb, vec3<f32>(50.0));
            weight = max(weight, 1.0e-6 * close * close) * mix(1.0 / (1.0 + bright * bright), 1.0, saturate(weight * 20.0)) * (near + 1.0e-4) * there;
            total.matte += light * weight;
            if (shiny) {
                total.mirror += textureSampleLevel(env_brdf_lut, env_sampler, at_mirror + corner_at, 0.0) * weight;
            }
            weights += weight;
        }
        total.seen += there * known * saturate(clear);
        total.share -= there * known;
        if (total.share < 0.004) {
            break;
        }
    }
    let reached = total.seen / max(weights, 1.0e-20);
    total.seen /= max(1.0 - total.share, 1.0e-4);
    total.matte *= reached;
    total.mirror *= reached;
    return total;
}

// ─── What a lit surface asks ───────────────────────────────────────────────

// The light around the surface's normal, over pi. Where no probe knows, the
// sky's, as without probes.
fn probe_matte(found: ProbeLight, normal: vec3<f32>) -> vec3<f32> {
    return found.matte.rgb + sh_irradiance(normal) * (env.lighting.y * found.share);
}

// The same of the light that arrives at a surface's back and shines through it,
// when `front` is what its front gets. Inside something solid no probe sees:
// there what is around it on this side has to do.
fn probe_behind(position: vec3<f32>, normal: vec3<f32>, front: vec3<f32>) -> vec3<f32> {
    let found = probe_light(position, -normal, -normal, -normal, false);
    return probe_matte(found, -normal) + front * ((1.0 - found.share) * (1.0 - found.seen));
}

// The middle of what a surface `roughness` rough shows, when `mirror` is where a
// smooth one looks: seen from low down it keeps the lower part of it to itself,
// and what is left leans up.
fn probe_lean(mirror: vec3<f32>, normal: vec3<f32>, roughness: f32) -> vec3<f32> {
    let low = 1.0 - saturate(dot(mirror, normal));
    return normalize(mirror + normal * (0.65 * smoothstep(0.1, 0.7, roughness) * low * sqrt(low)));
}

// What a surface `roughness` rough shows of its surroundings around `mirror`,
// from light asked for around `probe_lean` of it.
fn probe_mirror(found: ProbeLight, mirror: vec3<f32>, normal: vec3<f32>, roughness: f32) -> vec3<f32> {
    if (env.probe_flags.x > 0.5) {
        // A reflection probe's: it was taken in here.
        return env_specular_sample(mirror, roughness) * env.lighting.z;
    }
    // The narrow cone is as wide as what a surface half rough shows. A rougher
    // one shows some of what a matte one does as well.
    let wide = saturate((roughness - 0.4) / (PROBE_DULL - 0.4));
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
