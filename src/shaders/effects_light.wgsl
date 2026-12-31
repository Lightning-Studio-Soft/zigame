// The world's light on each particle that is drawn (docs/EFFECTS.md -> "Lit
// smoke"): how much comes from its right, its left, above, below, before and
// behind it, in the directions of its own picture, and what lies in the air
// before it. Once a particle, never once a pixel: the picture says what each
// of its pixels does with those six.
//
// A puff stands in the shade of the others: what its emitter has in the air is
// taken for one soft cloud (`effects_cloud.wgsl`), whose thickness falls off
// from its middle as a bell does, so how much of it lies on the way to a light
// is known without walking there.
//
// `effects_veil.wgsl` with the scene it looks at, `effects_common.wgsl` and
// `effects_world_light.wgsl` are in front.

@group(1) @binding(0) var<storage, read_write> drawn: array<Drawn>;
@group(1) @binding(1) var<storage, read> entries: array<u32>;
@group(1) @binding(2) var<storage, read> emitters: array<Emitter>;
@group(1) @binding(3) var<storage, read> draw: DrawArguments;
@group(1) @binding(4) var<storage, read> clouds: array<Cloud>;

// What comes through so much of it: straight, and passed on from puff to puff.
fn comes_through(thick: f32, passes_on: f32) -> f32 {
    return mix(exp(-thick), exp(-0.15 * thick), passes_on);
}

// A puff in its cloud: how far off the cloud's middle it is, how far its own
// side is from its middle (what lies inside it its picture shades), and how
// much of the cloud the others are.
struct Puff {
    off: vec3<f32>,
    reach: f32,
    others: f32,
};

fn before_puff(cloud: Cloud, puff: Puff, way: vec3<f32>, off_by: f32) -> f32 {
    return puff.others * thickness(cloud, puff.off + way * puff.reach, way, max(off_by - puff.reach, 0.0));
}

// How much of what is everywhere round the cloud comes to a puff from `way`:
// a side of the sky is wide, so the way there is seldom the thickest one.
fn open_to(cloud: Cloud, puff: Puff, way: vec3<f32>) -> f32 {
    return comes_through(0.5 * before_puff(cloud, puff, way, 1e9), 0.4);
}

@compute @workgroup_size(64)
fn cs_light(@builtin(global_invocation_id) at: vec3<u32>) {
    if (at.x >= draw.instances) {
        return;
    }
    let slot = entries[at.x] & PLACE_MASK;
    let which = drawn[slot].light[2].w & EMITTER_MASK;
    let lit = emitters[which].surface.x;
    let place = drawn[slot].middle;
    let veil = veil_before(place);
    drawn[slot].veil = vec4<f32>(veil.light, veil.kept);
    if (lit <= 0.0) {
        return;
    }
    let half_right = drawn[slot].right;
    let half_up = drawn[slot].up;
    let right = normalize(half_right);
    let up = normalize(half_up);
    let front = cross(right, up);
    let six = ((drawn[slot].picture >> 16u) & PICTURE_SIX) != 0u;
    // A picture with six sides lit evenly from all of them is one and a half
    // times as bright as it should be: a quarter of the light of each comes
    // out towards the camera.
    let even = select(1.0, 0.6, six);
    let straight = select(1.0, 1.5, six);
    let cloud = clouds[which];
    let color = drawn[slot].color;
    // How much of the cloud is other puffs, and how much light they pass on.
    let own = puff_hides(color.w, 2.0 * length(half_right), 2.0 * length(half_up));
    let passes_on = 0.12 + 0.65 * saturate(max(color.x, max(color.y, color.z)));
    let puff = Puff(place - cloud.middle.xyz, 0.35 * (length(half_right) + length(half_up)), saturate(1.0 - own / max(cloud.middle.w, 1e-9)));
    let known = known_around(place);
    var from_right = ambient_from(right, known) * (even * open_to(cloud, puff, right));
    var from_left = ambient_from(-right, known) * (even * open_to(cloud, puff, -right));
    var from_above = ambient_from(up, known) * (even * open_to(cloud, puff, up));
    var from_below = ambient_from(-up, known) * (even * open_to(cloud, puff, -up));
    var from_front = ambient_from(front, known) * (even * open_to(cloud, puff, front));
    var from_back = ambient_from(-front, known) * (even * open_to(cloud, puff, -front));

    let cluster = cluster_offsets[cluster_of(place)];
    for (var index = 0u; index < min(cluster.count, arrayLength(&lights)); index = index + 1u) {
        let light_index = cluster_light_indices[cluster.offset + index];
        let arrives = light_at(light_index, place, half_right, half_up);
        if (all(arrives.bright <= vec3<f32>(0.0))) {
            continue;
        }
        let shade = comes_through(before_puff(cloud, puff, arrives.way, arrives.off_by), passes_on);
        let bright = arrives.bright * (straight * shade);
        let along = vec3<f32>(dot(arrives.way, right), dot(arrives.way, up), dot(arrives.way, front));
        var toward = max(along, vec3<f32>(0.0));
        var against = max(-along, vec3<f32>(0.0));
        if (six) {
            toward = toward * toward;
            against = against * against;
        } else {
            // Light goes a little way round a puff.
            toward = max((along + 0.4) / 1.4, vec3<f32>(0.0));
            against = max((0.4 - along) / 1.4, vec3<f32>(0.0));
        }
        from_right = from_right + bright * toward.x;
        from_left = from_left + bright * against.x;
        from_above = from_above + bright * toward.y;
        from_below = from_below + bright * against.y;
        from_front = from_front + bright * toward.z;
        from_back = from_back + bright * against.z;
    }
    let unlit = 1.0 - lit;
    let most = vec3<f32>(60000.0);
    from_right = min(from_right * lit + unlit, most);
    from_left = min(from_left * lit + unlit, most);
    from_above = min(from_above * lit + unlit, most);
    from_below = min(from_below * lit + unlit, most);
    from_front = min(from_front * lit + unlit, most);
    from_back = min(from_back * lit + unlit, most);
    drawn[slot].light[0] = vec4<u32>(
        pack2x16float(from_right.xy),
        pack2x16float(vec2<f32>(from_right.z, from_left.x)),
        pack2x16float(from_left.yz),
        pack2x16float(from_above.xy),
    );
    drawn[slot].light[1] = vec4<u32>(
        pack2x16float(vec2<f32>(from_above.z, from_below.x)),
        pack2x16float(from_below.yz),
        pack2x16float(from_front.xy),
        pack2x16float(vec2<f32>(from_front.z, from_back.x)),
    );
    drawn[slot].light[2].x = pack2x16float(from_back.yz);
}
