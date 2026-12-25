// The light that has bounced as a picture of its own, smaller than the scene's
// (docs/RENDERING.md → "Bounced light", `gpu/light_picture.zig`): the light probes are asked once
// for every texel of it, before the scene is drawn. `probe_light_here` in pbr.wgsl takes it from
// there.
//
// Concatenated after light_probes.wgsl, contact_view.wgsl and light_contact.wgsl, whose
// bindings are in group 1 here. Each texel is of the upper left one of its pixels.

// What the probes say: a `ProbeTexel`. The light in a narrow cone. And by how much the light grows, as
// a share, with a normal that leans this way, and in w how much of it is open sky.
@group(1) @binding(4) var probe_made_texel: texture_storage_2d<rgba32uint, write>;
@group(1) @binding(5) var probe_made_mirror: texture_storage_2d<rgba16float, write>;
@group(1) @binding(6) var probe_made_way: texture_storage_2d<rgba16float, write>;

// All that a texel tells the ones around it, which is one read for each of them: the light and in w
// how much of it the probes can't tell, the way the surface with that light faces, 1 over how far away
// it is (`probe_open_line`; the sky's is less than -1), and what things close by leave of the light.
struct ProbeTexel {
    light: vec4<f32>,
    faces: vec3<f32>,
    line: f32,
    left: f32,
};

fn probe_packed(texel: ProbeTexel) -> vec4<u32> {
    let light = min(texel.light, vec4<f32>(65000.0));
    return vec4<u32>(pack2x16float(light.xy), pack2x16float(light.zw), pack2x16snorm(probe_fold(texel.faces)), pack2x16float(vec2<f32>(texel.line, texel.left)));
}

fn probe_unpacked(texel: vec4<u32>) -> ProbeTexel {
    let last = unpack2x16float(texel.w);
    return ProbeTexel(vec4<f32>(unpack2x16float(texel.x), unpack2x16float(texel.y)), normalize(probe_unfold(unpack2x16snorm(texel.z))), last.x, last.y);
}

// `probe_tilts` in the world, for a surface with that normal.
fn probe_way(normal: vec3<f32>) -> vec3<f32> {
    let flat = probe_fold(normal);
    // To the middle of the square, over whose edge the picture goes on elsewhere.
    let by = select(vec2<f32>(0.5), vec2<f32>(-0.5), flat > vec2<f32>(0.0));
    let texel = 2.0 / (PROBE_LIGHT_TEXELS - 1.0);
    let right = (normalize(probe_unfold(flat + vec2<f32>(by.x * texel, 0.0))) - normal) / by.x;
    let down = (normalize(probe_unfold(flat + vec2<f32>(0.0, by.y * texel))) - normal) / by.y;
    let square = vec3<f32>(dot(right, right), dot(right, down), dot(down, down));
    let both = max(square.x * square.z - square.y * square.y, 1.0e-6);
    return (right * (probe_tilts.x * square.z - probe_tilts.y * square.y) + down * (probe_tilts.y * square.x - probe_tilts.x * square.y)) / both;
}

@compute @workgroup_size(8, 8)
fn cs_probe_picture(@builtin(global_invocation_id) id: vec3<u32>) {
    if (any(id.xy >= textureDimensions(probe_made_texel))) {
        return;
    }
    let texel = vec2<i32>(id.xy);
    let pixel = texel * probe_texel_pixels();
    let depth = contact_depth_at(pixel);
    let line = probe_open_line(depth);
    let slope = probe_open_slope(pixel, line);
    let at = vec2<f32>(pixel);
    let place = probe_open_place(at, line);
    let right = probe_open_place(at + vec2<f32>(1.0, 0.0), line + slope.x) - place;
    let down = probe_open_place(at + vec2<f32>(0.0, 1.0), line + slope.y) - place;
    let facing = cross(right, down);
    if (depth >= 1.0 || dot(facing, facing) <= 0.0) {
        // Nothing is so near that this is its light.
        textureStore(probe_made_texel, texel, probe_packed(ProbeTexel(vec4<f32>(0.0), vec3<f32>(0.0, 1.0, 0.0), -PROBE_OPEN_FARTHEST, 0.0)));
        textureStore(probe_made_mirror, texel, vec4<f32>(0.0));
        textureStore(probe_made_way, texel, vec4<f32>(0.0));
        return;
    }
    let towards = select(-normalize(place), -contact.forward.xyz, contact.eye.w > 0.5);
    var normal = normalize(facing);
    normal = select(-normal, normal, dot(normal, towards) > 0.0);
    let open = probe_open_at(texel, place, normal, towards, contact_metres(depth));
    // As `probe_nearer` has it in pbr.wgsl, from the middle of its pixels.
    let back = select(-place, towards * contact_metres(depth), contact.eye.w > 0.5);
    let nearer = back * min((length(right) + length(down)) * 0.5 / max(length(back), 1.0e-4), 0.1);
    let mirror = probe_lean(reflect(-towards, normal), normal, PROBE_SHINE_ROUGH);
    let found = probe_light(contact.eye.xyz + place + nearer, normal, normal, mirror, true, back);
    // What things close by keep away, and less of that where the probes have seen little: what
    // they guess is dark already.
    let left = 1.0 - (1.0 - open) * (0.5 + 0.5 * found.seen);
    textureStore(probe_made_texel, texel, probe_packed(ProbeTexel(vec4<f32>(found.matte.rgb, found.share), normal, line, left)));
    textureStore(probe_made_mirror, texel, found.mirror);
    textureStore(probe_made_way, texel, vec4<f32>(probe_way(normal), found.matte.w));
}

// ─── The air before it ─────────────────────────────────────────────────────

@group(1) @binding(15) var probe_made_air: texture_storage_2d<rgba16float, write>;

// The light at a place in the air as a cell keeps it: from everywhere on average, and how much
// more of it there is towards x, y and z.
struct ProbeAir {
    around: vec4<f32>,
    along_x: vec4<f32>,
    along_y: vec4<f32>,
    along_z: vec4<f32>,
};

// `air` and `share` of a light that is so much towards x, y and z, and so much against them.
fn probe_air_with(air: ProbeAir, x: vec4<f32>, y: vec4<f32>, z: vec4<f32>, less_x: vec4<f32>, less_y: vec4<f32>, less_z: vec4<f32>, share: f32) -> ProbeAir {
    return ProbeAir(
        air.around + (x + y + z + less_x + less_y + less_z) * (share / 6.0),
        air.along_x + (x - less_x) * (share * 0.5),
        air.along_y + (y - less_y) * (share * 0.5),
        air.along_z + (z - less_z) * (share * 0.5),
    );
}

// The open sky's light on what faces along `axis`.
fn probe_sky_air(axis: vec3<f32>) -> vec4<f32> {
    return vec4<f32>(sh_irradiance(axis) * env.lighting.y, 1.0);
}

// The light around `position`, and the sky's where the probes can't tell. As `probe_mean` finds
// it: a probe counts by how near it is and whether it sees the place.
fn probe_around(position: vec3<f32>) -> ProbeAir {
    let texel = env.probe_flags.yz;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let reach_top = probe_light_top() + 2.0 * probe_shine_below();
    let last = i32(PROBE_LIGHT_TEXELS) - 1;
    let none = ProbeAir(vec4<f32>(0.0), vec4<f32>(0.0), vec4<f32>(0.0), vec4<f32>(0.0));
    var total = none;
    var rest = 1.0;
    for (var level = 0.0; level < env.probe_size.w; level += 1.0) {
        let there = probe_within(level, position) * rest;
        if (there <= 0.0) {
            continue;
        }
        let spacing = env.probe_levels[0].w * exp2(level);
        let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT);
        let first = probe_slot(floor(asks)) + fract(asks);
        var light = none;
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
            // The texels that look along each axis: up is in the middle (`probe_fold`).
            let begins = vec2<i32>(probe_light_corner(place, u32(level)));
            light = probe_air_with(
                light,
                textureLoad(env_brdf_lut, begins + vec2<i32>(last, last / 2), 0),
                textureLoad(env_brdf_lut, begins + vec2<i32>(last / 2), 0),
                textureLoad(env_brdf_lut, begins + vec2<i32>(last / 2, last), 0),
                textureLoad(env_brdf_lut, begins + vec2<i32>(0, last / 2), 0),
                textureLoad(env_brdf_lut, begins, 0),
                textureLoad(env_brdf_lut, begins + vec2<i32>(last / 2, 0), 0),
                weight,
            );
            weights += weight;
        }
        // Where none sees it, the next level is asked, and after the last it is dark.
        if (level + 1.5 < env.probe_size.w) {
            known *= saturate(clear / PROBE_DIM);
        }
        let share = there * known;
        let part = share * clear / max(weights, 1.0e-20);
        total = ProbeAir(total.around + light.around * part, total.along_x + light.along_x * part, total.along_y + light.along_y * part, total.along_z + light.along_z * part);
        rest -= share;
        if (rest < 0.004) {
            break;
        }
    }
    return probe_air_with(
        total,
        probe_sky_air(vec3<f32>(1.0, 0.0, 0.0)),
        probe_sky_air(vec3<f32>(0.0, 1.0, 0.0)),
        probe_sky_air(vec3<f32>(0.0, 0.0, 1.0)),
        probe_sky_air(vec3<f32>(-1.0, 0.0, 0.0)),
        probe_sky_air(vec3<f32>(0.0, -1.0, 0.0)),
        probe_sky_air(vec3<f32>(0.0, 0.0, -1.0)),
        rest,
    );
}

// What is before the farthest thing its part of the picture shows. A cell behind that has the
// light right before it: what is drawn close to a wall takes a part of both, and light in the
// room behind has no way through.
@compute @workgroup_size(8, 8)
fn cs_probe_air(@builtin(global_invocation_id) id: vec3<u32>) {
    let cells = vec2<u32>(PROBE_AIR_CELLS.xy);
    let turns = id.xy / cells;
    let across = vec2<f32>(id.xy - turns * cells);
    var depth = 0.0;
    for (var look = 0u; look < 16u; look++) {
        let spot = across + (vec2<f32>(f32(look & 3u), f32(look >> 2u)) + 0.5) * 0.25;
        depth = max(depth, contact_depth_at(vec2<i32>(spot / PROBE_AIR_CELLS.xy * contact.screen.xy)));
    }
    var metres = probe_air_metres(f32(turns.x) + f32(turns.y) * PROBE_AIR_BESIDE);
    if (depth < 1.0) {
        let ends = contact_metres(depth);
        metres = min(metres, ends - 0.02 * abs(ends));
    }
    let at = (across + 0.5) / PROBE_AIR_CELLS.xy;
    let ray = contact.ray_middle.xyz + contact.ray_across.xyz * (at.x * 2.0 - 1.0) + contact.ray_up.xyz * (1.0 - at.y * 2.0);
    let place = select(ray * metres, ray + contact.forward.xyz * metres, contact.eye.w > 0.5);
    let air = probe_around(contact.eye.xyz + place);
    let below = vec2<i32>(0, i32(PROBE_AIR_ROWS));
    let texel = vec2<i32>(id.xy);
    textureStore(probe_made_air, texel, air.around);
    textureStore(probe_made_air, texel + below, air.along_x);
    textureStore(probe_made_air, texel + below * 2, air.along_y);
    textureStore(probe_made_air, texel + below * 3, air.along_z);
}

// ─── Evenly along a surface ────────────────────────────────────────────────

@group(1) @binding(8) var probe_raw_texel: texture_2d<u32>;
@group(1) @binding(9) var probe_raw_mirror: texture_2d<f32>;
@group(1) @binding(10) var probe_raw_way: texture_2d<f32>;
// The same with the light of the places around it, and the way they face on average: that light is
// such a surface's.
@group(1) @binding(12) var probe_gathered: texture_2d<u32>;
@group(1) @binding(13) var probe_made_gathered: texture_storage_2d<rgba32uint, write>;
@group(1) @binding(14) var probe_made_picture: texture_storage_2d<rgba16float, write>;

// From one step of the grid to the next the light changes by more than it does in the world, for
// another eight probes are asked: dashes on a floor. So a texel has the light of the places
// around it on its surface as well. How far around it, as a share of the reach of the shade where
// things touch; in metres at most, for of the two places on each way the second must not lie
// behind a wall that the first has stepped over; and in texels at most.
const PROBE_EVEN_WIDE: f32 = 0.45;
const PROBE_EVEN_MOST: f32 = 0.24;
const PROBE_EVEN_TEXELS: f32 = 40.0;

fn probe_even_wide() -> f32 {
    return min(PROBE_EVEN_WIDE * contact.depths.w, PROBE_EVEN_MOST);
}

// How much `there`, which is `texel`, belongs to the surface through `place` that faces along `normal`,
// in x. In y how far it stands out from it, and in z how far away it is, in metres.
fn probe_even_same(texel: vec2<i32>, there: ProbeTexel, place: vec3<f32>, normal: vec3<f32>, room: f32) -> vec3<f32> {
    let apart = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), there.line) - place;
    let out = dot(apart, normal);
    return vec3<f32>(saturate(1.5 - 1.5 * abs(out) / room) * saturate(5.0 * dot(there.faces, normal) - 4.0), out, length(apart));
}

// Two places on each of four ways, which are turned in every one of four by four texels.
@compute @workgroup_size(8, 8)
fn cs_probe_gather(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    var out = probe_unpacked(textureLoad(probe_raw_texel, texel, 0));
    if (out.line > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), out.line);
        let normal = out.faces;
        let metres = select(1.0 / max(out.line, 1.0e-6), out.line, contact.eye.w > 0.5);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
        let reach = probe_even_wide();
        let wide = reach * min(1.0, contact.depths.z * PROBE_EVEN_TEXELS / max(probe_open_wide(metres) * reach / contact.depths.w, 1.0e-3));
        // Two ways along the surface, as the picture has them.
        let along = normalize(cross(normal, select(vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 1.0, 0.0), abs(normal.x) > 0.7)));
        let aside = cross(normal, along);
        let middle = contact.view_proj * vec4<f32>(place, 1.0);
        let one = contact.view_proj * vec4<f32>(along * wide, 0.0);
        let other = contact.view_proj * vec4<f32>(aside * wide, 0.0);
        let turn = probe_open_turn(texel);
        var weights = 1.0;
        for (var way = 0u; way < 4u; way++) {
            let angle = (f32(way) + turn.x) * (0.5 * PROBE_OPEN_PI);
            let there = one * cos(angle) + other * sin(angle);
            var free = 1.0;
            for (var far = 0u; far < 2u; far++) {
                let clip = middle + there * ((f32(far) + 0.2 + 0.8 * turn.y) * 0.5);
                if (clip.w <= 0.0) {
                    break;
                }
                let at = vec2<i32>(floor((clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * contact.screen.xy / contact.depths.z));
                if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                    break;
                }
                let held = probe_unpacked(textureLoad(probe_raw_texel, at, 0));
                let same = probe_even_same(at, held, place, normal, room);
                let weight = same.x * free;
                out.faces += held.faces * weight;
                out.light += held.light * weight;
                weights += weight;
                // What stands out keeps the light behind it to itself.
                free *= saturate(1.5 - 1.5 * same.y / room);
            }
        }
        out.light /= weights;
    }
    textureStore(probe_made_gathered, texel, probe_packed(out));
}

// Those sixteen together have looked all around, and what they found is the light, and how much of
// it is left. Where two things touch the lighter one is as closed in as the darker one is there: of
// a ball the picture shows the last of it from too far aside to tell, but the floor it stands on
// knows. Into the probes' texture, two by two.
@compute @workgroup_size(8, 8)
fn cs_probe_show(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    let own = probe_unpacked(textureLoad(probe_raw_texel, texel, 0));
    var out = probe_unpacked(textureLoad(probe_gathered, texel, 0));
    if (own.line > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
        let metres = select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
        // What is left where things touch, by those on its surface and by those of what stands on it.
        var near = vec2<f32>(own.left, 1.0);
        var touched = vec2<f32>(0.0);
        // And by all sixteen, whatever they show.
        var around = near;
        for (var turn = 0; turn < 16; turn++) {
            let at = texel + vec2<i32>(turn % 4, turn / 4) - 2;
            if (turn == 10 || any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            // On a floor seen from low down the next texel but one is far away.
            let there = probe_unpacked(textureLoad(probe_gathered, at, 0));
            let same = probe_even_same(at, there, place, own.faces, room);
            let weight = same.x * saturate(2.0 - same.z / (0.5 * probe_even_wide()));
            out.light += there.light * weight;
            out.faces += there.faces * weight;
            near += vec2<f32>(there.left, 1.0) * weight;
            around += vec2<f32>(there.left, 1.0) * select(0.0, 1.0, there.line > -1.0);
            let meets = saturate(1.0 - 2.0 * same.z / contact.depths.w) * saturate(same.y / (PROBE_OPEN_APART * contact.depths.w));
            touched += vec2<f32>(there.left, 1.0) * meets;
        }
        out.light /= near.y;
        // One that has hardly another on its surface, at the rim of a thing, doesn't know which way
        // it faces: all that is around seems to stand before it. It is no black dot among the others.
        out.left = mix(around.x / around.y, near.x / near.y, saturate((near.y - 4.0) / 3.0));
        // At the line itself half of the sixteen are the other thing's, and a few of those are near.
        out.left = min(out.left, mix(out.left, touched.x / max(touched.y, 1.0e-6), saturate(touched.y / 3.0)));
    }
    // A narrow cone's light comes from the same probes.
    let mirror = textureLoad(probe_raw_mirror, texel, 0);
    let evens = clamp(out.light.rgb / max(own.light.rgb, vec3<f32>(1.0e-5)), vec3<f32>(0.25), vec3<f32>(4.0));
    let way = textureLoad(probe_raw_way, texel, 0);
    let corner = texel + vec2<i32>(0, i32(env.probe_picture.x));
    textureStore(probe_made_picture, corner, vec4<f32>(out.light.rgb, way.w) * out.left);
    textureStore(probe_made_picture, corner + vec2<i32>(sides.x, 0), vec4<f32>(mirror.rgb * evens, mirror.w));
    textureStore(probe_made_picture, corner + vec2<i32>(0, sides.y), vec4<f32>(probe_fold(out.faces), out.line, out.light.w * out.left));
    textureStore(probe_made_picture, corner + sides, vec4<f32>(way.xyz, 0.0));
}
