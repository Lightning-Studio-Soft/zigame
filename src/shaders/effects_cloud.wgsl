// Where what a lit emitter has in the air is, as one soft cloud
// (docs/EFFECTS.md -> "Lit smoke"): its middle, how it spreads along every
// way at once, and how much of it there is. From those ten numbers
// `effects_light.wgsl` knows in one line how much smoke lies between any puff
// and any light, whatever number of puffs there are.
//
// Every particle that lives counts, seen or not: a cloud does not change its
// shade when the camera turns. `effects_common.wgsl` and `effects_rows.wgsl`
// are in front.

@group(0) @binding(0) var<storage, read> particles: array<Particle>;
@group(0) @binding(1) var<storage, read> emitters: array<Emitter>;
@group(0) @binding(2) var<storage, read> tables: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> shows: array<Show>;
@group(0) @binding(4) var<storage, read_write> clouds: array<Cloud>;

// The most particles of one emitter that are looked at: of more, every second,
// every third...
const MOST_LOOKS: u32 = 512u;

@compute @workgroup_size(1)
fn cs_cloud(@builtin(workgroup_id) group: vec3<u32>) {
    let show = shows[group.x];
    let which = show.ids.x;
    let flags = emitters[which].places.w;
    clouds[which].middle = vec4<f32>(0.0);
    if (emitters[which].surface.x <= 0.0 || (flags & (FLAG_ADDITIVE | FLAG_DISTORT)) != 0u) {
        return;
    }
    let first = emitters[which].places.x;
    let places = min(emitters[which].places.y, arrayLength(&particles));
    let stride = max((places + MOST_LOOKS - 1u) / MOST_LOOKS, 1u);
    var much = 0.0;
    var sum = vec3<f32>(0.0);
    var main = vec3<f32>(0.0);
    var mixed_sum = vec3<f32>(0.0);
    var own = 0.0;
    // Counted from the first of them, so a cloud far from the middle of the
    // world is as exact as one near it.
    var from_here = vec3<f32>(0.0);
    for (var index = 0u; index < places; index = index + stride) {
        let one = particles[first + index];
        let age = one.age - show.more.x;
        if (one.life <= 0.0 || age < 0.0) {
            continue;
        }
        let along = age / one.life;
        let looks = looks_at(which, along, one.velocity, show.place.w);
        let across = one.size * looks.scale.x;
        let hides = puff_hides(looks.color.w * show.more.w, across * emitters[which].look.y, across);
        if (hides <= 0.0) {
            continue;
        }
        var place = one.position - one.velocity * show.more.x;
        if ((flags & FLAG_EFFECT_SPACE) != 0u) {
            place = show.place.xyz + turned_by(show.turned, place);
        }
        if (much == 0.0) {
            from_here = place;
        }
        place = place - from_here;
        much = much + hides;
        sum = sum + place * hides;
        main = main + place * place * hides;
        mixed_sum = mixed_sum + place.xxy * place.yzz * hides;
        own = own + across * across * hides;
    }
    if (much <= 0.0) {
        return;
    }
    let middle = sum / much;
    // A puff is a small cloud itself: about a quarter of its width is its own
    // spread.
    main = main / much - middle * middle + vec3<f32>(0.0625 * own / much + 1e-6);
    let across = mixed_sum / much - middle.xxy * middle.yzz;
    // The inverse of that spread, and how thick it is where it is thickest.
    let first_part = main.y * main.z - across.z * across.z;
    let second_part = across.y * across.z - across.x * main.z;
    let third_part = across.x * across.z - across.y * main.y;
    let size = max(main.x * first_part + across.x * second_part + across.y * third_part, 1e-18);
    let all = much * f32(stride);
    clouds[which].middle = vec4<f32>(from_here + middle, all);
    clouds[which].main = vec4<f32>(
        vec3<f32>(first_part, main.x * main.z - across.y * across.y, main.x * main.y - across.x * across.x) / size,
        all / (2.0 * TAU * sqrt(size)),
    );
    clouds[which].mixed = vec4<f32>(vec3<f32>(second_part, third_part, across.x * across.y - main.x * across.z) / size, sqrt(own / much));
}
