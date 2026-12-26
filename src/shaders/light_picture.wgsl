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

fn probe_unpacked(texel: vec4<u32>) -> ProbeTexel {
    let parts = vec3<f32>((vec3<u32>(texel.w) >> vec3<u32>(16u, 24u, 31u)) & vec3<u32>(0xffu, 0x7fu, 1u)) / vec3<f32>(255.0, 127.0, 1.0);
    let faced = vec2<f32>((vec2<u32>(texel.z) >> vec2<u32>(0u, 12u)) & vec2<u32>(0xfffu)) * (2.0 / 4094.0) - 1.0;
    return ProbeTexel(vec4<f32>(unpack2x16float(texel.x), unpack2x16float(texel.y)), normalize(probe_unfold(faced)), unpack2x16float(texel.w).x, parts.x, parts.y, parts.z, f32(texel.z >> 24u) / 255.0);
}

// The direction of a texel of what a probe knows.
fn probe_texel_way(texel: vec2<f32>) -> vec3<f32> {
    return normalize(probe_unfold(texel * (2.0 / (PROBE_LIGHT_TEXELS - 1.0)) - 1.0));
}

// `probe_tilts` in the world, for a surface with that normal. From one corner to the other of the four
// texels around it. Along their sides it goes wrong near the directions along x and z, where the
// middles of the square's sides are (`probe_fold`): there a step along either side of a texel tilts the
// normal the same way, up or down, and none tells of the other. Most walls face there.
fn probe_way(normal: vec3<f32>) -> vec3<f32> {
    let least = clamp(floor(probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) - 0.5), vec2<f32>(0.0), vec2<f32>(PROBE_LIGHT_TEXELS - 2.0));
    var one = probe_texel_way(least + 1.0) - probe_texel_way(least);
    var other = probe_texel_way(least + vec2<f32>(1.0, 0.0)) - probe_texel_way(least + vec2<f32>(0.0, 1.0));
    one -= normal * dot(one, normal);
    other -= normal * dot(other, normal);
    let square = vec3<f32>(dot(one, one), dot(one, other), dot(other, other));
    let both = max(square.x * square.z - square.y * square.y, 1.0e-6);
    return (one * (probe_tilts.x * square.z - probe_tilts.y * square.y) + other * (probe_tilts.y * square.x - probe_tilts.x * square.y)) / both;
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
// How far the normal is leaned to see how what it mirrors changes.
const PROBE_TILT: f32 = 0.4;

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
const PROBE_STREWN: i32 = 12;
const PROBE_WIDE_BEFORE: f32 = 0.4;
// So much of that metre has to be in the picture, both ways. What runs out of it goes on as far as one sees: else a corner at
// the edge of the screen, or in a rifle's scope, would have what the same one hasn't in the middle.
const PROBE_WIDE_SEEN: f32 = 0.4;
fn probe_goes_on(pick: ProbePick, half: vec2<i32>, metres: f32) -> f32 {
    let parallel = contact.eye.w > 0.5;
    let metre = select(metres * metres, 1.0, parallel);
    let last = vec2<i32>(contact.screen.xy) - 1;
    var off = 1.0e20;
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
        off = min(off, max(behind, max(nearest.x, nearest.y)));
        // The flattest says it, and flatter than flat it needn't be.
        if (off <= PROBE_WIDE_ROUGH.x) {
            break;
        }
    }
    return 1.0 - smoothstep(PROBE_WIDE_ROUGH.x, PROBE_WIDE_ROUGH.y, off);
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
@group(1) @binding(19) var<storage, read_write> probe_few_groups: array<u32, 3>;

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

// What one of a texel's surfaces has, into the picture: the first all that a texel says, and of the second its light
// and where it is. `alone` is one that has nobody around it to share with, and `whole` one that looks all around itself.
fn probe_ask(texel: vec2<i32>, first: vec2<i32>, pick: ProbePick, count: i32, turn: i32, alone: bool, whole: bool) {
    let below = texel + vec2<i32>(0, i32(textureDimensions(probe_made_texel).y));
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
    for (var side = 0; side < select(0, 4, probe_sides_wanted); side++) {
        let to = select(frame.other, frame.one, side < 2) * (PROBE_TILT * f32(1 - 2 * (side & 1)));
        let tilted = normalize(normal + to);
        probe_sides_at[side] = probe_lean(reflect(-towards, tilted), tilted, PROBE_SHINE_ROUGH);
    }
    var wide = 0.0;
    if (contact_metres(depth) > PROBE_WIDE_FROM || env.probe_levels[0].w >= PROBE_WARY.y) {
        let goes = PROBE_WIDE * clamp(contact_metres(depth) / PROBE_WIDE_FROM, 0.5, 1.0);
        // Along the surface: a wall seen from low down goes on for metres from one pixel to the next.
        let half = clamp(0.5 * goes / max(vec2<f32>(length(right), length(down)), vec2<f32>(1.0e-4)), vec2<f32>(1.0), vec2<f32>(128.0));
        wide = probe_goes_on(pick, vec2<i32>(half), contact_metres(depth));
    }
    let found = probe_light(contact.eye.xyz + place + nearer, faces, free.xyz, mirror, turn == 0, back, wide);
    if (PROBE_PLAIN && probe_asks_on) {
        return;
    }
    let begins = probe_begins(pick, first);
    // What is a pixel or two wide has lit things right beside it, which light it as well.
    let left = 1.0 - (1.0 - free.w) * (0.5 + 0.5 * found.seen) * select(1.0, 1.0 - PROBE_NARROW_HAS, alone);
    if (turn == 0) {
        // What things close by keep away, and less of that where the probes have seen little: what
        // they guess is dark already.
        // And from where it mirrors. What a dull one shows comes from as wide around as its light.
        var shown = left;
        if (!pick.dull) {
            shown = probe_open_mirror(texel, pick.pixel, place, normal, towards, mirror, contact_metres(depth));
        }
        textureStore(probe_made_texel, texel, probe_packed(ProbeTexel(vec4<f32>(found.matte.rgb, found.share), normal, begins, left, shown, f32(count - 1), found.matte.w)));
        textureStore(probe_made_mirror, texel, found.mirror);
        // How much more light it has, as a share, with a normal that leans to either side, and how much
        // brighter what it mirrors is.
        let leans = probe_way(free.xyz);
        var brighter = vec2<f32>(0.0);
        if (probe_sides_wanted) {
            let middle = dot(probe_sides, vec4<f32>(1.0)) + 2.0 * dot(found.mirror.rgb, vec3<f32>(0.3, 0.6, 0.1));
            brighter = vec2<f32>(probe_sides.x - probe_sides.y, probe_sides.z - probe_sides.w) * (3.0 / (PROBE_TILT * max(middle, 1.0e-6)));
        }
        textureStore(probe_made_way, texel, vec4<f32>(dot(leans, frame.one), dot(leans, frame.other), brighter));
    } else {
        textureStore(probe_made_mirror, below, found.matte * left);
        textureStore(probe_made_way, below, vec4<f32>(probe_fold(normal), begins, found.share));
    }
}

// A texel that shows the sky: nothing is so near that this is its light.
fn probe_tell_none(texel: vec2<i32>) {
    textureStore(probe_made_texel, texel, probe_packed(ProbeTexel(vec4<f32>(0.0), vec3<f32>(0.0, 1.0, 0.0), -PROBE_OPEN_FARTHEST, 0.0, 1.0, 0.0, 0.0)));
    textureStore(probe_made_mirror, texel, vec4<f32>(0.0));
    textureStore(probe_made_way, texel, vec4<f32>(0.0));
}

// Which of a listed texel's surfaces is still to be asked for: its second one, or its first; and whether there are
// others around it that show that.
const PROBE_LATER_SECOND: u32 = 1u;
const PROBE_LATER_AROUND: u32 = 2u;

fn probe_list(texel: vec2<i32>, later: u32) {
    let told = vec2<u32>(texel);
    probe_few_found.texels[atomicAdd(&probe_few_found.count, 1u)] = told.x | (told.y << 14u) | (later << 28u);
}

// One whose light the plain ones couldn't tell: it asks as they do, from the beginning.
fn probe_list_sharing(texel: vec2<i32>, around: bool) {
    let told = vec2<u32>(texel);
    let place = arrayLength(&probe_few_found.texels) - 1u - atomicAdd(&probe_few_found.sharing, 1u);
    probe_few_found.texels[place] = told.x | (told.y << 14u) | select(0u, PROBE_LATER_AROUND << 28u, around);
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
    if (count > 1) {
        probe_list(texel, PROBE_LATER_SECOND);
    }
    if (asks) {
        probe_list(texel, select(PROBE_LATER_AROUND, 0u, alone));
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
            probe_wait(other);
        }
    }
    if (any(texel >= sides)) {
        return;
    }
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
    if (!clutter && picks.count > 1) {
        probe_list(texel, PROBE_LATER_SECOND);
    }
    if (!clutter && alone) {
        probe_list(texel, 0u);
    } else {
        // The four looks to the sides of what mirrors are none of the plain ones.
        probe_asks_on = PROBE_PLAIN && pick.turns;
        if (!probe_asks_on) {
            probe_ask(texel, first, pick, select(picks.count, 1, clutter), 0, alone, false);
        }
        if (probe_asks_on) {
            probe_list_sharing(texel, !alone);
        }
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
    probe_ask(texel, first, pick, select(picks.count, 1, shares && alone), i32(later & PROBE_LATER_SECOND), alone, !shares);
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
fn probe_show(texel: vec2<i32>, sides: vec2<i32>, whole: bool) -> bool {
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
        var light = vec4<f32>(0.0);
        var parts = vec3<f32>(0.0);
        var found = 0.0;
        for (var side = 0; side < 4; side++) {
            let at = probe_beside_at(texel, side);
            if (any(at < vec2<i32>(0)) || any(at >= sides)) {
                continue;
            }
            let held = probe_unpacked(textureLoad(probe_raw_texel, at, 0));
            let weight = select(0.0, probe_even_same(at, held, place, own, room).x + 1.0e-4, held.line > -1.0);
            light += held.light * weight;
            parts += vec3<f32>(held.left, held.shown, held.open) * weight;
            mirror += textureLoad(probe_raw_mirror, at, 0) * weight;
            way += textureLoad(probe_raw_way, at, 0) * weight;
            found += weight;
        }
        own.light = light / max(found, 1.0e-6);
        parts /= max(found, 1.0e-6);
        own.left = parts.x;
        own.shown = parts.y;
        own.open = parts.z;
        mirror /= max(found, 1.0e-6);
        way /= max(found, 1.0e-6);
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
            // On a floor seen from low down the next texel but one is far away.
            let there = probe_unpacked(textureLoad(probe_gathered, at, 0));
            let same = probe_even_same(at, there, place, own, room);
            let weight = same.x * saturate(2.0 - same.z / (0.5 * probe_even_wide()));
            shares += weight * select(1.0, select(2.0, 0.0, turn > 7), half);
            out.light += there.light * weight;
            out.shown += there.shown * weight;
            out.faces += there.faces * weight;
            near += vec2<f32>(there.left, 1.0) * weight;
        }
        out.light /= near.y;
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
            textureStore(probe_made_picture, corner + vec2<i32>(0, 2 * sides.y), probe_along(texel, sides, second.light, second.surface, own, true));
            textureStore(probe_made_picture, corner + vec2<i32>(sides.x, 2 * sides.y), textureLoad(probe_raw_way, texel + vec2<i32>(0, sides.y), 0));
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

@compute @workgroup_size(8, 8)
fn cs_probe_show(@builtin(global_invocation_id) id: vec3<u32>) {
    let sides = vec2<i32>(textureDimensions(probe_raw_texel));
    let texel = vec2<i32>(id.xy);
    if (all(texel < sides) && !probe_show(texel, sides, false)) {
        probe_list(texel, 0u);
    }
}

// Those it has left, side by side, as `cs_probe_few` asks for theirs.
@compute @workgroup_size(PROBE_FEW_GROUP)
fn cs_probe_show_few(@builtin(global_invocation_id) id: vec3<u32>) {
    let at = probe_few_at(id);
    if (at < probe_few[0]) {
        let told = probe_few[at + 2u];
        _ = probe_show(vec2<i32>(vec2<u32>(told, told >> 14u) & vec2<u32>(0x3fffu)), vec2<i32>(textureDimensions(probe_raw_texel)), true);
    }
}
