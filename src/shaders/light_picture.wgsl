// The light that has bounced as a picture of its own, smaller than the scene's
// (docs/RENDERING.md → "Bounced light", `gpu/light_picture.zig`): the light probes are asked once
// for every texel of it, before the scene is drawn. `probe_light_here` in pbr.wgsl takes it from
// there.
//
// Concatenated after light_probes.wgsl, contact_view.wgsl and light_contact.wgsl, whose
// bindings are in group 1 here. Each texel is of the upper left one of its pixels, and beside
// that of one that shows something thin (`probe_picks`).

// What the probes say: a `ProbeTexel`. The light in a narrow cone. And by how much the light grows, as
// a share, with a normal that leans this way, and in w how much of it is open sky. The last two are
// twice as high: below, a texel with something thin has the light of that, and the way it faces
// (`probe_fold`), in z where it is, and in w how much of its light the probes can't tell.
@group(1) @binding(4) var probe_made_texel: texture_storage_2d<rgba32uint, write>;
@group(1) @binding(5) var probe_made_mirror: texture_storage_2d<rgba16float, write>;
@group(1) @binding(6) var probe_made_way: texture_storage_2d<rgba16float, write>;

// All that a texel tells the ones around it, which is one read for each of them: the light and in w
// how much of it the probes can't tell, the way the surface with that light faces, 1 over how far away
// it is (`probe_open_line`; the sky's is less than -1), and what things close by leave of the light
// and of what it mirrors.
struct ProbeTexel {
    light: vec4<f32>,
    faces: vec3<f32>,
    line: f32,
    left: f32,
    shown: f32,
    // 1 where the texel's pixels show another surface as well, else 0.
    second: f32,
    // How much of what it faces is open sky.
    open: f32,
};

fn probe_packed(texel: ProbeTexel) -> vec4<u32> {
    let light = min(texel.light, vec4<f32>(65000.0));
    // Beside the 16 bits of where it is: 8 of what is left, 7 of what is shown, and the mark. Beside the
    // 24 of the way it faces 8 of the open sky.
    let parts = vec3<u32>(vec3<f32>(saturate(texel.left), saturate(texel.shown), texel.second) * vec3<f32>(255.0, 127.0, 1.0) + 0.5);
    let last = (pack2x16float(vec2<f32>(texel.line, 0.0)) & 0xffffu) | (parts.x << 16u) | (parts.y << 24u) | (parts.z << 31u);
    let faced = vec2<u32>((probe_fold(texel.faces) * 0.5 + 0.5) * 4094.0 + 0.5);
    let way = faced.x | (faced.y << 12u) | (u32(saturate(texel.open) * 255.0 + 0.5) << 24u);
    return vec4<u32>(pack2x16float(light.xy), pack2x16float(light.zw), way, last);
}

// The light of a texel that hasn't asked for any: no number there is (`probe_fill`).
const PROBE_WAITS: u32 = 0xffffffffu;

// In how many pictures a texel has had this light, up to 15: where the signs of its four numbers would be, for none is
// less than nothing (`probe_kept` in light_keep.wgsl).
fn probe_aged(texel: vec4<u32>, age: u32) -> vec4<u32> {
    return vec4<u32>((texel.x & 0x7fff7fffu) | ((age & 1u) << 15u) | ((age & 2u) << 30u), (texel.y & 0x7fff7fffu) | ((age & 4u) << 13u) | ((age & 8u) << 28u), texel.zw);
}

// The age itself, and beside it: one that asked out of its turn, for nothing was known of it or its light goes on changing.
const PROBE_AGES: u32 = 3u;
const PROBE_OUT_OF_TURN: u32 = 4u;
// In place of an age: it has just come into view and has its light from rays, of which there are few until then. ⚠ Taken over
// like any other light, what they happened to find stood on a post for three pictures while one turned past it.
const PROBE_UNSURE: u32 = 1u;

fn probe_unpacked_faces(told: u32) -> vec3<f32> {
    return normalize(probe_unfold(vec2<f32>((vec2<u32>(told) >> vec2<u32>(0u, 12u)) & vec2<u32>(0xfffu)) * (2.0 / 4094.0) - 1.0));
}

fn probe_unpacked(texel: vec4<u32>) -> ProbeTexel {
    let parts = vec3<f32>((vec3<u32>(texel.w) >> vec3<u32>(16u, 24u, 31u)) & vec3<u32>(0xffu, 0x7fu, 1u)) / vec3<f32>(255.0, 127.0, 1.0);
    let light = vec4<f32>(unpack2x16float(texel.x & 0x7fff7fffu), unpack2x16float(texel.y & 0x7fff7fffu));
    return ProbeTexel(light, probe_unpacked_faces(texel.z), unpack2x16float(texel.w).x, parts.x, parts.y, parts.z, f32(texel.z >> 24u) / 255.0);
}

// The direction of a texel of what a probe knows.
fn probe_texel_way(texel: vec2<f32>) -> vec3<f32> {
    return normalize(probe_unfold(texel * (2.0 / (PROBE_LIGHT_TEXELS - 1.0)) - 1.0));
}

// The two ways in the world that `probe_tilts` goes, each times one of its numbers, for a surface with that normal. From one corner to the other of the four
// texels around it. Along their sides it goes wrong near the directions along x and z, where the
// middles of the square's sides are (`probe_fold`): there a step along either side of a texel tilts the
// normal the same way, up or down, and none tells of the other. Most walls face there.
fn probe_ways(normal: vec3<f32>) -> array<vec3<f32>, 2> {
    let least = clamp(floor(probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) - 0.5), vec2<f32>(0.0), vec2<f32>(PROBE_LIGHT_TEXELS - 2.0));
    var one = probe_texel_way(least + 1.0) - probe_texel_way(least);
    var other = probe_texel_way(least + vec2<f32>(1.0, 0.0)) - probe_texel_way(least + vec2<f32>(0.0, 1.0));
    one -= normal * dot(one, normal);
    other -= normal * dot(other, normal);
    let square = vec3<f32>(dot(one, one), dot(one, other), dot(other, other));
    let both = max(square.x * square.z - square.y * square.y, 1.0e-6);
    return array<vec3<f32>, 2>((one * square.z - other * square.y) / both, (other * square.x - one * square.y) / both);
}

// ─── The depth, coarser and coarser ────────────────────────────────────────

@group(1) @binding(16) var probe_made_coarse: texture_storage_2d<r32float, write>;

var<workgroup> probe_farthest: array<f32, 64>;

@compute @workgroup_size(8, 8)
fn cs_probe_coarse(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_id) local: vec3<u32>) {
    let at = vec2<i32>(id.xy);
    let own = local.y * 8u + local.x;
    var farthest = max(
        max(contact_depth_at(at * 2), contact_depth_at(at * 2 + vec2<i32>(1, 0))),
        max(contact_depth_at(at * 2 + vec2<i32>(0, 1)), contact_depth_at(at * 2 + vec2<i32>(1, 1))),
    );
    probe_farthest[own] = farthest;
    var sides = (vec2<i32>(contact.screen.xy) + 1) / 2;
    if (all(at < sides)) {
        textureStore(probe_made_coarse, at, vec4<f32>(farthest));
    }
    for (var level = 2; level <= PROBE_COARSEST; level++) {
        workgroupBarrier();
        sides = (sides + 1) / 2;
        let block = 1u << u32(level - 1);
        if (all(local.xy % vec2<u32>(block) == vec2<u32>(0u))) {
            let to = block / 2u;
            farthest = max(max(probe_farthest[own], probe_farthest[own + to]), max(probe_farthest[own + 8u * to], probe_farthest[own + 9u * to]));
            probe_farthest[own] = farthest;
            let there = at / i32(block);
            if (all(there < sides)) {
                textureStore(probe_made_coarse, probe_coarse_texel(level, there), vec4<f32>(farthest));
            }
        }
    }
}

// ─── Which of its pixels a texel is of ─────────────────────────────────────

// How far off a surface another pixel is that is on it no more: as a share of how much that surface
// changes from a pixel to the next, and of how far away it is.
const PROBE_THIN: vec2<f32> = vec2<f32>(0.25, 3.0e-4);
// How much of its light a surface that hardly another texel shows has at least.
const PROBE_NARROW_HAS: f32 = 0.35;
// How much more light it has with a normal that leans to a side is found from four texels of what a probe knows, and between
// the same four it is the same: on a ball with a normal map there was an edge along every line where the next four begin. So
// each of the sixteen that share their light finds it around another way, all of them together over as much as lies between
// two of those texels, and what they find is shared as the light is. ⚠ It has to be: each asks towards another place, and with its own
// slope alone every one of them was a dot on a wall of bricks.
const PROBE_LEANS_WIDE: f32 = 0.55;

struct ProbePick {
    pixel: vec2<i32>,
    // What the pixel shows (`probe_open_line`), and how that goes on from one to the next in its plane.
    line: f32,
    slope: vec2<f32>,
    // The way its surface faces, smoothly, and the way its triangle does.
    around: vec3<f32>,
    face: vec3<f32>,
    // Whether its normal map turns what it mirrors, and whether it hardly shows any of that.
    turns: bool,
    dull: bool,
};

// The surfaces a texel's pixels show, its own first.
struct ProbePicks {
    all: array<ProbePick, 2>,
    count: i32,
};

// The surface a pixel shows, from what the depth's pass wrote beside it.
fn probe_pick_of(pixel: vec2<i32>) -> ProbePick {
    let line = probe_open_line_at(pixel);
    let said = textureLoad(contact_faces, clamp(pixel, vec2<i32>(0), vec2<i32>(contact.screen.xy) - 1), 0).x;
    let faces = probe_faces_read(said);
    let place = probe_open_place(vec2<f32>(pixel), line);
    let flat = contact.eye.w > 0.5;
    let towards = select(-normalize(place), -contact.forward.xyz, flat);
    let face = select(-faces.triangle, faces.triangle, dot(faces.triangle, towards) > 0.0);
    let around = select(-faces.around, faces.around, dot(faces.around, face) > 0.0);
    // A plane's distance, or one over it, goes evenly across the picture.
    let steps = vec2<f32>(dot(face, contact.ray_across.xyz) * 2.0 / contact.screen.x, dot(face, contact.ray_up.xyz) * -2.0 / contact.screen.y);
    let by = select(min(dot(face, place), -1.0e-5), max(-dot(face, contact.forward.xyz), 1.0e-3), flat);
    return ProbePick(pixel, line, steps / by, around, face, (said & PROBE_FACES_TURNS) != 0u, (said & PROBE_FACES_DULL) != 0u);
}

// How far another pixel is off its plane, as a change of `line`.
fn probe_pick_off(pick: ProbePick, by: vec2<i32>) -> f32 {
    return abs(probe_open_line_at(pick.pixel + by) - pick.line - dot(pick.slope, vec2<f32>(by)));
}

// Whether another pixel shows the same surface.
fn probe_pick_shows(pick: ProbePick, pixel: vec2<i32>) -> bool {
    if (any(pixel >= vec2<i32>(contact.screen.xy)) || contact_depth_at(pixel) >= 1.0) {
        return false;
    }
    let room = PROBE_THIN.x * (abs(pick.slope.x) + abs(pick.slope.y)) + PROBE_THIN.y * pick.line;
    let faces = probe_faces_read(textureLoad(contact_faces, pixel, 0).x);
    return probe_pick_off(pick, pixel - pick.pixel) <= room && abs(dot(faces.around, pick.around)) >= 0.8;
}

// Whether the texels next to this one, to the right, below or both, are of what a pixel of this one shows. Then the
// pixel has half of its light from there, or a quarter, and needs none from here. Two of them, one after the
// other: a gap that is only one wide has the mean along itself of all that show it. But far off, where the
// reach is a few pixels wide, one is enough.
fn probe_next_have(pick: ProbePick, first: vec2<i32>, wide: i32, to: vec2<i32>) -> bool {
    let far_off = probe_open_wide(select(1.0 / max(pick.line, 1.0e-6), pick.line, contact.eye.w > 0.5)) < PROBE_OPEN_ALL;
    var have = false;
    for (var turn = 1; turn < 4; turn++) {
        let by = vec2<i32>(turn & 1, turn >> 1u) * wide;
        if (all(by <= to * wide)) {
            have = have || (probe_pick_shows(pick, first + by) && (far_off || probe_pick_shows(pick, first + 2 * by)));
        }
    }
    return have;
}

// Whether what `other` shows is the surface that `one` has already.
fn probe_pick_known(one: ProbePick, other: ProbePick) -> bool {
    let room = PROBE_THIN.x * (abs(one.slope.x) + abs(one.slope.y)) + PROBE_THIN.y * one.line;
    return probe_pick_off(one, other.pixel - one.pixel) <= room && dot(other.around, one.around) >= 0.8;
}

// Its own surface, and the first of its other pixels' that no texel next to it is of: nobody else knows anything
// of one that is a pixel wide.
fn probe_picks(first: vec2<i32>, wide: i32) -> ProbePicks {
    var out: ProbePicks;
    for (var number = 0; number < 4; number++) {
        let pixel = first + vec2<i32>(number & 1, number >> 1u) * (wide / 2);
        if (contact_depth_at(pixel) >= 1.0) {
            continue;
        }
        let other = probe_pick_of(pixel);
        let known = (out.count > 0 && probe_pick_known(out.all[0], other)) || (out.count > 1 && probe_pick_known(out.all[1], other));
        if (!known && out.count < 2 && (out.count == 0 || !probe_next_have(other, first, wide, vec2<i32>(number & 1, number >> 1u)))) {
            // ⚠ By no running number: FXC, which compiles this on Direct3D 12, can't write so into an array
            // of a struct, and the pipeline would be none.
            if (out.count == 0) {
                out.all[0] = other;
            } else {
                out.all[1] = other;
            }
            out.count++;
        }
    }
    return out;
}

// Of the eight places around a texel that show its surface so few that it has nobody to share with.
const PROBE_ALONE: i32 = 4;
// And so few that show any of its surfaces that it is one of many things a few pixels large. Such a one has nobody to
// share with either: `cs_probe_few` goes by that.
const PROBE_CLUTTER: i32 = 3;
const_assert PROBE_CLUTTER <= PROBE_ALONE;

// How many of eight places a texel and a half or two away show its surface.
fn probe_shared(pick: ProbePick, metres: f32) -> i32 {
    let room = (PROBE_OPEN_APART * contact.depths.w + 0.001 * metres) * select(1.0 / (metres * metres), 1.0, contact.eye.w > 0.5);
    let texel = i32(contact.depths.z);
    var beside = 0;
    for (var turn = 0; turn < 4; turn++) {
        let straight = vec2<i32>(select(0, 2, turn < 2), select(2, 0, turn < 2)) * texel * ((turn & 1) * 2 - 1);
        let slanted = vec2<i32>((turn & 1) * 2 - 1, (turn & 2) - 1) * (3 * texel / 2);
        beside += select(0, 1, probe_pick_off(pick, straight) < room) + select(0, 1, probe_pick_off(pick, slanted) < room);
    }
    return beside;
}

// Whether a texel that has nobody to share with shows far things a few pixels large, as a crowd's or a
// wood's end: where hardly any place around shows any of its surfaces. Nobody sees there that two of
// them have one light, and to look for each on its own takes longer than all the rest of the picture.
fn probe_clutter(picks: ProbePicks, fellows: i32, metres: f32) -> bool {
    if (fellows >= PROBE_CLUTTER || probe_open_wide(metres) >= PROBE_OPEN_ALL) {
        return false;
    }
    var all = fellows;
    if (picks.count > 1) {
        let other = picks.all[1];
        all += probe_shared(other, contact_metres(contact_depth_at(other.pixel)));
    }
    return all < PROBE_CLUTTER;
}

// How far a large thing goes on flat, in metres, and how far off a plane four places on it are where it
// begins not to, and where it doesn't. Which probes have a say goes by the way such a thing faces: one
// behind a door has no light for it, whichever way the light before the door leans. A fold of a curtain
// or a thin shelf is a wrinkle in something else, and one behind the plane of its flank may well see it.
const PROBE_LARGE: f32 = 0.12;
const PROBE_LARGE_ROUGH: vec2<f32> = vec2<f32>(0.01, 0.03);
// The same for what only probes that surely see it have light for, far off (`PROBE_FAR` in light_probes.wgsl): the side of
// a window is less wide. Nearer to the camera than that only the finest grid of `low` has probes a metre apart: there half a
// metre will do from half as far off, for no more of a wall may be in the picture.
const PROBE_WIDE: f32 = 1.0;
const PROBE_WIDE_ROUGH: vec2<f32> = vec2<f32>(0.05, 0.15);
const PROBE_WIDE_FROM: f32 = 3.0;
// And how far any surface leans to its own way that has a texel to itself. The way it is open is found with two
// looks: of a narrow one, as the edge of a step before a bright yard, one texel hit on the light out there and
// those beside it did not, and it was a pale square. Where two surfaces share a texel, as the folds of a curtain
// far away do, their own way is another one as the camera goes by, and would make them blink.
const PROBE_ALONE_LEANS: f32 = 0.5;

// Whether what a pixel shows goes on flat for twice `half` pixels: in one of the quarters around it at least, for at
// its edge it is as large, and facing the way it does there. Its edges are hardly ever along the rows or the
// columns, so it looks into the middle of a quarter. And its own slope tells badly what is that far off.
fn probe_flat(pick: ProbePick, half: vec2<i32>, metres: f32, rough: vec2<f32>) -> f32 {
    var off = 1.0e20;
    for (var quarter = 0; quarter < 4; quarter++) {
        let to = half * (vec2<i32>(quarter & 1, quarter >> 1u) * 2 - 1);
        off = min(off, max(probe_pick_off(pick, to), max(probe_pick_off(pick, to * vec2<i32>(2, 1)), probe_pick_off(pick, to * vec2<i32>(1, 2)))));
    }
    off *= select(metres * metres, 1.0, contact.eye.w > 0.5);
    return 1.0 - smoothstep(rough.x, rough.y, off);
}

// The same for what goes on behind other things: a ladder or a shelf before a wall says nothing of it, and only what lies
// behind its plane is an edge. ⚠ And what is farther off than it can be within that metre: the side of a window runs away
// from who looks, and the garden past its end lies before its plane. In that quarter it has to show itself a metre off
// both across and along: beside a column the side of a window does along alone. Where it doesn't in the first three
// places it may in others, strewn about, for the boards of a shelf stand as far apart as the three. What stands up to
// `PROBE_WIDE_BEFORE` metres before a wall has the wall's light, a ladder's rail or a post: there all that is behind it
// is so by as much.
// Where something that stands so far before a wall hides it in one quarter and none shows it, as in a corner of a room beside somebody, it goes
// on all the same unless an edge of it is in sight. ⚠ Taken for something small the corner was believed to be seen by probes outdoors, which look
// past the edge of a wall twenty centimetres thick, and it had the light of the day until a finer grid took over.
const PROBE_WIDE_HIDES: vec2<f32> = vec2<f32>(0.5, 1.0);
const PROBE_STREWN: i32 = 12;
const PROBE_WIDE_BEFORE: f32 = 0.4;
// So much of that metre has to be in the picture, both ways. What runs out of it goes on as far as one sees: else a corner at
// the edge of the screen, or in a rifle's scope, would have what the same one hasn't in the middle.
const PROBE_WIDE_SEEN: f32 = 0.4;
fn probe_goes_on(pick: ProbePick, half: vec2<i32>, metres: f32, towards: vec3<f32>) -> f32 {
    let parallel = contact.eye.w > 0.5;
    let metre = select(metres * metres, 1.0, parallel);
    let last = vec2<i32>(contact.screen.xy) - 1;
    var off = 1.0e20;
    // How far behind it something shows past an edge of it, in all four, and how far before it what hides it stands.
    var ends = 0.0;
    var hides = 0.0;
    for (var quarter = 0; quarter < 4; quarter++) {
        let to = half * (vec2<i32>(quarter & 1, quarter >> 1u) * 2 - 1);
        let inside = clamp(pick.pixel + to * 2, vec2<i32>(0), last) - pick.pixel;
        if (any(vec2<f32>(abs(inside)) < vec2<f32>(half) * (2.0 * PROBE_WIDE_SEEN))) {
            continue;
        }
        var behind = 0.0;
        // How far behind it the wall is, if there is one.
        var wall = 1.0e20;
        var nearest = vec2<f32>(1.0e20);
        for (var turn = 0; turn < 6 + PROBE_STREWN; turn++) {
            if (turn > 5 && max(nearest.x, nearest.y) < PROBE_WIDE_ROUGH.x) {
                break;
            }
            // The first three twice: once for the wall, once for how far off it they are.
            let place = turn % 3;
            let strewn = 1.0 + 2.0 * fract(f32(turn - 3) * vec2<f32>(0.7549, 0.5698));
            let steps = select(vec2<f32>(f32(1 + (place & 1)), f32(1 + (place >> 1u))), strewn, turn > 5);
            let by = clamp(pick.pixel + vec2<i32>(vec2<f32>(to) * steps), vec2<i32>(0), last) - pick.pixel;
            let line = probe_open_line_at(pick.pixel + by);
            let deeper = (pick.line + dot(pick.slope, vec2<f32>(by)) - line) * select(metre, -1.0, parallel);
            if (turn < 3) {
                wall = min(wall, select(1.0e20, max(deeper, 0.0), deeper > -PROBE_WIDE_ROUGH.x));
                continue;
            }
            let from_wall = deeper - select(0.0, wall, wall < PROBE_WIDE_BEFORE);
            let past = select(1.0 / max(line, 1.0e-6), line, parallel) - metres - PROBE_WIDE * 1.5;
            behind = max(behind, select(max(from_wall, past), 0.0, turn > 5));
            nearest = min(nearest, select(vec2<f32>(1.0e20), vec2<f32>(abs(from_wall)), steps >= vec2<f32>(2.0)));
        }
        ends = max(ends, behind);
        hides = max(hides, max(nearest.x, nearest.y));
        off = min(off, max(behind, max(nearest.x, nearest.y)));
        // The flattest says it, and flatter than flat it needn't be.
        if (off <= PROBE_WIDE_ROUGH.x) {
            break;
        }
    }
    // Straight off the wall: along a glance the next side of a round tunnel is metres nearer as well.
    let hidden = smoothstep(PROBE_WIDE_HIDES.x, PROBE_WIDE_HIDES.y, hides * abs(dot(pick.face, towards)));
    let flat = 1.0 - smoothstep(vec2<f32>(PROBE_WIDE_ROUGH.x), vec2<f32>(PROBE_WIDE_ROUGH.y), vec2<f32>(off, ends));
    if (hidden * flat.y <= flat.x) {
        return flat.x;
    }
    // An edge may be nearer than all of these: of a window's side far down a hall a strip a hand wide is in sight, and half a metre on is what
    // stands before it. So it is looked for close by as well.
    for (var look = 0; look < 16; look++) {
        let far = max(vec2<i32>(vec2<f32>(half) * 0.125 * f32(1u << (u32(look) >> 2u))), vec2<i32>(1)) * (1 - (look & 2));
        let by = clamp(pick.pixel + select(vec2<i32>(far.x, 0), vec2<i32>(0, far.y), (look & 1) == 1), vec2<i32>(0), last) - pick.pixel;
        ends = max(ends, (pick.line + dot(pick.slope, vec2<f32>(by)) - probe_open_line_at(pick.pixel + by)) * select(metre, -1.0, parallel));
    }
    return max(flat.x, hidden * (1.0 - smoothstep(PROBE_WIDE_ROUGH.x, PROBE_WIDE_ROUGH.y, ends)));
}

// The texels still to be asked for: how many there are, and then of each where it is, 14 bits each way, and what of it
// (`PROBE_LATER_SECOND`). From the beginning on those that show something narrow, or a second surface. A graphics card
// goes through many texels in step, and those look around themselves four times as long: among the others these few would
// keep all of them waiting. And from the end on those that ask on where a plain look (`PROBE_PLAIN`) can't.
struct ProbeFew {
    count: atomic<u32>,
    sharing: atomic<u32>,
    texels: array<u32>,
};

@group(1) @binding(17) var<storage, read_write> probe_few_found: ProbeFew;
@group(1) @binding(18) var<storage, read> probe_few: array<u32>;
@group(1) @binding(19) var<storage, read_write> probe_few_groups: array<u32, 6>;

const PROBE_FEW_GROUP: u32 = 64u;
// A card takes no more groups than that side by side, 4 million texels. A list may be longer, for a poster that is all
// wires, and none may go without its light: there are as many rows of them as it takes.
const PROBE_FEW_ROW: u32 = 65535u;

// The place on the list of the one at `id`.
fn probe_few_at(id: vec3<u32>) -> u32 {
    return id.x + id.y * (PROBE_FEW_ROW * PROBE_FEW_GROUP);
}

// Where a surface is at the first of a texel's pixels: there all take it to be.
fn probe_begins(pick: ProbePick, first: vec2<i32>) -> f32 {
    return max(pick.line + dot(pick.slope, vec2<f32>(first - pick.pixel)), 0.1 * pick.line);
}

// Whether the texel has the light of the sky and no other, which is known without a question.
var<private> probe_sky_alone: bool;

// How far the surface at `place` goes along the way it looks, or away from there (`probe_goes`). Who stands is lit by the probes before
// a surface alone, by the nearest row of them for three quarters of the way to the next: who walks went from one to the other within a
// picture or two.
fn probe_goes_there(place: vec3<f32>, face: vec3<f32>) -> f32 {
    var most = 0.0;
    for (var index = 0u; index < probe_keep.now.z; index++) {
        let along = abs(dot(face, probe_keep.movers[index].way.xyz));
        if (along <= most || any(abs(place - probe_keep.movers[index].middle.xyz) > probe_keep.movers[index].half.xyz)) {
            continue;
        }
        // Who stands close beside them, or a wall they brush, is lit as before.
        var theirs = 0.0;
        for (var limb = u32(probe_keep.movers[index].middle.w); limb < u32(probe_keep.movers[index].half.w); limb++) {
            theirs = max(theirs, probe_limb_has(probe_keep.limbs[limb], place));
        }
        most = max(most, along * theirs);
    }
    return min(most, 1.0);
}

// What one of a texel's surfaces has, into the picture: the first all that a texel says, and of the second its light
// and where it is. `alone` is one that has nobody around it to share with, and `whole` one that looks all around itself.
fn probe_ask(texel: vec2<i32>, first: vec2<i32>, pick: ProbePick, count: i32, turn: i32, alone: bool, whole: bool, later: u32) -> u32 {
    let right_of = normalize(contact.ray_across.xyz);
    let up_of = normalize(contact.ray_up.xyz);
    let depth = contact_depth_at(pick.pixel);
    let line = pick.line;
    let at = vec2<f32>(pick.pixel);
    let place = probe_open_place(at, line);
    let right = probe_open_place(at + vec2<f32>(1.0, 0.0), line + pick.slope.x) - place;
    let down = probe_open_place(at + vec2<f32>(0.0, 1.0), line + pick.slope.y) - place;
    let towards = select(-normalize(place), -contact.forward.xyz, contact.eye.w > 0.5);
    let normal = pick.around;
    // As `probe_nearer` has it in pbr.wgsl, from the middle of its pixels.
    let back = select(-place, towards * contact_metres(depth), contact.eye.w > 0.5);
    let nearer = back * min((length(right) + length(down)) * 0.5 / max(length(back), 1.0e-4), 0.1);
    let mirror = probe_lean(reflect(-towards, normal), normal, PROBE_SHINE_ROUGH);
    // What things close by leave free, and which way that lies: from there its light comes.
    let free = probe_open_at(texel, pick.pixel, place, pick.face, normal, towards, contact_metres(depth), whole);
    // Smoothly: by its triangles a round column has a line down every edge between two of them.
    let large = i32(clamp(probe_open_wide(contact_metres(depth)) * PROBE_LARGE * 0.5 / contact.depths.w, 1.0, 128.0));
    let leans = max(probe_flat(pick, vec2<i32>(large), contact_metres(depth), PROBE_LARGE_ROUGH), select(0.0, PROBE_ALONE_LEANS, count == 1));
    let faces = normalize(mix(free.xyz, normal, leans));
    probe_sides_wanted = !PROBE_PLAIN && turn == 0 && pick.turns;
    let frame = probe_leans(normal, right_of, up_of, -contact.forward.xyz);
    probe_sides_from = ProbeSides(normal, normalize(back), frame);
    var wide = 0.0;
    if (contact_metres(depth) > PROBE_WIDE_FROM || env.probe_levels[0].w >= PROBE_WARY.y) {
        let goes = PROBE_WIDE * clamp(contact_metres(depth) / PROBE_WIDE_FROM, 0.5, 1.0);
        // Along the surface: a wall seen from low down goes on for metres from one pixel to the next.
        let half = clamp(0.5 * goes / max(vec2<f32>(length(right), length(down)), vec2<f32>(1.0e-4)), vec2<f32>(1.0), vec2<f32>(128.0));
        wide = probe_goes_on(pick, vec2<i32>(half), contact_metres(depth), towards);
    }
    let leans_by = (probe_ask_turn(texel).xy - 0.5) * select(PROBE_LEANS_WIDE, 0.0, whole);
    probe_tilts_at = normalize(free.xyz + frame.one * leans_by.x + frame.other * leans_by.y);
    // What is asked for once more after `probe_light` waits packed, and what can be told already is: how many texels a graphics card
    // asks for side by side goes by how many registers that takes at its most.
    let begins = probe_begins(pick, first);
    let hides = (1.0 - free.w) * select(1.0, 1.0 - PROBE_NARROW_HAS, alone);
    let texel_waits = u32(texel.x) | (u32(texel.y) << 14u) | ((u32(count - 1) | (later & (PROBE_LATER_AROUND | PROBE_LATER_KNOWN))) << 28u);
    let pixel_waits = u32(pick.pixel.x) | (u32(pick.pixel.y) << 14u) | (probe_first_age(texel, later, alone || turn != 0) << 28u);
    let normal_waits = pack2x16snorm(probe_fold(normal));
    // Which way the light leans follows from `probe_tilts` by six numbers.
    let ways = probe_ways(probe_tilts_at);
    let lies = free.xyz / max(dot(free.xyz, normal), 0.3) - normal;
    let leans_one = pack2x16float(vec2<f32>(dot(ways[0], frame.one), dot(ways[0], frame.other)));
    let leans_other = pack2x16float(vec2<f32>(dot(ways[1], frame.one), dot(ways[1], frame.other)));
    let leans_least = pack2x16float(vec2<f32>(dot(lies, frame.one), dot(lies, frame.other)));
    // Level ground in the open far out has the sky, and needn't ask for it (`probe_keep_open`).
    var found = ProbeLight(vec4<f32>(0.0, 0.0, 0.0, 0.5 + 0.5 * normal.y), vec4<f32>(0.0, 0.0, 0.0, 1.0), 1.0, 1.0);
    if (!probe_sky_alone) {
        probe_goes = probe_goes_there(contact.eye.xyz + place, faces);
        found = probe_light(contact.eye.xyz + place + nearer, faces, free.xyz, mirror, turn == 0, back, wide);
    }
    if (PROBE_PLAIN && probe_asks_on) {
        return texel_waits & ~(1u << 28u);
    }
    // What is a pixel or two wide has lit things right beside it, which light it as well.
    let left = 1.0 - hides * (0.5 + 0.5 * found.seen);
    let to = vec2<i32>((vec2<u32>(texel_waits) >> vec2<u32>(0u, 14u)) & vec2<u32>(0x3fffu));
    let below = to + vec2<i32>(0, i32(textureDimensions(probe_made_texel).y));
    let around = normalize(probe_unfold(unpack2x16snorm(normal_waits)));
    if (turn == 0) {
        // What things close by keep away, and less of that where the probes have seen little: what
        // they guess is dark already.
        // And from where it mirrors. What a dull one shows comes from as wide around as its light.
        var shown = left;
        if (!pick.dull) {
            // `towards` once more, the depth and the place: held from above they would take seven registers.
            let pixel = vec2<i32>((vec2<u32>(pixel_waits) >> vec2<u32>(0u, 14u)) & vec2<u32>(0x3fffu));
            shown = probe_open_mirror(to, pixel, probe_open_place(vec2<f32>(pixel), probe_open_line_at(pixel)), around, normalize(back), mirror, contact_metres(contact_depth_at(pixel)));
        }
        textureStore(probe_made_texel, to, probe_aged(probe_packed(ProbeTexel(vec4<f32>(found.matte.rgb * probe_shows(to, found.matte.rgb), found.share), around, begins, left, shown, f32((texel_waits >> 28u) & 1u), found.matte.w)), pixel_waits >> 28u));
        textureStore(probe_made_mirror, to, found.mirror);
        // How much more light it has, as a share, with a normal that leans to either side, and how much
        // brighter what it mirrors is.
        // What stands close by hides less of it from one that leans away from that.
        let leans = unpack2x16float(leans_one) * probe_tilts.x + unpack2x16float(leans_other) * probe_tilts.y + unpack2x16float(leans_least);
        var brighter = vec2<f32>(0.0);
        if (probe_sides_wanted) {
            let middle = dot(probe_sides, vec4<f32>(1.0)) + 2.0 * dot(found.mirror.rgb, vec3<f32>(0.3, 0.6, 0.1));
            brighter = vec2<f32>(probe_sides.x - probe_sides.y, probe_sides.z - probe_sides.w) * (3.0 / (PROBE_TILT * max(middle, 1.0e-6)));
        }
        textureStore(probe_made_way, to, vec4<f32>(leans, brighter));
    } else {
        textureStore(probe_made_mirror, below, found.matte * left);
        // The share is a hair less than none at times, and with the age beside it that would be another age and twice all.
        textureStore(probe_made_way, below, vec4<f32>(probe_fold(around), begins, saturate(found.share) + 2.0 * f32((pixel_waits >> 28u) & PROBE_AGES)));
    }
    return 0u;
}

// A texel that shows the sky: nothing is so near that this is its light.
fn probe_tell_none(texel: vec2<i32>) {
    textureStore(probe_made_texel, texel, probe_packed(ProbeTexel(vec4<f32>(0.0), vec3<f32>(0.0, 1.0, 0.0), -PROBE_OPEN_FARTHEST, 0.0, 1.0, 0.0, 0.0)));
    textureStore(probe_made_mirror, texel, vec4<f32>(0.0));
    textureStore(probe_made_way, texel, vec4<f32>(0.0));
}

// Which of a listed texel's surfaces is still to be asked for: its second one, or its first; whether there are
// others around it that show that; and whether the picture before had it.
const PROBE_LATER_SECOND: u32 = 1u;
const PROBE_LATER_AROUND: u32 = 2u;
const PROBE_LATER_KNOWN: u32 = 4u;

fn probe_list(texel: vec2<i32>, later: u32) {
    let told = vec2<u32>(texel);
    probe_few_found.texels[atomicAdd(&probe_few_found.count, 1u)] = told.x | (told.y << 14u) | (later << 28u);
}

// One whose light the plain ones couldn't tell: it asks as they do, from the beginning.
fn probe_list_sharing(texel: vec2<i32>, later: u32) {
    let told = vec2<u32>(texel);
    probe_list_told(told.x | (told.y << 14u) | (later << 28u));
}
fn probe_list_told(told: u32) {
    let place = arrayLength(&probe_few_found.texels) - 1u - atomicAdd(&probe_few_found.sharing, 1u);
    probe_few_found.texels[place] = told;
}

// How many of the four texels beside one that waits show its surface, in x, and how many show anything:
// those have asked.
fn probe_beside(pick: ProbePick, first: vec2<i32>, metres: f32) -> vec2<i32> {
    let room = (PROBE_OPEN_APART * contact.depths.w + 0.001 * metres) * select(1.0 / (metres * metres), 1.0, contact.eye.w > 0.5);
    var beside = vec2<i32>(0);
    for (var turn = 0; turn < 4; turn++) {
        let pixel = first + vec2<i32>(select(0, 1, turn < 2), select(1, 0, turn < 2)) * (probe_texel_pixels() * ((turn & 1) * 2 - 1));
        if (any(pixel < vec2<i32>(0)) || any(pixel >= vec2<i32>(contact.screen.xy))) {
            continue;
        }
        let faces = probe_faces_read(textureLoad(contact_faces, pixel, 0).x);
        beside.x += select(0, 1, probe_pick_off(pick, pixel - pick.pixel) < room && abs(dot(faces.around, pick.around)) > 0.9);
        beside.y += select(0, 1, contact_depth_at(pixel) < 1.0);
    }
    return beside;
}

// One between those that ask tells what it shows. It is on the list where hardly any of them shows that.
fn probe_wait(texel: vec2<i32>) {
    let first = texel * probe_texel_pixels();
    let picks = probe_picks(first, probe_texel_pixels());
    if (picks.count == 0) {
        probe_tell_none(texel);
        return;
    }
    let pick = picks.all[0];
    let metres = contact_metres(contact_depth_at(pick.pixel));
    let fellows = probe_shared(pick, metres);
    let alone = fellows < PROBE_ALONE;
    let beside = probe_beside(pick, first, metres);
    let clutter = beside.y > 2 && probe_clutter(picks, fellows, metres);
    let asks = !clutter && (alone || beside.x < 2);
    let count = select(picks.count, 1, clutter);
    var kept = ProbeKept(PROBE_KEEP_NONE, false, vec2<i32>(0), 0u);
    if (asks) {
        kept = probe_keeps(first, pick, false, alone);
    }
    if (count > 1) {
        let second = probe_keeps(first, picks.all[1], true, true);
        kept.state = select(second.state, probe_keeps_both(kept, second), asks);
        if (kept.state == PROBE_KEEP_HAS) {
            probe_take_second(texel, first, picks.all[1], second);
        } else {
            probe_list(texel, PROBE_LATER_SECOND | select(0u, PROBE_LATER_KNOWN, kept.state == PROBE_KEEP_TURN));
        }
    }
    if (asks && kept.state == PROBE_KEEP_HAS) {
        probe_take(texel, first, pick, count, kept);
    } else if (asks) {
        probe_keep_had(texel, kept, alone || probe_far_leapt(probe_open_place(vec2<f32>(first), probe_begins(pick, first))));
        probe_list(texel, select(PROBE_LATER_AROUND, 0u, alone) | select(0u, PROBE_LATER_KNOWN, kept.state == PROBE_KEEP_TURN));
    } else {
        let told = probe_packed(ProbeTexel(vec4<f32>(0.0), pick.around, probe_begins(pick, first), 0.0, 0.0, f32(count - 1), 0.0));
        textureStore(probe_made_texel, texel, vec4<u32>(PROBE_WAITS, told.yzw));
    }
}

@compute @workgroup_size(8, 8)
fn cs_probe_picture(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_made_texel));
    var texel = vec2<i32>(id.xy);
    if (probe_every_other()) {
        // Two beside each other at once: one asks, and the other one waits.
        texel.x = 2 * texel.x + (texel.y & 1);
        let other = vec2<i32>(texel.x ^ 1, texel.y);
        if (all(other < sides)) {
            textureStore(probe_made_had, other, vec4<u32>(PROBE_HAD_NONE));
            probe_wait(other);
        }
    }
    if (any(texel >= sides)) {
        return;
    }
    textureStore(probe_made_had, texel, vec4<u32>(PROBE_HAD_NONE));
    let first = texel * probe_texel_pixels();
    let picks = probe_picks(first, probe_texel_pixels());
    if (picks.count == 0) {
        probe_tell_none(texel);
        return;
    }
    let pick = picks.all[0];
    let metres = contact_metres(contact_depth_at(pick.pixel));
    let fellows = probe_shared(pick, metres);
    let alone = fellows < PROBE_ALONE;
    let clutter = probe_clutter(picks, fellows, metres);
    let count = select(picks.count, 1, clutter);
    var kept = probe_keeps(first, pick, false, alone);
    if (count > 1) {
        let second = probe_keeps(first, picks.all[1], true, true);
        kept.state = probe_keeps_both(kept, second);
        if (kept.state == PROBE_KEEP_HAS) {
            probe_take_second(texel, first, picks.all[1], second);
        } else {
            probe_list(texel, PROBE_LATER_SECOND | select(0u, PROBE_LATER_KNOWN, kept.state == PROBE_KEEP_TURN));
        }
    }
    if (kept.state == PROBE_KEEP_HAS) {
        probe_take(texel, first, pick, count, kept);
        return;
    }
    probe_keep_had(texel, kept, alone || probe_far_leapt(probe_open_place(vec2<f32>(first), probe_begins(pick, first))));
    let later = select(PROBE_LATER_AROUND, 0u, alone) | select(0u, PROBE_LATER_KNOWN, kept.state == PROBE_KEEP_TURN);
    if (!clutter && alone) {
        probe_list(texel, later);
        return;
    }
    let open = probe_keep_open(probe_open_place(vec2<f32>(first), probe_begins(pick, first)), pick.around);
    if (!open && probe_plain_fails(pick)) {
        probe_list_sharing(texel, later);
        return;
    }
    let told = vec2<u32>(texel);
    probe_asks_found.texels[atomicAdd(&probe_asks_found.count, 1u)] = told.x | (told.y << 14u) | ((later | select(0u, PROBE_ASKS_ONE, count == 1) | select(0u, PROBE_ASKS_OPEN, open)) << 28u);
}

// Whether the plain looks (`PROBE_PLAIN`) surely can't tell what a pixel shows, so it needn't be asked for twice: where its
// normal map turns what it mirrors, and past the last grid. Outdoors that is half of the picture and more.
fn probe_plain_fails(pick: ProbePick) -> bool {
    return pick.turns || probe_left(env.probe_size.w - 1.0, contact.eye.xyz + probe_open_place(vec2<f32>(pick.pixel), pick.line)) < 1.0;
}

// Those that share what they find, side by side: most of them, with the plain looks.
@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_asks(@builtin(global_invocation_id) id: vec3<u32>) {
    let at = probe_few_at(id);
    if (at >= probe_few[0]) {
        return;
    }
    let told = probe_few[at + 2u];
    let texel = vec2<i32>(vec2<u32>(told, told >> 14u) & vec2<u32>(0x3fffu));
    let first = texel * probe_texel_pixels();
    let picks = probe_picks(first, probe_texel_pixels());
    let pick = picks.all[0];
    let later = told >> 28u;
    let alone = (later & PROBE_LATER_AROUND) == 0u;
    probe_asks_on = false;
    probe_sky_alone = (later & PROBE_ASKS_OPEN) != 0u;
    let again = probe_ask(texel, first, pick, select(picks.count, 1, (later & PROBE_ASKS_ONE) != 0u), 0, alone, false, later);
    if (probe_asks_on) {
        probe_list_told(again);
    }
}

@compute @workgroup_size(1)
fn cs_probe_few_groups() {
    let groups = (probe_few[0] + PROBE_FEW_GROUP - 1u) / PROBE_FEW_GROUP + (probe_few[1] + PROBE_FEW_GROUP - 1u) / PROBE_FEW_GROUP;
    probe_few_groups[0] = min(groups, PROBE_FEW_ROW);
    probe_few_groups[1] = (groups + PROBE_FEW_ROW - 1u) / PROBE_FEW_ROW;
    probe_few_groups[2] = 1u;
}

@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_few(@builtin(global_invocation_id) id: vec3<u32>) {
    // No group has some of both kinds.
    let at = probe_few_at(id);
    let sharing = PROBE_FEW_GROUP * ((probe_few[0] + PROBE_FEW_GROUP - 1u) / PROBE_FEW_GROUP);
    let shares = at >= sharing;
    let number = at - select(0u, sharing, shares);
    if (number >= select(probe_few[0], probe_few[1], shares)) {
        return;
    }
    let told = probe_few[select(2u + number, arrayLength(&probe_few) - 1u - number, shares)];
    let texel = vec2<i32>(vec2<u32>(told, told >> 14u) & vec2<u32>(0x3fffu));
    let first = texel * probe_texel_pixels();
    let picks = probe_picks(first, probe_texel_pixels());
    let later = told >> 28u;
    var pick = picks.all[0];
    if ((later & PROBE_LATER_SECOND) != 0u) {
        pick = picks.all[1];
    }
    // Some have others around them, but none beside them that asks. And one that the plain way couldn't tell shares
    // what it finds with those around it, as if it had been asked there. If there are none it is one of many things
    // a few pixels large, and stands for all of them.
    let alone = (later & PROBE_LATER_AROUND) == 0u;
    _ = probe_ask(texel, first, pick, select(picks.count, 1, shares && alone), i32(later & PROBE_LATER_SECOND), alone, !shares, later);
}

// ─── What is far away ──────────────────────────────────────────────────────

// The texels that need more than the probes have (light_far.wgsl): how many there are, how many rays each gets, one of
// how many has any in this picture, and which one; and then two words of four for each: which it is, how much of its
// light is new and what it mirrors so far; and all it says so far (`ProbeTexel`).
struct ProbeFar {
    count: atomic<u32>,
    // Until it is known how many rays each gets, how many are taken over and would be on the list if every texel asked.
    rays: atomic<u32>,
    // And until it is known how they share, how many of those that ask have just come into view.
    share: atomic<u32>,
    turn: u32,
    texels: array<vec4<u32>>,
};

@group(1) @binding(20) var<storage, read_write> probe_far_found: ProbeFar;
@group(1) @binding(21) var<storage, read> probe_far: array<vec4<u32>>;
@group(1) @binding(22) var probe_far_light: texture_2d<f32>;
@group(1) @binding(23) var probe_far_tests: texture_2d<u32>;
@group(1) @binding(24) var probe_made_far: texture_storage_2d<rgba16float, write>;
@group(1) @binding(25) var<uniform> probe_far_view: ProbeFarView;
@group(1) @binding(33) var<uniform> probe_far_part: ProbeFarPart;
// Of those that ask, one beside the other: how deep it is, how much was in the way, how much of the way to who looks is
// outdoors and out of how many looks; and the light, and out of how many rays.
@group(1) @binding(26) var probe_far_known_before: texture_2d<f32>;
@group(1) @binding(27) var probe_far_known_now: texture_storage_2d<rgba16float, write>;
@group(1) @binding(28) var probe_far_lit_before: texture_2d<f32>;
@group(1) @binding(29) var probe_far_lit_now: texture_storage_2d<rgba16float, write>;
@group(1) @binding(30) var probe_far_known: texture_2d<f32>;
@group(1) @binding(31) var probe_far_lit: texture_2d<f32>;
@group(1) @binding(32) var probe_far_tests_before: texture_2d<u32>;
@group(1) @binding(38) var probe_made_far_before: texture_2d<f32>;

// What something else says for a surface that is too small for any of its own.
const PROBE_FAR_OTHERS: f32 = 0.001;
// How many texels, laid beside each other on the surface, those that share their rays are from each other.
const PROBE_FAR_REACH: f32 = 5.0;
// And how many times as far they may be in the open. A wall along a street is seen aslant, and next to none of the texels
// beside one counted for it: it was cloudy. Indoors light changes from one step to the next, and that would wash it out.
const PROBE_FAR_WIDER: f32 = 3.0;
// So many texels apart are those whose light one shows, under a roof and in the open, and from so many times as far off they count.
// What hasn't rays enough of its own keeps to what is right beside it: the sides of all posts along a street are one plane, and
// with the rays of those farther off it seemed to have enough, and had the light of another place for a picture.
const PROBE_FAR_APART: vec2<f32> = vec2<f32>(5.0, 7.0);
const PROBE_FAR_HEARD: vec2<f32> = vec2<f32>(5.0, 9.0);
// Seen from indoors a place that has come into view not long ago (`PROBE_FAR_YOUTH`) and hasn't rays enough of its own yet, wholly up to the first
// number and not at all from the second on, shares those of so many times as far around it, and of fewer close to something that glows. ⚠ Far down a
// corridor one row of the floor is farther from the next than what they share their rays within. Each had the few of its own, and after a turn round a
// corner the floor and the ceiling were striped. ⚠ Not what has been in sight for longer: beside a flame light is forgotten so fast while one moves
// that rays are few all the time, and the walls there were too dark for good. ⚠ Nor seen from outdoors: a lit garage was a little darker behind every
// post that one ran past.
const PROBE_FAR_LACKS: vec2<f32> = vec2<f32>(64.0, 256.0);
const PROBE_FAR_LACKS_WIDER: vec2<f32> = vec2<f32>(6.0, 3.0);
// So many of those that ask are looked through to either side for what the same surface has beside a place that has just come into view
// (`probe_far_beside_it`). One of them knows its light with so many rays, and with so many times as many as the place itself. ⚠ With the first alone
// one that was new as well held it down: a lit strip of a house that a post uncovered was black, for those beside it hadn't found the garage yet.
// And it is no farther off than so many metres, where the same probes say the same wrong light: the fronts of all houses in a street are one plane.
const PROBE_FAR_BESIDE_IT: i32 = 8;
const PROBE_FAR_BESIDE_KNOWS: vec2<f32> = vec2<f32>(128.0, 4.0);
const PROBE_FAR_BESIDE_OFF: f32 = 1.0;
// Of those it takes only light that is not much brighter than its own: wholly up to the first number of times as bright, not at all
// from the second on. The side of a garage is a few pixels wide from its front and lies between two of the steps, and the dark lawn
// beside it is on one plane with its lit floor.
const PROBE_FAR_ALIKE: vec2<f32> = vec2<f32>(3.0, 8.0);
// More than so many looks or rays are as good as endless.
const PROBE_FAR_MOST: f32 = 4096.0;
// One of so many that aren't known for long is in every picture from then on: they are marked by a share below nothing.
const PROBE_FAR_YOUTH: f32 = 60.0;
// Nearer than the wide grids a look lasts so many times as long: one of four groups looks in a picture.
const PROBE_FAR_NEAR_LASTS: f32 = 5.0;
// Seen from indoors rays have the light of a place from the second on, and none of it up to the first: how much of what its probes say
// comes from those that don't see it. In a corridor two metres wide they stand in the rooms beside it.
const PROBE_FAR_HIDDEN: vec2<f32> = vec2<f32>(0.0, 0.05);
// How much of it that is the looks tell, and there they are forgotten so many times as slowly: by those of half a second the light of a
// pillar whose share is near the first of these came and went. Walls stay where they are.
const PROBE_FAR_WITHIN_LASTS: f32 = 20.0;
// And what they find counts there by how unlikely chance made the difference, as `PROBE_FAR_CHANCE` in the open: a third more or less than the
// probes have is nothing, and three times as much is most of it. In a hall by day the probes are right, and with less there were dark dabs.
const PROBE_FAR_WITHIN_CHANCE: f32 = 256.0;
// Where they are few each ray counts for so many there, up to so many in all: a place has one where others have eight, and the edge of a door
// two texels wide had too few to say that its probes were wrong. Where they are more, as on the wall of a hall, that made it mottled.
const PROBE_FAR_WITHIN_COUNTS: vec2<f32> = vec2<f32>(8.0, 500.0);
// And they are forgotten there, and close to something that glows, the sooner the faster one comes nearer: so many times the part of the
// way that one has come in a picture. From afar a row of the picture is metres of a floor, and the light on it before a door lay on the
// dark behind it too, all the time one ran.
const PROBE_FAR_WITHIN_NEARER: f32 = 16.0;
// As how many rays the light of the probes counts beside a place that has some, where a lamp lights and nearer than the wide grids: of all that
// are known, and of those of one turn. ⚠ One more than a texel of a window ever sends (`probe_far_said`), and by that it is known.
const PROBE_FAR_PROBES: vec2<f32> = vec2<f32>(512.0, 33.0);
// How many of its rays a place keeps that nothing glowing was close to, once a light beside it leaps: they know the light of before, and with all
// of them the wall under the roof over a sign was too dark for half a second after it came on. With none it came back in patches where it blinks.
const PROBE_FAR_KEPT: f32 = 24.0;
// Of how much of a place beside something that glows its memory has to have been in sight to count in full. What was beyond an edge was brighter.
const PROBE_FAR_IN_SIGHT: f32 = 0.95;
// And how many rays a place knows at most then of which half was in sight, and the more of it was the more.
const PROBE_FAR_HALF_SEEN: f32 = 6.0;
// Seen more aslant than this, as the cosine to what it faces, each texel of a wall there counts by where it is alone. ⚠ Not one seen from the front, as the
// jamb of a door down a corridor: a texel of it is centimetres wide, and without how many rays each has its light was in bands.
const PROBE_FAR_ASLANT: f32 = 0.8;
// Outdoors by how many metres smaller the part of a surface gets that a place has its light from: at so many all of it is new. That is
// the ground more than a wall, and in a small picture more than in a large one: a wall in the shade needs what it knows on the way too.
const PROBE_FAR_SMALLER: f32 = 0.15;
// So many texels from a place those are at most that it shares its rays with.
const PROBE_FAR_ACROSS: f32 = 4.0;
// So many metres apart the two surfaces of a texel are in one place. A pole on the lawn before a garage is not.
const PROBE_FAR_TOGETHER: f32 = 2.0;
// A light that fewer than one ray in so many finds counts as if so many had to be sent for one. Where fewer are known, as if
// that many had.
const PROBE_FAR_SELDOM: f32 = 500.0;
// What has just come into view is alone with a lucky find where no more than so many texels of its surface have rays, of eight by
// eight around it, and with the second number it no longer is.
const PROBE_FAR_ALONE: vec2<f32> = vec2<f32>(16.0, 32.0);
// One find is no more than this share of all that is known, once those are rays enough. When it could be all of it, a strip of
// ceiling was lighter for two seconds whenever a ray got into the gap over the lamp. Of a few rays a third is less than one texel
// brings, and a post that had just come into view was half as light as a moment later.
const PROBE_FAR_FIND: f32 = 0.33;
// And close to something that glows, where nearly every ray finds it: a strip of floor behind a pillar went up by a twentieth. That is so
// when the rest of a picture's rays find so much of what is known, wholly with the second number.
const PROBE_FAR_LIT_FIND: f32 = 0.1;
const PROBE_FAR_LIT_OFTEN: vec2<f32> = vec2<f32>(0.3, 0.8);
// Where so many rays are known, and wholly with the second number, the two brightest of a picture count as one find. Where fewer are
// the second is much of what there is.
const PROBE_FAR_PAIR: vec2<f32> = vec2<f32>(16.0, 48.0);
// Darker than a night without a moon: from nothing at all no find would ever be a usual one.
const PROBE_FAR_DARKEST: f32 = 1.0e-4;
// What so many rays have found on average is within an eighth of what endless ones find.
const PROBE_FAR_ENOUGH: f32 = 64.0;
// That they found less than there is was chance only once in nine million times, this as a power of e: then it is dark. A minute
// in a street has as many texels of twigs.
const PROBE_FAR_CHANCE: f32 = 16.0;
// Both where a lit window or garage may give a place most of its light. One ray in a hundred finds that, and until one has they
// are all too dark alike: what a post had just uncovered of a wall at night was a dark patch. So the probes are believed longer.
const PROBE_FAR_LIT_ENOUGH: f32 = 512.0;
const PROBE_FAR_LIT_CHANCE: f32 = 128.0;
// But not where rays find a tenth of it and less: the side of a post that turns away from a garage is dark, and the probes beside
// it have the garage's light. By the logarithm as well, from the first number on less and less, from the second on not at all.
const PROBE_FAR_LIT_LESS: vec2<f32> = vec2<f32>(1.2, 2.4);
// And one of how many of the rays for all go to those that have just come into view, and to those that are known where few ask.
const PROBE_FAR_SPARE: u32 = 2u;
// What is close to something that glows forgets the light it knew so many times sooner than after a leap, where it has to.
const PROBE_FAR_LIT_SOONER: f32 = 2.5;
// By the logarithm of how much more or less light the rays of one picture find there: from where to where that is no chance, and from
// where to where all that was known goes. Then how many rays it takes for that, and how many have to be known by then: whoever has
// just forgotten all collects some first, or by chance it went on and on.
const PROBE_FAR_LIT_OTHER: vec4<f32> = vec4<f32>(0.15, 0.4, 0.7, 1.4);
const PROBE_FAR_LIT_RAYS: vec2<f32> = vec2<f32>(16.0, 48.0);
// After a leap so many finds of one brightness say as much as many rays, and so much sooner it goes anyway where rays are few.
const PROBE_FAR_LIT_FINDS: vec2<f32> = vec2<f32>(2.0, 5.0);
const PROBE_FAR_LIT_LEAPT: f32 = 0.3;
const PROBE_FAR_LIT_KNOWN: vec2<f32> = vec2<f32>(128.0, 384.0);
// And so many times the share that the brightest find has in the light of a picture is no more than chance.
const PROBE_FAR_LIT_LONE: f32 = 2.0;

// Where one that asks is among those that do, and where that one is in the picture.
fn probe_far_own(texel: vec2<i32>) -> vec2<i32> {
    return vec2<i32>(select(texel.x, texel.x >> 1u, probe_every_other()), texel.y);
}

fn probe_far_texel(cell: vec2<i32>) -> vec2<i32> {
    return select(cell, vec2<i32>(2 * cell.x + (cell.y & 1), cell.y), probe_every_other());
}

// How much what is `off` from a surface belongs to it, `far` away.
fn probe_far_along(off: f32, far: f32) -> f32 {
    return saturate(2.0 - abs(off) / (0.03 + 0.004 * far));
}

// So many metres wide is a texel at what is that deep, and looks straight here.
fn probe_far_wide(line: f32) -> f32 {
    let across = length(contact.ray_across.xyz) * 2.0 / contact.screen.x * f32(probe_texel_pixels());
    return across / select(max(line, 1.0e-6), 1.0, contact.eye.w > 0.5);
}

// And less the farther it is along it than `reach`: down a tunnel one texel is metres from the next.
fn probe_far_same(texel: vec2<i32>, line: f32, place: vec3<f32>, faces: vec3<f32>, reach: f32) -> f32 {
    return probe_far_near(probe_open_place(vec2<f32>(texel * probe_texel_pixels()), line) - place, length(place), faces, reach);
}

fn probe_far_near(off: vec3<f32>, far: f32, faces: vec3<f32>, reach: f32) -> f32 {
    let near = 1.0 + dot(off, off) / (reach * reach);
    return max(probe_far_along(dot(off, faces), far), PROBE_FAR_OTHERS) / (near * near);
}

// Which way one faces, by the second word in `probe_far_tests`.
fn probe_far_faces(way: u32) -> vec3<f32> {
    let faced = vec2<f32>((vec2<u32>(way) >> vec2<u32>(0u, 12u)) & vec2<u32>(0xfffu)) * (2.0 / 4094.0) - 1.0;
    return normalize(probe_unfold(faced));
}

// The jamb of a door is a few centimetres deep, and the wall beside it no farther from its plane.
fn probe_far_alike(way: u32, faces: vec3<f32>) -> bool {
    return dot(probe_far_faces(way), faces) > 0.5;
}

// Whether the one that asked there shows the surface of `place`.
fn probe_far_on(at: vec2<i32>, place: vec3<f32>, faces: vec3<f32>) -> bool {
    if (!probe_far_alike(textureLoad(probe_far_tests, at, 0).y, faces)) {
        return false;
    }
    let line = textureLoad(probe_far_known, at, 0).x;
    return line > 0.0 && probe_far_along(dot(probe_open_place(vec2<f32>(probe_far_texel(at) * probe_texel_pixels()), line) - place, faces), length(place)) > 0.0;
}

// Where the one at `cell` of the picture before showed its surface `line` away, from the eye of then.
fn probe_far_was(cell: vec2<i32>, line: f32) -> vec3<f32> {
    let screen = probe_far_view.before.screen;
    let texel = select(cell.x, 2 * cell.x + (cell.y & 1), screen.z > 0.5);
    let at = (vec2<f32>(f32(texel), f32(cell.y)) * probe_far_view.before.depths.z + 0.5) / screen.xy;
    let ray = probe_far_view.before.ray_middle.xyz + probe_far_view.before.ray_across.xyz * (at.x * 2.0 - 1.0) + probe_far_view.before.ray_up.xyz * (1.0 - at.y * 2.0);
    return select(ray / line, ray + probe_far_view.before.forward.xyz * line, probe_far_view.before.eye.w > 0.5);
}

// Whether `texel` is the one that goes on with what the one at `cell` of the picture before found: that is the texel whose part of the picture
// shows its place now, by the measure `probe_far_knew` has the nearest one by. ⚠ Who comes nearer has more texels on a surface than before, and two
// beside each other took over the same finds. A lucky one is held down as long as it is one (`cs_probe_far_gather`): as two it made the dark wall
// of a lit garage flash up for a tenth of a second.
fn probe_far_goes_on(cell: vec2<i32>, texel: vec2<i32>) -> bool {
    let there = probe_far_was(cell, textureLoad(probe_far_known_before, cell, 0).x) - probe_far_view.moved.xyz;
    let seen = contact.view_proj * vec4<f32>(there, 1.0);
    let off = ((seen.xy / max(seen.w, 1.0e-6) * vec2<f32>(0.5, -0.5) + 0.5) * contact.screen.xy - 0.5) / contact.depths.z - vec2<f32>(texel);
    let half = select(vec2<f32>(0.5), vec2<f32>(1.0, (2.0 - abs(off.x)) / 3.0), probe_every_other());
    return seen.w > 0.0 && all(off >= -half) && all(off < half);
}

// One of a row in the picture before, and how much it counts there: nothing where it is of something else.
struct ProbeFarBefore {
    cell: vec2<i32>,
    counts: f32,
};

// How much one of the picture before is of the surface through `there`.
fn probe_far_belongs(cell: vec2<i32>, there: vec3<f32>, faces: vec3<f32>) -> f32 {
    if (any(cell < vec2<i32>(0)) || any(cell >= vec2<i32>(textureDimensions(probe_far_known_before)))) {
        return 0.0;
    }
    let line = textureLoad(probe_far_known_before, cell, 0).x;
    // In a row with the floor behind a door is the foot of the wall beside it, a few centimetres above its plane.
    if (line <= 0.0 || !probe_far_alike(textureLoad(probe_far_tests_before, cell, 0).y, faces)) {
        return 0.0;
    }
    return probe_far_along(dot(probe_far_was(cell, line) - there, faces), length(there));
}

// The one left or right (`side` 0 or 1) of `x` in that row, for the surface through `there`.
fn probe_far_before(x: f32, row: i32, side: i32, there: vec3<f32>, faces: vec3<f32>) -> ProbeFarBefore {
    let across = select(x, (x - f32(row & 1)) * 0.5, probe_far_view.before.screen.z > 0.5);
    let cell = vec2<i32>(i32(floor(across)) + side, row);
    return ProbeFarBefore(cell, saturate(1.0 - abs(across - f32(cell.x))) * probe_far_belongs(cell, there, faces));
}

// So many rays a place beside something that glows knows then, by those it has its light from (`sure`, of which in the sum over them `unsure` is the
// part that each leaves open): as sure as the one that knows least lets it be, and where only `shown` of it was in sight of no more than so many. ⚠ That not where
// the light only goes on from the picture before (`cs_probe_far_pick`), nor where the surface ends on both sides (no part of it `beyond` the two texels the
// place lies between): half of something a texel across is out of sight in every picture, and the lit edge of something far away fell into light and dark
// pieces. ⚠ And it is a limit, never so much less each time: a strip two texels wide knew nothing any more after a few pictures.
fn probe_far_sure(sure: f32, unsure: f32, shown: f32, beyond: f32, gathers: bool) -> f32 {
    let sight = min(shown / PROBE_FAR_IN_SIGHT, 1.0);
    let most = PROBE_FAR_HALF_SEEN * sight / max(1.0 - sight, 1.0e-5);
    return min(sure / max(unsure, 1.0e-6), select(1.0e6, most, gathers && beyond > 0.5));
}

// `probe_far_remembered` for a wall beside something that glows. One sees it aslant, and from side to side one texel of it is decimetres from the next:
// so here the two rows it lies between, and four in each of them. ⚠ With two the glow got wider in every picture while one ran, for between two of them
// it is never as light as halfway from one to the other: a metre from a torch a wall went from 173 to 220 of 255, and came back a second later.
// One seen from the front (`PROBE_FAR_ASLANT`) is mixed of two, each by how many rays it has. ⚠ Here and not as everything else is: where neighbours went
// two ways a graphics card took both, for nearly twice as much.
fn probe_far_remembered_aside(seen: vec2<f32>, there: vec3<f32>, faces: vec3<f32>, anew: bool, gathers: bool) -> vec4<f32> {
    let first = i32(floor(seen.y));
    let below = seen.y - f32(first);
    let aslant = abs(dot(there, faces)) < PROBE_FAR_ASLANT * length(there);
    var of_two = vec4<f32>(0.0);
    var unsure = 0.0;
    var of_four = vec3<f32>(0.0);
    var fewest = 1.0;
    var beyond = 0.0;
    var shown = vec2<f32>(0.0);
    for (var row = first; row < first + 2; row++) {
        let share = select(1.0 - below, below, row > first);
        let across = select(seen.x, (seen.x - f32(row & 1)) * 0.5, probe_far_view.before.screen.z > 0.5);
        let on = across - floor(across);
        let off = 1.0 - on;
        let plain = vec4<f32>(0.0, off, on, 0.0);
        let level = vec4<f32>(0.0, off * off * (1.0 + 2.0 * on), on * on * (1.0 + 2.0 * off), 0.0);
        let slope = vec4<f32>(0.0, 0.0, on * off * off, -on * on * off);
        var last = vec3<f32>(0.0);
        var rose = vec3<f32>(0.0);
        for (var side = 0; side < 4; side++) {
            let cell = vec2<i32>(i32(floor(across)) + side - 1, row);
            let belongs = probe_far_belongs(cell, there, faces);
            var light = vec3<f32>(0.0);
            var counts = 0.0;
            if (belongs > 0.0) {
                let was = textureLoad(probe_far_lit_before, cell, 0);
                let rays = select(abs(was.w), max(was.w, min(-was.w, PROBE_FAR_KEPT)), anew);
                let part = select(rays, min(rays, 1.0), aslant);
                let weighs = belongs * plain[side] * share;
                of_two += vec4<f32>(was.rgb, 1.0) * (weighs * part);
                unsure += weighs * part / max(rays, 1.0e-6);
                let shows = belongs * plain[side] * part;
                shown += select(vec2<f32>(shows, 0.0), vec2<f32>(0.0, shows), row > first);
                light = was.rgb;
                counts = belongs * part;
            }
            fewest = min(fewest, counts);
            beyond = max(beyond, select(belongs, 0.0, side == 1 || side == 2));
            let rises = light - last;
            let steep = select(vec3<f32>(0.0), 2.0 * rose * rises / (rose + rises), rose * rises > vec3<f32>(0.0));
            of_four += (light * level[side] + steep * slope[side]) * share;
            rose = select(rises, vec3<f32>(0.0), side == 0);
            last = light;
        }
    }
    // What is a texel high, as a step or the front of a shelf, lies in one of the two rows alone: as far as that one shows it it was in sight. ⚠ Not the
    // better of two that both show some: at `low` they don't lie below each other, and the strip that a pillar uncovers was too light again.
    let sight = select(of_two.w, max(shown.x, shown.y), min(shown.x, shown.y) <= 0.0);
    return vec4<f32>(select(of_two.rgb / max(of_two.w, 1.0e-6), max(of_four, vec3<f32>(0.0)), aslant && fewest >= 0.9), probe_far_sure(of_two.w, unsure, sight, beyond, aslant && gathers));
}

// The light a place had in the picture before, and .w of how many rays that is: no more than `PROBE_FAR_KEPT` with `anew`, where nothing that
// glows was close to it then. `glows` where something that does is close, and `gathers` where the light is put together anew with that, turn or not.
fn probe_far_remembered(place: vec3<f32>, faces: vec3<f32>, glows: bool, anew: bool, gathers: bool) -> vec4<f32> {
    let there = place + probe_far_view.moved.xyz;
    let seen = probe_far_seen(there);
    if (seen.z <= 0.0) {
        return vec4<f32>(0.0);
    }
    if (glows && abs(faces.y) < 0.5) {
        return probe_far_remembered_aside(seen.xy, there, faces, anew, gathers);
    }
    // Far away one row of a floor is metres behind the next, and while one walks, turns or looks up a place lies between two of
    // them in every picture. Mixed of those two each time its light ran on from row to row, and the floor behind a door took on
    // that before it. So the row on either side of them counts too, where all eight show the surface: between two rows the light
    // goes the way it comes and leaves there, and never past either of them (Fritsch and Carlson's cubic).
    let first = i32(floor(seen.y));
    let on = seen.y - f32(first);
    let off = 1.0 - on;
    let plain = vec4<f32>(0.0, off, on, 0.0);
    let level = vec4<f32>(0.0, off * off * (1.0 + 2.0 * on), on * on * (1.0 + 2.0 * off), 0.0);
    let slope = vec4<f32>(0.0, 0.0, on * off * off, -on * on * off);
    var of_two = vec4<f32>(0.0);
    var weights = 0.0;
    var unsure = 0.0;
    var of_four = vec3<f32>(0.0);
    var fewest = 1.0;
    var beyond = 0.0;
    var last = vec3<f32>(0.0);
    var rose = vec3<f32>(0.0);
    for (var row = 0; row < 4; row++) {
        var held = vec4<f32>(0.0);
        var counts = 0.0;
        for (var side = 0; side < 2; side++) {
            let before = probe_far_before(seen.x, first + row - 1, side, there, faces);
            if (before.counts > 0.0) {
                let was = textureLoad(probe_far_lit_before, before.cell, 0);
                let rays = select(abs(was.w), max(was.w, min(-was.w, PROBE_FAR_KEPT)), anew);
                // ⚠ Close to something that glows each counts by where it is alone. By its rays as well a strip of wall beside a torch that a pillar had just
                // uncovered, and which knew few, was given its brighter neighbour's light anew in every picture: it was 80 of 255 too light. What has less
                // than one ray knows its light from other surfaces, and counts as much less.
                let part = select(rays, min(rays, 1.0), glows);
                held += before.counts * vec4<f32>(was.rgb, 1.0) * part;
                unsure += before.counts * plain[row] * part / max(rays, 1.0e-6);
                counts += before.counts;
                beyond = max(beyond, f32(row == 0 || row == 3));
            }
        }
        of_two += held * plain[row];
        weights += counts * plain[row];
        fewest = min(fewest, select(0.0, counts, held.w > 0.0));
        // How much brighter it is than the row before, and how steep it was in that one.
        let light = held.rgb / max(held.w, 1.0e-6);
        let rises = light - last;
        let steep = select(vec3<f32>(0.0), 2.0 * rose * rises / (rose + rises), rose * rises > vec3<f32>(0.0));
        of_four += light * level[row] + steep * slope[row];
        rose = select(rises, vec3<f32>(0.0), row == 0);
        last = light;
    }
    var rays = of_two.w / max(weights, 1.0e-6);
    if (glows) {
        rays = probe_far_sure(of_two.w, unsure, of_two.w, beyond, gathers);
    }
    return vec4<f32>(select(of_two.rgb / max(of_two.w, 1.0e-6), max(of_four, vec3<f32>(0.0)), fewest >= 0.9), rays);
}

// How much a place still lacks rays of its own, by how many the nearest one in the picture before had there.
fn probe_far_lacks(place: vec3<f32>) -> f32 {
    let seen = probe_far_seen(place + probe_far_view.moved.xyz);
    if (seen.z <= 0.0) {
        return 1.0;
    }
    let row = i32(round(seen.y));
    let across = select(seen.x, (seen.x - f32(row & 1)) * 0.5, probe_far_view.before.screen.z > 0.5);
    return 1.0 - smoothstep(PROBE_FAR_LACKS.x, PROBE_FAR_LACKS.y, abs(textureLoad(probe_far_lit_before, vec2<i32>(i32(round(across)), row), 0).w));
}

// A number from 0 to 1 that is another one for each cell in each picture.
fn probe_far_chance_at(cell: vec2<i32>) -> f32 {
    return f32(probe_hash(u32(cell.x) + u32(cell.y) * 4099u + probe_far_view.now.x * 65539u + 77u) & 0xffffu) / 65536.0;
}

// As the texture keeps it (`probe_rounded`): it is mixed with a little that is new in every picture, and rounded down each
// time a wall far away was darker by two or three hundredths.
fn probe_far_rounded(light: vec4<f32>, cell: vec2<i32>, picture: u32) -> vec4<f32> {
    return probe_rounded(light, probe_hash(u32(cell.x) + u32(cell.y) * 4099u + picture * 65539u));
}

// What one that has looked found: where it is, how often it looked, which way it faces, and its word in `probe_far_tests`.
struct ProbeFarLook {
    at: vec3<f32>,
    looks: f32,
    faces: vec3<f32>,
    heard: u32,
};

// Those around the eight by eight texels of a group. Each of these asks sixteen, and they are nearly the same ones: once for all
// it is a third of the pass.
var<workgroup> probe_far_looks: array<ProbeFarLook, 256>;

// The first of them, one of how many in a row looks in this picture, and how many of those a row has here.
struct ProbeFarAround {
    first: vec2<i32>,
    step: i32,
    row: i32,
};

fn probe_far_around(group: vec2<u32>) -> ProbeFarAround {
    var around = ProbeFarAround(probe_far_own(vec2<i32>(group * 8u)) - 4, 1, 16);
    // In a picture alone all of them have looked, else one of four.
    if (probe_far_view.now.z <= 1u) {
        around.first += vec2<i32>((vec2<u32>(probe_far_view.now.x) >> vec2<u32>(0u, 1u)) & vec2<u32>(1u));
        around.step = 2;
        around.row = 8;
    }
    return around;
}

fn probe_far_look(around: ProbeFarAround, number: i32) -> ProbeFarLook {
    let cell = around.first + around.step * vec2<i32>(number % around.row, number / around.row);
    var look = ProbeFarLook(vec3<f32>(0.0), 0.0, vec3<f32>(0.0), 0u);
    if (all(cell >= vec2<i32>(0)) && all(cell < vec2<i32>(textureDimensions(probe_far_tests)))) {
        let told = textureLoad(probe_far_tests, cell, 0).xy;
        look.looks = f32((told.x >> 16u) & 0x1fu);
        if (look.looks > 0.0) {
            let texel = probe_far_texel(cell);
            look.heard = told.x;
            look.at = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), unpack2x16float(textureLoad(probe_raw_texel, texel, 0).w).x);
            look.faces = probe_far_faces(told.y);
        }
    }
    return look;
}

// Whether a light whose light gets there has just leapt.
fn probe_far_leapt(place: vec3<f32>) -> bool {
    var leapt = false;
    for (var leap = 0; leap < 8 && probe_far_view.leaps[leap].w > 0.0; leap++) {
        leapt = leapt || distance(place, probe_far_view.leaps[leap].xyz) < probe_far_view.leaps[leap].w;
    }
    return leapt;
}

// What the picture before knew of a place, from the four around it: `looks` as `probe_far_known_before` has it, times how much
// each counts, which `weights` adds up. And the one of them that counts most, if any does.
struct ProbeFarKnown {
    looks: vec3<f32>,
    weights: f32,
    // How much of that is of those that aren't known for long.
    youth: f32,
    nearest: vec2<i32>,
};

fn probe_far_knew(place: vec3<f32>, faces: vec3<f32>) -> ProbeFarKnown {
    let there = place + probe_far_view.moved.xyz;
    let seen = probe_far_seen(there);
    var out = ProbeFarKnown(vec3<f32>(0.0), 0.0, 0.0, vec2<i32>(0));
    var most = 0.0;
    for (var corner = 0; corner < 4 && seen.z > 0.0; corner++) {
        let row = i32(floor(seen.y)) + (corner >> 1u);
        let before = probe_far_before(seen.x, row, corner & 1, there, faces);
        let weight = before.counts * (1.0 - abs(seen.y - f32(row)));
        if (weight > 0.0) {
            let was = textureLoad(probe_far_known_before, before.cell, 0);
            out.looks += weight * vec3<f32>(abs(was.y), was.z, 1.0) * was.w;
            out.weights += weight;
            out.youth += weight * f32(was.y < 0.0);
            out.nearest = select(out.nearest, before.cell, weight > most);
            most = max(most, weight);
        }
    }
    return out;
}

// How much a picture takes from what rays found before it at a place, in the pictures between two turns as well: `newest`, by whether
// something changes there, and `comes`, by how much nearer one is than before. `heard` where a light has changed.
struct ProbeFarAge {
    newest: f32,
    comes: f32,
    heard: bool,
};

// `first` tells whether it is seen from indoors or close to something that glows, and `reach` how far it asks around itself.
fn probe_far_age(place: vec3<f32>, faces: vec3<f32>, line: f32, reach: f32, comes_soon: bool) -> ProbeFarAge {
    // Two seconds of them are too few for a wall in the shade of a street: it looked stained, and stood still for good. So they last longer
    // where nobody has heard of a change. ⚠ What this picture finds says nothing about that: of a small lamp most pictures find nothing.
    var age = ProbeFarAge(probe_far_view.ages.z, 0.0, false);
    for (var stir = 0; stir < 8 && probe_far_view.stirs[stir].w > 0.0; stir++) {
        if (distance(place, probe_far_view.stirs[stir].xyz) < probe_far_view.stirs[stir].w) {
            age.newest = probe_far_view.ages.x;
            age.heard = true;
        }
    }
    if (probe_far_leapt(place)) {
        age.newest = probe_far_view.ages.y;
        age.heard = true;
    }
    // Seen from afar the light before a garage lies on more of the lawn than it does, and who ran there came near with eight seconds of that.
    let along = PROBE_FAR_ACROSS * probe_far_wide(line) * length(place) / max(abs(dot(place, faces)), 0.02 * length(place));
    let nearer = 1.0 - length(place) / max(length(place + probe_far_view.moved.xyz), 1.0e-3);
    age.comes = clamp(select(min(along, reach) / PROBE_FAR_SMALLER, PROBE_FAR_WITHIN_NEARER, comes_soon) * nearer, 0.0, 0.25);
    return age;
}

@compute @workgroup_size(8, 8)
fn cs_probe_far_pick(@builtin(global_invocation_id) id: vec3<u32>, @builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) number: u32) {
    let around = probe_far_around(group.xy);
    for (var turn = 0; turn < around.row * around.row / 64; turn++) {
        let at = i32(number) + 64 * turn;
        probe_far_looks[at] = probe_far_look(around, at);
    }
    workgroupBarrier();
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    let asks = !probe_every_other() || ((texel.x + texel.y) & 1) == 0;
    let cell = probe_far_own(texel);
    if (asks) {
        textureStore(probe_made_far, cell, vec4<f32>(0.0));
        textureStore(probe_far_known_now, cell, vec4<f32>(0.0));
        textureStore(probe_far_lit_now, cell, vec4<f32>(0.0));
    }
    let raw = textureLoad(probe_raw_texel, texel, 0);
    // One that waits has its light from those beside it, but for something thin before it; and one between those that ask,
    // which was on the list, what they find.
    let waits = raw.x == PROBE_WAITS;
    if (waits && (raw.w >> 31u) == 0u) {
        return;
    }
    let own = probe_unpacked(raw);
    // One between them has said nothing itself: it is as far away as the one beside it that is as deep.
    var says = 0u;
    if (asks) {
        says = textureLoad(probe_far_tests, cell, 0).x;
    } else {
        var nearest = PROBE_OPEN_FARTHEST;
        for (var turn = 0; turn < 4; turn++) {
            let beside = texel + vec2<i32>(select(0, 1, turn < 2), select(1, 0, turn < 2)) * ((turn & 1) * 2 - 1);
            if (any(beside < vec2<i32>(0)) || any(beside >= sides)) {
                continue;
            }
            let off = abs(unpack2x16float(textureLoad(probe_raw_texel, beside, 0).w).x - own.line);
            if (off < nearest) {
                nearest = off;
                says = textureLoad(probe_far_tests, probe_far_own(beside), 0).x;
            }
        }
    }
    if ((says & 0xffffu) == 0u || own.line <= 0.0) {
        return;
    }
    let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
    // What those found that have looked: blocked, outdoors, and how many they are.
    let reach = PROBE_FAR_REACH * probe_far_wide(own.line);
    let far = length(place);
    var found = vec3<f32>(0.0);
    let from_here = (cell - 4 - around.first + around.step - 1) / around.step;
    // Where a group rests, what those of the next one say isn't worth the way through all of them.
    let looked = select(8 / around.step, 0, probe_far_rests(vec2<u32>(cell), place));
    for (var turn = 0; turn < looked * looked; turn++) {
        let at = from_here + vec2<i32>(turn % looked, turn / looked);
        let look = probe_far_looks[at.x + at.y * around.row];
        if (look.looks == 0.0) {
            continue;
        }
        let alike = select(PROBE_FAR_OTHERS, 1.0, dot(look.faces, own.faces) > 0.5);
        let weight = alike * probe_far_near(look.at - place, far, own.faces, reach);
        found += weight * vec3<f32>(f32((look.heard >> 21u) & 0x1fu), f32((look.heard >> 26u) & 0x1fu), look.looks);
    }
    let there = place + probe_far_view.moved.xyz;
    let seen = probe_far_seen(there);
    let wider = probe_far_past(PROBE_FAR_WIDE_STEP, contact.eye.xyz + place);
    let brighter = probe_far_brighter(own.light.rgb);
    let tells = f32(says & 0xffu) / 255.0;
    let near_glow = select(0.0, tells, (says >> 31u) != 0u);
    let over = !waits && probe_taken_over(raw);
    // Most of what is nearer than the wide grids stands in the open, and did in the picture before: that is all there is to know of it.
    if (wider <= 0.0 && near_glow <= 0.0 && brighter <= 0.0 && found.x <= 0.0 && seen.z > 0.0) {
        let row = i32(round(seen.y));
        let across = select(seen.x, (seen.x - f32(row & 1)) * 0.5, probe_far_view.before.screen.z > 0.5);
        let before = probe_far_before(seen.x, row, i32(fract(across) >= 0.5), there, own.faces);
        if (before.counts >= 0.5) {
            let was = textureLoad(probe_far_known_before, before.cell, 0);
            // ⚠ One that is taken over has the light that rays found for it, not the probes'. The lawn beside a lit garage is dark that
            // way and seems to ask for nothing, and what they know of it would be gone when it asks.
            let has = over && textureLoad(probe_far_lit_before, before.cell, 0).w != 0.0;
            if (!has && was.y >= 0.0 && was.y < 0.5 * PROBE_FAR_COVERED.x && was.z > 0.75) {
                if (asks) {
                    let looks = found.z + was.w * (1.0 - probe_far_view.moved.w / PROBE_FAR_NEAR_LASTS);
                    let keeps = probe_far_rounded(vec4<f32>(0.0, (was.yz * was.w + vec2<f32>(0.0, found.y)) / max(was.w + found.z, 1.0e-6), min(looks, PROBE_FAR_MOST)), cell, probe_far_view.now.x);
                    textureStore(probe_far_known_now, cell, vec4<f32>(own.line, keeps.yzw));
                }
                return;
            }
        }
    }
    let knew = probe_far_knew(place, own.faces);
    // Older ones count less and less, whether this picture has any or not.
    let forgets = probe_far_view.moved.w / select(select(1.0, PROBE_FAR_NEAR_LASTS, wider <= 0.0), PROBE_FAR_WITHIN_LASTS, knew.looks.y < 0.5 * knew.looks.z);
    let most = knew.looks.z / max(knew.weights, 1.0e-6) * (1.0 - forgets);
    let looks = found.z + most;
    // ⚠ What has just come into view where the group rests has had no look yet. It is taken to stand in the open, as most does: left as it
    // was it had the light of probes on the other side of a wall, and beside a lit garage that was a bright fleck for a picture. And the looks of
    // others may count for less than a millionth: held to more than they are, all of a street seemed to be indoors.
    let nobody_looked = looks <= 0.0;
    let heard = (found.xy + knew.looks.xy / max(knew.looks.z, 1.0e-6) * most) / select(looks, 1.0, nobody_looked);
    let share = select(heard, vec2<f32>(0.0, 1.0), nobody_looked);
    let young = knew.weights <= 0.0 || (knew.youth > 0.5 * knew.weights && probe_far_chance_at(cell) >= 1.0 / PROBE_FAR_YOUTH);
    // Somebody who walks brings places out to where only the wide grids are. One that is taken over there sends no rays, so it
    // stays new and asks in the next picture. ⚠ Known from now on it would have one ray at a time in place of the eight of a new
    // one, and a trunk kept the light of the fine grid until enough had come together.
    let enters = over && knew.weights <= 0.0;
    if (asks && !enters) {
        let keeps = probe_far_rounded(vec4<f32>(0.0, share, min(looks, PROBE_FAR_MOST)), cell, probe_far_view.now.x);
        // Nothing has no sign that is sure to come through.
        textureStore(probe_far_known_now, cell, vec4<f32>(own.line, select(keeps.y, -max(keeps.y, 6.2e-5), young), keeps.zw));
    }
    // One that is taken over has that light already. What is known there goes on, for when it asks, and from where the place was:
    // it goes on for as long as the place is seen. Always from the nearest it would stay with the texel instead, while a crown
    // passes behind a trunk by less than half a texel in each picture, and be seconds behind.
    var since = 1u;
    var by_probes = false;
    if (asks && knew.weights > 0.0 && probe_far_view.ages.w > 1.0) {
        // And what its own rays have found: one beside it that asks needs those of all around it. With only those that ask
        // together it would have the same few of the sixty-four numbers every time, and what those few lack for good. One that asks
        // keeps them too, for as long as no other ones are due (`probe_far_due`).
        let made = textureLoad(probe_made_far_before, knew.nearest, 0);
        let said = u32(made.w);
        since = said % PROBE_FAR_AGES + 1u;
        by_probes = said / PROBE_FAR_AGES == u32(PROBE_FAR_PROBES.y);
        // Where nobody moves it is its own, and nothing found goes nowhere.
        let stays = all(knew.nearest == cell) && dot(seen.xy - vec2<f32>(texel), seen.xy - vec2<f32>(texel)) < 1.0e-4;
        let goes_on = said < PROBE_FAR_AGES || by_probes || stays || probe_far_goes_on(knew.nearest, texel);
        textureStore(probe_made_far, cell, vec4<f32>(made.rgb, probe_far_later(select(said % PROBE_FAR_AGES, said, goes_on))));
    }
    let wide = probe_far_say(select(tells, probe_far_share(contact.eye.xyz + place).x, near_glow > 0.0), length(place), knew.weights <= 0.0);
    // Nothing nearer than the wide grids is past the last one: there it is how unlike the light of the probes around it is, of what a lamp lights.
    let beside = f32((says >> 8u) & 0xffu) / 255.0;
    let is_near = wider < 0.45 && probe_far_from(PROBE_FAR_WIDE_STEP) < env.probe_size.w;
    let past = select(beside, 0.0, is_near);
    let unlike = select(0.0, beside, is_near && wider < 0.35);
    // Seen from outdoors what is sheltered has no light from the wide grids, nor has a wall: the ground it faces may lie in its
    // shade, and a lit room next to it lights the probes there. Past the last of them that is all that looks at anything
    // but the sky.
    let outdoors = smoothstep(0.25, 0.75, share.y);
    let looks_aside = 0.5 - 0.5 * own.faces.y;
    // Where few have looked yet nothing may seem to stand near by, as after a cut: on a lawn beside a lit garage the probes had its
    // light, and that showed until one of them had met the garage. What has more light than the sky could give has something near it.
    // Nearer than the wide grids the probes know open ground and the fronts of houses, but not what stands under something.
    let hides = mix(PROBE_FAR_COVERED, vec2<f32>(0.03, 0.25), wider);
    // Nor do they where some of them are in the light of a lamp and some aren't, as beside the door of a lit garage. ⚠ With rays for all that lamps
    // light a wall under ninety of them had dark patches for seconds after a sign on it came on: few rays find much of so many.
    let covered = max(smoothstep(hides.x, hides.y, share.x), brighter * max(min(wider / PROBE_FAR_SOON, 1.0), unlike));
    let aside = wider * max(smoothstep(0.2, 0.35, looks_aside), past * smoothstep(0.02, 0.1, looks_aside));
    // Seen from indoors it is the wide grids alone whose probes stand in another room.
    let of_grids = wide * mix(wider * smoothstep(PROBE_FAR_HIDDEN.x, PROBE_FAR_HIDDEN.y, share.x), max(covered, aside), outdoors);
    // While a leap of its light lasts one close to what glows has its turns as often as one that isn't known for long.
    let is_leapt = near_glow > 0.0 && probe_far_leapt(place);
    // Close to a thing that has just gone dark the grids would bring back what isn't shown any more: the wall kept a quarter of its light
    // for a third of a second. When the leap is over nothing of that is known, and they have their say again.
    let by_grids = select(of_grids, 0.0, is_leapt && near_glow < PROBE_FAR_BESIDE_DARK + 0.5 / 255.0);
    // One close to something that glows takes as much as that says, or as what follows from the wide grids where that is more. When the
    // share of the wide grids alone chose, it fell from one to the other, and the ceiling of a hall had an edge.
    let is_close = near_glow > 0.0 && near_glow >= by_grids;
    let in_open = outdoors * select(wide * max(covered, aside), near_glow, is_close);
    let sheltered = max(by_grids, near_glow);
    // Seen from indoors rays have all the light that nobody answers for past the last of them, as that of a house front across the street: else
    // the sky would have it, in a closed hall as well. Less than half a hundredth is what the probes leave over (`probe_light`).
    // One that is taken over has what rays found in that already, and there it goes by how far out it is alone.
    let nobody = wide * (1.0 - outdoors) * saturate(200.0 * min(select(own.light.w, 1.0, over), past) - 1.0);
    let takes = vec2<f32>(sheltered, select(0.0, max(sheltered, nobody), past > 0.0));
    // Indoors the grids are asked with care (`PROBE_WARY`), and what they have is what is there, past the last of them as
    // well. In the open that would be the light of the last house on the way: there the sky has all that lies past them.
    let keeps = mix(1.0, min((1.0 - past) / max(1.0 - own.light.w, 1.0e-3), 1.0), outdoors - in_open);
    // Its second surface has the light on the way there, seen from the open as well.
    let keeps_second = mix(1.0, 1.0 - past, outdoors - in_open);
    // How much of the sky it sees, for lightning.
    let sky = mix(own.open, (1.0 - share.x) * (0.5 + 0.5 * own.faces.y), outdoors);
    let within = select(0u, PROBE_FAR_WITHIN, outdoors < 0.5);
    let kind = select(within, PROBE_FAR_LIT_CLOSE, is_close || is_leapt);
    // What rays know of one that is taken over goes on as it does for one without a turn (`cs_probe_far_gather`).
    var knows = false;
    if (over && asks && knew.weights > 0.0) {
        let glows = is_close || is_leapt;
        let lit = probe_far_remembered(place, own.faces, glows, glows && probe_far_leapt(place), false);
        knows = lit.w > 0.0;
        let age = probe_far_age(place, own.faces, own.line, reach * mix(1.0, PROBE_FAR_WIDER, probe_far_open(sky, own.faces)), probe_far_within(kind) || probe_far_is_close(kind));
        let goes_on = probe_far_rounded(vec4<f32>(lit.rgb, lit.w * (1.0 - select(max(age.newest, age.comes), 0.0, glows))), cell, probe_far_view.now.x);
        textureStore(probe_far_lit_now, cell, vec4<f32>(goes_on.rgb, select(-goes_on.w, goes_on.w, glows)));
    }
    let is_right = max(takes.x, takes.y * past) < 0.01 && (keeps > 0.99 || own.light.w >= 1.0);
    if (is_right) {
        // It counts among those that ask, though the light that rays found asks for none. ⚠ But not where all that is known is the light of the
        // probes, as of the ground under a lamp, which never asks: with that half of the picture everybody had rays half as often, and the wall
        // beside the lamp was darker for good.
        atomicAdd(&probe_far_found.rays, u32(knows && !by_probes));
        // Those beside it that ask had only one side of what a lamp lights: the light at the edge of its patch ran along with who ran past.
        if (asks && !knows && is_near && brighter > 0.0) {
            textureStore(probe_far_lit_now, cell, vec4<f32>(own.light.rgb, -PROBE_FAR_PROBES.x));
            textureStore(probe_made_far, cell, vec4<f32>(own.light.rgb, probe_far_said(u32(PROBE_FAR_PROBES.y), 0u)));
        }
        if (own.second == 0.0 || keeps_second > 0.99) {
            return;
        }
    } else if (!waits && (!over || enters)) {
        let shares = pack4x8unorm(vec4<f32>(takes, sky, keeps));
        let mirror = min(textureLoad(probe_raw_mirror, texel, 0), vec4<f32>(65000.0));
        let is = vec2<u32>(texel);
        let alike = probe_far_runs(probe_far_view.moved.xyz, probe_far_view.ages.x) * probe_far_lit_by_few(own.light.rgb, place);
        // By chance, in as many texels of 64 as that says.
        let itself = f32((probe_far_number(vec2<u32>(cell)) + probe_far_view.now.x * 37u) & 63u) + 0.5 < alike * 64.0;
        let marks = kind | select(0u, PROBE_FAR_YOUNG, is_leapt || (young && !is_close && (wider <= 0.0 || brighter > 0.5) && outdoors >= 0.5)) | select(1u << 31u, 0u, asks) | select(0u, PROBE_FAR_FIRST, knew.weights <= 0.0 && !enters) | select(0u, PROBE_FAR_ASIDE, aside > covered) | select(0u, PROBE_FAR_ITSELF, itself);
        let says = probe_far_with_since(vec2<u32>(pack2x16float(mirror.xy), pack2x16float(mirror.zw)), since);
        // It has the light of the picture before, and nothing is put on that once more.
        probe_far_list(vec4<u32>(is.x | (is.y << 14u) | marks, select(shares, PROBE_FAR_NOTHING, enters), says), raw);
    } else if (over) {
        atomicAdd(&probe_far_found.rays, 1u);
    }
    // A shelf a pixel or two high has no texel of its own that asks: what is found right behind it is its light too. In the
    // open, before a wall, it has a better one itself.
    if (own.second == 0.0 || aside > covered) {
        return;
    }
    let below = texel + vec2<i32>(0, sides.y);
    let kept = textureLoad(probe_raw_way, below, 0);
    if (distance(probe_open_place(vec2<f32>(texel * probe_texel_pixels()), kept.z), place) > PROBE_FAR_TOGETHER) {
        return;
    }
    // It may be taken over as well, whatever the first one is.
    if (kept.w < 0.0) {
        atomicAdd(&probe_far_found.rays, 1u);
        return;
    }
    // What nobody answers for in the first is light on the way in this one.
    let shares = pack4x8unorm(vec4<f32>(max(takes.x, takes.y * own.light.w * (1.0 - outdoors)), takes.y, sky, keeps_second));
    let under = vec2<u32>(below);
    probe_far_list(vec4<u32>(under.x | (under.y << 14u) | within | (1u << 31u), shares, 0u, 0u), probe_packed(ProbeTexel(textureLoad(probe_raw_mirror, below, 0), normalize(probe_unfold(kept.xy)), kept.z, 1.0, 1.0, 0.0, 0.0)));
}

// One there is no room for keeps what it has.
fn probe_far_list(asks: vec4<u32>, says: vec4<u32>) {
    let number = atomicAdd(&probe_far_found.count, 1u);
    atomicAdd(&probe_far_found.share, select(0u, 1u, (asks.x & PROBE_FAR_FIRST) != 0u && (asks.x >> 31u) == 0u));
    if (number * 2u + 2u <= arrayLength(&probe_far_found.texels)) {
        probe_far_found.texels[number * 2u] = asks;
        probe_far_found.texels[number * 2u + 1u] = says;
    }
}

@compute @workgroup_size(1)
fn cs_probe_far_groups() {
    let count = min(atomicLoad(&probe_far_found.count), arrayLength(&probe_far_found.texels) / 2u);
    atomicStore(&probe_far_found.count, count);
    let room = probe_far_view.now.w;
    // With those that are taken over: as if every texel asked.
    let many = count + atomicLoad(&probe_far_found.rays);
    // In a picture alone all of them are new.
    let alone = probe_far_view.moved.w >= 1.0;
    let fresh = select(min(atomicLoad(&probe_far_found.share), count), count, alone);
    // What has just come into view gets its part first: it shows what it finds now, and the others have what they found before.
    var rays = clamp(room / PROBE_FAR_SPARE / max(fresh, 1u), 1u, probe_far_view.now.y);
    if (alone) {
        rays = probe_far_view.now.y;
        while (rays > 1u && rays * count > room) {
            rays >>= 1u;
        }
    }
    let left = room - min(rays * fresh, room / PROBE_FAR_SPARE);
    // Too many for one each: some in this picture, and the others in those after it.
    var share = 1u;
    while (share < 16u && many - fresh > left * share && !alone) {
        share <<= 1u;
    }
    // Who isn't known for long has its turn up to four times as often, while all of them have no more than twice the rays there are for all.
    var soon = share;
    while (soon > 1u && soon * 4u > share && many <= room * soon) {
        soon >>= 1u;
    }
    // Of one that is known a ray is enough where many ask. A garage far away, with a small lamp that few rays meet, has the
    // more of them the smaller it is in the picture.
    let known = clamp(room / PROBE_FAR_SPARE / max(many, 1u), 1u, probe_far_view.now.y);
    atomicStore(&probe_far_found.rays, rays | (select(known, max(rays >> 3u, 1u), alone) << 16u));
    atomicStore(&probe_far_found.share, share | (u32(probe_far_view.ages.w) << 8u) | (soon << 16u));
    probe_far_found.turn = (probe_far_view.now.x & ~PROBE_FAR_STILL) | select(0u, PROBE_FAR_STILL, alone);
    probe_few_groups[0] = (count + PROBE_FEW_GROUP - 1u) / PROBE_FEW_GROUP;
    probe_few_groups[1] = 1u;
    probe_few_groups[2] = 1u;
    probe_far_part_groups();
}

// After those of all of them, the groups that one part of the rays has.
fn probe_far_part_groups() {
    let head = vec4<u32>(atomicLoad(&probe_far_found.count), atomicLoad(&probe_far_found.rays), 0u, probe_far_found.turn);
    let shared_by = probe_far_cut(head, probe_far_part).y;
    probe_few_groups[3] = (probe_few_groups[0] + shared_by - 1u) / shared_by;
    probe_few_groups[4] = 1u;
    probe_few_groups[5] = 1u;
}

// A still picture has no other before it: it sends its rays over and over, each time other ones.
@compute @workgroup_size(1)
fn cs_probe_far_again() {
    probe_far_found.turn += 1u;
    probe_far_part_groups();
}

// The shares of one that takes nothing new and keeps all that it has, for it asks in the next picture. No other one on the list has
// them.
const PROBE_FAR_NOTHING: u32 = 0xff000000u;

struct ProbeFarAsks {
    texel: vec2<i32>,
    // How much is new of what the probes have for it, and of the share that the sky has.
    takes: vec2<f32>,
    sky: f32,
    // And how much of what they have it keeps before that. The sky has the rest.
    keeps: f32,
    asks: bool,
};

fn probe_far_asks(told: vec4<u32>) -> ProbeFarAsks {
    let shares = unpack4x8unorm(told.y);
    return ProbeFarAsks(vec2<i32>(vec2<u32>(told.x, told.x >> 14u) & vec2<u32>(0x0fffu, 0x1fffu)), shares.xy, shares.z, shares.w, (told.x >> 31u) == 0u);
}

// What eight by eight texels have found together, of those on one surface, and those before them: for the one in their middle.

@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_far_gather(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= probe_far[0].x) {
        return;
    }
    let told = probe_far_asks(probe_far[1u + id.x * 2u]);
    if (!told.asks || all(told.takes == vec2<f32>(0.0))) {
        return;
    }
    let own = probe_unpacked(probe_far[2u + id.x * 2u]);
    let cells = vec2<i32>(textureDimensions(probe_far_tests));
    let place = probe_open_place(vec2<f32>(told.texel * probe_texel_pixels()), own.line);
    let cell = probe_far_own(told.texel);
    let first = probe_far[1u + id.x * 2u];
    let is_new = (first.x & PROBE_FAR_FIRST) != 0u;
    // A still picture has none before it and rays enough. ⚠ And where a light has just leapt few are left for another reason: the patch of light
    // behind a door that opens was spread over the dark around it, and came up later.
    let has_leapt = probe_far_leapt(place);
    let lacks = select(select(probe_far_lacks(place), 1.0, is_new), 0.0, has_leapt || (probe_far[0].w & PROBE_FAR_STILL) != 0u);
    let looked = textureLoad(probe_far_known, cell, 0);
    let wider = select(1.0, select(PROBE_FAR_LACKS_WIDER.x, PROBE_FAR_LACKS_WIDER.y, probe_far_is_close(first.x)), looked.y < 0.0 && looked.z < 0.5);
    let reach = PROBE_FAR_REACH * probe_far_wide(own.line) * max(select(mix(1.0, PROBE_FAR_WIDER, probe_far_open(told.sky, own.faces)), 1.0, is_new), mix(1.0, wider, lacks));
    // Where it has no turn nothing new was found around it: it keeps what is known.
    // What is older than the last time it did this it had then, and that may be longer ago than its four bits tell. One that is new had nothing, and
    // takes what is a quarter of a second old at most. ⚠ Both in one number: the loop below is where this pass holds the most, and one number
    // more there has fewer groups of it run side by side.
    let since = probe_far_since(first);
    let due_since = probe_far_due(vec2<u32>(cell), first, probe_far[0].z, probe_far[0].w).x | (select(select(since, PROBE_FAR_AGES, since == 16u), 16u, is_new) << 16u);
    let asked = select(0u, 64u, (due_since & 0xffffu) > 0u);
    // Which of them show this surface, a bit each. The floor on both sides of a wall is one plane: what lies behind
    // something else, seen from here, is another place.
    var shows = vec2<u32>(0u);
    for (var turn = 0u; turn < asked; turn++) {
        let at = cell + vec2<i32>(vec2<u32>(turn & 7u, turn >> 3u)) - 4;
        if (all(at >= vec2<i32>(0)) && all(at < cells) && probe_far_on(at, place, own.faces)) {
            shows |= vec2<u32>(1u << (turn & 31u)) * select(vec2<u32>(1u, 0u), vec2<u32>(0u, 1u), turn >= 32u);
        }
    }
    var light = vec4<f32>(0.0);
    var brightest = vec4<f32>(0.0);
    var second = vec4<f32>(0.0);
    // What of either is a lucky find of something that has just come into view, and how many texels of this surface have rays that
    // count here. A post's edge has a few and nobody to hold such a find against, a wall or a gallery nearly all.
    // Of the brightest two only which part, for the same reason.
    var lucky = vec3<f32>(0.0);
    var brightest_lucky = 0.0;
    var second_lucky = 0.0;
    var beside = 0u;
    for (var turn = 0; turn < i32(asked); turn++) {
        let by = vec2<i32>(turn & 7, turn >> 3u) - 4;
        let at = cell + by;
        if (any(at < vec2<i32>(0)) || any(at >= cells)) {
            continue;
        }
        // And in .w with how many rays it found that, and when (`probe_far_said`).
        let held = textureLoad(probe_far_light, at, 0);
        let said = u32(held.w);
        let had = f32(said / PROBE_FAR_AGES);
        if (had == 0.0 || said % PROBE_FAR_AGES >= (due_since >> 16u)) {
            continue;
        }
        let steps = max(abs(by.x), abs(by.y));
        var apart = false;
        for (var step = 1; step <= steps; step++) {
            let between = vec2<u32>(vec2<i32>(round(vec2<f32>(by * step) / f32(steps))) + 4);
            let bit = between.x + between.y * 8u;
            apart = apart || ((select(shows.x, shows.y, bit >= 32u) >> (bit & 31u)) & 1u) == 0u;
        }
        // ⚠ Each counts for the rays it had itself. What has just come into view sends eight, and with that number for all of
        // them a single ray beside it counted for eight: it had found nothing, and a twig in the light went black.
        let line = textureLoad(probe_far_known, at, 0).x;
        let one = vec4<f32>(abs(held.rgb), 1.0) * (had * probe_far_same(probe_far_texel(at), line, place, own.faces, reach) * select(1.0, PROBE_FAR_OTHERS, apart));
        let find = 1.0 - probe_far_left(held.rgb);
        light += one;
        lucky += one.rgb * find;
        let is_most = probe_far_bright(one.rgb) > probe_far_bright(brightest.rgb);
        let is_second = !is_most && probe_far_bright(one.rgb) > probe_far_bright(second.rgb);
        second = select(select(second, one, is_second), brightest, is_most);
        second_lucky = select(select(second_lucky, find, is_second), brightest_lucky, is_most);
        brightest = select(brightest, one, is_most);
        brightest_lucky = select(brightest_lucky, find, is_most);
        beside += u32(!apart);
    }
    let alone = 1.0 - smoothstep(PROBE_FAR_ALONE.x, PROBE_FAR_ALONE.y, f32(beside));
    light -= vec4<f32>(lucky * alone, 0.0);
    brightest -= vec4<f32>(brightest.rgb * brightest_lucky * alone, 0.0);
    second -= vec4<f32>(second.rgb * second_lucky * alone, 0.0);
    let rays = light.w;
    // All that is still to be known of it, before what is held now grows by what was known.
    let glows = probe_far_is_close(first.x);
    let within = probe_far_within(first.x);
    let due_every = (due_since & 0xffffu) * (1u + (probe_far_share_of(first.x, probe_far[0].z, probe_far[0].w) << 16u));
    // What was close to nothing that glows knows the light of before, and a light beside it has just leapt.
    let known = probe_far_remembered(place, own.faces, glows, has_leapt && glows, true);
    let due = due_every & 0xffffu;
    let every = due_every >> 16u;
    // Two rays of one picture may meet the same small thing, and the second got past what holds the first back: the ground far down
    // a street had a bright fleck. So the two brightest are one find, where rays are known to hold them against.
    brightest += second * smoothstep(PROBE_FAR_PAIR.x, PROBE_FAR_PAIR.y, known.w);
    let age = probe_far_age(place, own.faces, own.line, reach, within || glows);
    var newest = age.newest;
    var heard = age.heard;
    // Close to something that glows nearly every ray finds it, so what was known may go sooner where it has to: after a light has
    // leapt, and where the rays of one picture say something else, as beside a flame that is carried along a wall. Where they
    // plainly do it goes at once. Else it stays, or the glow would shimmer. A still picture sends its rays over and over, and in it nothing
    // changes: what it forgot was missing, and the floor behind a lit door was too dark by a third.
    let is_close = glows && (probe_far[0].w & PROBE_FAR_STILL) == 0u;
    if (is_close) {
        let leapt = newest > probe_far_view.ages.x;
        let elsewhere = max(min(newest, probe_far_view.ages.x), age.comes);
        newest = 0.0;
        if (due > 0u) {
            // A strip a few pixels wide has a few rays, and they have to last. But after a leap they are enough where they find light:
            // beside a sign that came on such a strip was dark for a second, and where a flame was carried past it stayed bright.
            // Of one turn: one that asks in every fourth picture has those of several, was sure of more, and the glow before a garage got darker.
            let many = smoothstep(PROBE_FAR_LIT_RAYS.x, PROBE_FAR_LIT_RAYS.y, rays / f32(due));
            let finds = probe_far_bright(light.rgb) / max(probe_far_bright(brightest.rgb), 1.0e-20);
            let own = max(many, select(0.0, smoothstep(PROBE_FAR_LIT_FINDS.x, PROBE_FAR_LIT_FINDS.y, finds), leapt));
            // Without the brightest: one lucky find would make all that was known go, and shine alone.
            let others = max(light - brightest, vec4<f32>(0.0));
            // And where one find is much of all, as on the ceiling at the far end of a corridor, the rest is as much by chance.
            let lone = probe_far_bright(brightest.rgb) / max(probe_far_bright(light.rgb), 1.0e-20);
            let differs = abs(log(max(probe_far_bright(others.rgb) / max(others.w, 1.0), PROBE_FAR_DARKEST) / max(probe_far_bright(known.rgb), PROBE_FAR_DARKEST)));
            let off = own * max(differs - PROBE_FAR_LIT_LONE * lone, 0.0);
            let soon = max(smoothstep(PROBE_FAR_LIT_OTHER.x, PROBE_FAR_LIT_OTHER.y, off), select(0.0, mix(PROBE_FAR_LIT_LEAPT, 1.0, many), leapt));
            // Those between two turns count too. After a leap nothing goes at once: a sign that came back after seconds of darkness had the
            // rays of one picture around it, and those were blotches.
            let goes = min(mix(elsewhere, probe_far_view.ages.y * PROBE_FAR_LIT_SOONER, soon) * f32(every), 0.5);
            newest = mix(goes, 1.0, smoothstep(PROBE_FAR_LIT_OTHER.z, PROBE_FAR_LIT_OTHER.w, off) * select(smoothstep(PROBE_FAR_LIT_KNOWN.x, PROBE_FAR_LIT_KNOWN.y, known.w), 0.0, leapt));
        }
    } else if (age.comes > newest) {
        newest = age.comes;
        // What a post has just uncovered of a wall knew the few rays of those beside it, all too dark alike, and was sure of them.
        heard = heard || !within;
    }
    var most = known.w * (1.0 - newest);
    // Eight seconds have four times as many rays as two, and those held the light of before up: a lawn before a door that opened stayed dark.
    // So no more count than the shorter time would have, with as many as now each time it has its turn. Close to something that glows
    // `newest` has that already.
    if (heard && rays > 0.0) {
        most = min(most, rays / (newest * select(f32(every), 1.0, is_close)));
    }
    let all = rays + most;
    if (all <= 0.0) {
        return;
    }
    // One that found thousands of times what a ray finds here got into the narrow gap between a lamp and a ceiling. It says
    // little of how often that happens, and the dark lawn before a lit garage had a bright fleck for it for two seconds.
    // What the probes have counts as one ray among the others, for those may have found nothing at all. A post one texel wide
    // has no others when it comes into view: held against nothing it would have none of its light, and from then on be held
    // against that.
    let others = light.rgb - brightest.rgb + known.rgb * most;
    let sent = max(all - brightest.w, 0.0);
    let usual = (probe_far_bright(others) + max(probe_far_bright(own.light.rgb), PROBE_FAR_DARKEST)) / (sent + 1.0);
    let alike = probe_far_runs(probe_far_view.moved.xyz, probe_far_view.ages.x) * probe_far_lit_by_few(own.light.rgb, place);
    // Where the rest of the rays find next to nothing all of the light is such finds, as at the far end of a corridor with lamps behind its doors.
    let rest = max(light - brightest, vec4<f32>(0.0));
    let often = smoothstep(PROBE_FAR_LIT_OFTEN.x, PROBE_FAR_LIT_OFTEN.y, probe_far_bright(rest.rgb) / max(rest.w * probe_far_bright(known.rgb), 1.0e-20));
    let share = mix(PROBE_FAR_FIND, PROBE_FAR_LIT_FIND, select(0.0, often, is_close));
    let least = mix(1.0, share, min(all / PROBE_FAR_ENOUGH, 1.0) * (1.0 - alike)) * min(all, PROBE_FAR_SELDOM) * usual / max(probe_far_bright(brightest.rgb), 1.0e-20);
    let counts = clamp(least, 1.0 - min(sent, 1.0), 1.0);
    let found = (others + brightest.rgb * counts) / all;
    // By the number of the turn: a still picture comes here several times.
    // The number of rays is below nothing where nothing that glows is close.
    let keeps = probe_far_rounded(vec4<f32>(found, min(all, PROBE_FAR_MOST)), cell, probe_far_view.now.x + probe_far[0].w * 257u);
    textureStore(probe_far_lit_now, cell, vec4<f32>(keeps.rgb, select(-keeps.w, keeps.w, glows)));
}

// What the probes have, and in w the share of the sky, with what rays found in place of so much of both.
fn probe_far_with(light: vec4<f32>, found: vec3<f32>, takes: vec2<f32>) -> vec4<f32> {
    return vec4<f32>(light.rgb * (1.0 - takes.x) + found * mix(takes.x, takes.y, light.w), light.w * (1.0 - takes.y));
}

fn probe_far_kept(light: vec4<f32>, keeps: f32) -> vec4<f32> {
    return vec4<f32>(light.rgb * keeps, 1.0 - (1.0 - light.w) * keeps);
}

// The one whose finds a texel has: itself, or where every other one asks the nearest one beside it that shows its surface. ⚠ Always the one
// in its own cell, that was the wall of a lit garage for a texel of the dark lawn right behind it, and where the lawn is a few texels wide it
// had next to no rays: a bright dot came and went there while one walked past. Nor any that shows it: along a wall seen from the side the next
// texel of a row is metres farther on, too far to count, and those had the light of the garage behind them as a bright line.
fn probe_far_beside_on(texel: vec2<i32>, place: vec3<f32>, faces: vec3<f32>) -> vec2<i32> {
    var cell = probe_far_own(texel);
    if (((texel.x + texel.y) & 1) != 0 && probe_every_other()) {
        let sides = vec2<i32>(textureDimensions(probe_far_tests));
        var nearest = 1.0e20;
        for (var turn = 0; turn < 4; turn++) {
            let beside = probe_beside_at(texel, turn);
            let at = probe_far_own(beside);
            if (all(beside >= vec2<i32>(0)) && all(at < sides) && probe_far_on(at, place, faces)) {
                let off = probe_open_place(vec2<f32>(beside * probe_texel_pixels()), textureLoad(probe_far_known, at, 0).x) - place;
                if (dot(off, off) < nearest) {
                    nearest = dot(off, off);
                    cell = at;
                }
            }
        }
    }
    return cell;
}

// How bright the same surface is beside a place that has just come into view and knows `rays`, by the nearest one in its row that knows its light,
// also on the other side of what stands before it. Below nothing where there is none.
fn probe_far_beside_it(cell: vec2<i32>, place: vec3<f32>, faces: vec3<f32>, rays: f32) -> f32 {
    let cells = vec2<i32>(textureDimensions(probe_far_tests));
    let knows = max(PROBE_FAR_BESIDE_KNOWS.x, PROBE_FAR_BESIDE_KNOWS.y * rays);
    for (var turn = 2; turn < 2 * PROBE_FAR_BESIDE_IT + 2; turn++) {
        let at = cell + vec2<i32>((turn >> 1u) * (1 - 2 * (turn & 1)), 0);
        if (at.x < 0 || at.x >= cells.x) {
            continue;
        }
        // Few know so much: that is asked first, for it costs the least.
        let held = abs(textureLoad(probe_far_lit, at, 0));
        if (held.w >= knows && probe_far_on(at, place, faces)) {
            let off = probe_open_place(vec2<f32>(probe_far_texel(at) * probe_texel_pixels()), textureLoad(probe_far_known, at, 0).x) - place;
            if (dot(off, off) < PROBE_FAR_BESIDE_OFF * PROBE_FAR_BESIDE_OFF) {
                return probe_far_bright(held.rgb);
            }
        }
    }
    return -1.0;
}

// And what those around it have, as the light of each on the list.
@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_far_show(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= probe_far[0].x) {
        return;
    }
    let first = probe_far[1u + id.x * 2u];
    let told = probe_far_asks(first);
    let raw = probe_far[2u + id.x * 2u];
    var own = probe_unpacked(raw);
    let sides = vec2<i32>(textureDimensions(probe_far_lit));
    // The second surface of a texel is as many rows farther down.
    let thin = told.texel.y >= sides.y;
    let texel = told.texel - vec2<i32>(0, select(0, sides.y, thin));
    if (!thin) {
        // What the probes have found, and not what the texel shows of it yet.
        own.light = vec4<f32>(own.light.rgb * probe_found(textureLoad(probe_told_had, texel, 0).x, probe_keep_bright(own.light.rgb)), own.light.w);
    }
    let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
    let cell = probe_far_beside_on(texel, place, own.faces);
    let reach = PROBE_FAR_REACH * probe_far_wide(own.line);
    // Close to something that glows what the probes have is what is wrong: a few rays are enough to say so.
    let is_close = probe_far_is_close(first.x);
    let lit = select(probe_far_lit_by_few(own.light.rgb, place), 0.0, is_close);
    let mine = abs(textureLoad(probe_far_lit, cell, 0));
    // ⚠ The probes have the light of a lit garage on the other side of its walls too, and there they are believed for long. What a post had just
    // uncovered of the dark wall behind it was as light as the garage, and then had light dabs for a sixth of a second. The rest of that wall was in
    // sight all the time: it has no more light here than there, until rays find some.
    if (lit > 0.0 && mine.w < PROBE_FAR_LIT_ENOUGH) {
        let beside = probe_far_beside_it(cell, place, own.faces, mine.w);
        let has = probe_far_bright(own.light.rgb);
        own.light = vec4<f32>(own.light.rgb * select(1.0, beside / max(has, 1.0e-20), beside >= 0.0 && beside < has), own.light.w);
    }
    // Seen from indoors all are counted that are remembered: fewer said too little of an end wall four times too light.
    let within = probe_far_within(first.x);
    let needs = select(mix(PROBE_FAR_ENOUGH, PROBE_FAR_LIT_ENOUGH, lit), PROBE_FAR_LIT_ENOUGH, within);
    var light = vec4<f32>(0.0);
    var counted = 0.0;
    // Every other of five by five: each has what eight by eight found. Each counts for the rays it has.
    let turns = select(25, 0, all(told.takes == vec2<f32>(0.0)));
    let open = probe_far_open(told.sky, own.faces);
    let is_near = !probe_far_on(cell, place, own.faces) || mine.w < PROBE_FAR_ENOUGH;
    // Seen from indoors what hasn't is asked as far around as the others.
    let keeps_near = is_near && !within;
    // Beside something that glows those right beside it where it is too narrow for that, as what shows between two posts: nobody else would answer for the
    // few rays it has, and single rows of a garage were up to 60 of 255 too dark for a picture.
    let narrow = is_close && keeps_near && !(cell.x >= 3 && probe_far_on(cell - vec2<i32>(3, 0), place, own.faces))
        && !(cell.x + 3 < sides.x && probe_far_on(cell + vec2<i32>(3, 0), place, own.faces));
    let step = select(i32(round(select(mix(PROBE_FAR_APART.x, PROBE_FAR_APART.y, open), 3.0, keeps_near))), 1, narrow);
    let heard = reach * select(mix(PROBE_FAR_HEARD.x, PROBE_FAR_HEARD.y, open), 1.0, keeps_near);
    for (var turn = 0; turn < turns; turn += 2) {
        let by = vec2<i32>(turn % 5, turn / 5) - 2;
        if (all(abs(by) == vec2<i32>(2))) {
            continue;
        }
        let at = cell + by * step;
        if (any(at < vec2<i32>(0)) || any(at >= sides)) {
            continue;
        }
        let held = abs(textureLoad(probe_far_lit, at, 0));
        if (held.w > 0.0) {
            let across = 3.0 - abs(vec2<f32>(by));
            let together = probe_far_on(at, place, own.faces) && (all(by == vec2<i32>(0)) || (probe_far_on(cell + by * step / 3, place, own.faces) && probe_far_on(cell + by * step * 2 / 3, place, own.faces)));
            let brighter = max(probe_far_bright(held.rgb), PROBE_FAR_DARKEST) / max(probe_far_bright(mine.rgb), PROBE_FAR_DARKEST);
            let alike = select(1.0 - smoothstep(PROBE_FAR_ALIKE.x, PROBE_FAR_ALIKE.y, brighter), 1.0, is_near);
            let counts = across.x * across.y * alike * select(PROBE_FAR_OTHERS, 1.0, together) * probe_far_same(probe_far_texel(at), textureLoad(probe_far_known, at, 0).x, place, own.faces, heard);
            light += vec4<f32>(held.rgb, 1.0) * (counts * min(held.w, needs));
            counted += counts;
        }
    }
    // Seen from indoors what is too small to have asked has what the others in its cell found. Nobody else answers for it past the last
    // probe, and the sky would light a pixel of a dark tunnel.
    let borrows = within && light.w <= 0.0 && mine.w > 0.0;
    let found = select(light.rgb / max(light.w, 1.0e-20), mine.rgb, borrows);
    // Beside a flame less of what the probes say stays, also where the wide grids' rule says how much the rays do: else there would be an edge where that
    // one begins. ⚠ Only once a ray has found something: a texel would be black for a picture.
    if (!thin && light.w > 0.0) {
        // ⚠ And never below what the rays found: how much each grid counts here is an estimate there, and a wall two to three metres from a torch had
        // an upright dark strip, 16 of 255 deep, for who stood before it.
        let stays = f32(textureLoad(probe_far_tests, cell, 0).y >> 24u) / 255.0;
        own.light = vec4<f32>(own.light.rgb * max(stays, min(probe_far_bright(found) / max(probe_far_bright(own.light.rgb), 1.0e-20), 1.0)), own.light.w);
    }
    own.light = probe_far_kept(own.light, told.keeps);
    // What nobody has found anything for yet has what the probes know, as if they knew all of it: below, the share that they don't know goes
    // by what rays found, and here that is nothing: it would be too dark for a picture. One that has its light from the picture before keeps that.
    if (within && light.w <= 0.0 && !borrows && first.y != PROBE_FAR_NOTHING) {
        own.light = vec4<f32>(own.light.rgb / max(1.0 - own.light.w, 0.01), 0.0);
    }
    // What the probes have is shown until enough rays are known: a twig has none beside it, and while one runs past it had what
    // one or two of them found, dark in one texel and light in the next. The farther that is from what they found the fewer of
    // them it takes to say so: beside a lit garage the probes have its light on the other side of the wall, and too little of it
    // at its edges. Here `rays` are all that the mean is of, and the middle texel's have counted nine times.
    let rays = light.w / 9.0;
    // Seen from indoors nobody answers for a part of it past the last probe (`own.light.w`), and then the probes have only the rest: held against
    // all that the rays found, that rest seemed right, and the end wall of a hall was twice as light.
    let guess = probe_far_bright(own.light.rgb) / select(1.0, max(1.0 - own.light.w, 0.01), within) + 1.0e-20;
    // Where nothing was found for it: something too small to have asked. In a shed the others around it have the better light,
    // and on a wall in the open what it has.
    let of_its_own = select(f32(light.w > 0.0), smoothstep(0.1, 0.5, counted), (first.x & PROBE_FAR_ASIDE) != 0u);
    let times = max(probe_far_bright(found), PROBE_FAR_DARKEST) / max(guess, PROBE_FAR_DARKEST);
    var enough = rays / PROBE_FAR_ENOUGH;
    if (times < 1.0) {
        // That they find less may be chance, and ten rays with a third of it were a black dot on a twig for a picture. How
        // likely that is goes by the logarithm, for each ray but those that it sends in one picture: they all leave from one
        // place, and right behind another twig that is a gap where all of them find nothing.
        let own_rays = f32(probe_far_rays(first.x, probe_far[0].y, probe_far[0].w) * max(probe_far_due(vec2<u32>(cell), first, probe_far[0].z, probe_far[0].w).x, 1u));
        let less = times - 1.0 - log(times);
        let chance = mix(PROBE_FAR_CHANCE, PROBE_FAR_LIT_CHANCE, lit * (1.0 - smoothstep(PROBE_FAR_LIT_LESS.x, PROBE_FAR_LIT_LESS.y, less)));
        enough = max(select(2.0 - lit, 1.0, is_close) * rays / needs, (rays - own_rays) * less / chance);
    } else {
        // And more by the square of how many times as much, where what the probes have counts for one ray itself: where they have
        // next to nothing that is more than a number holds, and a million times is as sure.
        let lighter = clamp((probe_far_bright(found) * rays + guess) / (rays + 1.0) / guess, 1.0, 1.0e6);
        enough *= lighter * lighter;
    }
    // However many rays there are.
    if (within) {
        let count = max(rays, min(rays * PROBE_FAR_WITHIN_COUNTS.x, PROBE_FAR_WITHIN_COUNTS.y));
        enough = count * (times - 1.0 - log(times)) / PROBE_FAR_WITHIN_CHANCE;
    }
    // ⚠ Beside something that glows the first ray counts in full: what the probes have is several times too much there, and the wall that a pillar uncovered
    // beside a torch began with it. ⚠ Not where the surface is narrow: an edge a texel wide is lost and found again in every picture of a turn, and one ray
    // that found little made it dark. And what is lighter than they say is believed at once anywhere, also where it is only known from beside it: in a lit
    // garage they have far too little, and every second row that a post uncovered was dark, by up to 129 of 255. Not of other surfaces, which count a
    // little (`PROBE_FAR_OTHERS`) and have another light.
    if (is_close) {
        enough = max(enough, select(select(rays, 0.0, narrow), smoothstep(0.1, 0.5, counted), times >= 1.0));
    }
    let share = told.takes.x * of_its_own * saturate(enough);
    // And from one to the other by how many times as light, not by how much: of what is a thousand times too light a tenth is
    // still a hundred times.
    let sure = select((1.0 - pow(times, share)) / (1.0 - times), share, abs(1.0 - times) < 1.0e-2);
    // Of what the probes don't know, a place seen from indoors has all from its rays, also in a gap between thin things where hardly anything
    // around it shows the same surface. In what was left over the sky stayed: a bright pixel of a dark hall, for two pictures after a turn.
    let takes = vec2<f32>(sure, told.takes.y * select(of_its_own, 1.0, within));
    let is_new = mix(takes.x, takes.y, own.light.w);
    own.light = probe_far_with(own.light, found, takes);
    if (thin) {
        textureStore(probe_made_mirror, told.texel, own.light);
        return;
    }
    own.open = mix(own.open, told.sky, is_new);
    // Those rays have met what is close by as well.
    own.left = mix(own.left, 1.0, is_new);
    own.shown = mix(own.shown, 1.0, is_new);
    // Nor is it sure of what the probes know, or of what its cell lends it, where nobody around it has found anything.
    let unsure = (first.x & PROBE_FAR_FIRST) != 0u || first.y == PROBE_FAR_NOTHING || (within && light.w <= 0.0);
    let age = select(probe_age(raw) & (PROBE_TAKEN_OVER - 1u), PROBE_UNSURE, unsure);
    own.light = vec4<f32>(own.light.rgb * probe_shows(texel, own.light.rgb), own.light.w);
    textureStore(probe_made_texel, told.texel, probe_aged(probe_packed(own), age));
    textureStore(probe_made_mirror, told.texel, probe_far_with(probe_far_kept(vec4<f32>(unpack2x16float(first.z & 0x7fff7fffu), unpack2x16float(first.w & 0x7fff7fffu)), told.keeps), found, takes));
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
// So many times the light a texel has itself a place brings at most. ⚠ The floor by a door ajar goes on outdoors,
// where it has many times the light: with all of that each texel indoors that finds it is a square among those
// that don't. With four times a door's own leaf has a hard edge where the light of the two rooms meets.
const PROBE_EVEN_BRINGS: f32 = 16.0;

fn probe_even_wide() -> f32 {
    return min(PROBE_EVEN_WIDE * contact.depths.w, PROBE_EVEN_MOST);
}

// How much `there`, which is `texel`, belongs to the surface of `own` through `place`, in x. In y how
// far it stands out from it, and in z how far away it is, in metres.
fn probe_even_same(texel: vec2<i32>, there: ProbeTexel, place: vec3<f32>, own: ProbeTexel, room: f32) -> vec3<f32> {
    let apart = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), there.line) - place;
    let out = dot(apart, own.faces);
    return vec3<f32>(saturate(1.5 - 1.5 * abs(out) / room) * saturate(5.0 * dot(there.faces, own.faces) - 4.0), out, length(apart));
}

// The four texels beside one that waits: all of them have asked.
fn probe_beside_at(texel: vec2<i32>, turn: i32) -> vec2<i32> {
    return texel + vec2<i32>(select(0, 1, turn < 2), select(1, 0, turn < 2)) * ((turn & 1) * 2 - 1);
}

// Two places on each of four ways, which are turned in every one of four by four texels.
@compute @workgroup_size(8, 8)
fn cs_probe_gather(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    var texel = vec2<i32>(id.xy);
    if (probe_every_other()) {
        // Those that wait have nothing to spread, and none of what the others spread is asked of them.
        texel.x = 2 * texel.x + (texel.y & 1);
    }
    if (any(texel >= sides)) {
        return;
    }
    let own = probe_unpacked(textureLoad(probe_raw_texel, texel, 0));
    var out = own;
    if (own.line > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
        let normal = own.faces;
        let metres = select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5);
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
        let brings = PROBE_EVEN_BRINGS * dot(own.light.rgb, vec3<f32>(1.0));
        var weights = 1.0;
        for (var way = 0u; way < 4u; way++) {
            let angle = (f32(way) + turn.x) * (0.5 * PROBE_OPEN_PI);
            let there = one * cos(angle) + other * sin(angle);
            var free = 1.0;
            for (var far = 0u; far < 2u; far++) {
                let off = (f32(far) + 0.2 + 0.8 * turn.y) * 0.5;
                let clip = middle + there * off;
                if (clip.w <= 0.0) {
                    break;
                }
                var at = vec2<i32>(floor((clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * contact.screen.xy / contact.depths.z));
                if (probe_every_other()) {
                    // The one of two beside each other that has asked.
                    at.x = (at.x & -2) + (at.y & 1);
                }
                if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                    break;
                }
                let held = probe_unpacked(textureLoad(probe_raw_texel, at, 0));
                let same = probe_even_same(at, held, place, own, room);
                // The farthest have next to no say, so what is bright comes in bit by bit.
                let weight = same.x * free * (1.0 - off * off);
                let most = min(1.0, brings / max(dot(held.light.rgb, vec3<f32>(1.0)), 1.0e-6));
                out.faces += held.faces * weight;
                out.light += held.light * vec4<f32>(vec3<f32>(most), 1.0) * weight;
                out.shown += held.shown * weight;
                weights += weight;
                // What stands out keeps the light behind it to itself.
                free *= saturate(1.5 - 1.5 * same.y / room);
            }
        }
        out.light /= weights;
        out.shown /= weights;
    }
    textureStore(probe_made_gathered, texel, probe_packed(out));
}

// What a texel has from the places around it. One that waits has nothing (`PROBE_WAITS`), and one
// between those that ask, which is on the list, what it has found itself.
fn probe_spread_at(at: vec2<i32>) -> vec4<u32> {
    if (probe_every_other() && ((at.x + at.y) & 1) != 0) {
        return textureLoad(probe_raw_texel, at, 0);
    }
    return textureLoad(probe_gathered, at, 0);
}

// How far along a narrow surface its light is taken together, in texels to either side.
const PROBE_ALONG: i32 = 8;

// The second surface of a texel, and its light, which is shaded already.
struct ProbeSecond {
    there: bool,
    surface: ProbeTexel,
    light: vec4<f32>,
};

fn probe_second(texel: vec2<i32>, sides: vec2<i32>) -> ProbeSecond {
    let row = vec2<i32>(0, sides.y);
    let kept = textureLoad(probe_raw_way, texel + row, 0);
    let marked = (textureLoad(probe_raw_texel, texel, 0).w >> 31u) != 0u;
    return ProbeSecond(marked, ProbeTexel(vec4<f32>(0.0), normalize(probe_unfold(kept.xy)), kept.z, 1.0, 1.0, 1.0, 0.0), textureLoad(probe_raw_mirror, texel + row, 0));
}

// Which way on the picture a surface goes on that is only a texel or two wide there: along its edge with
// `beside`; and where both face one way, as the back of a gap and what is before it, along the texels around
// that have two surfaces as well.
fn probe_along_way(texel: vec2<i32>, sides: vec2<i32>, own: ProbeTexel, beside: vec3<f32>, place: vec3<f32>, room: f32) -> vec2<f32> {
    let along = cross(own.faces, beside);
    var way = vec2<f32>(0.0);
    if (dot(along, along) > 0.1) {
        let middle = contact.view_proj * vec4<f32>(place, 1.0);
        let onward = contact.view_proj * vec4<f32>(along, 0.0);
        way = (onward.xy * middle.w - middle.xy * onward.w) * vec2<f32>(contact.screen.x, -contact.screen.y);
    } else {
        var spread = vec3<f32>(0.0);
        for (var turn = 0; turn < 25; turn++) {
            let to = vec2<i32>(turn % 5, turn / 5) - 2;
            let at = texel + to;
            if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            let there = probe_unpacked(textureLoad(probe_raw_texel, at, 0));
            let same = max(there.second, probe_even_same(at, there, place, own, room).x);
            spread += vec3<f32>(vec2<f32>(to * to), f32(to.x * to.y)) * same;
        }
        // One with nobody around it has no way at all, and gets that along the rows.
        let level = spread.x - spread.y;
        let angle = 0.5 * atan2(2.0 * spread.z, select(level, 1.0, level == 0.0 && spread.z == 0.0));
        way = vec2<f32>(cos(angle), sin(angle));
    }
    return way / max(max(abs(way.x), abs(way.y)), 1.0e-9);
}

// The light of a surface that is only a pixel or two wide between or before another, `beside`: a joint, a
// page, a wire. Each of its pixels shows another depth of the gap. So from one row of the picture to the
// next it is lit, half lit and dark, and begins again where the gap has moved by a pixel, which is a line
// of dashes. It has the mean along itself of all that stands beside the same surface, as it has for the eye.
// And of the texels around it, where it is the second surface of a texel: the last pixel of a ball's rim lies
// in one that shows the floor, and nothing along the floor has the ball, but the next one up has.
fn probe_along(texel: vec2<i32>, sides: vec2<i32>, light: vec4<f32>, own: ProbeTexel, beside: ProbeTexel, two: bool) -> vec4<f32> {
    let pixel = vec2<f32>(texel * probe_texel_pixels());
    let place = probe_open_place(pixel, own.line);
    let place_beside = probe_open_place(pixel, beside.line);
    let metres = select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5);
    let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
    let by = probe_along_way(texel, sides, own, select(own.faces, beside.faces, two), place, room);
    var total = light;
    var weights = 1.0;
    for (var turn = 0; turn < 2 * PROBE_ALONG + select(0, 8, two); turn++) {
        let far = f32(turn / 2 + 1);
        var at = vec2<i32>(floor(vec2<f32>(texel) + 0.5 + by * far * f32(1 - 2 * (turn & 1))));
        var nears = 1.0 - far / f32(PROBE_ALONG + 1);
        if (turn >= 2 * PROBE_ALONG) {
            // Of three by three, without the one in the middle.
            let number = turn - 2 * PROBE_ALONG + (turn - 2 * PROBE_ALONG) / 4;
            at = texel + vec2<i32>(number % 3, number / 3) - 1;
            nears = 1.0;
        }
        if (any(at < vec2<i32>(0)) || any(at >= sides)) {
            continue;
        }
        let told = probe_spread_at(at);
        let first = probe_unpacked(told);
        if (first.line <= -1.0) {
            continue;
        }
        let second = probe_second(at, sides);
        let one = probe_even_same(at, first, place, own, room);
        var first_has = one.x;
        if (second.there) {
            let other = probe_even_same(at, second.surface, place, own, room);
            var second_has = other.x;
            if (two) {
                first_has = max(first_has, probe_even_same(at, second.surface, place_beside, beside, room).x);
                second_has = max(second_has, probe_even_same(at, first, place_beside, beside, room).x);
            }
            second_has *= nears * saturate(2.0 - other.z / (0.5 * probe_even_wide()));
            total += second.light * second_has;
            weights += second_has;
        }
        if (told.x != PROBE_WAITS) {
            first_has *= nears * saturate(2.0 - one.z / (0.5 * probe_even_wide()));
            total += vec4<f32>(first.light.rgb, first.open) * (first.left * first_has);
            weights += first_has;
        }
    }
    return total / weights;
}

// Those sixteen together have looked all around, and what they found is the light, and how much of
// it is left. Into the probes' texture: the light and that of a narrow cone, below them where its surface
// is and how the light changes with the normal, and below those the same two of something thin. What
// has a mean along itself as well is left for later without `whole`. Says whether it is done.
fn probe_show(texel: vec2<i32>, sides: vec2<i32>, whole: bool, corner_of: vec2<i32>) -> bool {
    let told = textureLoad(probe_raw_texel, texel, 0);
    let waits = told.x == PROBE_WAITS;
    var own = probe_unpacked(told);
    if (!whole && own.second > 0.0) {
        return false;
    }
    var mirror = vec4<f32>(0.0);
    var way = vec4<f32>(0.0);
    if (waits) {
        // The mean of those beside it that show its surface.
        let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5);
        let reach = 2.0 * probe_far_wide(own.line);
        var light = vec4<f32>(0.0);
        var parts = vec3<f32>(0.0);
        var found = 0.0;
        for (var side = 0; side < 4; side++) {
            let at = probe_beside_at(texel, side);
            if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            let held = probe_unpacked(textureLoad(probe_raw_texel, at, 0));
            // On a floor far away the row above and the one below are metres from it.
            let same = probe_even_same(at, held, place, own, room);
            let weight = select(0.0, (same.x + 1.0e-4) / (1.0 + same.z * same.z / (reach * reach)), held.line > -1.0);
            light += held.light * weight;
            parts += vec3<f32>(held.left, held.shown, held.open) * weight;
            mirror += textureLoad(probe_raw_mirror, at, 0) * weight;
            way += textureLoad(probe_raw_way, at, 0) * weight;
            found += weight;
        }
        // A twig may have only such as lie tens of metres behind it, and together those weigh a millionth. Their light is all
        // there is to show then, and it counts in full.
        own.light = light / max(found, 1.0e-20);
        parts /= max(found, 1.0e-20);
        own.left = parts.x;
        own.shown = parts.y;
        own.open = parts.z;
        mirror /= max(found, 1.0e-20);
        way /= max(found, 1.0e-20);
    } else {
        mirror = textureLoad(probe_raw_mirror, texel, 0);
        way = textureLoad(probe_raw_way, texel, 0);
    }
    var out = own;
    if (!waits) {
        out = probe_unpacked(probe_spread_at(texel));
    }
    var shares = 1.0;
    if (own.line > -1.0) {
        let place = probe_open_place(vec2<f32>(texel * probe_texel_pixels()), own.line);
        let metres = select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5);
        let room = PROBE_OPEN_APART * contact.depths.w + 0.001 * metres;
        // Where only every other one asks they are in twice as wide a block, and one that waits counts for
        // none: with the nearest eight alone the shade had teeth and hard edges.
        let half = probe_every_other();
        let counts = select(1.0, 0.01, waits);
        out.light *= counts;
        out.shown *= counts;
        out.faces *= counts;
        // What is left where things touch, by those on its surface.
        var near = vec2<f32>(own.left, 1.0) * counts;
        // Whether it is narrow say those close by, and then each of the eight counts for two.
        shares = select(counts, 2.0 * counts, half && !waits);
        // How the light leans, by how much light each has (`PROBE_LEANS_WIDE`).
        var leans = vec3<f32>(way.xy, 1.0) * (own.light.g * counts);
        for (var turn = 0; turn < 16; turn++) {
            var at = texel + vec2<i32>(turn % 4, turn / 4) - 2;
            if (half) {
                at = texel + vec2<i32>(2 * (turn & 1), (turn >> 1u) & 3) - 2;
                // The farther eight are to either side of the others.
                at.x += select(0, 4 * (turn & 1) - 2, turn > 7);
                at.x += (at.x + at.y) & 1;
            }
            if (all(at == texel) || any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            // Out of what the whole group has read, but for those on a list, which lie anywhere.
            var told: vec4<u32>;
            if (whole) {
                told = textureLoad(probe_gathered, at, 0);
            } else {
                told = probe_near_texels[probe_near_at(at - corner_of, half)];
            }
            // On a floor seen from low down the next texel but one is far away.
            let there = probe_unpacked(told);
            let same = probe_even_same(at, there, place, own, room);
            let weight = same.x * saturate(2.0 - same.z / (0.5 * probe_even_wide()));
            shares += weight * select(1.0, select(2.0, 0.0, turn > 7), half);
            out.light += there.light * weight;
            leans += vec3<f32>(textureLoad(probe_raw_way, at, 0).xy, 1.0) * (there.light.g * weight);
            out.shown += there.shown * weight;
            out.faces += there.faces * weight;
            near += vec2<f32>(there.left, 1.0) * weight;
        }
        out.light /= near.y;
        way = vec4<f32>(leans.xy / max(leans.z, 1.0e-20), way.zw);
        out.shown /= near.y;
        out.left = near.x / near.y;
    }
    // Where hardly anybody around shares its surface. Far away what is that narrow is a few pixels large
    // altogether, nobody follows its light along it, and a crowd or a wood has nothing else.
    let few = own.line > -1.0 && shares < 8.0 && probe_open_wide(select(1.0 / max(own.line, 1.0e-6), own.line, contact.eye.w > 0.5)) >= PROBE_OPEN_ALL;
    if (few && !whole) {
        return false;
    }
    let corner = texel + vec2<i32>(0, i32(env.probe_picture.x));
    // The mark of something thin is in the first number, which is 1 at most.
    var shows = vec4<f32>(out.light.rgb, own.open) * out.left;
    if (whole) {
        let second = probe_second(texel, sides);
        if (few) {
            // From four that share to eight: how many do wavers by two or three as an edge crosses the texels,
            // and with a shorter way from one mean to the other a crease blinks.
            shows = mix(shows, probe_along(texel, sides, shows, own, second.surface, second.there), saturate(2.0 - 0.25 * shares));
        }
        if (second.there) {
            let kept = textureLoad(probe_raw_way, texel + vec2<i32>(0, sides.y), 0);
            let left = abs(kept.w) - 2.0 * floor(abs(kept.w) * 0.5);
            textureStore(probe_made_picture, corner + vec2<i32>(0, 2 * sides.y), probe_along(texel, sides, second.light, second.surface, own, true));
            textureStore(probe_made_picture, corner + vec2<i32>(sides.x, 2 * sides.y), vec4<f32>(kept.xyz, left));
        }
    }
    textureStore(probe_made_picture, corner, shows);
    textureStore(probe_made_picture, corner + vec2<i32>(0, sides.y), vec4<f32>(probe_fold(out.faces) + vec2<f32>(4.0 * own.second, 0.0), out.line, out.light.w * out.left));
    // A narrow cone's light comes from the same probes.
    let evens = clamp(out.light.rgb / max(own.light.rgb, vec3<f32>(1.0e-5)), vec3<f32>(0.25), vec3<f32>(4.0));
    // What stands close by is in the mirror before all that is behind it, and has about half of the
    // light that this surface has.
    textureStore(probe_made_picture, corner + vec2<i32>(sides.x, 0), mix(vec4<f32>(out.light.rgb * 0.5, 0.0), vec4<f32>(mirror.rgb * evens, mirror.w), out.shown));
    textureStore(probe_made_picture, corner + sides, vec4<f32>(way.xy, way.zw * out.shown));
    return true;
}

// What eight by eight texels read of those around them, each once: eleven by eleven, or every other one of sixteen by eleven, packed as
// the picture has them. ⚠ The less of this memory a group takes, the more of them a graphics card has side by side: these are just under
// two kilobytes, and with how their light leans, which each reads for itself, it would be a third fewer.
const PROBE_NEAR: u32 = 11u;
var<workgroup> probe_near_texels: array<vec4<u32>, PROBE_NEAR * PROBE_NEAR>;

// The place in those of a texel `at` steps from the first of the group.
fn probe_near_at(at: vec2<i32>, half: bool) -> u32 {
    let cell = vec2<u32>(at + vec2<i32>(select(2, 4, half), 2));
    return select(cell.x + PROBE_NEAR * cell.y, (cell.x >> 1u) + 8u * cell.y, half);
}

@compute @workgroup_size(8, 8)
fn cs_probe_show(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_index) local: u32, @builtin(workgroup_id) group: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    let texel = vec2<i32>(id.xy);
    let corner_of = vec2<i32>(group.xy * 8u);
    let half = probe_every_other();
    for (var number = local; number < select(PROBE_NEAR, 8u, half) * PROBE_NEAR; number += 64u) {
        var at = corner_of - 2 + vec2<i32>(vec2<u32>(number % PROBE_NEAR, number / PROBE_NEAR));
        if (half) {
            at = corner_of - vec2<i32>(4, 2) + vec2<i32>(i32(number & 7u) * 2, i32(number >> 3u));
            at.x += (at.x + at.y) & 1;
        }
        probe_near_texels[number] = textureLoad(probe_gathered, clamp(at, vec2<i32>(0), sides - 1), 0);
    }
    workgroupBarrier();
    if (all(texel < sides) && !probe_show(texel, sides, false, corner_of)) {
        probe_list(texel, 0u);
    }
}

// Those it has left, side by side, as `cs_probe_few` asks for theirs.
@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_show_few(@builtin(global_invocation_id) id: vec3<u32>) {
    let at = probe_few_at(id);
    if (at < probe_few[0]) {
        let told = probe_few[at + 2u];
        _ = probe_show(vec2<i32>(vec2<u32>(told, told >> 14u) & vec2<u32>(0x3fffu)), vec2<i32>(textureDimensions(probe_raw_texel)), true, vec2<i32>(0));
    }
}

// ─── What toon surfaces ask ────────────────────────────────────────────────

// How much of each lamp's light gets round to what every so many pixels show, as a toon surface there asks it (`toon_ask`): the shares of the first
// four numbers, beside them those of the next four and of the last, and beside these in x 1 over how far away it is (`probe_open_line`;
// less than -1 for the sky or nothing) and then `ToonTold.around`. As many rows farther down the same of a second surface: the nearest one among
// a texel's pixels that is off the first one's plane, a slat, a wire or a leaf. `toon_beside` in pbr.wgsl takes it from there. Only for a picture
// with something toon in it.
@group(1) @binding(42) var probe_made_toon: texture_storage_2d<rgba16float, write>;

fn toon_tell(texel: vec2<i32>, across: i32, pick: ProbePick, there: bool) {
    var told = ToonTold(vec4<f32>(0.0), vec4<f32>(0.0), vec4<f32>(0.0), vec3<f32>(0.0));
    if (there) {
        let place = probe_open_place(vec2<f32>(pick.pixel), pick.line);
        told = toon_ask(contact.eye.xyz + place, pick.around, select(-place, -contact.forward.xyz, contact.eye.w > 0.5));
    }
    textureStore(probe_made_toon, texel, told.lamps_0);
    textureStore(probe_made_toon, texel + vec2<i32>(across, 0), told.lamps_4);
    textureStore(probe_made_toon, texel + vec2<i32>(2 * across, 0), told.lamps_8);
    textureStore(probe_made_toon, texel + vec2<i32>(3 * across, 0), vec4<f32>(select(-65500.0, pick.line, there), told.around));
}

/// Whether the surface all of a texel's pixels show ends right beside them.
fn toon_ends(pick: ProbePick, wide: i32, by_line: f32, room: f32) -> bool {
    let less = wide / 2 + 1;
    let more = wide - wide / 2;
    var ways = array<vec2<i32>, 4>(vec2<i32>(-less, 0), vec2<i32>(more, 0), vec2<i32>(0, -less), vec2<i32>(0, more));
    for (var way = 0; way < 4; way++) {
        let at = pick.pixel + ways[way];
        if (all(at >= vec2<i32>(0)) && all(at < vec2<i32>(contact.screen.xy)) && (contact_depth_at(at) >= 1.0 || probe_pick_off(pick, ways[way]) * by_line >= room)) {
            return true;
        }
    }
    return false;
}

@compute @workgroup_size(8, 8)
fn cs_probe_toon(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_made_toon)) / vec2<i32>(4, 2);
    let texel = vec2<i32>(id.xy);
    if (any(texel >= sides)) {
        return;
    }
    let wide = i32(env.probe_toon.y);
    let first = texel * wide;
    let screen = vec2<i32>(contact.screen.xy);
    let pixel = min(first + wide / 2, screen - 1);
    let depth = contact_depth_at(pixel);
    let pick = probe_pick_of(pixel);
    let metres = contact_metres(depth);
    let by_line = select(metres * metres, 1.0, contact.eye.w > 0.5);
    let room = TOON_BESIDE + 0.001 * metres + 0.5 * by_line * (abs(pick.slope.x) + abs(pick.slope.y));
    var nearest = 1.0e9;
    var other = pixel;
    var third = pixel;
    for (var turn = 0; turn < wide * wide; turn++) {
        let at = first + vec2<i32>(turn % wide, turn / wide);
        let deep = contact_depth_at(at);
        if (any(at >= screen) || deep >= 1.0 || contact_metres(deep) >= nearest || (depth < 1.0 && probe_pick_off(pick, at - pixel) * by_line < room)) {
            continue;
        }
        nearest = contact_metres(deep);
        other = at;
        third = at;
    }
    // Every other texel has another one: what is nearer than the first and off both planes, else the far end of one of the two, and only then what is
    // behind them: that the texels beside this one show. A slat seen nearly from the side has its edge, half a metre of its side and the wall behind it
    // within four pixels, and each pixel has texels of both kinds around it.
    var there = nearest < 1.0e9;
    if (((texel.x + texel.y) & 1) == 1 && (there || (depth < 1.0 && toon_ends(pick, wide, by_line, room)))) {
        let second = probe_pick_of(other);
        let near = select(metres, nearest, there);
        let by_other = select(near * near, 1.0, contact.eye.w > 0.5);
        let room_other = TOON_BESIDE + 0.001 * near + 0.5 * by_other * (abs(second.slope.x) + abs(second.slope.y));
        // Of one surface alone it is worth it only from so far along it.
        var most = select(TOON_BESIDE, 0.0, there);
        for (var turn = 0; turn < wide * wide; turn++) {
            let at = first + vec2<i32>(turn % wide, turn / wide);
            let deep = contact_depth_at(at);
            if (any(at >= screen) || deep >= 1.0) {
                continue;
            }
            let here = contact_metres(deep);
            var along = 1.0e9;
            if (depth < 1.0 && probe_pick_off(pick, at - pixel) * by_line < room) {
                along = abs(here - metres);
            }
            if (probe_pick_off(second, at - second.pixel) * by_other < room_other) {
                along = min(along, abs(here - near));
            }
            var says = along / (1.0 + along);
            if (along >= 1.0e9) {
                says = select(0.05, 1.0 + 1.0 / (1.0 + here - near), depth >= 1.0 || here < metres);
            }
            if (says > most) {
                most = says;
                third = at;
                there = true;
            }
        }
    }
    toon_tell(texel, sides.x, pick, depth < 1.0);
    toon_tell(texel + vec2<i32>(0, sides.y), sides.x, probe_pick_of(third), there);
}
