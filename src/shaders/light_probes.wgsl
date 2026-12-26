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
// On what goes on flat for a metre none of them goes farther than so many metres (`PROBE_FAR`): 17 metres on it is out
// of a shed, and 6 metres on by the door of a dark room, and it brings the day to the back wall.
const PROBE_AGAIN_METRES: f32 = 4.0;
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
// What the probes of a level have to count for in all for it to have its whole part in the light
// of a picture. With less it has less, or one probe far off in the sun would bring the day into a
// shed, but never less than the second of these of what the surest level so far has, or it would be
// gone from one picture to the next. One that counts for less than the third sees next to nothing of
// the place and has no claim to that: it would bring the day under a low stage.
const PROBE_LEVEL_HEARD: vec3<f32> = vec3<f32>(0.3, 0.2, 0.001);
// How bright something is there is fifty times its light, more than a half float has room for.
const PROBE_HALVED: vec2<f32> = vec2<f32>(0.005, 1.0);
// How many times the light of those that surely see it one brings at most that may not. At
// the far edge of what is under a stage they are those out in the light behind it, and the
// others stand in the dark.
const PROBE_DOUBTFUL: f32 = 3.0;
// How much one that is half to three quarters sure counts beside those, for a ray.
const PROBE_HALF_SURE: f32 = 0.05;
// How well one sees it at most that stands in a gap itself.
const PROBE_SQUEEZED: f32 = 0.88;
// Where the steps from one probe to the next are longer than the first of these, in metres, and wholly from the second
// on, a texel of a probe's distances is as wide as that. One outdoors that looks past the edge of a shed with half of it
// takes the back wall in there for one that it sees, through walls 30 cm thick: white clouds along the roof and in the
// corners. So on what goes on flat for a metre one with an edge in that texel brings no more light than those that surely
// see it, from here or from nearer to who looks. And one that isn't
// sure and stands in the open has no say at all: it leaves the sky's blue there, or the dark in the corners of a lit room.
// One with a roof over it and a floor below stands in the same hall, beside a window, where none is sure. What is smaller
// stays as it is: the side of a window is often lit by one that isn't sure.
const PROBE_FAR: vec2<f32> = vec2<f32>(1.0, 1.5);
// Where they stand a metre apart one in the open that isn't sure has no say either: it left a black speck in the corner of
// a room. But one that surely sees the place is believed there with an edge in its texel too: the one on the sunny side of
// a door lights the floor by its lower edge.
const PROBE_WARY: vec2<f32> = vec2<f32>(0.75, 1.0);
// Where the steps are longer than the first of these, and wholly from the second on, a shed or a garage has one probe or
// two in it. The border for an edge in a texel shrinks there as the steps grow. And of the eight one counts the less the
// farther off the surface's plane it stands: one by the way out only sees the middle of the back wall without a bit of
// floor or roof in the same texel, and drew a pale patch there, while one right before the wall knows its light everywhere.
const PROBE_WIDEST: vec2<f32> = vec2<f32>(4.0, 6.0);
// How far apart what a texel holds lies where there may be an edge in it, as a share of how far off it is, and where there
// surely is.
const PROBE_EDGES: vec2<f32> = vec2<f32>(0.06, 0.12);
// How near what one sees is, as a share of how near the place is, for it to look past the place, and to see it: a wall
// would fill the texel. One above a shed that looks past the roof's corner at the ground, twice as far off as the back
// wall, seems to surely see that. It is heard, but as one that isn't sure.
const PROBE_PAST: vec2<f32> = vec2<f32>(0.7, 0.9);
// How many times the light of the sure ones such a one brings where that may be a leak, and where it is. In a room one
// looks past the wall beside a window, and outdoors past a rock in the shade, and what they say is right.
const PROBE_LEAKS: vec2<f32> = vec2<f32>(1.5, 3.0);
// What a surface looks at may be nearer to a probe than the surface is, as the wall right behind it: from
// there it lies in another direction, and is a small part of all it sees. From so many times as near on its
// narrow cone tells what light comes from there, and from the second on that alone.
const PROBE_TURNS: vec2<f32> = vec2<f32>(2.0, 4.0);
// Past the last probe it is as it is at the last ones where those have a roof over them: this share of
// open sky straight up, or less. Where they have twice as much the sky's light is all there is.
const PROBE_ROOFED: f32 = 0.2;
// How far in from half its size a level's edge is, in steps: half a step to its
// last probe, and `PROBE_LIFT`. And how much farther once it has drawn in, which
// is how far off its middle the levels' may be (`sway` in `light_probes.zig`).
const PROBE_EDGE: f32 = 0.75;
const PROBE_SWAY: vec3<f32> = vec3<f32>(1.1, 0.6, 0.6);
// Where on the way from a place to who looks at it a finer level is asked for the light there, in steps from its middle: well
// inside of what it knows while it moves on, so nothing jumps for who walks.
const PROBE_ON_WAY: vec3<f32> = vec3<f32>(0.32, 0.2, 0.32);
// A level that finds a place no better than this gives a part of its say away.
const PROBE_FOUND: f32 = 0.3;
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

// Where the end of what lies `near` along `way` (one through how far) from one place is seen
// from another, `stands` away from it.
fn probe_towards(stands: vec3<f32>, way: vec3<f32>, near: f32) -> vec3<f32> {
    return way * max(1.0 + near * dot(stands, way), 0.0) - stands * near;
}

// How far inside the part of a level that surfaces ask a point is: 1 well
// inside, 0 at its edge and past it.
fn probe_within(level: f32, position: vec3<f32>) -> f32 {
    let band = env.probe_bands[u32(level)];
    let away = abs(position - band.xyz) / (env.probe_levels[0].w * exp2(level));
    let left = env.probe_size.xyz * 0.5 - PROBE_EDGE - PROBE_SWAY * band.w - away;
    return saturate(min(min(left.x, left.y), left.z) / PROBE_FADE);
}

// The place nearest to `position` where a level ends. A level that draws in still has its probes: a roof just past that
// asks where it is, and nothing stands for it.
fn probe_last_place(level: f32, position: vec3<f32>) -> vec3<f32> {
    let band = env.probe_bands[u32(level)];
    let far = (env.probe_size.xyz * 0.5 - PROBE_EDGE - PROBE_SWAY * band.w) * (env.probe_levels[0].w * exp2(level));
    return clamp(position, band.xyz - far, band.xyz + far);
}

// Where the way from a place to who looks at it comes into the middle part of a level.
fn probe_way_in(level: f32, position: vec3<f32>, back: vec3<f32>) -> vec3<f32> {
    let middle = env.probe_bands[u32(level)].xyz;
    let far = env.probe_size.xyz * PROBE_ON_WAY * (env.probe_levels[0].w * exp2(level));
    let off = position - middle;
    let ways = (abs(off) - far) / max(-sign(off) * back, vec3<f32>(1.0e-6));
    return clamp(position + back * saturate(max(max(ways.x, ways.y), ways.z)), middle - far, middle + far);
}

fn probe_hash(value: u32) -> u32 {
    var mixed = value * 747796405u + 2891336453u;
    mixed = ((mixed >> ((mixed >> 28u) + 4u)) ^ mixed) * 277803737u;
    return (mixed >> 22u) ^ mixed;
}

// A half float beside `value`, the one above or the one below by chance and as near as each is: right on
// average. Rounded down, as graphics cards do, a light that takes many small steps loses a part of each.
// ⚠ How far apart two of them are comes from the bits of the number itself: a graphics card's `exp2` of a whole
// number may be a little less than the power of two, and what isn't a half float to its last bit is rounded down
// once more, every round.
fn probe_rounded(value: vec4<f32>, dice: u32) -> vec4<f32> {
    let chances = (vec4<f32>((vec4<u32>(dice) >> vec4<u32>(0u, 8u, 16u, 24u)) & vec4<u32>(255u)) + 0.5) / 256.0;
    let step = max(bitcast<vec4<f32>>(bitcast<vec4<u32>>(value) & vec4<u32>(0x7f800000u)), vec4<f32>(6.103515625e-5)) * 0.0009765625;
    return floor(value / step + chances) * step;
}

// The probes' light at `at`, a share of the texture's sides: what is shown. The rays by
// which the probes learn have what is known instead (`light_probes.zig`).
fn probe_lit(at: vec2<f32>) -> vec4<f32> {
    return textureSampleLevel(env_brdf_lut, env_sampler, at, 0.0);
}

// For the picture: how much more the light is from one corner to the other of the four texels
// around the normal in what a probe knows, as a share of the light: to the right and down, and
// to the right and up.
var<private> probe_tilts: vec2<f32>;
// And how bright a narrow cone is around each of four other ways, `probe_sides_at`.
var<private> probe_sides: vec4<f32>;
var<private> probe_sides_at: array<vec3<f32>, 4>;
var<private> probe_sides_wanted: bool;
// Whether a plain look (`PROBE_PLAIN`) found that the place needs more than those: then its light is none.
var<private> probe_asks_on: bool;

// Two ways along a surface, by which the picture tells the pixels how its light changes with the
// normal. They turn as evenly as the surface does, but where it faces straight away from the camera
// (Duff and others 2017).
struct ProbeLeans {
    one: vec3<f32>,
    other: vec3<f32>,
};

fn probe_leans(normal: vec3<f32>, right: vec3<f32>, up: vec3<f32>, back: vec3<f32>) -> ProbeLeans {
    let in_view = vec3<f32>(dot(normal, right), dot(normal, up), dot(normal, back));
    let share = in_view.xy / max(1.0 + in_view.z, 0.05);
    return ProbeLeans(
        right * (1.0 - in_view.x * share.x) - up * (in_view.x * share.y) - back * in_view.x,
        up * (1.0 - in_view.y * share.y) - right * (in_view.x * share.y) - back * in_view.y,
    );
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

// Four numbers as half floats, for what has to be held for long: see `probe_light`.
fn probe_halves(numbers: vec4<f32>) -> vec2<u32> {
    return vec2<u32>(pack2x16float(numbers.xy), pack2x16float(numbers.zw));
}

fn probe_numbers(halves: vec2<u32>) -> vec4<f32> {
    return vec4<f32>(unpack2x16float(halves.x), unpack2x16float(halves.y));
}

// The light the probes have for a surface at `position`; without `shiny`,
// nothing around `mirror`. `face` is the normal of the surface itself, which says
// where it has room: by a normal map's, light would end in jags along the grain.
// `back` goes from there to who looks at it: an eye, or where a ray began. `wide` is 1 where the surface goes on
// flat for a metre (`PROBE_FAR`), and 0 for a ray.
// Every lit pixel comes through here, and what it holds at once decides how many
// pixels a graphics card shades side by side: hence nothing kept that can be had
// again for less, and in a picture half floats of what the levels before brought.
fn probe_light(position: vec3<f32>, face: vec3<f32>, normal: vec3<f32>, mirror: vec3<f32>, shiny: bool, back: vec3<f32>, wide: f32) -> ProbeLight {
    let goes_on = select(0.0, wide, PROBE_PICTURE);
    let texel = env.probe_flags.yz;
    let light_step = texel * PROBE_LIGHT_TEXELS;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let light_top = probe_light_top();
    let reach_top = light_top + 2.0 * probe_shine_below();
    let at_normal = (probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top)) * texel;
    var total = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 0.0);
    probe_sides = vec4<f32>(0.0);
    var weights = 0.0;
    // Which way off the surface the place is that a probe has to see: half towards who looks at it.
    // At the rim of a pipe before a wall the way the surface faces leads into the wall, and the
    // probes behind that see the place; the way to who looks is free.
    // `off` is how much of `face` and of `back` that is: two numbers to hold through the loops, not three.
    let to_eye = inverseSqrt(max(dot(back, back), 1.0e-12));
    let both = face + back * to_eye;
    let off = vec2<f32>(1.0, to_eye) * (PROBE_SIGHT * inverseSqrt(max(dot(both, both), 1.0e-2)));
    // The four texels around the normal, by the corner they share.
    let inside = probe_inside(probe_fold(normal), PROBE_LIGHT_TEXELS) - 0.5;
    let least = clamp(floor(inside), vec2<f32>(0.0), vec2<f32>(PROBE_LIGHT_TEXELS - 2.0));
    var tilts = vec2<f32>(0.0);
    // How bright what they have is, and how much it counts: of those that see the point past
    // the edge of something, of those that surely see it, and of the same asked nearer.
    var doubtful = vec2<f32>(0.0);
    var certain = vec2<f32>(0.0);
    var again = vec2<f32>(0.0);
    // And how much of the doubtful look past it.
    var looked_past = 0.0;
    let turns = select(env.probe_size.w, 2.0 * env.probe_size.w - 1.0, PROBE_PICTURE);
    for (var turn = 0.0; turn <= turns; turn += 1.0) {
        // Once more the last ones, for what lies past them.
        let beyond = turn == env.probe_size.w;
        // And what no level finds has the light on the way to who looks at it, of the finer levels from the coarsest on: the end
        // of a corridor, where the probes four metres apart all stand outside. Nothing is in that way, or nobody would see it.
        let on_way = turn > env.probe_size.w;
        let level = select(turn - select(0.0, 1.0, beyond), 2.0 * env.probe_size.w - 1.0 - turn, on_way);
        let there = select(probe_within(level, position), 1.0, beyond || on_way) * total.share;
        // What the last level holds it was asked for already.
        if (there <= 0.0 || (PROBE_PICTURE && beyond && probe_within(level, position) >= 1.0)) {
            continue;
        }
        if (PROBE_PLAIN && (beyond || on_way)) {
            probe_asks_on = true;
            break;
        }
        // Where among the eight probes around it the point asks: the slot of the
        // first, and how far from there to the others.
        let spacing = env.probe_levels[0].w * exp2(level);
        // How far each of these holds for steps as long as that. By how far the surface goes on they count where they are
        // asked: carried along each would take a register more.
        let far = saturate((spacing - PROBE_FAR.x) / (PROBE_FAR.y - PROBE_FAR.x));
        let warily = saturate((spacing - PROBE_WARY.x) / (PROBE_WARY.y - PROBE_WARY.x));
        let farthest = far * saturate((spacing - PROBE_WIDEST.x) / (PROBE_WIDEST.y - PROBE_WIDEST.x));
        let asks = select(select(position, probe_last_place(level, position), beyond), probe_way_in(level, position, back), on_way) / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT);
        let at_surface = asks + face * PROBE_LIFT;
        var first = probe_slot(floor(at_surface)) + fract(at_surface);
        var known = 0.0;
        var clear = 0.0;
        var plain = 0.0;
        // What a probe asked nearer counts for against the eight, and what those did in all.
        // In a picture, as long as the eight are asked, how far the rule holds that one in the open has to be sure.
        var share = select(0.0, 1.0, PROBE_PICTURE);
        // A picture sums up every level for itself. What the ones before it brought waits as half floats:
        // as whole ones a quarter fewer pixels fit side by side.
        let matte_before = probe_halves(total.matte);
        let mirror_before = probe_halves(total.mirror);
        let sides_before = probe_halves(probe_sides);
        let sure_before = probe_halves(vec4<f32>(certain, again) * PROBE_HALVED.xyxy);
        let others_before = probe_halves(vec4<f32>(doubtful * PROBE_HALVED, tilts));
        let weights_before = pack2x16float(vec2<f32>(weights, looked_past));
        let place_before = probe_halves(vec4<f32>(total.share, total.seen, there, 0.0));
        if (PROBE_PICTURE) {
            total.matte = vec4<f32>(0.0);
            total.mirror = vec4<f32>(0.0);
            probe_sides = vec4<f32>(0.0);
            certain = vec2<f32>(0.0);
            again = vec2<f32>(0.0);
            doubtful = vec2<f32>(0.0);
            tilts = vec2<f32>(0.0);
            weights = 0.0;
            looked_past = 0.0;
        }
        let sofar = weights;
        // And of the last looks, by how little the ones before them found that is sure.
        var last = 1.0;
        // How far nearer to who looks it asks, as a part of `back`.
        var ahead = 0.0;
        for (var corner = 0u; corner < 40u; corner++) {
            if (corner >= 8u && corner < 16u) {
                // One in the open that isn't sure has no say, but on a wall that stands in the open nobody has a roof and a
                // floor. Where none of the eight has and the rule took from one of them, they are asked once more without it:
                // else over a lit sign the looks from nearer to the eye alone draw a stain with a hard edge. All pixels count
                // alike: a count that begins anew for one of them would take a register more.
                if (!PROBE_PICTURE) {
                    continue;
                }
                if (corner == 8u && again.y > 0.0 && again.x < 0.99) {
                    share = again.x;
                    total.matte = vec4<f32>(0.0);
                    total.mirror = vec4<f32>(0.0);
                    probe_sides = vec4<f32>(0.0);
                    certain = vec2<f32>(0.0);
                    doubtful = vec2<f32>(0.0);
                    tilts = vec2<f32>(0.0);
                    weights = 0.0;
                    looked_past = 0.0;
                    known = 0.0;
                    clear = 0.0;
                    again = vec2<f32>(0.0);
                }
                if (share == 1.0) {
                    continue;
                }
            }
            let nearer = !PROBE_PLAIN && corner >= 16u;
            if (corner >= 16u && (corner & 7u) == 0u) {
                // One that isn't sure and is brighter than those that are wants to be checked, and all where
                // none is sure: in the picture a single pixel with the full sun shows, and a ray that ends
                // close under the roof of a shut room brings the day in.
                let doubts = doubtful.x - doubtful.y * select(1.0, PROBE_DOUBTFUL, PROBE_PICTURE) * certain.x / max(certain.y, 1.0e-20);
                if (corner == 16u) {
                    let seen = min(select(again.y, plain, !PROBE_PICTURE || share == 1.0) / PROBE_KNOWN, 1.0);
                    if (PROBE_PICTURE) {
                        // From here on `plain` is how well the level finds the place. One indoors before it does, however little
                        // it has to say: else the back wall of a shed, seen from outside, has the day on the way there.
                        plain = max(plain, select(share, again.x, share == 1.0));
                    }
                    share = (1.0 - seen) * max((weights - sofar) / max(seen, 1.0e-3), PROBE_AGAIN_COUNTS);
                    if (PROBE_PICTURE) {
                        again = vec2<f32>(0.0);
                    }
                }
                if (corner == 24u) {
                    // Farther out one before a window sees the way as well.
                    last = 1.0 - far * goes_on * saturate(again.y / PROBE_AGAIN_ENOUGH);
                }
                if (corner == 32u) {
                    last = saturate(1.0 - again.y / PROBE_AGAIN_ENOUGH);
                }
                if (beyond || on_way || (share <= 0.0 && plain >= PROBE_FOUND && doubts <= 0.01 * (doubtful.x + certain.x)) || dot(back, back) == 0.0 || last <= 0.0) {
                    break;
                }
                if (PROBE_PLAIN) {
                    probe_asks_on = true;
                    break;
                }
                // Not all the way, or it would be in the eye.
                let long = length(back) / spacing;
                // The outermost level has nobody in what is closed in, wherever it asks: there all of it is as light as the day.
                let steps = select(select(PROBE_AGAIN_AT.z, PROBE_AGAIN_AT.y, corner == 24u), PROBE_AGAIN_AT.x, corner == 16u);
                let farther = select(mix(steps, min(steps, PROBE_AGAIN_METRES / spacing), far * goes_on), steps, level + 1.0 >= env.probe_size.w);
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
            let corner_at = vec2<f32>(column, row) * light_step;
            if (!nearer && !beyond) {
                known += near * select(0.0, 1.0, state.w != 0.0);
            }
            // From the surface to the probe. One behind the surface has light from
            // in front of it that the surface itself keeps away: it counts where
            // no other does. In the air nothing is behind anything, nor on the way to who looks. Nor is it behind a wall where
            // the last level ends: none stands there, and a row of probes that place goes past would be silent all at once. A
            // floor lies as high there as it does farther off.
            let probe = select(face, vec3<f32>(0.0), nearer) * PROBE_LIFT + aside + state.xyz;
            let before = select(dot(probe, face), 1.0, nearer || on_way || (beyond && abs(face.y) < 0.5));
            if (state.w <= 0.0 || before <= -PROBE_BESIDE) {
                continue;
            }

            // How likely the probe sees the point, from how far it sees that way
            // and how much that varies (Donnelly and Lauritzen 2006, Majercik and
            // others 2019).
            let away = select(face * off.x + back * off.y, vec3<f32>(0.0), nearer) - probe;
            // Two probes share a texel of distances.
            let couple = floor(place.x * 0.5);
            let second = place.x > 2.0 * couple + 0.5;
            let reach_at = vec2<f32>(couple + env.probe_size.x * 0.5 * place.y, row) * reach_step + vec2<f32>(0.0, reach_top) * texel;
            let pair = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(away), PROBE_REACH_TEXELS) * texel, 0.0);
            let nearness = select(pair.xy, pair.zw, second);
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
            // At the edge of a thing a texel holds the thing and what lies beyond it: the
            // surface may be behind the nearer of the two.
            let apart = max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
            let split = smoothstep(PROBE_EDGES.x, PROBE_EDGES.y, sqrt(varies) / max(nearness.x, 1.0e-6) * max(spacing / PROBE_WIDEST.x, 1.0));
            let edge = far * goes_on * split;
            let nearest = nearness.x + apart * (1.0 + edge);
            let at_most = max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there));
            let surely = 1.0 - smoothstep(hidden.x, hidden.y, at_most);
            var roof = 0.0;
            var indoors = 0.0;
            if (beyond || (warily * goes_on > 0.0 && !nearer)) {
                let up = probe_lit((vec2<f32>(0.5 * PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top)) * texel + corner_at).w;
                roof = saturate(2.0 - up / PROBE_ROOFED);
                if (warily * goes_on > 0.0) {
                    // Straight down is in the corner of what is folded.
                    let down = probe_lit((vec2<f32>(PROBE_LIGHT_TEXELS - 0.5) + vec2<f32>(0.0, light_top)) * texel + corner_at).w;
                    indoors = min(roof, saturate(2.0 - down / PROBE_ROOFED));
                }
            }
            // For a place in the air before it only those count that surely see that: nothing there fills a texel.
            let strictly = mix(1.0, max(saturate(4.0 * surely), indoors), select(warily * goes_on * split, far * goes_on, nearer));
            let believed = select(mix(1.0, strictly, share), strictly, nearer);
            let past_it = select(edge * (1.0 - saturate(4.0 * surely) * smoothstep(PROBE_PAST.x, PROBE_PAST.y, nearness.x / from_there)), 0.0, nearer || beyond);
            // One squeezed into a gap knows the gap, and the floor beside it less well.
            let known_well = plainly * shown * mix(PROBE_SQUEEZED, 1.0, smoothstep(0.5, 1.0, state.w));
            plain = max(plain, known_well * strictly);
            if (PROBE_PICTURE && !nearer) {
                // Nobody is asked nearer yet: till then this holds whether one is indoors, and what the rule took. Behind the
                // surface one is in another room, and it counts from the first bit it has a say: else a thin wall leaks. The
                // second time it holds how well the place is seen without the rule.
                let before_it = 64.0 * min(before, min(min(between.x, between.y), between.z));
                again = max(again, select(vec2<f32>(0.0, known_well * believed), vec2<f32>(indoors * saturate(before_it), 1.0 - believed), corner < 8u));
            }
            // A picture that is shaded where things touch (light_picture.wgsl) needs no guess
            // of how closed in the surface is where the air before it is seen. Where nothing
            // shades it, a ray's end for one, half of the light is a fair one.
            var comes = 1.0;
            if (!nearer) {
                // Past the last level nothing lies in a gap: the place only stands for one farther off, and goes along with who
                // walks. Where one of the eight is inside a pillar another that sees the place well has a say at once.
                clear = max(clear, select(max(plainly, joins * around), roof * max(smoothstep(0.05, 0.5, sees), around), beyond));
            } else {
                clear = max(clear, plainly * last * select(PROBE_UNSHADED, 1.0, PROBE_PICTURE));
                // One in the gap itself knows how dark it is there.
                let whole_way = probe + back * ahead;
                let high = dot(whole_way, face) * inverseSqrt(max(dot(whole_way, whole_way), 1.0e-6));
                comes = mix(PROBE_AGAIN_LEAST, 1.0, max(smoothstep(PROBE_LOW.x, PROBE_LOW.y, high), 1.0 - state.w));
            }
            var weight = sees * sees * sees;
            // A little of the light behind a wall can be more than all there is here.
            weight *= saturate(weight * weight * 25.0) * faces;
            var light = probe_lit(at_normal + corner_at);
            let stands = probe + back * ahead;
            if (PROBE_PICTURE) {
                // Right before a wall in the sun a probe has that wall's light, all of it. A door's leaf
                // beside it, a few times as far off, sees the end of the wall and the way out.
                let looks = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(normal), PROBE_REACH_TEXELS) * texel, 0.0);
                let near_it = select(looks.x, looks.z, second);
                let times = near_it * length(stands);
                let turned = smoothstep(PROBE_TURNS.x, PROBE_TURNS.y, times);
                if (turned > 0.0) {
                    let lies = probe_inside(probe_fold(probe_towards(stands, normal, near_it)), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below());
                    light = mix(light, probe_lit(lies * texel + corner_at), turned);
                }
            }
            // And where none sees the surface well, those with the most light are the
            // most likely to stand behind that wall. So is one that sees past the edge
            // of a roof, and by how far what it sees varies might see what is under it.
            let bright = dot(light.rgb, vec3<f32>(50.0));
            // For a ray one that isn't sure is one of these, however well it seems to see: in the corner of two
            // walls no probe is, and the one outdoors would have all the say.
            weight *= select(saturate(4.0 * surely), believed, PROBE_PICTURE);
            let sure = saturate(weight * 20.0) * shown;
            weight = max(weight, 1.0e-6 * joins * around * around) * mix(1.0 / (1.0 + bright * bright), 1.0, sure) * (near + 1.0e-4 * joins) * select(there, 1.0, PROBE_PICTURE) * state.w;
            // The last look has a say where the ones before have almost none.
            weight *= select(select(1.0, last, corner >= 24u), 0.02 * last, corner >= 32u);
            // What the last level says past its end as well: that would have all the say where the level gives way to it.
            let off_plane = before * spacing;
            weight *= select(1.0 / (1.0 + farthest * goes_on * off_plane * off_plane), 1.0, nearer);
            if (beyond) {
                // Only as far as the probe has a roof over it, and `known` is what they would count for without. One
                // without that may stand outdoors before a hall, and brings the sky no farther than it surely sees.
                known += weight * mix(1.0, mix(roof, 1.0, surely), far * goes_on);
                weight *= roof;
            }
            let says = vec2<f32>(bright, 1.0) * weight;
            // One that is three quarters sure is none to measure others by: a tenth of the sun is more
            // than all that is in a dark room. Where there is no other, as behind a pipe, a ray asks
            // those that are more than half sure, or it would believe whoever has the day.
            let measure = (1.0 - past_it) * max(saturate(4.0 * surely - 3.0), select(PROBE_HALF_SURE * saturate(4.0 * surely - 2.0), 0.0, PROBE_PICTURE));
            certain += says * select(measure, 0.0, nearer);
            again += says * select(0.0, measure, nearer);
            // It is heard as one that is sure even where it has next to no say. However little one that isn't
            // sure counts, it may bring as much light as those that are: else there is none where few are.
            let even = evenly.x * evenly.y * evenly.z;
            // The farther off the place may be the less of it, down to as much as the sure ones have.
            let brings = select(1.0, max((1.0 - past_it) * hidden.y * hidden.y / (hidden.y * hidden.y + at_most * at_most), 1.0 / PROBE_DOUBTFUL), PROBE_PICTURE);
            doubtful += says * vec2<f32>(1.0, brings) * (even * select(1.0 - measure, 0.0, nearer));
            looked_past += says.y * even * past_it;
            weight *= even * select(1.0, share, nearer);
            total.matte += light * (weight * comes);
            if (PROBE_PICTURE) {
                let four = textureGather(1, env_brdf_lut, env_sampler, (least + 1.0 + vec2<f32>(0.0, light_top)) * texel + corner_at);
                tilts += vec2<f32>(four.y - four.w, four.z - four.x) * (weight * comes);
            }
            if (shiny) {
                // What a mirror shows is somewhere: as far away as the probe sees that way. It
                // looks there from where it stands, or a floor would show the window over the
                // foot of the wall beside it.
                let ends = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(mirror), PROBE_REACH_TEXELS) * texel, 0.0);
                let ended = select(ends.x, ends.z, second);
                let towards = probe_towards(stands, mirror, ended);
                let shows = probe_inside(probe_fold(towards), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below());
                total.mirror += probe_lit(shows * texel + corner_at) * (weight * comes);
                if (PROBE_PICTURE && !PROBE_PLAIN && probe_sides_wanted) {
                    for (var side = 0; side < 4; side++) {
                        let aside_to = probe_towards(stands, probe_sides_at[side], ended);
                        let lit = probe_lit((probe_inside(probe_fold(aside_to), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below())) * texel + corner_at);
                        // By a mask: a card's driver may lose a lane that is written by a running number.
                        probe_sides += select(vec4<f32>(0.0), vec4<f32>(1.0), vec4<i32>(side) == vec4<i32>(0, 1, 2, 3)) * (dot(lit.rgb, vec3<f32>(0.3, 0.6, 0.1)) * weight * comes);
                    }
                }
            }
            weights += weight;
        }
        if (PROBE_PLAIN && probe_asks_on) {
            break;
        }
        // Where all eight are inside something or behind the surface, as under what is
        // larger than a step, it is dark: the next level's stand in there as well.
        known = select(known, (weights - sofar) / max(known, 1.0e-20), beyond);
        // A level none of whose looks finds the place, surely or from indoors, has no say: it would be black there, or as light as
        // the day. The last one asked has what is left.
        let answers = select(1.0, smoothstep(0.0, PROBE_FOUND, plain), PROBE_PICTURE && turn < turns);
        if (PROBE_PICTURE) {
            // It has as large a part in the light as in the place. In one sum with the others the finest, whose
            // probes surely see the back of a recess, have all the say as soon as their level begins there: it
            // is dark from one picture to the next.
            let counted = unpack2x16float(weights_before);
            let place = probe_numbers(place_before);
            total.share = place.x;
            total.seen = place.y;
            let heard = min(weights / max(PROBE_LEVEL_HEARD.x * known, 1.0e-30), 1.0);
            // How well the surest before it is heard follows from what they count for in all: near enough, and
            // nothing more to hold.
            let surest = max(heard, counted.x / max(1.0 - total.share, 1.0e-4));
            let claim = PROBE_LEVEL_HEARD.y * surest * saturate(heard * PROBE_LEVEL_HEARD.x / PROBE_LEVEL_HEARD.z);
            // Where no level sees anything one still has to be left, and half floats end soon.
            let speaks = max(max(heard, claim), 0.001);
            let part = place.z * known * answers * speaks / max(weights, 1.0e-30);
            total.matte = probe_numbers(matte_before) + total.matte * part;
            total.mirror = probe_numbers(mirror_before) + total.mirror * part;
            probe_sides = probe_numbers(sides_before) + probe_sides * part;
            let sure = probe_numbers(sure_before);
            certain = sure.xy / PROBE_HALVED + certain * part;
            again = sure.zw / PROBE_HALVED + again * part;
            let others = probe_numbers(others_before);
            doubtful = others.xy / PROBE_HALVED + doubtful * part;
            tilts = others.zw + tilts * part;
            weights = counted.x + weights * part;
            looked_past = counted.y + looked_past * part;
        }
        // A picture has `there` only among what waits: held beside it, it would take a register more.
        let had = select(there, probe_numbers(place_before).z, PROBE_PICTURE) * known * answers;
        total.seen += had * clear;
        total.share -= had;
        if (total.share < 0.004) {
            break;
        }
    }
    // Those that see the point past the edge of something may stand behind a wall: they bring
    // no more than a few times the light that one of the others has, here or nearer to who
    // looks: none in the dark. Where there is no other they are believed.
    let others = max(certain.x / (certain.y + 1.0e-4 * weights + 1.0e-20), again.x / (again.y + 1.0e-5 * weights + 1.0e-20));
    let heard = saturate(100.0 * (certain.y + again.y) / max(weights, 1.0e-20));
    let may = doubtful.y * others * PROBE_DOUBTFUL;
    let leaks = mix(1.0, smoothstep(PROBE_LEAKS.x, PROBE_LEAKS.y, doubtful.x / max(may, 1.0e-20)), saturate(looked_past / max(doubtful.y * PROBE_DOUBTFUL, 1.0e-20)));
    let too_much = leaks * heard * max(doubtful.x - may, 0.0) / max(dot(total.matte.rgb, vec3<f32>(50.0)), 1.0e-20);
    if (PROBE_PICTURE) {
        probe_tilts = tilts / max(total.matte.g, 1.0e-20);
    }
    let reached = total.seen * saturate(1.0 - too_much) / max(weights, 1.0e-20);
    total.seen /= max(1.0 - total.share, 1.0e-4);
    total.matte *= reached;
    total.mirror *= reached;
    probe_sides *= reached;
    return total;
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

// ─── What the air before the picture has ───────────────────────────────────

// The light in the air the camera looks through, for what isn't in the picture of the light
// (light_picture.wgsl): what blends, as glass, water and smoke. Cells across the picture, down
// it and away from the camera, each farther from the last. Each has four texels: the light from
// everywhere on average, and how much more there is towards x, y and z, over pi; in w the same
// of the open sky. They lie below that picture, eight steps away side by side.
const PROBE_AIR_CELLS: vec3<f32> = vec3<f32>(64.0, 36.0, 32.0);
const PROBE_AIR_BESIDE: f32 = 8.0;
const PROBE_AIR_ROWS: f32 = 144.0;

// How far away the cells of step `number` are, in metres.
fn probe_air_metres(number: f32) -> f32 {
    if (env.probe_air.w > 0.5) {
        return env.probe_air.y + number * env.probe_air.z;
    }
    return env.probe_air.y * exp2(number * env.probe_air.z);
}

// One of the four, `at` cells across and down, in step `number`.
fn probe_air_part(at: vec2<f32>, number: f32, part: f32) -> vec4<f32> {
    let row = floor(number / PROBE_AIR_BESIDE);
    let first = vec2<f32>(number - row * PROBE_AIR_BESIDE, row) * PROBE_AIR_CELLS.xy + vec2<f32>(0.0, env.probe_air.x + part * PROBE_AIR_ROWS);
    return textureSampleLevel(env_brdf_lut, env_sampler, (first + at) * env.probe_flags.yz, 0.0);
}

// The light in the air at `position`, for a surface that faces `normal` and shows what lies
// around `mirror`.
fn probe_in_air(position: vec3<f32>, normal: vec3<f32>, mirror: vec3<f32>) -> ProbeLight {
    if (env.probe_air.z <= 0.0) {
        return ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    }
    let clip = scene.view_proj * vec4<f32>(position, 1.0);
    let at = clamp((clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5) * PROBE_AIR_CELLS.xy, vec2<f32>(0.5), PROBE_AIR_CELLS.xy - 0.5);
    var number = log2(max(clip.w, 1.0e-4) / env.probe_air.y);
    if (env.probe_air.w > 0.5) {
        let deeper = transpose(scene.view_proj)[2].xyz;
        number = dot(position - scene.camera_pos, normalize(deeper)) - env.probe_air.y;
    }
    number = clamp(number / env.probe_air.z, 0.0, PROBE_AIR_CELLS.z - 1.0);
    let nearer = min(floor(number), PROBE_AIR_CELLS.z - 2.0);
    let farther = number - nearer;
    let around = mix(probe_air_part(at, nearer, 0.0), probe_air_part(at, nearer + 1.0, 0.0), farther);
    let along_x = mix(probe_air_part(at, nearer, 1.0), probe_air_part(at, nearer + 1.0, 1.0), farther);
    let along_y = mix(probe_air_part(at, nearer, 2.0), probe_air_part(at, nearer + 1.0, 2.0), farther);
    let along_z = mix(probe_air_part(at, nearer, 3.0), probe_air_part(at, nearer + 1.0, 3.0), farther);
    // A matte surface has two thirds of what leans one way, a mirror all of it.
    let matte = around + along_x * normal.x + along_y * normal.y + along_z * normal.z;
    let shine = around + 1.5 * (along_x * mirror.x + along_y * mirror.y + along_z * mirror.z);
    return ProbeLight(max(matte, vec4<f32>(0.0)), max(shine, vec4<f32>(0.0)), 0.0, 1.0);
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
    let found = probe_light(position, -normal, -normal, -normal, false, vec3<f32>(0.0), 0.0);
    return probe_matte(found, -normal) + front * ((1.0 - found.share) * (1.0 - found.seen));
}

// What the picture of the light has at a place in it, from 0 to 1 across and down
// (light_picture.wgsl): what shines on the first solid thing there. The sky's without one.
fn probe_shown(at: vec2<f32>) -> ProbeLight {
    if (env.probe_picture.w <= 0.0) {
        return ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    }
    let sides = ceil(env.probe_picture.yz / env.probe_picture.w);
    let texel = clamp(floor(at * env.probe_picture.yz / env.probe_picture.w), vec2<f32>(0.0), sides - 1.0);
    let begins = vec2<i32>(texel + vec2<f32>(0.0, env.probe_picture.x));
    let share = textureLoad(env_brdf_lut, begins + vec2<i32>(0, i32(sides.y)), 0).w;
    return ProbeLight(textureLoad(env_brdf_lut, begins, 0), vec4<f32>(0.0), share, 1.0);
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
