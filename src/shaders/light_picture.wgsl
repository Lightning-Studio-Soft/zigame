// The light that has bounced as a picture of its own, half as wide and half as high as the
// scene's (docs/RENDERING.md → "Bounced light", `gpu/light_picture.zig`): the light probes are
// asked once for every four pixels, before the scene is drawn. `probe_light_here` in
// light_probes.wgsl takes it from there.
//
// Concatenated after light_probes.wgsl, contact_view.wgsl and light_contact.wgsl, whose
// bindings are in group 1 here. Each texel is of the upper left one of its four pixels.

// What the probes say. The light, and in w what things close by leave of it. The light in a narrow
// cone. The surface: its normal folded flat, 1 over how far away it is (`probe_open_line`), and how
// much of the light the probes can't tell. And by how much the light grows, as a share, with a
// normal that leans this way, and in w how much of it is open sky.
@group(1) @binding(4) var probe_made_matte: texture_storage_2d<rgba16float, write>;
@group(1) @binding(5) var probe_made_mirror: texture_storage_2d<rgba16float, write>;
@group(1) @binding(6) var probe_made_surface: texture_storage_2d<rgba16float, write>;
@group(1) @binding(7) var probe_made_way: texture_storage_2d<rgba16float, write>;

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
    if (any(id.xy >= textureDimensions(probe_made_matte))) {
        return;
    }
    let texel = vec2<i32>(id.xy);
    let pixel = texel * 2;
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
        textureStore(probe_made_matte, texel, vec4<f32>(0.0));
        textureStore(probe_made_mirror, texel, vec4<f32>(0.0));
        textureStore(probe_made_surface, texel, vec4<f32>(0.0, 0.0, -PROBE_OPEN_FARTHEST, 0.0));
        textureStore(probe_made_way, texel, vec4<f32>(0.0));
        return;
    }
    let towards = select(-normalize(place), -contact.forward.xyz, contact.eye.w > 0.5);
    var normal = normalize(facing);
    normal = select(-normal, normal, dot(normal, towards) > 0.0);
    // As `probe_nearer` has it in pbr.wgsl, from the middle of the four.
    let back = select(-place, towards * contact_metres(depth), contact.eye.w > 0.5);
    let nearer = back * min((length(right) + length(down)) * 0.5 / max(length(back), 1.0e-4), 0.1);
    let mirror = probe_lean(reflect(-towards, normal), normal, PROBE_SHINE_ROUGH);
    let found = probe_light(contact.eye.xyz + place + nearer, normal, normal, mirror, true, back);
    // What things close by keep away, and less of that where the probes have seen little: what
    // they guess is dark already.
    let left = 1.0 - (1.0 - textureLoad(probe_openness, texel, 0).x) * (0.5 + 0.5 * found.seen);
    textureStore(probe_made_matte, texel, vec4<f32>(found.matte.rgb, left));
    textureStore(probe_made_mirror, texel, found.mirror);
    textureStore(probe_made_surface, texel, vec4<f32>(probe_fold(normal), line, found.share));
    textureStore(probe_made_way, texel, vec4<f32>(probe_way(normal), found.matte.w));
}

// ─── Evenly along a surface ────────────────────────────────────────────────

@group(1) @binding(8) var probe_raw_matte: texture_2d<f32>;
@group(1) @binding(9) var probe_raw_mirror: texture_2d<f32>;
@group(1) @binding(10) var probe_raw_surface: texture_2d<f32>;
@group(1) @binding(11) var probe_raw_way: texture_2d<f32>;
// The light from the places around it, and in w how much of it the probes can't tell.
@group(1) @binding(12) var probe_gathered: texture_2d<f32>;
@group(1) @binding(13) var probe_made_gathered: texture_storage_2d<rgba16float, write>;
@group(1) @binding(14) var probe_made_picture: texture_storage_2d<rgba16float, write>;

// From one step of the grid to the next the light changes by more than it does in the world, for
// another eight probes are asked: dashes on a floor. So a texel has the light of the places
// around it on its surface as well. How far around it, as a share of the reach of the shade where
// things touch, and in texels at most.
const PROBE_EVEN_WIDE: f32 = 0.33;
const PROBE_EVEN_TEXELS: f32 = 40.0;

// How much a texel whose surface is `there` belongs to the surface through `place` that faces
// along `normal`, in x. In y how far it stands out from it, and in z how far away it is, in metres.
fn probe_even_same(texel: vec2<i32>, there: vec4<f32>, place: vec3<f32>, normal: vec3<f32>, room: f32) -> vec3<f32> {
    let apart = probe_open_place(vec2<f32>(texel * 2), there.z) - place;
    let out = dot(apart, normal);
    let faces = dot(normalize(probe_unfold(there.xy)), normal);
    return vec3<f32>(saturate(1.5 - 1.5 * abs(out) / room) * saturate(5.0 * faces - 4.0), out, length(apart));
}

// Two places on each of four ways, which are turned in every one of four by four texels.
@compute @workgroup_size(8, 8)
fn cs_probe_gather(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_matte));
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    let own = textureLoad(probe_raw_matte, texel, 0).rgb;
    let surface = textureLoad(probe_raw_surface, texel, 0);
    var sum = vec4<f32>(own, surface.w);
    if (surface.z > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * 2), surface.z);
        let normal = normalize(probe_unfold(surface.xy));
        let metres = select(1.0 / max(surface.z, 1.0e-6), surface.z, contact.eye.w > 0.5);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
        let reach = PROBE_EVEN_WIDE * contact.depths.w;
        let wide = reach * min(1.0, 2.0 * PROBE_EVEN_TEXELS / max(probe_open_wide(metres) * PROBE_EVEN_WIDE, 1.0e-3));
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
                let at = vec2<i32>(floor((clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * contact.screen.xy * 0.5));
                if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                    break;
                }
                let held = textureLoad(probe_raw_surface, at, 0);
                let same = probe_even_same(at, held, place, normal, room);
                let weight = same.x * free;
                sum += vec4<f32>(textureLoad(probe_raw_matte, at, 0).rgb, held.w) * weight;
                weights += weight;
                // What stands out keeps the light behind it to itself.
                free *= saturate(1.5 - 1.5 * same.y / room);
            }
        }
        sum /= weights;
    }
    textureStore(probe_made_gathered, texel, sum);
}

// Those sixteen together have looked all around, and what they found is the light. Into the
// probes' texture, two by two.
@compute @workgroup_size(8, 8)
fn cs_probe_show(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_matte));
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    let own = textureLoad(probe_raw_matte, texel, 0);
    let surface = textureLoad(probe_raw_surface, texel, 0);
    var sum = textureLoad(probe_gathered, texel, 0);
    if (surface.z > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * 2), surface.z);
        let normal = normalize(probe_unfold(surface.xy));
        let metres = select(1.0 / max(surface.z, 1.0e-6), surface.z, contact.eye.w > 0.5);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
        var weights = 1.0;
        for (var turn = 0; turn < 16; turn++) {
            let at = texel + vec2<i32>(turn % 4, turn / 4) - 2;
            if (turn == 10 || any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            // On a floor seen from low down the next texel but one is far away.
            let same = probe_even_same(at, textureLoad(probe_raw_surface, at, 0), place, normal, room);
            let weight = same.x * saturate(2.0 - same.z / (0.5 * PROBE_EVEN_WIDE * contact.depths.w));
            sum += textureLoad(probe_gathered, at, 0) * weight;
            weights += weight;
        }
        sum /= weights;
    }
    // A narrow cone's light comes from the same probes.
    let mirror = textureLoad(probe_raw_mirror, texel, 0);
    let evens = clamp(sum.rgb / max(own.rgb, vec3<f32>(1.0e-5)), vec3<f32>(0.25), vec3<f32>(4.0));
    let way = textureLoad(probe_raw_way, texel, 0);
    let corner = texel + vec2<i32>(0, i32(env.probe_picture.x));
    textureStore(probe_made_picture, corner, vec4<f32>(sum.rgb, way.w) * own.w);
    textureStore(probe_made_picture, corner + vec2<i32>(sides.x, 0), vec4<f32>(mirror.rgb * evens, mirror.w));
    textureStore(probe_made_picture, corner + vec2<i32>(0, sides.y), vec4<f32>(surface.xyz, sum.w * own.w));
    textureStore(probe_made_picture, corner + sides, vec4<f32>(way.xyz, 0.0));
}
