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
// How far the normal is leaned to see how what it mirrors changes.
const PROBE_TILT: f32 = 0.4;
// From this roughness on a surface shows only what a matte one does.
const PROBE_DULL: f32 = 0.94;
// How far off its surface a point stands between the probes, in steps of the
// grid, and how far off a probe has to see it: more than the pictures of the
// distance are wrong, less than a thin floor is thick.
const PROBE_LIFT: f32 = 0.25;
// Who is on their way is lit by the rows on both sides of a surface, half a step to each: one gives way to the next evenly, and no
// sooner than they get there. How much of that holds for the texel a picture asks for (`probe_goes_there` in light_picture.wgsl).
const PROBE_LIFT_GOING: f32 = 0.5;
var<private> probe_goes: f32 = 0.0;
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
// gone from one picture to the next. Where the finest only ends it has as much as that one (`ends`).
// One that counts for less than the third sees next to nothing of the place and has no claim to that:
// it would bring the day under a low stage.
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
// One with a roof over it and a floor below stands in the same hall, beside a window, where none is sure. For what is
// smaller one that isn't sure counts a fiftieth where something stands before the place on the whole. Elsewhere it stays as
// it is: the side of a window is often lit by one that isn't sure.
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
// But beside a slim pillar that is the pillar's dark side alone, or past it whatever is there at the probe's height: a dark band up the wall,
// and one with beads. Off both sides of where it is right before, by the first of these times as far as the surface is from that, a probe
// looks whether it goes on: it does where something is at least as near as the third of how far that would be, and not from the second
// on. What ends on both sides is slim, and the probe's whole light holds. A wall that ends on one side, beside a door, isn't.
const PROBE_SLIM: vec3<f32> = vec3<f32>(0.7, 0.5, 0.8);
// A post close to a wall has that on its one side: something so many times as near as the post would go on there, from the first of these
// on a little and from the second on wholly.
const PROBE_SLIM_WALL: vec2<f32> = vec2<f32>(1.4, 1.7);
// One under a table is in the shade, and has a say a step around it, where the lamp shines. The one a step above knows what light the
// table keeps from it: that comes in as it has from the first of these times as much light on to the second.
const PROBE_SHADED: vec2<f32> = vec2<f32>(1.2, 2.0);
// As long as that comes from a lamp: so many steps away at most, from the second on none of it. The sky is farther off.
const PROBE_LAMP_STEPS: vec2<f32> = vec2<f32>(6.0, 9.0);
// And only where they stand closer than this, in metres: farther apart they know a desk's shade by one of them at most, and it would be gone.
const PROBE_SHADED_SPACING: f32 = 0.9;
// How many metres before a wall the way to the lamp has to be free, behind a table that doesn't touch it. And only where the probes stand
// closer than this: a wider row leaves no such patch there, and got a pale one.
const PROBE_SHADED_OUT: f32 = 0.5;
const PROBE_GAP_SPACING: f32 = 0.6;
// Under a window's sill the probe below has a say (`PROBE_APART`) only where they stand closer than this. In the wider rows farther out it had one
// too, and in a closed hall the wall above the racks got more of the night outside.
const PROBE_APART_SPACING: f32 = 1.5;
// From which part of the light that the probe over the table has the one under it has to see on the wall over its top: under a desk by a wall
// that is a sixth and more, in a dark room under a lit one less than a fiftieth.
const PROBE_GAP_LIT: vec2<f32> = vec2<f32>(0.04, 0.12);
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

// On from `way`, a step towards where the most light of a probe comes from: by how much more there is half a texel to each side in its
// map, whose corner is at `corner`. By the four texels around it instead a lamp that swings would jump whenever the next four begin.
// `narrow`: how much more narrowly than a surface that map looks.
fn probe_climbs(way: vec3<f32>, corner: vec2<f32>, narrow: f32) -> vec3<f32> {
    let texel = env.probe_flags.yz;
    let at = probe_inside(probe_fold(way), PROBE_LIGHT_TEXELS);
    // Between the middles of its outermost texels: past them the next map begins.
    let least = clamp(at - 0.5, vec2<f32>(0.5), vec2<f32>(PROBE_LIGHT_TEXELS - 0.5));
    let most = clamp(at + 0.5, vec2<f32>(0.5), vec2<f32>(PROBE_LIGHT_TEXELS - 0.5));
    let lit = vec4<f32>(probe_lit(vec2<f32>(most.x, at.y) * texel + corner).g, probe_lit(vec2<f32>(least.x, at.y) * texel + corner).g, probe_lit(vec2<f32>(at.x, most.y) * texel + corner).g, probe_lit(vec2<f32>(at.x, least.y) * texel + corner).g);
    var one = probe_way_at(vec2<f32>(most.x, at.y)) - probe_way_at(vec2<f32>(least.x, at.y));
    var other = probe_way_at(vec2<f32>(at.x, most.y)) - probe_way_at(vec2<f32>(at.x, least.y));
    one -= way * dot(one, way);
    other -= way * dot(other, way);
    let more = vec2<f32>(lit.x - lit.y, lit.z - lit.w) * (4.0 / max(dot(lit, vec4<f32>(1.0)), 1.0e-20));
    let square = vec3<f32>(dot(one, one), dot(one, other), dot(other, other));
    let both = max(square.x * square.z - square.y * square.y, 1.0e-6);
    return normalize(way + (one * (more.x * square.z - more.y * square.y) + other * (more.y * square.x - more.x * square.y)) / (both * narrow));
}

// The way that is so many texels from the corner of a probe's map of light: `probe_inside` back.
fn probe_way_at(inside: vec2<f32>) -> vec3<f32> {
    return normalize(probe_unfold((inside - 0.5) * (2.0 / (PROBE_LIGHT_TEXELS - 1.0)) - 1.0));
}

// The same as `probe_within` for the wider levels, not held to 0 and 1. ⚠ A branch on whether a place is all inside or all outside asks this
// one: of a number held to 0 and 1, FXC, which compiles this on Direct3D 12, may take it that it is never quite either, and drop the branch
// without a word.
fn probe_left(level: f32, position: vec3<f32>) -> f32 {
    let band = env.probe_bands[u32(level)];
    let away = abs(position - band.xyz) / (env.probe_levels[0].w * exp2(level));
    let left = env.probe_size.xyz * 0.5 - PROBE_EDGE - PROBE_SWAY * band.w - away;
    return min(min(left.x, left.y), left.z);
}

// How far inside the part of a level that surfaces ask a point is: 1 well
// inside, 0 at its edge and past it.
fn probe_within(level: f32, position: vec3<f32>) -> f32 {
    if (level > 0.0) {
        return saturate(probe_left(level, position));
    }
    // The finest has ends of its own, on each side one. Where: `moveEnds` in light_probes.zig.
    let inside = min((position - env.probe_ends_low.xyz) * env.probe_rises_low.xyz, (env.probe_ends_high.xyz - position) * env.probe_rises_high.xyz);
    let within = saturate(min(min(inside.x, inside.y), inside.z));
    // Its share grows evenly, and so does the light: what it leaves here the next level says as loudly as it does (`ends` in `probe_light`).
    return within;
}

// How far a place is past the last level, 0 to 1. The place alone tells it, before anybody asks: where it is past at all the
// plain looks (`PROBE_PLAIN`) have no answer.
fn probe_past(position: vec3<f32>) -> f32 {
    return 1.0 - probe_within(env.probe_size.w - 1.0, position);
}

// The place nearest to `position` where a level ends. A level that draws in still has its probes: a roof just past that
// asks where it is, and nothing stands for it.
fn probe_last_place(level: f32, position: vec3<f32>) -> vec3<f32> {
    let band = env.probe_bands[u32(level)];
    let step = env.probe_levels[0].w * exp2(level);
    let far = (env.probe_size.xyz * 0.5 - PROBE_EDGE - PROBE_SWAY * band.w) * step;
    if (level < 1.0) {
        // Of the finest all that is there, wherever its ends are.
        let middle = env.probe_origin.xyz + (PROBE_SHIFT + env.probe_levels[0].xyz + (env.probe_size.xyz - 1.0) * 0.5) * step;
        return clamp(position, middle - (env.probe_size.xyz * 0.5 - PROBE_EDGE) * step, middle + (env.probe_size.xyz * 0.5 - PROBE_EDGE) * step);
    }
    return clamp(position, band.xyz - far, band.xyz + far);
}

// Where the way from a place to who looks at it comes into the middle part of a level.
fn probe_way_in(level: f32, position: vec3<f32>, back: vec3<f32>) -> vec3<f32> {
    let middle = env.probe_bands[u32(level)].xyz;
    let far = env.probe_size.xyz * PROBE_ON_WAY * (env.probe_levels[0].w * exp2(level));
    let off = position - middle;
    let ways = (abs(off) - far) / max(-sign(off) * back, vec3<f32>(1.0e-6));
    let way_in = clamp(position + back * saturate(max(max(ways.x, ways.y), ways.z)), middle - far, middle + far);
    // The finest may lie farther ahead than that, and has less behind who looks.
    return select(way_in, probe_last_place(0.0, way_in), level < 1.0);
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

// For a ray (`PROBE_TOLD`): one of the probes its light is from, by chance and the likelier the more it brings. Its `probe_index` and one more, or 0 if
// it is one of a grid with steps of a metre and less. Not where it stands: that would take the shader a quarter more registers.
var<private> probe_teller: u32;
// The chance by which it is picked, from 0 to 1. Whoever asks sets it first.
var<private> probe_teller_pick: f32;

// The probes' light at `at`, a share of the texture's sides: what is shown. The rays by
// which the probes learn have what is known instead (`light_probes.zig`).
fn probe_lit(at: vec2<f32>) -> vec4<f32> {
    return textureSampleLevel(env_brdf_lut, env_sampler, at, 0.0);
}

// For the picture: how much more the light is from one corner to the other of the four texels
// around the normal in what a probe knows, as a share of the light: to the right and down, and
// to the right and up.
var<private> probe_tilts: vec2<f32>;
// Around which way: in a picture not quite the one that is asked (`PROBE_LEANS_WIDE`).
var<private> probe_tilts_at: vec3<f32>;
// And how bright a narrow cone is around each of four other ways, `probe_side_way`.
var<private> probe_sides: vec4<f32>;
var<private> probe_sides_from: ProbeSides;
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

// What those four ways follow from. All of it is held anyway, and the ways themselves would take twelve registers more:
// how many pixels a graphics card shades side by side goes by how many `probe_light` takes at its most.
struct ProbeSides {
    normal: vec3<f32>,
    towards: vec3<f32>,
    leans: ProbeLeans,
};

// Where a mirror looks whose normal leans to one of its four sides.
fn probe_side_way(side: i32) -> vec3<f32> {
    let to = select(probe_sides_from.leans.other, probe_sides_from.leans.one, side < 2) * (PROBE_TILT * f32(1 - 2 * (side & 1)));
    let tilted = normalize(probe_sides_from.normal + to);
    return probe_lean(reflect(-probe_sides_from.towards, tilted), tilted, PROBE_SHINE_ROUGH);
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

// How far what a probe is right before goes on to the place that lies `to` from it: in x 1 where it does and 0 where the probe looks past
// it, and in y 1 where a wall beside it stands in between.
fn probe_goes_on_there(reach_at: vec2<f32>, second: bool, to: vec3<f32>) -> vec2<f32> {
    let ends = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(to), PROBE_REACH_TEXELS) * env.probe_flags.yz, 0.0);
    let times = select(ends.x, ends.z, second) * length(to);
    return vec2<f32>(smoothstep(PROBE_SLIM.y, PROBE_SLIM.z, times), smoothstep(PROBE_SLIM_WALL.x, PROBE_SLIM_WALL.y, times));
}

// How likely a probe sees the place that lies `to` from it, from how far it sees that way and how much that varies.
fn probe_sees_there(reach_at: vec2<f32>, second: bool, to: vec3<f32>) -> f32 {
    let ends = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(to), PROBE_REACH_TEXELS) * env.probe_flags.yz, 0.0);
    let near = select(ends.xy, ends.zw, second);
    let past = max(near.x - inverseSqrt(max(dot(to, to), 1.0e-4)), 0.0);
    let varies = max(near.y, near.x * near.x * 4.0e-4) + 1.0e-12;
    return varies / (varies + past * past);
}

// What a probe has where it looks `to` a place on a wall: how far that texel of its distances holds two things, and how far it holds that wall alone.
// Both go over wide ranges: beside somebody who walks past, the probe measures anew, and what turned from no to yes there made the light jump.
fn probe_has_there(reach_at: vec2<f32>, second: bool, to: vec3<f32>) -> vec2<f32> {
    let ends = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(to), PROBE_REACH_TEXELS) * env.probe_flags.yz, 0.0);
    let near = select(ends.xy, ends.zw, second);
    let times = near.x * length(to);
    let apart = sqrt(max(near.y, 0.0)) / max(near.x, 1.0e-6);
    let is_it = smoothstep(0.65, 0.95, times) * (1.0 - smoothstep(1.1, 1.5, times));
    return vec2<f32>(smoothstep(0.03, 0.12, apart), is_it * (1.0 - smoothstep(0.1, 0.3, apart)));
}

// A texel of distances up or down a wall from where one looks `to`.
fn probe_texel_up(to: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(0.0, 0.21 * dot(to, to) / max(length(to.xz), 1.0e-4), 0.0);
}

// One of the eight probes around a place, by its corner: where it is kept, and how far from the place in steps.
struct ProbeNear {
    state: vec4<f32>,
    aside: vec3<f32>,
    reach_at: vec2<f32>,
    light_at: vec2<f32>,
    second: bool,
};

fn probe_near(first: vec3<f32>, corner: u32, level: f32) -> ProbeNear {
    let texel = env.probe_flags.yz;
    let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
    let after = floor(first) + upper;
    let place = select(after, vec3<f32>(0.0), after + 0.5 >= env.probe_size.xyz);
    let column = place.x + env.probe_size.x * place.y;
    let row = place.z + env.probe_size.z * level;
    let couple = floor(place.x * 0.5);
    let reach_top = probe_light_top() + 2.0 * probe_shine_below();
    return ProbeNear(
        textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(PROBE_TABLE + column, row)), 0),
        upper - fract(first),
        vec2<f32>(couple + env.probe_size.x * 0.5 * place.y, row) * texel * PROBE_REACH_TEXELS + vec2<f32>(0.0, reach_top) * texel,
        vec2<f32>(column, row) * texel * PROBE_LIGHT_TEXELS,
        place.x > 2.0 * couple + 0.5,
    );
}

// These three do as `probe_light` does with each of the eight, and have to stay as that is: what is held through its loop costs registers.
//
// How near it stands before the surface, and how much of a say it has by that. `probe` goes there from the surface: one behind it has
// none, and it comes out from there bit by bit, or a wall that leans would show an edge. Those right before a wall are a few
// centimetres off it, and have all of theirs.
fn probe_near_says(one: ProbeNear, probe: vec3<f32>, face: vec3<f32>) -> vec2<f32> {
    let between = 1.0 - abs(one.aside);
    let evenly = mix(between * (3.0 - 2.0 * between), vec3<f32>(1.0), saturate(one.state.w));
    let near = between.x * between.y * between.z * select(0.0, saturate(32.0 * dot(probe, face)), one.state.w > 0.0);
    return vec2<f32>(near, near * evenly.x * evenly.y * evenly.z * max(one.state.w, 0.0));
}

// How well it sees what lies `away` from it, by the measure by which it has its say in the picture, and how surely: at the edge of a
// thing a texel holds the thing and what lies beyond it, and what is asked for may be behind the nearer of the two.
// `probe_light` moves that border farther out on a surface that goes on flat. Here the narrow one is meant, although one counts as sure
// a little sooner by it: what is asked for may be another probe, and that lies on no surface.
fn probe_near_sees(one: ProbeNear, away: vec3<f32>, spacing: f32) -> vec2<f32> {
    let pair = textureSampleLevel(env_brdf_lut, env_sampler, one.reach_at + probe_inside(probe_fold(away), PROBE_REACH_TEXELS) * env.probe_flags.yz, 0.0);
    let nearness = select(pair.xy, pair.zw, one.second);
    let from_there = inverseSqrt(max(dot(away, away), 1.0e-4));
    let varies = max(nearness.y, nearness.x * nearness.x * 4.0e-4) + 1.0e-12;
    let past = max(nearness.x - from_there, 0.0);
    let sees = varies / (varies + past * past);
    let cubed = sees * sees * sees;
    let nearest = nearness.x + max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
    let hidden = PROBE_HIDDEN * min(1.0, 0.75 / spacing);
    let surely = 1.0 - smoothstep(hidden.x, hidden.y, max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there)));
    return vec2<f32>(cubed * saturate(cubed * cubed * 25.0), surely);
}

// Whether it is slim, by how it goes on to its two sides: it ends on both, or on one and there is a wall beside the other. Between two
// walls it may be the end of a corridor.
fn probe_is_slim(one: vec2<f32>, other: vec2<f32>) -> f32 {
    return (1.0 - one.x) * (1.0 - other.x + other.y) + (1.0 - other.x) * one.y;
}

// So many metres from the eye the rays for far places begin to end (`PROBE_FAR_ENDS` in light_far_view.wgsl). In a tunnel longer than
// that the light on the way has the last word again, or its end would have the sky's.
const PROBE_RAYS_END: f32 = 250.0;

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
    let inside = probe_inside(probe_fold(select(normal, probe_tilts_at, PROBE_PICTURE)), PROBE_LIGHT_TEXELS) - 0.5;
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
        // On the way to who looks it is asked for what the last level would have had to find, and not for what that one leaves where it ends:
        // out of a tunnel the way to a street lies in the dark. That is for rays (`takes` in light_picture.wgsl), as far as those go, but for a
        // texel's second surface (the one that isn't `shiny`), which seldom has any.
        let within = probe_within(select(level, env.probe_size.w - 1.0, on_way), position);
        let leaves = (1.0 - within) * select(0.0, saturate((PROBE_RAYS_END - length(back)) / 10.0), shiny && PROBE_FAR_RAYS);
        let there = select(select(within, 1.0, beyond) * total.share, total.share - leaves, on_way);
        // What the last level holds it was asked for already.
        if (there <= select(0.0, 0.004, on_way) || (PROBE_PICTURE && beyond && within >= 1.0)) {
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
        var lift = PROBE_LIFT;
        var goes = 0.0;
        if (PROBE_PICTURE && probe_goes > 0.0 && !beyond && !on_way) {
            goes = probe_goes;
            // No farther than the level's last probes: past those lie the first ones, from its other side.
            let low = env.probe_levels[u32(level)].xyz;
            let room = select(asks - low, low + env.probe_size.xyz - 1.0 - asks, face > vec3<f32>(0.0)) / max(abs(face), vec3<f32>(1.0e-4));
            lift = clamp(min(room.x, min(room.y, room.z)), PROBE_LIFT, mix(PROBE_LIFT, PROBE_LIFT_GOING, goes));
        }
        let at_surface = asks + face * lift;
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
        // Of the eight that stand before the surface, by how near each does: how much sees the place, how much of the row right
        // before the surface does, and all.
        var finds = vec3<f32>(0.0);
        // How bright what the eight say is, and how much of the light of a look that is brighter may stay so.
        var of_eight = vec2<f32>(0.0, 1.0);
        // How far nearer to who looks it asks, as a part of `back`.
        var ahead = 0.0;
        // The looks from nearer to who looks: in a picture first those of the eight around the place itself, the third only as far as the
        // two before it find nothing sure. From the lower edge of a shelf's compartment both of those still lie between the boards.
        let farther_out = select(16u, 40u, PROBE_PICTURE);
        for (var corner = 0u; corner < farther_out + 24u; corner++) {
            if (corner >= 8u && corner < 16u) {
                // One in the open that isn't sure has no say, but on a wall that stands in the open nobody has a roof and a
                // floor. Where none of the eight has and the rule took from one of them, they are asked once more without it:
                // else over a lit sign the looks from nearer to the eye alone draw a stain with a hard edge. They are asked again
                // too where one is indoors but nobody surely finds the place, and those outside lose their say by as much as the
                // one indoors counts: a closed hall at night would have black patches where the wall meets the roof. All pixels count alike:
                // a count that begins anew for one of them would take a register more. Till they have been asked again `share`
                // is what those indoors count less two, and the first of `again` how little the place was found.
                if (!PROBE_PICTURE) {
                    continue;
                }
                if (corner == 8u && (!on_way || turn == turns) && ((again.y > 0.0 && again.x < 0.99) || (again.x > 0.0 && plain < PROBE_FOUND))) {
                    share = again.x - 2.0;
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
                    again = vec2<f32>(1.0 - smoothstep(0.0, PROBE_FOUND, plain), 0.0);
                }
                if (share == 1.0) {
                    continue;
                }
            }
            let nearer = !PROBE_PLAIN && corner >= 16u;
            // One of the eight that sees a point on the way to who looks stands where that way is free, and its light is that of the place.
            let around_it = nearer && corner < farther_out;
            if (corner >= 16u && (corner & 7u) == 0u) {
                // One that isn't sure and is brighter than those that are wants to be checked, and all where
                // none is sure: in the picture a single pixel with the full sun shows, and a ray that ends
                // close under the roof of a shut room brings the day in.
                let doubts = doubtful.x - doubtful.y * select(1.0, PROBE_DOUBTFUL, PROBE_PICTURE) * certain.x / max(certain.y, 1.0e-20);
                if (PROBE_PICTURE && corner == 16u && far > 0.0 && !beyond && !on_way && weights > 1.0e-30) {
                    // The boards of a shelf hide a place from the probes right before the wall, and all of its light came from those a
                    // step farther out in the room: a compartment was lighter than the wall beside it. Where less than half of that row
                    // sees the place, one of the row counts after all as far as the probe right farther out surely sees both: all three are in
                    // one room. That holds for a whole row before the surface: beside a window half of it stands in the opening, and
                    // the other half, inside a shelf, has less light than the open wall. And only for probes more than a metre apart: closer
                    // by, enough of them see into a shelf.
                    let sizes = abs(face);
                    let axis = select(select(vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(0.0, 1.0, 0.0), sizes.y >= sizes.z), vec3<f32>(1.0, 0.0, 0.0), sizes.x >= max(sizes.y, sizes.z));
                    let bit = u32(dot(axis, vec3<f32>(1.0, 2.0, 4.0)) + 0.5);
                    let outer = select(0u, bit, dot(face, axis) > 0.0);
                    let spot = face * (off.x - lift) + back * off.y;
                    // The `finds` of the row see the place, all of them that stand before the surface are in z, and as much of the row could.
                    let could = abs(dot(axis, fract(first)) - select(0.0, 1.0, outer != 0u));
                    let none = far * saturate(1.0 - 2.0 * finds.y / max(finds.z, 1.0e-20)) * smoothstep(0.65, 0.95, finds.z / max(could, 1.0e-20));
                    if (none > 0.0) {
                        var matte = vec4<f32>(0.0);
                        var counts = 0.0;
                        for (var pair = 0u; pair < 8u; pair++) {
                            if ((pair & bit) != 0u) {
                                continue;
                            }
                            let one = probe_near(first, pair | (bit ^ outer), level);
                            let out = probe_near(first, pair | outer, level);
                            let stands = one.aside + one.state.xyz;
                            let out_stands = out.aside + out.state.xyz;
                            let says = probe_near_says(one, face * lift + stands, face).y * (1.0 - probe_near_sees(one, spot - stands, spacing).x);
                            if (says <= 0.0 || out.state.w <= 0.0) {
                                continue;
                            }
                            let weight = none * says * probe_near_sees(out, spot - out_stands, spacing).y * probe_near_sees(out, stands - out_stands, spacing).y;
                            matte += probe_lit(at_normal + one.light_at) * weight;
                            counts += weight;
                        }
                        let more = 1.0 + counts / weights;
                        // Which way the light leans is measured by the light: it grows with that.
                        tilts *= 1.0 + matte.g / max(total.matte.g, 1.0e-20);
                        total.matte += matte;
                        total.mirror *= more;
                        probe_sides *= more;
                        certain += vec2<f32>(dot(matte.rgb, vec3<f32>(50.0)), counts);
                        weights *= more;
                    }
                }
                if (corner == 16u) {
                    var seen = min(select(again.y, plain, !PROBE_PICTURE || share == 1.0) / PROBE_KNOWN, 1.0);
                    if (PROBE_PICTURE && !beyond && !on_way) {
                        // A place is found by no more than what those that see it count among the eight. Where the boards of a shelf hide
                        // it from all but one out in the room, it had the light out there as soon as that one was of the eight, right beside
                        // places lit from nearer to the eye: an upright edge in the middle of a compartment. But one right before the
                        // surface that sees the place knows its light, however little it counts. Far away the rule above is for that.
                        let shares = finds.xy / max(finds.z, 1.0e-20);
                        let hidden_by = (1.0 - far) * saturate(1.0 - 8.0 * shares.y) * smoothstep(vec2<f32>(0.5, 0.6), vec2<f32>(0.95, 1.0), vec2<f32>(1.0 - shares.x));
                        let less = seen * (1.0 - hidden_by.x);
                        let lighter = seen * (1.0 - min(hidden_by.x, hidden_by.y));
                        // It only takes light away: what few of them see lies hidden, and is no lighter than those few say. A look keeps
                        // its say all the same, or the darkest of them would have all of it. And as long as the one that sees the place has
                        // hardly joined the eight a look may bring more: else the edge would be back where that one is the darker.
                        of_eight = vec2<f32>(dot(total.matte.rgb, vec3<f32>(50.0)) / max(weights, 1.0e-30), (1.0 - lighter) * max(less, 1.0e-3) / max((1.0 - less) * max(lighter, 1.0e-3), 1.0e-6));
                        seen = less;
                    }
                    if (PROBE_PICTURE) {
                        // From here on `plain` is how well the level finds the place. One indoors before it does, however little
                        // it has to say: else the back wall of a shed, seen from outside, has the day on the way there.
                        plain = max(plain, select(share + 2.0, again.x, share == 1.0));
                    }
                    share = (1.0 - seen) * max((weights - sofar) / max(seen, 1.0e-3), PROBE_AGAIN_COUNTS);
                    if (PROBE_PICTURE) {
                        again = vec2<f32>(0.0);
                    }
                }
                if (PROBE_PICTURE && (corner == 32u || corner == farther_out)) {
                    last = saturate(1.0 - again.y / PROBE_AGAIN_ENOUGH);
                }
                if (corner == farther_out + 8u) {
                    // Farther out one before a window sees the way as well.
                    last *= 1.0 - far * goes_on * saturate(again.y / PROBE_AGAIN_ENOUGH);
                }
                if (corner == farther_out + 16u) {
                    last = saturate(1.0 - again.y / PROBE_AGAIN_ENOUGH);
                }
                if (PROBE_PICTURE) {
                    // As far as the looks before found the place nobody farther out is asked, and it is as open as if one had been.
                    // Those that found it count for that only by how long each has been one of the eight: where a row of probes
                    // stands in a crate, the slot beside it had a dark streak along that row.
                    clear = max(clear, 1.0 - last);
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
                let look = corner - select(farther_out, 16u, around_it);
                let steps = select(select(PROBE_AGAIN_AT.z, PROBE_AGAIN_AT.y, look == 8u), PROBE_AGAIN_AT.x, look == 0u);
                let farther = select(mix(steps, min(steps, PROBE_AGAIN_METRES / spacing), far * goes_on), steps, level + 1.0 >= env.probe_size.w);
                ahead = min(farther, long * 0.9) / (long * spacing);
                if (!around_it) {
                    let from_there = asks + back * ahead;
                    first = probe_slot(floor(from_there)) + fract(from_there);
                }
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
            let close = between.x * between.y * between.z;
            // For one that sees the point on the way to who looks it matters more that it does than how near it stands.
            let near = select(close, sqrt(close), around_it);
            let corner_at = vec2<f32>(column, row) * light_step;
            if (!nearer && !beyond) {
                known += near * select(0.0, 1.0, state.w != 0.0);
            }
            // From the surface to the probe. One behind the surface has light from
            // in front of it that the surface itself keeps away: it counts where
            // no other does. In the air nothing is behind anything, nor on the way to who looks. Nor is it behind a wall where
            // the last level ends: none stands there, and a row of probes that place goes past would be silent all at once. A
            // floor lies as high there as it does farther off.
            let probe = select(face, vec3<f32>(0.0), nearer && !around_it) * lift + aside + state.xyz;
            let ahead_of = select(dot(probe, face), 1.0, (nearer && !around_it) || on_way || (beyond && abs(face.y) < 0.5));
            // For who is on their way one behind it counts as well, by what it sees and no more: what follows for one before it doesn't hold.
            let before = mix(ahead_of, 1.0, goes);
            if (state.w <= 0.0 || before <= -PROBE_BESIDE) {
                continue;
            }

            // How likely the probe sees the point, from how far it sees that way
            // and how much that varies (Donnelly and Lauritzen 2006, Majercik and
            // others 2019).
            let away = select(select(face * off.x + back * off.y, vec3<f32>(0.0), nearer), back * ahead, around_it) - probe;
            // Two probes share a texel of distances.
            let couple = floor(place.x * 0.5);
            let second = place.x > 2.0 * couple + 0.5;
            let reach_at = vec2<f32>(couple + env.probe_size.x * 0.5 * place.y, row) * reach_step + vec2<f32>(0.0, reach_top) * texel;
            let pair = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(away), PROBE_REACH_TEXELS) * texel, 0.0);
            let nearness = select(pair.xy, pair.zw, second);
            let from_there = inverseSqrt(max(dot(away, away), 1.0e-4));
            let past = max(nearness.x - from_there, 0.0);
            let varies = max(nearness.y, nearness.x * nearness.x * 4.0e-4) + 1.0e-12;
            var sees = varies / (varies + past * past);
            // Where one texel of its distances lies wholly on a window's sill, and the next holds the night outside as well, the wall under
            // it had dark drips. So a place on a wall is seen after all where the same wall is to both sides of it, a texel away or two.
            if (PROBE_PICTURE && !nearer && !beyond && !on_way && spacing < PROBE_SHADED_SPACING && abs(face.y) < 0.5 && ahead_of > 0.0 && sees > 0.02 && sees < 0.98) {
                let along = vec3<f32>(face.z, 0.0, -face.x);
                let one = along * (0.21 * dot(away, away) / max(abs(dot(away, face)) * length(along), 1.0e-4));
                let left = max(probe_sees_there(reach_at, second, away - one), probe_sees_there(reach_at, second, away - 2.0 * one));
                let right = max(probe_sees_there(reach_at, second, away + one), probe_sees_there(reach_at, second, away + 2.0 * one));
                sees = max(sees, min(left, right) * saturate(2.5 - 5.0 * abs(face.y)));
            }
            // A metre apart one probe over a desk and one under it are all there is before the wall behind it. To the one above a window's sill
            // and the night over that are as far off as the wall they hide, and the one below has the desk's edge in the same texel as the wall:
            // the first had all the say, and under the sill lay a ragged pale patch. Where the one above has two things there and the wall alone
            // neither a texel higher nor lower, and the one below does have it a texel lower, that one sees the place as well.
            var after_all = 0.0;
            if (PROBE_APART && spacing < PROBE_APART_SPACING && !nearer && !beyond && !on_way && upper.y < 0.5 && away.y > 0.0 && abs(face.y) < 0.5 && ahead_of > 0.0 && sees < 0.98) {
                after_all = saturate(2.5 - 5.0 * abs(face.y)) * saturate(8.0 * away.y) * smoothstep(0.0, 0.6, probe_has_there(reach_at, second, away).x * probe_has_there(reach_at, second, away - probe_texel_up(away)).y);
                if (after_all > 0.0) {
                    let over = select(place.y + 1.0, 0.0, place.y + 1.5 >= env.probe_size.y);
                    let over_state = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(PROBE_TABLE + place.x + env.probe_size.x * over, row)), 0);
                    let over_reach = vec2<f32>(couple + env.probe_size.x * 0.5 * over, row) * reach_step + vec2<f32>(0.0, reach_top) * texel;
                    let down = away - vec3<f32>(0.0, 1.0, 0.0) + state.xyz - over_state.xyz;
                    let alone = max(probe_has_there(over_reach, second, down + probe_texel_up(down)).y, probe_has_there(over_reach, second, down - probe_texel_up(down)).y);
                    after_all *= smoothstep(0.0, 0.8, probe_has_there(over_reach, second, down).x * (1.0 - alone)) * saturate(over_state.w);
                }
                // Its say goes by the third power of this, and shall grow evenly.
                sees = max(sees, pow(max(after_all, 1.0e-6), 1.0 / 3.0));
            }
            // How much one behind it counts goes over so that the light does so evenly, for who stops and who sets off. At first it is next to
            // nothing: farther than `PROBE_BESIDE` behind it is left out at once.
            let faces = mix(saturate(ahead_of / PROBE_LIFT), 1.0, goes * goes);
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
            let shown = max(1.0 - smoothstep(hidden.x, hidden.y, behind), after_all);
            // At the edge of a thing a texel holds the thing and what lies beyond it: the
            // surface may be behind the nearer of the two.
            let apart = max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
            let split = smoothstep(PROBE_EDGES.x, PROBE_EDGES.y, sqrt(varies) / max(nearness.x, 1.0e-6) * max(spacing / PROBE_WIDEST.x, 1.0));
            let edge = far * goes_on * split;
            // How far something stands before the place on the whole, and not only at the edge of what a texel holds.
            let stood = saturate(4.0 * past / max(apart, 1.0e-12));
            let nearest = nearness.x + apart * (1.0 + edge);
            let at_most = max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there));
            let surely = 1.0 - smoothstep(hidden.x, hidden.y, at_most);
            // How much of its say one loses that doesn't surely see the place.
            let missing = select(0.0, again.x, share < 0.0);
            let strict = select(select(warily * max(mix(0.98 * stood, split, goes_on), missing), warily, on_way), far * mix(0.98, 1.0, goes_on), nearer) * select(1.0, share + 2.0, share < 0.0);
            var roof = 0.0;
            var indoors = 0.0;
            if (beyond || (PROBE_PICTURE && warily > 0.0 && !nearer && !on_way)) {
                let up = probe_lit((vec2<f32>(0.5 * PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top)) * texel + corner_at).w;
                roof = saturate(2.0 - up / PROBE_ROOFED);
                if (PROBE_PICTURE && warily > 0.0) {
                    // Straight down is in the corner of what is folded.
                    let down = probe_lit((vec2<f32>(PROBE_LIGHT_TEXELS - 0.5) + vec2<f32>(0.0, light_top)) * texel + corner_at).w;
                    indoors = min(roof, saturate(2.0 - down / PROBE_ROOFED));
                }
            }
            // For a place in the air before it only those count that surely see that: nothing there fills a texel.
            // Whether one finds the place it says with the wide border, however narrow the surface is: at the foot of a door's
            // frame the wall in between is as near to it as a window's edge is to the window's side. How much light it brings
            // goes by the narrow one there, for the side of a window is often lit by one that isn't sure.
            let widest = nearness.x + apart * (1.0 + select(edge, far * split, PROBE_PICTURE && !beyond));
            let at_least = max(widest - from_there, 0.0) / (from_there * max(widest, from_there));
            let holds = max(max(saturate(4.0 - 4.0 * smoothstep(hidden.x, hidden.y, at_least)), indoors), after_all);
            let believed = 1.0 - (1.0 - holds) * strict;
            let past_it = select(edge * (1.0 - saturate(4.0 * surely) * smoothstep(PROBE_PAST.x, PROBE_PAST.y, nearness.x / from_there)), 0.0, nearer || beyond);
            // One squeezed into a gap knows the gap, and the floor beside it less well.
            let known_well = plainly * shown * mix(PROBE_SQUEEZED, 1.0, smoothstep(0.5, 1.0, state.w));
            // Only who surely sees the place, or stands indoors, finds it for the level, however narrow it is.
            plain = max(plain, known_well * mix(1.0, holds, warily));
            if (PROBE_PICTURE && !nearer) {
                // Nobody is asked nearer yet: till then this holds whether one is indoors, and what the rule took. Behind the
                // surface one is in another room, and it counts from the first bit it has a say: else a thin wall leaks. The
                // second time it holds how well the place is seen without the rule.
                let before_it = 64.0 * min(ahead_of, min(min(between.x, between.y), between.z));
                again = max(again, select(vec2<f32>(0.0, known_well * believed), vec2<f32>(indoors * saturate(before_it), (1.0 - believed) * select(goes_on, 1.0, on_way)), corner < 8u));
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
                clear = max(clear, select(plainly * last * PROBE_UNSHADED, mix(1.0, plainly, last), PROBE_PICTURE));
                // One in the gap itself knows how dark it is there.
                let whole_way = probe + back * select(ahead, 0.0, around_it);
                let high = dot(whole_way, face) * inverseSqrt(max(dot(whole_way, whole_way), 1.0e-6));
                comes = mix(PROBE_AGAIN_LEAST, 1.0, max(smoothstep(PROBE_LOW.x, PROBE_LOW.y, high), 1.0 - state.w));
            }
            var weight = sees * sees * sees;
            // A little of the light behind a wall can be more than all there is here.
            weight *= saturate(weight * weight * 25.0);
            if (PROBE_PICTURE && corner < 8u) {
                // The row right before the surface is the nearer one of the two along the axis it faces most.
                let sizes = abs(face);
                let axis = select(select(vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(0.0, 1.0, 0.0), sizes.y >= sizes.z), vec3<f32>(1.0, 0.0, 0.0), sizes.x >= max(sizes.y, sizes.z));
                let says = close * saturate(32.0 * dot(probe, face));
                // Where they stand more than a metre apart only that row is asked for (`far` is 0 or 1).
                let in_row = select(0.0, 1.0, dot(vec3<f32>(upper) - 0.5, axis) * dot(face, axis) < 0.0);
                finds += says * vec3<f32>(weight, weight * in_row, select(1.0, in_row, far > 0.0));
            }
            weight *= faces;
            // How much of a say it has but for how bright it is, and what that counts for: worked out before what follows, for the parts of
            // it held through that would take three times the registers.
            // For a ray one that isn't sure is one of these, however well it seems to see: in the corner of two
            // walls no probe is, and the one outdoors would have all the say.
            weight *= select(saturate(4.0 * surely), believed, PROBE_PICTURE);
            let sure = saturate(weight * 20.0) * shown;
            weight = max(weight, 1.0e-6 * joins * around * around * select(1.0, believed, PROBE_PICTURE && (share < 0.0 || nearer || on_way))) * (near + 1.0e-4 * joins) * select(there, 1.0, PROBE_PICTURE) * state.w;
            // The last look has a say where the ones before have almost none.
            weight *= select(select(1.0, last, corner >= select(24u, 32u, PROBE_PICTURE)), 0.02 * last, corner >= farther_out + 16u);
            // What the last level says past its end as well: that would have all the say where the level gives way to it.
            let off_plane = before * spacing;
            weight *= select(1.0 / (1.0 + farthest * goes_on * off_plane * off_plane), 1.0, nearer);
            // One that is three quarters sure is none to measure others by: a tenth of the sun is more
            // than all that is in a dark room. Where there is no other, as behind a pipe, a ray asks
            // those that are more than half sure, or it would believe whoever has the day.
            let has_roof = select(1.0, roof, beyond);
            let measured = (1.0 - past_it) * max(saturate(4.0 * surely - 3.0), select(PROBE_HALF_SURE * saturate(4.0 * surely - 2.0), 0.0, PROBE_PICTURE));
            let measure = measured * has_roof;
            // It is heard as one that is sure even where it has next to no say. However little one that isn't
            // sure counts, it may bring as much light as those that are: else there is none where few are.
            let even = evenly.x * evenly.y * evenly.z * has_roof;
            let doubt = even * select(1.0 - measured, 0.0, nearer);
            // The farther off the place may be the less of it, down to as much as the sure ones have.
            let brings = select(1.0, max((1.0 - past_it) * hidden.y * hidden.y / (hidden.y * hidden.y + at_most * at_most), 1.0 / PROBE_DOUBTFUL), PROBE_PICTURE);
            // Past the end only as far as the probe has a roof over it, and `known` is what they would count for without. One
            // without that may stand outdoors before a hall, and brings the sky no farther than it surely sees. Such a one has no table
            // over it, and its share waits where else it says how little a probe can tell for one.
            var unsure = select(0.0, mix(1.0, mix(roof, 1.0, surely), far * goes_on), beyond);
            var light = probe_lit(at_normal + corner_at);
            let stands = probe + back * select(ahead, 0.0, around_it);
            if (PROBE_PICTURE) {
                // Right before a wall in the sun a probe has that wall's light, all of it. A door's leaf
                // beside it, a few times as far off, sees the end of the wall and the way out.
                let looks = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(normal), PROBE_REACH_TEXELS) * texel, 0.0);
                let near_it = select(looks.x, looks.z, second);
                let times = near_it * length(stands);
                var turned = smoothstep(PROBE_TURNS.x, PROBE_TURNS.y, times);
                if (turned > 0.0) {
                    let right_before = normal / near_it;
                    let aside_by = PROBE_SLIM.x * max(1.0 / near_it + dot(stands, normal), 0.0);
                    let one = aside_by * normalize(cross(normal, select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), abs(normal.y) > 0.75)));
                    let other = cross(normal, one);
                    let ends_one = probe_is_slim(probe_goes_on_there(reach_at, second, right_before + one), probe_goes_on_there(reach_at, second, right_before - one));
                    let ends_other = probe_is_slim(probe_goes_on_there(reach_at, second, right_before + other), probe_goes_on_there(reach_at, second, right_before - other));
                    turned *= 1.0 - max(ends_one, ends_other);
                }
                if (turned > 0.0) {
                    let towards = probe_towards(stands, normal, near_it);
                    let lies = probe_inside(probe_fold(towards), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below());
                    let from_place = probe_lit(lies * texel + corner_at);
                    let from_probe = probe_lit(at_normal + vec2<f32>(0.0, probe_shine_below()) * texel + corner_at);
                    // The rest of what the probe has lights the place too, as what comes in at a shelf's open front does from right under its next
                    // board. But as the place has it, tilted to the side it lies on: the floor under a sofa's edge sees little of a fire on the
                    // other side. A narrow cone may have more than its part of the whole, so it never goes past either of the two.
                    let leans = probe_inside(probe_fold(towards + normal * (near_it * max(dot(stands, normal), 0.0))), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top);
                    let rest = probe_lit(leans * texel + corner_at) - from_probe;
                    // Where what the probe is right before ends short of the place, the cone sees what lies behind that: a far wall in the light made
                    // round patches on the floor before a shelf, and beside a bed's headboard. There it only takes light away.
                    let goes_on = probe_goes_on_there(reach_at, second, towards / near_it).x;
                    let most = max(light, mix(light, from_place, goes_on));
                    light = mix(light, clamp(from_place + rest, min(light, from_place), most), turned);
                }
            }
            if (PROBE_PICTURE && spacing < PROBE_SHADED_SPACING && !beyond && !on_way && weight > 3.0e-3 * state.w) {
                // The highest ones of a level have none above.
                let band = env.probe_bands[u32(level)];
                // How much of the lamp it is that the one above sees and this one doesn't: less with each question, the cheap ones first.
                var from_lamp = saturate(env.probe_size.y * 0.5 - PROBE_EDGE - PROBE_SWAY.y * band.w - (position.y - band.y) / spacing - stands.y);
                let up = select(1.0, -place.y, place.y + 1.5 >= env.probe_size.y) * env.probe_size.x;
                let over_at = corner_at + vec2<f32>(up, 0.0) * light_step;
                let lit = probe_lit(at_normal + over_at);
                from_lamp *= smoothstep(PROBE_SHADED.x, PROBE_SHADED.y, dot(lit.rgb, vec3<f32>(1.0)) / max(dot(light.rgb, vec3<f32>(1.0)), 1.0e-20));
                if (from_lamp > 0.0) {
                    // Which way the lamp is from there, sought from halfway up: it hangs over both, and level with the ground the map of light has its
                    // fold, where no side has more. The light in narrow cones leans that way more than all of it does.
                    let cones = vec2<f32>(0.0, light_top + probe_shine_below()) * texel + over_at;
                    var its_way = probe_climbs(normalize(face + vec3<f32>(0.0, 0.5, 0.0)), vec2<f32>(0.0, light_top) * texel + over_at, 1.0);
                    its_way = probe_climbs(its_way, cones, PROBE_SHINE_CONE);
                    its_way = probe_climbs(its_way, cones, PROBE_SHINE_CONE);
                    // And how far off. All of these are from the place, in steps. Only a lamp that hangs over both.
                    let over_state = textureLoad(env_brdf_lut, vec2<i32>(over_at / light_step + vec2<f32>(PROBE_TABLE + 0.5, 0.5)), 0);
                    let over_reach = reach_at + vec2<f32>(0.5 * up, 0.0) * reach_step;
                    let ends = textureSampleLevel(env_brdf_lut, env_sampler, over_reach + probe_inside(probe_fold(its_way), PROBE_REACH_TEXELS) * texel, 0.0);
                    from_lamp *= smoothstep(0.2, 0.4, its_way.y) * select(0.0, 1.0, over_state.w > 0.0);
                    its_way /= max(select(ends.x, ends.z, second), 1.0e-3);
                    from_lamp *= 1.0 - smoothstep(PROBE_LAMP_STEPS.x, PROBE_LAMP_STEPS.y, length(its_way));
                    // What the one in the shade is right before on the way there is the table's top, and that lies level.
                    let lamp = stands + vec3<f32>(0.0, 1.0, 0.0) + over_state.xyz - state.xyz + its_way;
                    let there = lamp - stands;
                    let stops = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(there), PROBE_REACH_TEXELS) * texel, 0.0);
                    // As a part of the way to the lamp. Only as long as what makes the shade is close over the one in it.
                    let near_by = 1.0 / (max(select(stops.x, stops.z, second), 1.0e-3) * max(length(there), 1.0e-6));
                    from_lamp *= (1.0 - smoothstep(1.5, 2.5, near_by * length(there))) * (1.0 - smoothstep(0.5, 0.8, near_by));
                    if (from_lamp > 0.0) {
                        let height = stands.y + there.y * near_by;
                        let through = saturate(height / max(lamp.y, 1.0e-3));
                        // Where the way from the place to the lamp comes through that height the one above has to see past it. None does
                        // through a floor or a roof: a dark room under a lit one stays dark to the last bit.
                        // Before a wall it can't where a window's sill hangs over the gap behind the table. What comes down that gap comes in under the
                        // sill, so it only has to see the way a little before it comes to the wall. There is a gap where the one below sees the wall
                        // over the table's top, and that the higher up the farther below the top it stands: right over it a ceiling would seem to have one too.
                        // Over that top itself nothing of the table is in the way, and nobody asks.
                        let out_by = PROBE_SHADED_OUT / (spacing * max(length(lamp), 1.0e-3));
                        var gap = select(0.0, saturate(2.5 - 5.0 * abs(face.y)) * saturate(3.0 - 3.0 * through / out_by), spacing < PROBE_GAP_SPACING);
                        if (gap > 0.0) {
                            // Not where the one above stands in another room: over a board close under a ceiling it has that room's floor below it, higher than
                            // the board, and a lamp there lit the dark room. Straight down is the middle of the last texel of its map.
                            let below = textureSampleLevel(env_brdf_lut, env_sampler, over_reach + (PROBE_REACH_TEXELS - 0.5) * texel, 0.0);
                            gap *= 1.0 - smoothstep(0.1, 0.16, lamp.y - its_way.y - 1.0 / max(select(below.x, below.z, second), 1.0e-3) - height);
                        }
                        if (gap > 0.0) {
                            let right_over = vec3<f32>(0.0, max(height, 0.0) + max(0.1, 0.35 * (max(height, 0.0) - stands.y)), 0.0) - stands;
                            let looks = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(right_over), PROBE_REACH_TEXELS) * texel, 0.0);
                            gap *= select(1.0, 1.0 - smoothstep(1.05, 1.25, select(looks.x, looks.z, second) * length(right_over)), height > 0.0);
                            // And there it sees light. Over a board close under a ceiling, or a cupboard, it sees none in a dark room, however thin that ceiling is:
                            // then the one above stands in another room, and a lamp there would light this one.
                            let sees_lit = probe_lit((probe_inside(probe_fold(right_over), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below())) * texel + corner_at);
                            gap *= smoothstep(PROBE_GAP_LIT.x, PROBE_GAP_LIT.y, dot(sees_lit.rgb, vec3<f32>(1.0)) / max(dot(lit.rgb, vec3<f32>(1.0)), 1.0e-20));
                        }
                        let from_over = lamp * (max(through, min(out_by, 1.0) * gap) - 1.0) + its_way - vec3<f32>(0.0, 0.08, 0.0);
                        let seen = textureSampleLevel(env_brdf_lut, env_sampler, over_reach + probe_inside(probe_fold(from_over), PROBE_REACH_TEXELS) * texel, 0.0);
                        let met = select(seen.xy, seen.zw, second);
                        from_lamp *= smoothstep(0.93, 1.0, 1.0 / max((met.x + 0.5 * sqrt(max(met.y, 0.0))) * length(from_over), 1.0e-3));
                        if (from_lamp > 0.0) {
                            // Unless it is the side of a box, which goes on over that: there it is as near as well where one looks a third as steeply, and
                            // under a top there is nothing, but for a leg. That is slim: of three places beside each other it is at one at most.
                            let side = vec3<f32>(there.x, 0.33 * there.y, there.z) * near_by;
                            let along = 0.25 * normalize(vec3<f32>(there.z, 0.0, -there.x) + vec3<f32>(1.0e-6, 0.0, 0.0));
                            from_lamp *= 1.0 - smoothstep(1.2, 1.8, probe_goes_on_there(reach_at, second, side).x + probe_goes_on_there(reach_at, second, side + along).x + probe_goes_on_there(reach_at, second, side - along).x);
                            // And the one below has to see no top there.
                            let from_under = lamp * through - stands;
                            let held = textureSampleLevel(env_brdf_lut, env_sampler, reach_at + probe_inside(probe_fold(from_under), PROBE_REACH_TEXELS) * texel, 0.0);
                            let holds_it = select(held.xy, held.zw, second);
                            let times = holds_it.x * length(from_under);
                            let above = smoothstep(0.0, 0.1, height);
                            // In such a gap what ends its look there is the wall behind, as long as it is no nearer than that.
                            let to_wall = times * dot(stands, face) / max(-dot(from_under, face), 1.0e-3);
                            let ends_there = mix(smoothstep(0.6, 1.0, times), smoothstep(1.1, 1.5, to_wall), gap);
                            let hides = above * ends_there * (1.0 - smoothstep(0.4, 0.7, sqrt(max(holds_it.y, 0.0)) / max(holds_it.x, 1.0e-6)));
                            // By how far off the lamp is from the place, and how much that faces it.
                            let farther = min(dot(its_way, its_way) / max(dot(lamp, lamp), 1.0e-6), 1.0) * min(max(dot(normal, lamp), 0.0) * inverseSqrt(max(dot(lamp, lamp), 1.0e-12)) / max(dot(normal, its_way) * inverseSqrt(max(dot(its_way, its_way), 1.0e-12)), 0.1), 1.0);
                            light += max(lit - light, vec4<f32>(0.0)) * (from_lamp * (1.0 - hides) * farther);
                            // A leg of the table right before it is in the way of what it sees there: then it can't tell, and the others do.
                            unsure = from_lamp * above * smoothstep(1.2, 1.8, times);
                        }
                    }
                }
            }
            // And where none sees the surface well, those with the most light are the
            // most likely to stand behind that wall. So is one that sees past the edge
            // of a roof, and by how far what it sees varies might see what is under it.
            let bright = dot(light.rgb, vec3<f32>(50.0));
            weight *= mix(1.0 / (1.0 + bright * bright), 1.0, sure);
            if (beyond) {
                known += weight * unsure;
                unsure = 0.0;
            }
            let says = vec2<f32>(bright, 1.0) * weight;
            certain += says * select(measure, 0.0, nearer);
            again += says * select(0.0, measure, nearer);
            doubtful += says * vec2<f32>(1.0, brings) * doubt;
            looked_past += says.y * even * past_it;
            weight *= even * select(1.0, share, nearer) * (1.0 - 0.98 * unsure);
            // How much of its light a look keeps, and of the way that leans, or a normal map would have bumps too strong there.
            var kept = 1.0;
            if (PROBE_PICTURE && nearer) {
                kept = mix(min(of_eight.x / max(bright, 1.0e-20), 1.0), 1.0, min(of_eight.y, 1.0));
                light *= kept;
            }
            total.matte += light * (weight * comes);
            if (PROBE_TOLD) {
                let chance = bright * weight * comes / max(dot(total.matte.rgb, vec3<f32>(50.0)), 1.0e-30);
                if (probe_teller_pick < chance) {
                    probe_teller_pick /= chance;
                    let in_table = corner_at / light_step;
                    probe_teller = select(0u, u32(in_table.x + env.probe_size.x * env.probe_size.y * in_table.y + 1.5), far > 0.0 && !beyond);
                } else {
                    probe_teller_pick = (probe_teller_pick - chance) / max(1.0 - chance, 1.0e-6);
                }
            }
            if (PROBE_PICTURE) {
                let four = textureGather(1, env_brdf_lut, env_sampler, (least + 1.0 + vec2<f32>(0.0, light_top)) * texel + corner_at);
                tilts += vec2<f32>(four.y - four.w, four.z - four.x) * (weight * comes * kept);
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
                        let aside_to = probe_towards(stands, probe_side_way(side), ended);
                        let lit = probe_lit((probe_inside(probe_fold(aside_to), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, light_top + probe_shine_below())) * texel + corner_at);
                        // By a mask: a card's driver may lose a lane that is written by a running number.
                        probe_sides += select(vec4<f32>(0.0), vec4<f32>(1.0), vec4<i32>(side) == vec4<i32>(0, 1, 2, 3)) * (dot(lit.rgb, vec3<f32>(0.3, 0.6, 0.1)) * weight * comes);
                    }
                }
            }
            weights += weight;
        }
        // ⚠ By what is written here `clear` is never none where anything has a weight: whatever counts makes it more in the same round. The question stays all
        // the same, for a graphics card did lose it. While other programs used the card an Apple M5 took it for none for the thirty-two texels it asks
        // for side by side, in one picture of two hundred, and those were black in it: up to four dark dots in a room where nothing moved. Such a place asks
        // once more, with all looks.
        // Since this line is here that card has lost none: it goes by the shape of the whole shader, so this is the net for the next change to it.
        if (PROBE_PLAIN && (probe_asks_on || (weights > 0.0 && clear <= 0.0))) {
            probe_asks_on = true;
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
            // ⚠ What the finest leaves only because it ends there the next one says as loudly as it does. Its probes count up to nine times as much: of a
            // share that grew evenly the first twentieth took over a quarter of the light, and the wall beside a sofa went dark at a stroke.
            let ends = select(0.0, saturate((1.0 - probe_within(0.0, position)) / max(place.z, 1.0e-4)), turn == 1.0);
            let claim = mix(PROBE_LEVEL_HEARD.y, 1.0, ends) * surest * saturate(heard * PROBE_LEVEL_HEARD.x / PROBE_LEVEL_HEARD.z);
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
        // In next to no light it has no end, and sixteen texels share it: times no light it would spoil them all.
        probe_tilts = clamp(tilts / max(total.matte.g, 1.0e-20), vec2<f32>(-100.0), vec2<f32>(100.0));
    }
    let reached = total.seen * saturate(1.0 - too_much) / max(weights, 1.0e-20);
    total.seen /= max(1.0 - total.share, 1.0e-4);
    total.matte *= reached;
    total.mirror *= reached;
    probe_sides *= reached;
    return total;
}

// ─── What the air asks ─────────────────────────────────────────────────────

// How much of the eight has to see a place surely for `probe_arrives` to go by them: from the first on, wholly from the second.
const PROBE_ARRIVES_SURELY: vec2<f32> = vec2<f32>(0.05, 0.2);

// What the probes of one level have to say of the light that gets to a place (`probe_arrives`).
struct ProbeArrives {
    // In x how bright the light from everywhere around is, in y how much the probes count beside which that is meant, and in z how much of the
    // eight has learned anything.
    around: vec4<f32>,
    // How much of each lamp's light gets there, by the lamp's number, four at a time, and first that of the suns: 1 where nothing throws a shadow on
    // what is around the place, 0 in a room that none of it comes into, whatever colour the things there have. ⚠ No array: FXC, which compiles this
    // on Direct3D 12, can't write into one of a struct by a running number (`probe_picks`).
    lamps_0: vec4<f32>,
    lamps_4: vec4<f32>,
    lamps_8: vec4<f32>,
};

const_assert LAMP_NUMBERS == 12u;

// What the eight probes of `level` around `position` say of the light from everywhere. For a place at a surface: a probe that sees past the edge of a
// house may stand behind its wall and hardly counts beside those that surely see the place (`probe_light` has the same rule). No probe counts for a
// brighter light than `most`, and with none nobody asks how bright it is; more than a metre apart they do, or one in the dark house would darken a
// whole figure in its doorway. The lamps have `fours` times four numbers.
fn probe_arrives(level: f32, position: vec3<f32>, most: f32, fours: f32) -> ProbeArrives {
    var out = ProbeArrives();
    let texel = env.probe_flags.yz;
    let reach_step = texel * PROBE_REACH_TEXELS;
    let reach_top = probe_light_top() + 2.0 * probe_shine_below();
    let across = env.probe_size.x * env.probe_size.y;
    let means = PROBE_TABLE + across;
    let spacing = env.probe_levels[0].w * exp2(level);
    let apart = max(spacing, 1.0);
    let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT);
    let first = probe_slot(floor(asks)) + fract(asks);
    for (var corner = 0u; corner < 8u; corner++) {
        let upper = vec3<f32>((vec3<u32>(corner) >> vec3<u32>(0u, 1u, 2u)) & vec3<u32>(1u));
        let after = floor(first) + upper;
        let place = select(after, vec3<f32>(0.0), after + 0.5 >= env.probe_size.xyz);
        let column = place.x + env.probe_size.x * place.y;
        let row = place.z + env.probe_size.z * level;
        let state = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(PROBE_TABLE + column, row)), 0);
        let aside = upper - fract(first);
        // As even at a probe as between two: on a round surface a bend shows as a ring.
        let straight = 1.0 - abs(aside);
        let between = straight * straight * (3.0 - 2.0 * straight);
        let near = between.x * between.y * between.z;
        out.around.z += near * select(0.0, 1.0, state.w != 0.0);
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
        let nearest = nearness.x + max(sqrt(varies), varies / max(nearness.x, 1.0e-6));
        let hidden = PROBE_HIDDEN * min(1.0, 0.75 / spacing);
        let surely = 1.0 - smoothstep(hidden.x, hidden.y, max(nearest - from_there, 0.0) / (from_there * max(nearest, from_there)));
        // Where none surely sees the place, those that see it best say it.
        let weight = near * (smoothstep(0.05, 0.5, sees) * surely + 1.0e-3 * sqrt(sees) + 1.0e-7);
        out.around.y += weight;
        if (most > 0.0) {
            let mean = textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(means + column, row)), 0).rgb;
            out.around.x += min(dot(max(mean, vec3<f32>(0.0)), vec3<f32>(0.2126, 0.7152, 0.0722)), most * apart * apart) * weight;
        }
        if (fours > 0.5) {
            out.lamps_0 += textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(means + across * 1.0 + column, row)), 0) * weight;
        }
        if (fours > 1.5) {
            out.lamps_4 += textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(means + across * 2.0 + column, row)), 0) * weight;
        }
        if (fours > 2.5) {
            out.lamps_8 += textureLoad(env_brdf_lut, vec2<i32>(vec2<f32>(means + across * 3.0 + column, row)), 0) * weight;
        }
    }
    return out;
}

// ─── What a toon surface asks ──────────────────────────────────────────────

// The largest number that `pack2x16float` takes, with something to spare.
const HALF_MOST: f32 = 65000.0;
// The second thing that tells a toon surface that a light gets round to it: the share of its light that gets round to what lies around. The first is
// `TOON_AROUND` in pbr.wgsl. For a lamp this one alone: close to it, over dark ground, the first is next to nothing, and behind a house beside lit
// ground it is enough to tint one side of a figure. None of its shadow side up to the
// first number; beside an open door with a lamp outside it is a quarter at most, right above it a little less than that. All of it from the
// second on close to the lamp, where a figure's own shadow lies around it and leaves it half and more, and from the third on farther away
// (`TOON_CLOSE`): in a room with a wide door the share is about half everywhere, and with the short way dark clouds lay on its walls.
const TOON_ARRIVES: vec3<f32> = vec3<f32>(0.36, 0.5, 0.7);
// So many metres from a lamp are close, and so many are not.
const TOON_CLOSE: vec2<f32> = vec2<f32>(1.0, 3.0);
// Where no probe surely sees the place, as between the slats of a blind, the share is a guess, and the way from none to all of it so much longer at
// both ends: else the tone broke off there along a ragged edge.
const TOON_UNSURE: f32 = 0.18;
// The sun is as bright in a shadow as beside it, so the light around tells enough by day, and its share says something under a black sky alone.
const TOON_SUN_ARRIVES: f32 = 0.5;
// So many metres off a surface's plane, along the way the camera looks, may be what the picture of toon surfaces' shares (`cs_probe_toon`) shows as the
// same one. They change over half a metre and more, but not from one side of a wall to the other.
const TOON_BESIDE: f32 = 0.08;
// So far before the surface it asks, in metres,
const TOON_ASKS_BEFORE: f32 = 0.1;
// and so far towards the eye, where nothing is in the way: where a wall meets the ceiling a probe behind them seems to see the place itself.
const TOON_ASKS_TOWARD: f32 = 0.3;

// What the probes say of the place that a pixel of a toon surface shows (`toon_ask`).
struct ToonTold {
    // How far the share of each lamp's light that gets round to there is on the long way from none of the tone to all of it (`TOON_ARRIVES`, first to
    // third), by the lamp's number, four at a time, and first that of the suns.
    lamps_0: vec4<f32>,
    lamps_4: vec4<f32>,
    lamps_8: vec4<f32>,
    // The light from everywhere around; how much of that the surface's own light has to tell; and how much nobody can.
    around: vec3<f32>,
};

// The more `unsure`, the longer the way is, at both ends.
fn toon_ways(shares: vec4<f32>, unsure: f32) -> vec4<f32> {
    let wider = unsure * TOON_UNSURE;
    return saturate((shares - TOON_ARRIVES.x + wider) / (TOON_ARRIVES.z - TOON_ARRIVES.x + 2.0 * wider));
}

// For the surface at `position` with `normal`, `eye` away from who looks: somewhat before it and nearer to the eye, where nothing is in the way.
fn toon_ask(position: vec3<f32>, normal: vec3<f32>, eye: vec3<f32>) -> ToonTold {
    let place = position + normal * TOON_ASKS_BEFORE + normalize(eye) * TOON_ASKS_TOWARD;
    var level = 0.0;
    // Not `<= 0.0`: FXC may drop that question of a number held to 0 and 1 (docs/RENDERING.md), and far off nobody could tell.
    while (level < env.probe_size.w - 1.0 && probe_within(level, place) < 1.0e-4) {
        level += 1.0;
    }
    // How bright it is around; how much of it the probes can't tell; how much of it those tell that surely see the place: x counts only so far, for
    // without them one above the roof lights a room. And the lamps' shares.
    var told = vec3<f32>(0.0, 1.0, 0.0);
    var lamps_0 = vec4<f32>(0.0);
    var lamps_4 = vec4<f32>(0.0);
    var lamps_8 = vec4<f32>(0.0);
    // The finest level that has the place, and the next one where that ends.
    for (var turn = 0; turn < 2 && level < env.probe_size.w; turn++) {
        let there = probe_within(level, place) * told.y;
        if (there > 0.0) {
            let found = probe_arrives(level, place, env.probe_toon.z, env.probe_toon.w);
            let share = there * found.around.z;
            let counts = max(found.around.y, 1.0e-20);
            let surely = smoothstep(PROBE_ARRIVES_SURELY.x, PROBE_ARRIVES_SURELY.y, found.around.y / max(found.around.z, 1.0e-9));
            told += vec3<f32>(found.around.x / counts * surely, -1.0, surely) * share;
            lamps_0 += found.lamps_0 / counts * share;
            lamps_4 += found.lamps_4 / counts * share;
            lamps_8 += found.lamps_8 / counts * share;
        }
        level += 1.0;
    }
    let knows = 1.0 - probe_lacks();
    lamps_0.x *= TOON_SUN_ARRIVES * told.z;
    let rest = saturate(vec2<f32>((1.0 - told.y - told.z) * knows, 1.0 - (1.0 - told.y) * knows));
    return ToonTold(toon_ways(lamps_0 * knows, rest.x), toon_ways(lamps_4 * knows, rest.x), toon_ways(lamps_8 * knows, rest.x), vec3<f32>(min(told.x * knows, HALF_MOST), rest));
}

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
    var light = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    if (env.probe_air.z > 0.0) {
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
        light = ProbeLight(max(matte, vec4<f32>(0.0)), max(shine, vec4<f32>(0.0)), 0.0, 1.0);
    }
    return light;
}

// ─── What a lit surface asks ───────────────────────────────────────────────

// How much of this light isn't here yet, from 0 to 1, while it comes into a window that has gone without it
// (gpu/light_behind.zig). Whatever has the light has so much of what it would have without probes instead, by the rules it
// has then: a polished floor, glass and fog have others than a matte wall. So the first picture with the light is the last
// one without.
fn probe_lacks() -> f32 {
    return env.probe_origin.w;
}

// What `found` with this light and `without` it come to on that way: evenly to the eye, for the screen's curve lies between
// (`aces_filmic`, then gamma). By the light itself a room that gets dark would keep nearly all of its brightness until the
// last few pictures.
fn probe_comes(found: vec3<f32>, without: vec3<f32>) -> vec3<f32> {
    let between = mix(probe_seen(found), probe_seen(without), probe_lacks());
    return pow(PROBE_SEEN_HALF * between / (1.0 - between), vec3<f32>(1.0 / PROBE_SEEN_ROOT));
}

// About how bright `light` is on the screen, by a formula that can be turned around for the brightest as well.
const PROBE_SEEN_ROOT: f32 = 0.8;
const PROBE_SEEN_HALF: f32 = 0.25;
fn probe_seen(light: vec3<f32>) -> vec3<f32> {
    let root = pow(max(light, vec3<f32>(0.0)), vec3<f32>(PROBE_SEEN_ROOT));
    return root / (root + PROBE_SEEN_HALF);
}

// The light around the surface's normal, over pi. Where no probe knows, the
// sky's, as without probes. A flash of lightning is over before they could learn it,
// so it lights whatever sees the open sky.
fn probe_matte(found: ProbeLight, normal: vec3<f32>) -> vec3<f32> {
    let flash = vec3<f32>(0.74, 0.84, 1.0) * env.probe_flags.w;
    return found.matte.rgb + flash * found.matte.w + sh_irradiance(normal) * (env.lighting.y * found.share);
}

// How much nearer than the surface what a probe sees that way may be, as a share, for half of its light to come through:
// with probes up to 75 cm apart, and with those a metre apart, whose pictures are as much coarser. From a metre and a half on it
// is less the farther apart they stand: a wall is no thicker for it.
const PROBE_BEHIND: vec2<f32> = vec2<f32>(0.14, 0.035);
// And what share of what the eight have to say has to come through for all of it: before a window half of them may stand
// higher than it is, behind the wall.
const PROBE_BEHIND_ALL: f32 = 0.9;
// How far to each side of a place the four are that are asked for, in steps.
const PROBE_BEHIND_WIDE: f32 = 0.07;
// And how far behind the cloth they lie, a tenth of a step but no more metres than this. With two metres between probes they lay
// in the wall behind it, and with four past it: the whole curtain had the light of the window, and so had a cloth on a bare wall.
const PROBE_BEHIND_NEAR: f32 = 0.1;

// The same of the light that arrives at a surface's back and shines through it, when `front` is what its front gets.
//
// A curtain hangs a hand's breadth before a wall, and the probes behind it stand outdoors. `probe_light` believes those that
// surely see a place, and where none does the ones with the least light: on a curtain that was an edge like torn paper
// around the window. Here each brings its light by how much nearer than the surface that is which it sees that way, all of
// it through the window and little where a wall or a sill is before it.
// Where nobody's light comes through, as before the wall, in a lampshade or inside something solid, it is three quarters of
// what the front has: of that so much comes through cloth and is thrown back, half through a dark one and nine tenths through
// a white one. What lies past the last level has the sky no more than the front has, whose share of it is `sky_left`: under
// a roof there is none, and the back of a banner far off in a hall has as much as before a wall.
fn probe_behind(position: vec3<f32>, normal: vec3<f32>, front: vec3<f32>, sky_left: f32) -> vec3<f32> {
    let way = -normal;
    let right = normalize(cross(way, select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), abs(way.y) > 0.75)));
    let below = cross(way, right);
    let at_normal = (probe_inside(probe_fold(way), PROBE_LIGHT_TEXELS) + vec2<f32>(0.0, probe_light_top())) * env.probe_flags.yz;
    var light = vec4<f32>(0.0);
    var share = 1.0;
    var shut = 0.0;
    for (var level = 0.0; level < env.probe_size.w; level += 1.0) {
        let there = probe_within(level, position) * share;
        if (there <= 0.0) {
            continue;
        }
        let spacing = env.probe_levels[0].w * exp2(level);
        let half_way = mix(PROBE_BEHIND.x, PROBE_BEHIND.y, saturate(4.0 * spacing - 3.0)) * min(1.5 / spacing, 1.0);
        let sight = min(PROBE_SIGHT, PROBE_BEHIND_NEAR / spacing);
        let asks = position / spacing - (env.probe_origin.xyz / spacing + PROBE_SHIFT) + way * PROBE_LIFT;
        let first = probe_slot(floor(asks)) + fract(asks);
        var brought = vec4<f32>(0.0);
        var comes = 0.0;
        var known = 0.0;
        var all = 1.0e-4;
        for (var corner = 0u; corner < 8u; corner++) {
            let one = probe_near(first, corner, level);
            let between = 1.0 - abs(one.aside);
            known += between.x * between.y * between.z * select(0.0, 1.0, one.state.w != 0.0);
            let probe = way * PROBE_LIFT + one.aside + one.state.xyz;
            let says = probe_near_says(one, probe, way).y;
            if (says <= 0.0) {
                continue;
            }
            // The mean of four places around this one: by one alone the edge has teeth. They lie on the surface and not side
            // by side in the probe's picture, whose fold would give the edge a horn before every row of probes.
            var nearness = 0.0;
            for (var turn = 0u; turn < 4u; turn++) {
                let beside = (vec2<f32>(vec2<u32>(turn & 1u, turn >> 1u)) * 2.0 - 1.0) * PROBE_BEHIND_WIDE;
                let away = way * sight + right * beside.x + below * beside.y - probe;
                let pair = textureSampleLevel(env_brdf_lut, env_sampler, one.reach_at + probe_inside(probe_fold(away), PROBE_REACH_TEXELS) * env.probe_flags.yz, 0.0);
                nearness += 0.25 * select(pair.x, pair.z, one.second) * length(away);
            }
            let nearer = max(nearness - 1.0, 0.0) / half_way;
            let through = says / (1.0 + nearer * nearer);
            all += says;
            comes += through;
            brought += probe_lit(at_normal + one.light_at) * through;
        }
        let open = smoothstep(0.0, PROBE_BEHIND_ALL, comes / all);
        light += brought * (there * known * open / max(comes, 1.0e-20));
        shut += there * known * (1.0 - open);
        share -= there * known;
        if (share < 0.004) {
            break;
        }
    }
    let sky = min(share, sky_left);
    return probe_matte(ProbeLight(light, vec4<f32>(0.0), sky, 1.0), way) + front * (0.75 * (shut + share - sky));
}

// What the picture of the light has at a place in it, from 0 to 1 across and down
// (light_picture.wgsl): what shines on the first solid thing there. The sky's without one.
fn probe_shown(at: vec2<f32>) -> ProbeLight {
    var light = ProbeLight(vec4<f32>(0.0), vec4<f32>(0.0), 1.0, 1.0);
    if (env.probe_picture.w > 0.0) {
        let sides = ceil(env.probe_picture.yz / env.probe_picture.w);
        let texel = clamp(floor(at * env.probe_picture.yz / env.probe_picture.w), vec2<f32>(0.0), sides - 1.0);
        let begins = vec2<i32>(texel + vec2<f32>(0.0, env.probe_picture.x));
        let share = textureLoad(env_brdf_lut, begins + vec2<i32>(0, i32(sides.y)), 0).w;
        light = ProbeLight(textureLoad(env_brdf_lut, begins, 0), vec4<f32>(0.0), share, 1.0);
    }
    return light;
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
