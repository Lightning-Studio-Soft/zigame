// What the picture before this one had, for the texels of the picture of the light that show the same place (docs/RENDERING.md →
// "The picture of the light", `gpu/light_keep.zig`). To ask the probes costs more than all else a texel does, and from one
// picture to the next hardly any of them has another answer. So each asks once in a few pictures, and takes over what it had
// in those between.
//
// Concatenated after light_picture.wgsl. Nothing is mixed: a texel has what was asked for at one of the last pictures,
// whole, and never what is older than `now.x` pictures. So light that goes is gone after as many, and what is carried
// over by less than a texel again and again doesn't blur. Only in the picture it asks in it shows the middle of what it had and
// what it has found (`probe_shows`).

struct ProbeKeepView {
    // The picture before, and what is added to a place seen from here to have it from there. .w 1 where there is one.
    before: ContactFrame,
    moved: vec4<f32>,
    // .x after how many pictures a texel asks again, .y how many levels of `anew` there are, and .z how many `movers`.
    now: vec4<u32>,
    // Where probes of each level have just gone to another place: the lowest corner of that, and the highest one.
    anew: array<vec4<f32>, 10>,
    // Who is on their way (light_movers.wgsl).
    movers: array<ProbeMover, 16>,
    limbs: array<ProbeLimb, 192>,
};

@group(1) @binding(41) var<uniform> probe_keep: ProbeKeepView;
@group(1) @binding(34) var probe_was_texel: texture_2d<u32>;
@group(1) @binding(35) var probe_was_mirror: texture_2d<f32>;
@group(1) @binding(36) var probe_was_way: texture_2d<f32>;
// The texels that ask, for `cs_probe_asks`.
@group(1) @binding(37) var<storage, read_write> probe_asks_found: ProbeFew;
// What one that asks had until then, for the picture after it, which sees both: how bright it was and how much of the sky it
// had, as two half floats. Below zero where the new light is to show at once. Or that it had nothing, or didn't ask.
@group(1) @binding(39) var probe_made_had: texture_storage_2d<r32uint, write>;
@group(1) @binding(40) var probe_was_had: texture_2d<u32>;
const PROBE_HAD_NONE: u32 = 0xffffffffu;
// This picture's, for `probe_shows`.
@group(1) @binding(42) var probe_told_had: texture_2d<u32>;
// Light that has changed by more than this share of itself from one question to the next goes on changing: those around it
// ask in every picture until it doesn't. Else a room whose door falls shut is darker three pictures late.
const PROBE_KEEP_STIRS: f32 = 0.05;

// How far the ways two surfaces face may be apart, as a cosine, for one to have the light of the other.
const PROBE_KEEP_FACES: f32 = 0.95;
// Beside where one of the list is, with `PROBE_LATER_AROUND` and `PROBE_LATER_KNOWN`: it has one surface alone.
const PROBE_ASKS_ONE: u32 = 1u;
// And it has the sky, whatever the probes say.
const PROBE_ASKS_OPEN: u32 = 8u;
// What faces up by so much is level, and what the looks of the last pictures say of a place is sure enough: how much of what
// is over it may be in the way, and how much of the way to who looks has to be outdoors (`cs_probe_far_pick`).
const PROBE_KEEP_LEVEL: f32 = 0.96;
const PROBE_KEEP_OPEN: vec2<f32> = vec2<f32>(0.03, 0.75);
// And that so many looks have told so: with fewer a place is as good as new.
const PROBE_KEEP_LOOKS: f32 = 16.0;
// What is slim, the only one of its texel or its second surface, takes over only from a texel no further off than this, as a
// square of texels: the one it was in itself. ⚠ Two twigs beside each other lie in one plane as far as this can tell and may face
// one way, and the light at them is not the same: a twig that had just come into view took the next one's for a picture, a
// dark dot on it while one walked past.
const PROBE_KEEP_SLIM: f32 = 0.26;
// What the picture before says of a surface: nothing; that it is known, and its turn to ask; or what it has, taken over.
const PROBE_KEEP_NONE: u32 = 0u;
const PROBE_KEEP_TURN: u32 = 1u;
const PROBE_KEEP_HAS: u32 = 2u;

// Which of sixteen one is, so that those beside each other have numbers far apart, and any two, four or eight of them that
// follow each other lie evenly over the picture.
fn probe_keep_number(texel: vec2<i32>) -> u32 {
    let at = vec2<u32>(vec2<i32>(select(texel.x, texel.x >> 1u, probe_every_other()), texel.y));
    let slant = at.x ^ at.y;
    return ((slant & 1u) << 0u) | ((at.y & 1u) << 1u) | ((slant & 2u) << 1u) | ((at.y & 2u) << 2u);
}

// From the camera of now to the place at `line` on the ray that the picture before had through a pixel.
fn probe_keep_place(pixel: vec2<f32>, line: f32) -> vec3<f32> {
    let at = (pixel + 0.5) / probe_keep.before.screen.xy;
    let ray = probe_keep.before.ray_middle.xyz + probe_keep.before.ray_across.xyz * (at.x * 2.0 - 1.0) + probe_keep.before.ray_up.xyz * (1.0 - at.y * 2.0);
    if (probe_keep.before.eye.w > 0.5) {
        return ray + probe_keep.before.forward.xyz * line - probe_keep.moved.xyz;
    }
    return ray / max(line, 1.0e-6) - probe_keep.moved.xyz;
}

struct ProbeKept {
    // `PROBE_KEEP_NONE` and those beside it.
    state: u32,
    there: bool,
    texel: vec2<i32>,
    age: u32,
};

// Whether a surface of the picture before is the one at `place`.
fn probe_keep_fits(texel: vec2<i32>, line: f32, faces: vec3<f32>, place: vec3<f32>, normal: vec3<f32>, room: f32) -> bool {
    let apart = probe_keep_place(vec2<f32>(texel) * probe_keep.before.depths.z, line) - place;
    return abs(dot(apart, normal)) < room && dot(faces, normal) > PROBE_KEEP_FACES;
}

// The nearest texel of the picture before that shows what one of now does, at `place` seen from the camera. `second` is one
// that is the second surface of its texel, and has only what such a one had: what is far away lights it by other rules
// (`cs_probe_far_pick`), and with the light of a first one it would be brighter for three pictures. `slim`: `PROBE_KEEP_SLIM`.
fn probe_kept(place: vec3<f32>, normal: vec3<f32>, metres: f32, second: bool, slim: bool) -> ProbeKept {
    var out = ProbeKept(PROBE_KEEP_NONE, false, vec2<i32>(0), 0u);
    if (probe_keep.moved.w < 0.5) {
        return out;
    }
    let clip = probe_keep.before.view_proj * vec4<f32>(place + probe_keep.moved.xyz, 1.0);
    if (clip.w <= 0.0) {
        return out;
    }
    let sides = vec2<i32>(textureDimensions(probe_was_texel));
    // A texel stands for the middle of its first pixel.
    let at = ((clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * probe_keep.before.screen.xy - 0.5) / probe_keep.before.depths.z;
    if (any(at < vec2<f32>(-0.5)) || any(at > vec2<f32>(sides) - 0.5)) {
        return out;
    }
    let first = vec2<i32>(floor(at));
    let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
    var nearest = select(1.0e20, PROBE_KEEP_SLIM, slim);
    for (var corner = 0; corner < 4; corner++) {
        let texel = first + vec2<i32>(corner & 1, corner >> 1u);
        if (any(texel < vec2<i32>(0)) || any(texel >= sides)) {
            continue;
        }
        let off = vec2<f32>(texel) - at;
        let far = dot(off, off);
        if (far >= nearest) {
            continue;
        }
        let told = textureLoad(probe_was_texel, texel, 0);
        let line = unpack2x16float(told.w).x;
        if (line <= -1.0) {
            continue;
        }
        if (!second) {
            if (told.x != PROBE_WAITS && probe_keep_fits(texel, line, probe_unpacked_faces(told.z), place, normal, room)) {
                let age = probe_age(told);
                out = ProbeKept(select(PROBE_KEEP_HAS, PROBE_KEEP_NONE, age == PROBE_UNSURE), true, texel, age & PROBE_AGES);
                nearest = far;
            }
        } else if ((told.w >> 31u) != 0u) {
            let kept = textureLoad(probe_was_way, texel + vec2<i32>(0, sides.y), 0);
            if (probe_keep_fits(texel, kept.z, normalize(probe_unfold(kept.xy)), place, normal, room)) {
                out = ProbeKept(PROBE_KEEP_HAS, true, texel, u32(abs(kept.w) * 0.5));
                nearest = far;
            }
        }
    }
    return out;
}

// Light that differs by no more than this part stands. ⚠ Half floats round, and the middle of two numbers that only rounding tells apart is a
// third one: in a dark corner where nothing moved some spots got lighter and darker by one of 255 from picture to picture.
const PROBE_KEEP_STANDS: f32 = 1.0 / 256.0;

fn probe_keep_bright(light: vec3<f32>) -> f32 {
    return dot(light, vec3<f32>(0.3, 0.6, 0.1));
}

// How much of what it has found a texel shows: in the picture it asks in it goes half the way there from what it had. All at once a texel
// showed what had changed in four pictures, and the wall beside a sofa got darker by 11 of 255 within a tenth of a second for who walks up to it.
// ⚠ The texel itself holds what it shows. To smooth it, the picture reads nine texels for each: looking up there what each had cost 0.4 ms on an M5.
// `cs_probe_far_pick` reads it as it is, and what it remembers of it for the rays is half a step behind while the light changes.
fn probe_shows(texel: vec2<i32>, light: vec3<f32>) -> f32 {
    let told = textureLoad(probe_told_had, texel, 0).x;
    let had = unpack2x16float(told).x;
    let bright = probe_keep_bright(light);
    if (told == PROBE_HAD_NONE || told == 0u || had < 0.0 || abs(had - bright) < PROBE_KEEP_STANDS * bright) {
        return 1.0;
    }
    return 0.5 + 0.5 * min(had / max(bright, 1.0e-20), 4.0);
}

// And back: how many times what one shows that has asked it has found, by what it `had` and how bright that is.
fn probe_found(told: u32, bright: f32) -> f32 {
    let had = unpack2x16float(told).x;
    if (told == PROBE_HAD_NONE || told == 0u || had < 0.0 || abs(had - bright) < PROBE_KEEP_STANDS * bright) {
        return 1.0;
    }
    return max(2.0 - had / max(bright, 1.0e-20), 0.4);
}

// How bright what a texel of the picture before has found is, and how much of the sky it has. `had`: `probe_was_had` there.
fn probe_had(told: vec4<u32>, had: u32) -> vec2<f32> {
    let light = probe_unpacked(told).light;
    let bright = probe_keep_bright(light.rgb);
    return vec2<f32>(bright * probe_found(had, bright), light.w);
}

// Whether one of the four around `texel` that take turns has asked in the picture before and found something else than it had, or `texel`
// itself. ⚠ It is none of the four where every other one takes turns and it asks between them, as on a strip a few pixels wide: beside a lit
// garage at night one that found a wrong light for a picture handed it on, and a dark wall had a bright streak while it came into view.
fn probe_keep_stirs(texel: vec2<i32>) -> bool {
    let sides = vec2<i32>(textureDimensions(probe_was_had));
    let half = probe_every_other();
    let corner = vec2<i32>(select(texel.x, texel.x >> 1u, half), texel.y) & vec2<i32>(-2);
    for (var turn = 0; turn < 5; turn++) {
        var at = corner + vec2<i32>(turn & 1, turn >> 1u);
        at.x = select(at.x, 2 * at.x + (at.y & 1), half);
        at = select(at, texel, turn == 4);
        if (any(at >= sides)) {
            continue;
        }
        let had = textureLoad(probe_was_had, at, 0).x;
        if (had == PROBE_HAD_NONE) {
            continue;
        }
        let was = abs(unpack2x16float(had));
        let is = probe_had(textureLoad(probe_was_texel, at, 0), had);
        if (any(abs(is - was) > PROBE_KEEP_STIRS * max(is, was) + 0.001)) {
            return true;
        }
    }
    return false;
}

// Whether probes that light a place have just gone to another one: their light leaps, and the picture before has the old one.
fn probe_keep_anew(position: vec3<f32>) -> bool {
    var rest = 1.0;
    for (var level = 0u; level < probe_keep.now.y && rest > 0.0; level++) {
        // As `probe_light` goes through them, from the finest on.
        let there = probe_within(f32(level), position) * rest;
        if (there > 0.0 && all(position >= probe_keep.anew[2u * level].xyz) && all(position <= probe_keep.anew[2u * level + 1u].xyz)) {
            return true;
        }
        rest -= there;
    }
    return false;
}

// What the picture before knew of a surface, and whether that will do.
fn probe_keeps(first: vec2<i32>, pick: ProbePick, second: bool, slim: bool) -> ProbeKept {
    let place = probe_open_place(vec2<f32>(first), probe_begins(pick, first));
    let metres = contact_metres(contact_depth_at(pick.pixel));
    var kept = probe_kept(place, pick.around, metres, second, slim);
    // Around a lamp that has just gone out nothing lasts: it would light the wall for three pictures more.
    if (kept.state == PROBE_KEEP_NONE || probe_far_leapt(place) || probe_keep_anew(contact.eye.xyz + place)) {
        kept.state = PROBE_KEEP_NONE;
    } else if (kept.age + 1u >= probe_keep.now.x) {
        kept.state = PROBE_KEEP_TURN;
    } else if (probe_keep_stirs(kept.texel)) {
        kept.state = PROBE_KEEP_NONE;
    }
    return kept;
}

// A texel with two surfaces asks for both of them or for neither. How much of its light the second one keeps far out goes by
// what the first one has just heard (`keeps` in `cs_probe_far_pick`), and one that is taken over says nothing of that.
fn probe_keeps_both(one: ProbeKept, other: ProbeKept) -> u32 {
    // By number: nothing before a turn to ask, and that before what is taken over.
    return min(one.state, other.state);
}

// It asks: what it had goes to the picture after this one (`probe_keep_stirs`).
fn probe_keep_had(texel: vec2<i32>, kept: ProbeKept, leaps: bool) {
    if (kept.there) {
        let told = textureLoad(probe_was_texel, kept.texel, 0);
        let had = probe_had(told, textureLoad(probe_was_had, kept.texel, 0).x);
        // Never 0: that says that no picture keeps anything.
        let at_once = leaps || probe_age(told) == PROBE_UNSURE || probe_keep.now.x <= 1u;
        textureStore(probe_made_had, texel, vec4<u32>(pack2x16float(vec2<f32>(select(1.0, -1.0, at_once) * max(had.x, 1.0e-6), had.y))));
    }
}

// The first surface of `texel` as the picture before had it.
fn probe_take(texel: vec2<i32>, first: vec2<i32>, pick: ProbePick, count: i32, kept: ProbeKept) {
    let told = textureLoad(probe_was_texel, kept.texel, 0);
    var own = probe_unpacked(told);
    if (!probe_taken_over(told)) {
        // It asked in the picture before.
        own.light = vec4<f32>(own.light.rgb * probe_found(textureLoad(probe_was_had, kept.texel, 0).x, probe_keep_bright(own.light.rgb)), own.light.w);
    }
    own.faces = pick.around;
    own.line = probe_begins(pick, first);
    own.second = f32(count - 1);
    textureStore(probe_made_texel, texel, probe_aged(probe_packed(own), (kept.age + 1u) | PROBE_TAKEN_OVER));
    textureStore(probe_made_mirror, texel, textureLoad(probe_was_mirror, kept.texel, 0));
    textureStore(probe_made_way, texel, textureLoad(probe_was_way, kept.texel, 0));
}

// And the second one, below it.
fn probe_take_second(texel: vec2<i32>, first: vec2<i32>, pick: ProbePick, kept: ProbeKept) {
    let old = kept.texel + vec2<i32>(0, i32(textureDimensions(probe_was_texel).y));
    let below = texel + vec2<i32>(0, i32(textureDimensions(probe_made_texel).y));
    let share = abs(textureLoad(probe_was_way, old, 0).w) - 2.0 * f32(kept.age);
    textureStore(probe_made_mirror, below, textureLoad(probe_was_mirror, old, 0));
    // Below none: it is taken over (`PROBE_TAKEN_OVER`).
    textureStore(probe_made_way, below, vec4<f32>(probe_fold(pick.around), probe_begins(pick, first), -share - 2.0 * f32(kept.age + 1u)));
}

// How old what a texel asks for in this picture is taken to be. Where many ask at once, in the first picture or where one
// turns to look elsewhere, they don't all ask again in one. ⚠ What is `slim` (`PROBE_KEEP_SLIM`) and new asks again in the very
// next one: it goes by few looks, and a first answer that was too bright stood beside a lit garage as a streak for three pictures.
fn probe_first_age(texel: vec2<i32>, later: u32, slim: bool) -> u32 {
    if ((later & PROBE_LATER_KNOWN) != 0u) {
        return 0u;
    }
    let turn = probe_keep_number(texel) % max(probe_keep.now.x, 1u);
    return select(turn, PROBE_AGES, slim && probe_keep.now.x > 1u) | PROBE_OUT_OF_TURN;
}

// Whether a place is level ground in the open past the last grid, as far as the pictures before know. There the sky has all of
// the light (`keeps` in `cs_probe_far_pick`), and what the probes would say counts for nothing. A wall may stand before a lamp,
// and what is new in the picture may stand in a hall: those ask.
fn probe_keep_open(place: vec3<f32>, faces: vec3<f32>) -> bool {
    if (probe_keep.now.x <= 1u || faces.y < PROBE_KEEP_LEVEL || probe_left(env.probe_size.w - 1.0, contact.eye.xyz + place) > 0.0) {
        return false;
    }
    let knew = probe_far_knew(place, faces);
    let share = knew.looks.xy / max(knew.looks.z, 1.0e-6);
    return knew.looks.z >= PROBE_KEEP_LOOKS * max(knew.weights, 1.0e-6) && share.x <= PROBE_KEEP_OPEN.x && share.y >= PROBE_KEEP_OPEN.y;
}
