// Where the sun's map is asked, in a project whose shadows meet what throws them
// (docs/RENDERING.md -> "The sun meets what throws the shadow"). Everything that
// holds pbr.wgsl holds this too, and `sample_cascade` there takes its numbers from here.
//
// A surface the light falls on aslant is before itself a texel further on, or it
// would be striped. 1.0 hid that by a bias that grew to 35 cm, thicker than a
// door, and the sun shone through the door. A step off the surface does the same
// however aslant it lies, and goes through nothing: into the open, not to the light.

// False on a driver on which the pixels of a quad cannot tell each other what they found (`sunConstants`): each follows all the rays.
override SUN_SHARES_RAYS: bool = true;
// So many texels off the surface is as far as a tent of four reads can be before itself, times the sine
// of the light's slant. A toon surface's tent reaches a texel further, but what is at its rim the sharpened
// edge doesn't show; and a longer step moves the far end of a shadow under a low sun.
const SUN_MEETS_TEXELS: f32 = 2.0;
// And so many metres more, times how far the surface is turned away from the light: a mesh's flat faces stand before the round thing
// they are drawn as, and a toon surface's last tone, which fades past the light's end, would break off from face to face. It begins
// with nothing where the light ends: a rule that changes there draws a line. How much it is hardly shows: at three times as much a
// toon figure under a hat changes by 15 levels in a few hundred pixels, for the step leads away from the light, behind what is before
// the surface already.
const SUN_MEETS_TURNED: f32 = 0.1;
// And towards the light, in metres: by so many texels' slope, so that ground before the foot of a lit wall throws no shadow on it.
// With the step no nearer than `_MOST`, or it would be asked for before a door, nor than those texels, or a fine map would lose what
// is small and near, a nose on a face; but by some of a texel in any case, for a coarse map sees more of that ground.
const SUN_MEETS_BIAS: f32 = 0.002;
const SUN_MEETS_SLOPE: f32 = 4.0;
// And by so much of a texel where the light falls straight on it: beside that the ground may rise.
const SUN_MEETS_FLAT: f32 = 0.3;
const SUN_MEETS_MOST: f32 = 0.045;
const SUN_MEETS_LEAST: f32 = 0.7;
// And by so many texels in any case, the step not counted, but no more than `_MOST` and than 1.0's bias. The map can't tell what passes
// closer than that before a thing it has no texel of: between two bars of a fence's first row the second would show rows of dots, some
// bars dark and some not.
const SUN_MEETS_THIN: f32 = 2.0;
// What a place so many metres from the middle of the world is rounded by on its way into the map: a few times what it is itself.
const SUN_MEETS_ROUNDING: f32 = 0.00000048;
// How much steeper than the tent an edge is. The last tenth of light or shadow is what the outermost texels
// alone say: a line in the joint of two walls, a line at the foot of one.
const SUN_MEETS_EDGE: f32 = 1.3;
// What throws an edge no wider than so many texels to either side is the hard sun's, whose tent blurs an edge about as much, without noise.
const SUN_MEETS_NARROW: f32 = 2.0;
// By so much of an octave the heights at which one ray reads the map lie off the last ray's: no other step up to 32 rays leaves gaps as
// even.
const SUN_MEETS_SPREAD: f32 = 0.55;
// What rises before the point's surface by more than so much of its width in the disc, or by so many metres, is something else.
const SUN_MEETS_BEND: f32 = 0.3;
const SUN_MEETS_THICK: f32 = 0.05;
// A place where the map shows another surface than the point's own says so much less of the light on it than one where that goes on.
const SUN_MEETS_UNSURE: f32 = 0.25;
// Each of these places counts by the square of its nearness, as if it lay so many texels farther off. Otherwise the nearest would say it
// all, and that is another one after each new drawing of the map.
const SUN_MEETS_EVEN: f32 = 16.0;
// And the dark that a way along the world's upright ends in counts as much as so many rays' places.
const SUN_MEETS_UPRIGHT: f32 = 48.0;
// Where the thing in the dark seems to come down to the ground past the point, though the other way ends in the light, that dark counts as
// this many: a wall does come down there, a ball bends away before.
const SUN_MEETS_FOOT: f32 = 8.0;
// Otherwise light at one end counts as this many, and dark that light stands against as that many. The light counts more: a strip of it may
// lie between a beam's shade and a board's that the map is too coarse to have.
const SUN_MEETS_LIGHT: f32 = 10.0;
const SUN_MEETS_DOUBT: f32 = 2.0;
// Up to so much light among the places the point is dark, and from so much on it is lit.
const SUN_MEETS_DARK: f32 = 0.1;
const SUN_MEETS_LIT: f32 = 0.75;
// A strip of light no wider than a few texels is in one map and not in the next. So one that is there is no more than this much light.
const SUN_MEETS_STRIP: f32 = 0.65;
// A wall so thick, in metres, keeps the map from taking the lit ground behind it for the floor before it (`sun_meets_seen`).
const SUN_MEETS_WALL: f32 = 0.1;
// So many texels from the one the point lies in the tent's reads end.
const SUN_MEETS_NEAR: f32 = 2.0;
// The sine of the lowest sun that a soft shadow's reads follow the surface under: half a degree.
const SUN_MEETS_LOWEST: f32 = 0.01;
// So many rays the four pixels of a quad follow together, a quarter each; who asks for a point alone follows every second one.
const SUN_MEETS_RAYS: u32 = 32u;
const SUN_MEETS_ALONE: u32 = 2u;
// By so much the rays of each pixel of a quad are turned from those of the one before it, 100 degrees: at that the edge of a shadow is
// the least restless.
const SUN_MEETS_QUARTER: f32 = 1.745;
// And so much more than one of the others' counts one of its own. If all four had the same light, a smoothing over time (`taa.wgsl`) would
// see too little of the grain round a pixel, take what it remembers for wrong, and flicker; and at three times single pixels stand out.
const SUN_MEETS_OWN: f32 = 2.25;
// A block's slope is kept as this many times itself (`SLOPE` in sun_blocks.wgsl), and what it says is no surer than that.
const SUN_BLOCK_SLOPE: f32 = 65536.0;
const SUN_BLOCK_ROUNDING: f32 = 0.0000005;

/// The vertices' normal at the pixel that is drawn, before any normal map: the map holds the surface, not its bumps. 0 where
/// nobody said (`sun_normal_see`).
var<private> sun_normal: vec3<f32>;
/// The place it is of, in a shader that may ask elsewhere.
var<private> sun_normal_place: vec3<f32>;
/// This surface says itself where it is in shadow (a `FaceShading`), so what stands within 1.0's bias before it throws none on it.
var<private> sun_shades_itself: bool = false;

/// How much of the sun comes to the pixel that is drawn, where its quad has found that out (`sun_see`); below 0 elsewhere.
var<private> sun_seen: f32 = -1.0;

/// The normal the mesh gave this pixel. At the top of a fragment stage.
fn sun_normal_see(normal: vec3<f32>, place: vec3<f32>) {
    sun_normal = normalize(normal);
    if (SUN_ASKS_ELSEWHERE) {
        sun_normal_place = place;
    }
}

/// Where a point beside its surface lies in a cascade of the sun's map (`sun_meets_at`).
struct SunMeetsAt {
    /// Whether the map holds it.
    inside: bool,
    uv: vec2<f32>,
    /// Its depth there, less the bias.
    depth: f32,
    /// What is nearer than 1.0's bias, but not than this one: the second look's (`sun_meets_hard`).
    spare: f32,
    /// How far before its surface it lies, in the map's own depth.
    above: f32,
    /// What a metre along the surface's normal adds to that depth: below 0 where the light falls on it.
    deeper: f32,
}

/// What one pixel finds of the sun by itself (`sun_meets_look`).
struct SunMeetsLook {
    /// The share of its rays that come past, 1 or 0 where it needs none (.x). And if it may say what stands beside it: how near the
    /// places are that its rays saw last (`SunMeetsRays`: .y, .z), and 1 (.w).
    rays: vec4<f32>,
    /// What a hard sun's reads say there: below 0 before they are asked.
    hard: f32,
    /// How much of the point the map sees past what throws a wide edge.
    beside: f32,
    /// Where it lies in the map.
    at: SunMeetsAt,
    /// (`sun_meets_rays`)
    slope: vec2<f32>,
    per_depth: f32,
}

/// How much of the sun comes to `place` on the surface of `normal`, the pixel's own at `pixel`, if it `asks`: of a soft one, and of a
/// hard one with this `tent` where no light asks for that again (`SUN_SEES_HARD`). At the top of a fragment stage, where every pixel of
/// a quad comes by: under a soft sun it asks its neighbours. The four of a quad follow a quarter of the rays each
/// and put together what they found: that is as good as four times the rays, and the grain of a wide edge is a quad wide. Each one sees
/// by itself what covers it (`sun_meets_end`): a pixel past the edge of its triangle, inside a wall or outside a room, brings no light
/// in.
fn sun_see(normal: vec3<f32>, place: vec3<f32>, pixel: vec2<f32>, tent: i32, asks: bool) {
    let soft = shadow_data.sun_penumbra > 0.0;
    if (shadow_data.sun_enabled == 0u || !sun_shadow_meets() || !(soft || SUN_SEES_HARD)) {
        return;
    }
    // A soft sun takes it as the vertices hand it on, a little short where they turn.
    let own = select(normalize(normal), normal, soft);
    let odd = vec2<f32>(vec2<i32>(pixel) & vec2<i32>(1));
    // One turn of the disc for all four, the upper left one's.
    let own_phi = shadow_noise(place);
    let row_phi = own_phi - odd.x * dpdxFine(own_phi);
    let phi = row_phi - odd.y * dpdyFine(row_phi);
    let first = select(0u, u32(odd.x) + 2u * u32(odd.y), SUN_SHARES_RAYS);
    let every = select(1u, 4u, SUN_SHARES_RAYS);
    // One hard cascade is read whatever the depth, as in `sample_sun_shadow_tent`.
    var cascades = SunCascades(0u, 1u, 0.0);
    if (soft || shadow_data.cascade_count > 1u) {
        cascades = sun_cascades(place);
    }
    var here: f32 = 1.0;
    var next: f32 = 1.0;
    // Even cascades have one turn and odd ones the other: across a split the pixels of a quad ask the same one in the same turn.
    for (var i: u32 = 0u; i < clamp(shadow_data.cascade_count, 1u, 2u); i = i + 1u) {
        let after = (i ^ cascades.index) & 1u;
        var look = sun_meets_open();
        if (asks && after < cascades.layers) {
            look = sun_meets_look(cascades.index + after, place, own, tent, phi, first, every);
        }
        var rays = look.rays;
        if (SUN_SHARES_RAYS && soft) {
            rays = sun_meets_share(rays, select(-1.0, f32(cascades.index + after), look.at.inside), odd);
        }
        var lit: f32 = 1.0;
        if (asks && after < cascades.layers) {
            lit = sun_meets_end(place, own, look, i32(cascades.index + after), rays, phi, f32(SUN_MEETS_RAYS / every));
        }
        if (after == 0u) {
            here = lit;
        } else {
            next = lit;
        }
    }
    sun_seen = mix(here, next, cascades.fade);
}

/// What the four pixels of a quad found, each but for those whose light is another surface's, and those that `asked` another cascade or
/// none (below 0): past a split, or past the edge of the last map, where nothing is known and all is light.
fn sun_meets_share(own: vec4<f32>, asked: f32, odd: vec2<f32>) -> vec4<f32> {
    let to = 1.0 - 2.0 * odd;
    let across = own + to.x * dpdxFine(own);
    let down = own + to.y * dpdyFine(own);
    let both = across + to.y * dpdyFine(across);
    let asked_across = asked + to.x * dpdxFine(asked);
    let asked_down = asked + to.y * dpdyFine(asked);
    let asked_both = asked_across + to.y * dpdyFine(asked_across);
    let same = select(vec3<f32>(0.0), vec3<f32>(1.0), vec3<f32>(asked_across, asked_down, asked_both) == vec3<f32>(asked));
    // Full light and none are never shared: that is a pixel past the edge of its triangle, inside the wall that the ground ends at.
    let alike = same * (1.0 - smoothstep(vec3<f32>(0.5), vec3<f32>(1.0), abs(vec3<f32>(across.x, down.x, both.x) - own.x)));
    let open = (SUN_MEETS_OWN * own.x + dot(alike, vec3<f32>(across.x, down.x, both.x))) / (SUN_MEETS_OWN + dot(alike, vec3<f32>(1.0)));
    let near = own.yzw + alike.x * across.yzw + alike.y * down.yzw + alike.z * both.yzw;
    return vec4<f32>(open, near.xy / max(near.z, 1e-9), near.z);
}

/// The way the sun shines, as its map has it: a kept map is some of a texel behind a sun that turns.
fn sun_meets_away() -> vec3<f32> {
    let to_map = shadow_data.cascade_view_proj[0];
    return normalize(vec3<f32>(to_map[0].z, to_map[1].z, to_map[2].z));
}

/// The normal of the surface at `place`: the drawn pixel's own, or where that says nothing of it the one that was `handed` in. 0
/// where neither is known. On the other side where the one handed in is: a leaf that lets light through is asked for from where the
/// light falls on it.
fn sun_normal_at(place: vec3<f32>, handed: vec3<f32>) -> vec3<f32> {
    if (any(sun_normal != vec3<f32>(0.0)) && !(SUN_ASKS_ELSEWHERE && any(place != sun_normal_place))) {
        return select(sun_normal, -sun_normal, dot(sun_normal, handed) < -0.5);
    }
    let long = length(handed);
    return select(vec3<f32>(0.0), handed / max(long, 0.5), long > 0.5);
}

/// Where the point beside the surface of `normal` at `place` lies in cascade `index` of the sun's map.
fn sun_meets_at(index: u32, place: vec3<f32>, normal: vec3<f32>) -> SunMeetsAt {
    let params = shadow_data.cascade_params[index];
    // The map's axes, and not the light's: a kept map is some of a texel behind a light that turns.
    let to_map = shadow_data.cascade_view_proj[index];
    let deeper = dot(normal, vec3<f32>(to_map[0].z, to_map[1].z, to_map[2].z)) * params.y;
    let facing = min(abs(deeper), 1.0);
    let slant = sqrt(1.0 - facing * facing);
    let off = params.x * SUN_MEETS_TEXELS * slant + SUN_MEETS_TURNED * max(deeper, 0.0);
    let clip = to_map * vec4<f32>(place + normal * off, 1.0);
    let uv = vec2<f32>(clip.x * 0.5 + 0.5, -clip.y * 0.5 + 0.5);
    let inside = !(uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || clip.z < 0.0 || clip.z > 1.0);
    let most = max(min(SUN_MEETS_MOST, params.x * SUN_MEETS_SLOPE) - off * facing, min(params.x * SUN_MEETS_LEAST, SUN_MEETS_MOST));
    let loose = sun_world_bias(params.x, 1.0 - facing, shadow_data.cascade_count <= 1u);
    let thin = min(min(params.x * SUN_MEETS_THIN, SUN_MEETS_MOST), loose);
    let bias = max(SUN_MEETS_BIAS + dot(abs(place), vec3<f32>(SUN_MEETS_ROUNDING)) + min(params.x * max(SUN_MEETS_SLOPE * slant / max(facing, 0.01), SUN_MEETS_FLAT), most), thin);
    let above = (off / max(facing, SUN_MEETS_LOWEST) + bias) / params.y;
    return SunMeetsAt(inside, uv, clip.z - bias / params.y, max(loose - bias, 0.0) / params.y, above, deeper);
}

/// A shadow with an edge as wide as the filter. What passes close before a surface that lies in the light smears its shadow onto it, for
/// a texel is as wide as the gap: rows of dots along a blind's slats. Where the map sees the surface itself, what lies less than `spare`
/// further before it than `depth` throws none, as in 1.0.
fn sun_meets_hard(index: u32, place: vec3<f32>, normal: vec3<f32>, at: SunMeetsAt, tent: i32, low: bool) -> f32 {
    let layer = i32(index);
    var lit = sun_meets_read(at.uv, layer, at.depth, tent, low);
    // In deep shade one read tells that the second look would change nothing.
    if (lit < 1.0 && (lit > 0.0 || sun_lit(at.uv, layer, at.depth - at.spare) > 0.0)) {
        let without = sun_meets_read(at.uv, layer, at.depth - at.spare, tent, low);
        if (without > lit) {
            lit = mix(lit, without, sun_meets_seen(index, place, normal, at.deeper));
        }
    }
    // A toon surface sharpens it itself.
    return select(lit, sun_meets_edge(lit, SUN_MEETS_EDGE), tent == SHADOW_TENT_PBR && !low);
}

/// Its reads: a tent, or one comparison where the quality is low.
fn sun_meets_read(uv: vec2<f32>, layer: i32, depth: f32, tent: i32, low: bool) -> f32 {
    if (low) {
        return sun_lit(uv, layer, depth);
    }
    return sun_tent(uv, layer, depth, tent);
}

/// How much deeper the surface of `normal` lies a texel further on, in the map's own depth, whichever side of it is drawn. `deeper`
/// is what a metre along the normal adds.
fn sun_meets_slope(index: u32, normal: vec3<f32>, deeper: f32) -> vec2<f32> {
    let params = shadow_data.cascade_params[index];
    let to_map = shadow_data.cascade_view_proj[index];
    let lit_side = select(normal, -normal, deeper > 0.0);
    let across = vec2<f32>(dot(lit_side, vec3<f32>(to_map[0].x, to_map[1].x, to_map[2].x)), -dot(lit_side, vec3<f32>(to_map[0].y, to_map[1].y, to_map[2].y)));
    return across * (0.5 * params.z * params.x / (params.y * max(min(abs(deeper), 1.0), SUN_MEETS_LOWEST)));
}

/// How sure the map is that the surface at `place` itself lies in the light, by how much of what it holds round the point is that
/// surface, or lies past its edge: 1 where half is, and 0 where a tenth is, for that much of the ground outside shows past a door.
/// Where a texel covers more of the surface than a door is thick, that ground begins half a texel from the point, and it takes seven
/// tenths, and more than half. Of a surface so aslant that a texel covers more of it than a wall (`SUN_MEETS_WALL`) it says nothing.
fn sun_meets_seen(index: u32, place: vec3<f32>, normal: vec3<f32>, deeper: f32) -> f32 {
    let params = shadow_data.cascade_params[index];
    let sure = smoothstep(0.5, 1.0, SUN_MEETS_WALL * abs(deeper) / params.x);
    let fine = smoothstep(0.5, 1.0, SUN_MEETS_MOST * abs(deeper) / params.x);
    if (sure <= 0.0) {
        return 0.0;
    }
    let clip = shadow_data.cascade_view_proj[index] * vec4<f32>(place, 1.0);
    let size = f32(textureDimensions(sun_shadow_map).x);
    let at = vec2<f32>(clip.x * 0.5 + 0.5, -clip.y * 0.5 + 0.5) * size - 0.5;
    let first = floor(at);
    let slope = sun_meets_slope(index, normal, deeper);
    let least = SUN_MEETS_BIAS + dot(abs(place), vec3<f32>(SUN_MEETS_ROUNDING)) + params.x * SUN_MEETS_FLAT;
    // Four by four texels, wherever in its layer the map begins (it goes round), and how deep the surface lies in the first of them.
    let last = i32(size);
    let corner = vec2<i32>(first + round(shadow_data.cascade_offsets[index].xy * size));
    let texels_x = sun_meets_round(corner.x, last);
    let texels_y = sun_meets_round(corner.y, last);
    let depth = clip.z - least / params.y - dot(at - first + 1.0, slope);
    let across = sun_meets_hump(at.x - first.x);
    let down = sun_meets_hump(at.y - first.y);
    let layer = i32(index);
    let row = depth + slope.x * vec4<f32>(0.0, 1.0, 2.0, 3.0);
    let seen = down.x * dot(across, sun_meets_row(texels_x, texels_y.x, layer, row)) +
        down.y * dot(across, sun_meets_row(texels_x, texels_y.y, layer, row + slope.y)) +
        down.z * dot(across, sun_meets_row(texels_x, texels_y.z, layer, row + 2.0 * slope.y)) +
        down.w * dot(across, sun_meets_row(texels_x, texels_y.w, layer, row + 3.0 * slope.y));
    return sure * clamp((seen - mix(0.5, 0.1, fine)) / mix(0.2, 0.4, fine), 0.0, 1.0);
}

/// The weights of four texels in a row for a point `at` between the middle two: a hump without a corner, or the edge of a shadow would
/// step from texel to texel.
fn sun_meets_hump(at: f32) -> vec4<f32> {
    let back = 1.0 - at;
    return vec4<f32>(back * back * back, 4.0 - 3.0 * at * at * (1.0 + back), 4.0 - 3.0 * back * back * (1.0 + at), at * at * at) / 6.0;
}

/// The four texels round `middle` and the next along an axis of a map `size` wide, which goes round once.
fn sun_meets_round(middle: i32, size: i32) -> vec4<i32> {
    let texels = middle + vec4<i32>(-1, 0, 1, 2);
    return texels + select(vec4<i32>(0), vec4<i32>(size), texels < vec4<i32>(0)) - select(vec4<i32>(0), vec4<i32>(size), texels >= vec4<i32>(size));
}

/// 1 for each of four texels in a row in which the map sees as far as the surface, which lies `depth` deep in them.
fn sun_meets_row(x: vec4<i32>, y: i32, layer: i32, depth: vec4<f32>) -> vec4<f32> {
    let there = vec4<f32>(
        textureLoad(sun_shadow_map, vec2<i32>(x.x, y), layer, 0),
        textureLoad(sun_shadow_map, vec2<i32>(x.y, y), layer, 0),
        textureLoad(sun_shadow_map, vec2<i32>(x.z, y), layer, 0),
        textureLoad(sun_shadow_map, vec2<i32>(x.w, y), layer, 0),
    );
    return select(vec4<f32>(0.0), vec4<f32>(1.0), there >= depth);
}

/// `lit` with a steeper edge.
fn sun_meets_edge(lit: f32, steep: f32) -> f32 {
    return clamp((lit - 0.5) * steep + 0.5, 0.0, 1.0);
}

/// What the blocks of the map know of all texels up to `far` from `uv` (`Bound` in sun_blocks.wgsl): how far before the surface
/// something can lie there (.x) and how far before the point (.y), no farther than which it is all (.z).
fn sun_meets_around(uv: vec2<f32>, layer: i32, depth: f32, slope: vec2<f32>, far: f32, first: f32) -> vec3<f32> {
    let size = i32(textureDimensions(sun_shadow_map).x);
    let side = size / SUN_BLOCK;
    let level = i32(far > 2.0) + i32(far > 10.0) + i32(far > 18.0) + i32(far > 34.0);
    let at = min(uv * f32(size), vec2<f32>(f32(size) - 0.5)) + round(shadow_data.cascade_offsets[layer].xy * f32(size));
    let texel = vec2<i32>(at);
    let place = select(texel, texel - size, texel >= vec2<i32>(size)) / SUN_BLOCK;
    // Three numbers a block, two a cluster.
    let number = ((level * side + place.y) * side + place.x) * 3;
    let one = cluster_offsets[i32(first) + number / 2];
    let next = cluster_offsets[i32(first) + number / 2 + 1];
    let known = select(vec3<u32>(one.offset, one.count, next.offset), vec3<u32>(one.count, next.offset, next.count), number % 2 == 1);
    let own_slope = unpack2x16float(known.y) / SUN_BLOCK_SLOPE;
    let middle = (floor(at / f32(SUN_BLOCK)) + 0.5) * f32(SUN_BLOCK);
    let before = bitcast<f32>(known.x) + dot(own_slope, at - middle) - SUN_BLOCK_ROUNDING;
    let apart = abs(own_slope - slope);
    let aslant = abs(own_slope);
    return vec3<f32>(depth - before + (apart.x + apart.y) * far, depth - before + (aslant.x + aslant.y) * far, bitcast<f32>(known.z));
}

/// What a filter `reach` texels wide answers where the blocks know all it reads to be alike: 1 or 0, and `SUN_UNKNOWN` where they
/// don't. Never another answer than the reads'. Something less than `spare` before the surface makes nothing dark here: in the end it
/// may throw no shadow (`sun_meets_hard`).
fn sun_meets_alike(uv: vec2<f32>, layer: i32, depth: f32, spare: f32, slope: vec2<f32>, reach: f32, first: f32, per_depth: f32) -> f32 {
    // A read takes its neighbours too. The narrowest are the tent's, which end two texels from the one the point lies in.
    let narrow = reach <= SUN_MEETS_NARROW;
    let far = select(min(reach * 1.4142136, PCSS_MAX_TEXELS) + 2.0, SUN_MEETS_NEAR, narrow);
    let known = sun_meets_around(uv, layer, depth, slope, far, first);
    // Where nothing is before the surface the wide reads are all lit. But a search that finds nothing leaves it to the narrowest, and
    // those ask for the point's own depth.
    if (known.y <= 0.0 || (!narrow && known.x <= 0.0 && sun_meets_around(uv, layer, depth, slope, SUN_MEETS_NEAR, first).y <= 0.0)) {
        return 1.0;
    }
    // What stands no farther before the surface than this the wide reads take for the surface itself, which may bend. And what throws no
    // wide edge lets their rays through.
    let clear = select(max(max(spare, SUN_MEETS_THICK / shadow_data.cascade_params[layer].y), SUN_MEETS_NARROW / per_depth), spare, narrow);
    return select(SUN_UNKNOWN, 0.0, known.z < depth - clear - (abs(slope.x) + abs(slope.y)) * far);
}

/// What the rays of a wide sun say of a point (`sun_meets_rays`).
struct SunMeetsRays {
    /// The share of them that comes past all that throws a wide edge.
    open: f32,
    /// How near the places are where those that did last saw a surface: all (.y), and those where the light falls on the point's own (.x).
    near: vec2<f32>,
}

/// What the map shows beside a point (`sun_meets_place`).
struct SunMeetsPlace {
    /// How wide an edge it throws onto the point, in texels to either side: 0 where it is the point's own surface.
    high: f32,
    /// Whether it stands before the point, where the point's surface would lie if it went on, or before that.
    covers: bool,
    /// How far behind the point's own surface it lies, or before it: beyond 1 to either side it is another one.
    past: f32,
}

/// Nothing between a point and the sun.
fn sun_meets_open() -> SunMeetsLook {
    return SunMeetsLook(vec4<f32>(1.0, 0.0, 0.0, 0.0), 1.0, 1.0, SunMeetsAt(false, vec2<f32>(0.0), 0.0, 0.0, 0.0, 0.0), vec2<f32>(0.0), 0.0);
}

/// What one pixel finds of the sun in cascade `index`: of a soft one with one in `every` of the rays, from the `first` on, and of a hard
/// one with this `tent`.
fn sun_meets_look(index: u32, place: vec3<f32>, normal: vec3<f32>, tent: i32, phi: f32, first: u32, every: u32) -> SunMeetsLook {
    let at = sun_meets_at(index, place, normal);
    let soft = shadow_data.sun_penumbra > 0.0;
    // ⚠ One way out of a function that hands back a structure, here and below (`tent_axis`).
    var look = sun_meets_open();
    if (at.inside) {
        look = SunMeetsLook(vec4<f32>(1.0, 0.0, 0.0, 0.0), -1.0, 1.0, at, vec2<f32>(0.0), 0.0);
        if (soft) {
            look = sun_meets_soft(at, i32(index), sun_meets_slope(index, normal, at.deeper), shadow_data.cascade_params[index], phi, first, every);
        }
        if (look.hard < 0.0 && look.beside > 0.0) {
            // Beside a wide edge a tent in every quality. A hard sun's is one comparison where `shadow_quality` is low, as in
            // `sample_cascade`.
            look.hard = sun_meets_hard(index, place, normal, at, select(tent, SHADOW_TENT_PBR, soft), !soft && env.lighting.w > 0.5);
        }
        look.hard = max(look.hard, 0.0);
    }
    return look;
}

/// Coverage by a nearby blocker hidden behind a more distant one. Both
/// comparisons see the same texels. Their difference excludes both empty
/// space and anything too far away for a narrow shadow. An empty tile can
/// have clipped away a roof, so it can never establish that a point is lit.
fn sun_under(place: vec3<f32>, normal: vec3<f32>, layer: i32) -> f32 {
    let away = sun_meets_away();
    let facing = min(abs(dot(normal, away)), 1.0);
    let slant = sqrt(1.0 - facing * facing);
    let pitch = 8.0 / 512.0;
    let tile = u32(i32(floor(place.y / 5.0 + 0.5)) & 3);
    let clip = shadow_data.under_view_proj[tile] * vec4<f32>(place + normal * (1.25 * pitch * slant), 1.0);
    let fade = shadow_data.under_fade[tile];
    let xy = abs(clip.xy + fade.xy);
    let edge = max(xy.x, xy.y);
    let band = min(clip.z, 1.0 - clip.z) * 8.0;
    let weight = fade.z * (1.0 - smoothstep(0.65, 0.96, edge)) * smoothstep(0.05, 1.0, band) * smoothstep(0.05, 0.15, -away.y);
    if (weight <= 0.0) {
        return 0.0;
    }
    let corner = vec2<f32>(f32(tile & 1u), f32(tile >> 1u)) * 0.5;
    let at = clip.xy * vec2<f32>(0.25, -0.25) + 0.25 + corner;
    let page = i32(textureNumLayers(spot_shadow_maps)) - 1;
    let unit = -away.y / 8.0;
    let depth = clip.z - (pitch + 0.002) * unit;
    // A blocker that already casts a wide shadow in this cascade
    // was counted by the disc rays. Counting it again as a contact
    // shadow would turn the soft shadow of a thin rod nearly black.
    let narrow = SUN_MEETS_NARROW * min(pitch, shadow_data.cascade_params[layer].x);
    let gap = min(3.0, narrow / max(shadow_data.sun_penumbra, 1e-6));
    let light = textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, at, page, depth);
    let close = textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, at, page, depth - gap * unit);
    return (close - light) * weight;
}

/// Its rays. Every point of the sun's disc sends one, and a thing's edge is as wide as the rays past it lie apart. What throws an edge
/// narrower than `SUN_MEETS_NARROW` stays the hard sun's: it has no noise, and a thin thing's shadow is as dark in it.
fn sun_meets_soft(at: SunMeetsAt, layer: i32, slope: vec2<f32>, params: vec4<f32>, phi: f32, first: u32, every: u32) -> SunMeetsLook {
    // How many texels to either side the edge goes that something throws a depth of 1 before the surface.
    let per_depth = params.y * shadow_data.sun_penumbra / params.z * f32(textureDimensions(sun_shadow_map).x);
    var reach = clamp(at.depth * per_depth, 1.0, PCSS_MAX_TEXELS);
    // What the blocks know: how lit it is where all is alike, and more than 1 where it isn't.
    var known: f32 = 2.0;
    if (LIT_SOFT_SUN && params.w > 0.0) {
        // Nothing within the reach is nearer to the light than that, so no edge is wider; and within that again.
        for (var i = 0; i < 2; i = i + 1) {
            let most = sun_meets_around(at.uv, layer, at.depth, slope, min(reach * 1.4142136, PCSS_MAX_TEXELS) + 1.0, params.w);
            reach = min(reach, select(clamp(most.y * per_depth, 1.0, PCSS_MAX_TEXELS), 1.0, most.x <= 0.0));
        }
        known = sun_meets_alike(at.uv, layer, at.depth, at.spare, slope, reach, params.w, per_depth);
    }
    // What throws no wide edge leaves every ray open.
    let narrow = reach <= SUN_MEETS_NARROW;
    var look = SunMeetsLook(vec4<f32>(1.0, 0.0, 0.0, 0.0), -1.0, 1.0, at, slope, per_depth);
    if (known <= 1.0) {
        let open = select(known, 1.0, narrow);
        look.rays.x = open;
        look.hard = known;
        look.beside = open;
    } else if (!narrow) {
        // What stands close before the point the hard sun's reads say, where the map sees past what is far.
        let beside = sun_meets_edge(sun_tent(at.uv, layer, at.depth - max(SUN_MEETS_NARROW / per_depth, at.spare), SHADOW_TENT_PBR), SUN_MEETS_EDGE);
        let rays = sun_meets_rays(at.uv, layer, at.depth, at.above, slope, per_depth, reach, params.w, beside >= 1.0, phi, first, every);
        // Where no ray comes past, or the map sees the point itself, nobody asks what stands beside it.
        let quiet = rays.open <= 0.0 || beside >= 1.0;
        look.rays = vec4<f32>(rays.open, select(vec3<f32>(rays.near, 1.0), vec3<f32>(0.0), quiet));
        look.beside = beside;
    }
    return look;
}

/// How lit a pixel is by what `look` found there and what the `rays` say of all that looked, `many` of them each.
fn sun_meets_end(place: vec3<f32>, normal: vec3<f32>, look: SunMeetsLook, layer: i32, rays: vec4<f32>, phi: f32, many: f32) -> f32 {
    if (rays.x <= 0.0 || look.beside >= 1.0) {
        return rays.x * look.hard;
    }
    // Only a point that received some rays through the distant shadow
    // needs the second view. A fully covered point needs no search.
    var covered = 0.0;
    if (shadow_data.under_view_proj[0][3].w > 0.0) {
        covered = sun_under(place, normal, layer);
        if (covered >= 1.0) {
            return rays.x * look.hard;
        }
    }
    // Elsewhere what stands close is hidden behind what is far, and goes on there as it does beside it: the shadow of a pipe that runs
    // into a roof's, and a room's own roof beside a tower, or the sun would shine into the room past both.
    let lit = sun_meets_beside(look.at.uv, layer, look.at.depth, look.at.above, look.slope, look.per_depth, phi, rays.yz * (f32(SUN_MEETS_RAYS) / many));
    // And what the map sees of the point itself is as near as a texel.
    let near = max(rays.z, 1e-6);
    // The second view gives the fraction covered, independently of how
    // many rays saw the gap. Keep it out of their normalization or one
    // partially covered texel becomes solid shade beside a thin post.
    let share = (1.0 - look.beside) / (near + look.beside) * (1.0 - covered);
    return rays.x * (lit * near * share + (1.0 + share) * look.hard);
}

/// The rays from the sun's disc that come to a point, one in `every` of them from the `first` on, each followed from far off to near:
/// it passes a thing that throws an edge `step` texels wide to either side at `step` times its own place in the disc, and there the map
/// is read, at half the step each time. A thing nearer than that, which the map shows there and nothing behind it, says nothing: the
/// ray goes on as it was last seen.
fn sun_meets_rays(uv: vec2<f32>, layer: i32, depth: f32, off: f32, slope: vec2<f32>, per_depth: f32, widest: f32, blocks: f32, whole: bool, phi: f32, first: u32, every: u32) -> SunMeetsRays {
    // Where the blocks know the rest a ray ends at once, with the answer that its reads would give: all within 2, 10, 18 and 34 texels
    // is as high as `under`, and nothing is before the surface within `bare`. What it saw last its reads alone can tell, but at a point
    // that the map sees as a `whole` nobody asks for that.
    var bare: f32 = 0.0;
    var under = vec4<f32>(0.0);
    if (LIT_SOFT_SUN && blocks > 0.0) {
        for (var i: u32 = 0u; i < 4u; i = i + 1u) {
            let far = select(2.0 + 8.0 * f32(i), 34.0, i == 3u);
            let known = sun_meets_around(uv, layer, depth, slope, far, blocks);
            bare = select(bare, far, whole && known.x <= 0.0);
            let top = min((depth - known.z - (abs(slope.x) + abs(slope.y)) * far) * per_depth, PCSS_MAX_TEXELS);
            under = select(under, vec4<f32>(top), vec4<u32>(0u, 1u, 2u, 3u) == vec4<u32>(i));
        }
    }
    var open: f32 = 0.0;
    var near = vec2<f32>(0.0);
    for (var i = first; i < SUN_MEETS_RAYS; i = i + max(every, 1u)) {
        // All of them together fill the disc as `vogel_disk` does, and so do each pixel's own.
        let turn = f32((i - first) / every) * 2.39996323 + f32(first) * SUN_MEETS_QUARTER + phi;
        let aside = sqrt((f32(i) + 0.5) / f32(SUN_MEETS_RAYS));
        let way = vec2<f32>(cos(turn), sin(turn)) * aside;
        // Each ray's heights lie between the others', or a thing would throw one edge for each of them. They are the same ones at every
        // point: `widest` only says how many it passes before anything can catch it.
        let between = fract(f32(i) * SUN_MEETS_SPREAD);
        var step = exp2(floor(log2(widest) + 0.5 + between) - between);
        var seen = 2.0 * step;
        var last = SunMeetsPlace(0.0, false, 0.0);
        var hidden = false;
        var dark = false;
        for (var level = 0; level < 7 && step > SUN_MEETS_NARROW * 0.7071068; level = level + 1) {
            let out = step * aside + 1.0;
            if (out <= bare) {
                hidden = false;
                break;
            }
            if (out <= 34.0 && under[u32(out > 2.0) + u32(out > 10.0) + u32(out > 18.0)] > step * 1.4142136) {
                hidden = true;
                dark = last.high > SUN_MEETS_NARROW;
                break;
            }
            let place = sun_meets_place(uv, layer, depth, off, slope, per_depth, way * min(step, PCSS_MAX_TEXELS));
            hidden = place.high > step * 1.4142136;
            if (!hidden) {
                last = place;
                seen = step;
            }
            if (last.high > max(SUN_MEETS_NARROW, step * 0.7071068)) {
                dark = true;
                break;
            }
            step = step * 0.5;
        }
        open = open + select(1.0, 0.0, dark);
        if (hidden || !dark) {
            let blocked = dark || last.covers;
            // Where the map shows another surface nothing tells what the light does on the point's own.
            let sure = select(1.0, SUN_MEETS_UNSURE, abs(last.past) > 1.0 && !blocked);
            near = near + vec2<f32>(select(1.0, 0.0, blocked), 1.0) * (sure * sun_meets_near(seen * max(aside, 0.1)));
        }
    }
    return SunMeetsRays(open * f32(every) / f32(SUN_MEETS_RAYS), near);
}

/// How lit a point is that the map doesn't see, but for what covers it there. This alone answers for what lies hidden under the cover:
/// whoever knows more of it than the one map does says so here (`sun_meets_end`). What the map shows round the cover says it, each place
/// the more the nearer it is: those that the rays saw last, `near`, all round, and where the map sees the point's surroundings again up and
/// down along the world's upright, for what stands close is a post, a pipe or a wall more often than not. The ways across only forbid:
/// where a way ends in the dark and none in the light it is dark, whatever the rays saw past the house: no sun comes into a closed room. If
/// an upright way ends at another surface that takes two, for then the point's own may be too small for a way to end on, a board under a
/// beam.
fn sun_meets_beside(uv: vec2<f32>, layer: i32, depth: f32, off: f32, slope: vec2<f32>, per_depth: f32, phi: f32, near: vec2<f32>) -> f32 {
    let to_map = shadow_data.cascade_view_proj[layer];
    let up = vec2<f32>(to_map[1].x, -to_map[1].y);
    let upright = select(vec2<f32>(1.0, 0.0), up / max(length(up), 1e-9), length(up) > 1e-6);
    let cover = sun_meets_place(uv, layer, depth, off, slope, per_depth, vec2<f32>(0.0)).high;
    var found = near;
    var light = false;
    var dark = 0;
    var needed = 1;
    // Up, down and, where neither ends in the light, the two ways across. One call in a loop, for FXC puts every call in anew.
    var one = vec3<f32>(0.0);
    for (var i = 0u; i < 4u && !(i == 2u && light); i = i + 1u) {
        let along = select(vec2<f32>(-upright.y, upright.x), upright, i < 2u);
        let way = select(along, -along, (i & 1u) == 1u);
        let other = sun_meets_out(uv, layer, depth, off, slope, per_depth, way, cover, phi);
        light = light || (other.y > 0.0 && other.x > 0.0);
        dark = dark + i32(other.y > 0.0 && other.x <= 0.0);
        if (i == 1u) {
            needed = select(1, 2, min(one.y, other.y) < 0.0);
            found = found + sun_meets_says(one, other) + sun_meets_says(other, one);
        }
        one = other;
    }
    let lit = found.x / max(found.y, 1e-9);
    return select(smoothstep(SUN_MEETS_DARK, SUN_MEETS_LIT, lit), 0.0, !light && dark >= needed);
}

/// What a place counts that lies so many texels off.
fn sun_meets_near(away: f32) -> f32 {
    return 1.0 / ((away + SUN_MEETS_EVEN) * (away + SUN_MEETS_EVEN));
}

/// What the end of an upright way says of the point (`sun_meets_out`), its light (.x) and how much it counts (.y), `facing` being the end
/// of the other one.
fn sun_meets_says(end: vec3<f32>, facing: vec3<f32>) -> vec2<f32> {
    let light = end.x > 0.0;
    // Light at one end alone says nothing: past the rim of a ball it is the light beside its shadow.
    if (end.x < 0.0 || end.y <= 0.0 || (light && facing.y <= 0.0)) {
        return vec2<f32>(0.0);
    }
    var counts = select(SUN_MEETS_UPRIGHT, SUN_MEETS_LIGHT, light);
    if (facing.y > 0.0 && (facing.x > 0.0) != light) {
        // Where the thing in the dark comes down to the ground before the other way's end, the light there lies past its foot and says
        // nothing against its shadow.
        let foot = select(end.z, facing.z, light) > -select(facing.y, end.y, light);
        counts = select(select(SUN_MEETS_DOUBT, counts, light), select(SUN_MEETS_FOOT, 0.0, light), foot);
    }
    return vec2<f32>(end.x, 1.0) * (counts * sun_meets_near(end.y));
}

/// Where the map sees the point's surroundings again along `way`. Whether light comes to that place (.x): below 0 for a face in the dark that
/// may be the side of the very thing the point lies on. How many texels away it is (.y): below 0 where what lies there says nothing of the
/// point's own surface, 0 where the way doesn't end. And in the dark, how far along the way what stands there comes down to that surface
/// (.z), far below 0 where it doesn't.
fn sun_meets_out(uv: vec2<f32>, layer: i32, depth: f32, off: f32, slope: vec2<f32>, per_depth: f32, way: vec2<f32>, covers: f32, phi: f32) -> vec3<f32> {
    var cover = covers;
    var step = 1.5 * exp2(0.5 * fract(phi * 37.0));
    // The rays came past it, so its rim is hardly farther off than its own edge is wide; but another thing may stand in the way.
    for (var level = 0; level < 16 && step < max(cover * 4.0, 3.0); level = level + 1) {
        let place = sun_meets_place(uv, layer, depth, off, slope, per_depth, way * step);
        // Beside the thing that covers the point, what is half as high as that is something else.
        let low = max(SUN_MEETS_NARROW, cover * 0.5);
        if (place.high <= low) {
            // Two texels further shows how it goes on, but not under the next leaf.
            let next = sun_meets_place(uv, layer, depth, off, slope, per_depth, way * (step + 2.0));
            let dark = place.covers || place.past < -1.0;
            // Another surface may only cross the point's own, as a wall's outside does in a room's corner. And what stands before the
            // point's own surface ends where it comes down to that: no post throws a shadow below its foot.
            let turned = abs(next.past - place.past) * SUN_MEETS_THICK * f32(textureDimensions(sun_shadow_map).x) > shadow_data.cascade_params[layer].z;
            let crosses = place.past > 1.0 || ((abs(next.past) > 1.0 || turned) && next.high <= low);
            let lands = next.past < 0.0 && next.high <= low && place.past - step * 0.5 * (next.past - place.past) > 0.0;
            // And farther on: what is too narrow to reach the point throws no shadow on it.
            let on = sun_meets_place(uv, layer, depth, off, slope, per_depth, way * (step * 1.5 + 2.0));
            if (dark && !lands && !on.covers && abs(on.past) <= 1.0) {
                return vec3<f32>(0.0);
            }
            // A face behind the point's plane and before the point may be a wall, and that closes a room (`sun_meets_beside`). Or it is the
            // side of the very box the point lies on, seen below its rim: so it says nothing of how lit the point is.
            let light = select(select(1.0, SUN_MEETS_STRIP, on.covers), select(0.0, -1.0, place.past > 1.0), dark);
            let rises = 0.5 * (place.past - next.past);
            let foot = select(-1e5, step + place.past / max(rises, 1e-6), rises > 0.0 && place.past < 0.0);
            return vec3<f32>(light, select(step, -step, select(crosses, lands, dark)), foot);
        }
        cover = max(cover, place.high);
        step = step * 1.4142136;
    }
    return vec3<f32>(0.0);
}

/// The map `aside` texels from the point, which lies `off` before its surface there, both in the map's own depth.
fn sun_meets_place(uv: vec2<f32>, layer: i32, depth: f32, off: f32, slope: vec2<f32>, per_depth: f32, aside: vec2<f32>) -> SunMeetsPlace {
    let size = f32(textureDimensions(sun_shadow_map).x);
    let corner = vec2<i32>(round(shadow_data.cascade_offsets[layer].xy * size));
    let texel = clamp(floor(uv * size + aside), vec2<f32>(0.0), vec2<f32>(size - 1.0));
    let round_it = vec2<i32>(texel) + corner;
    let there = textureLoad(sun_shadow_map, select(round_it, round_it - i32(size), round_it >= vec2<i32>(i32(size))), layer, 0);
    let on = dot(texel + 0.5 - uv * size, slope);
    let high = select(0.0, min((depth - there) * per_depth, PCSS_MAX_TEXELS), there < depth + min(on, 0.0));
    // A surface that bends rises before itself, the less the nearer it is. And one that the sun looks along goes on, by its slope, right
    // through the wall it ends at: that wall's face lies behind it then, but before the point.
    let thick = SUN_MEETS_THICK * per_depth / shadow_data.cascade_params[layer].y;
    let bends = SUN_MEETS_BEND * shadow_data.sun_penumbra * length(aside);
    let past = (there - depth - off - on) * per_depth / thick;
    return SunMeetsPlace(high, high > min(bends, thick) || (past > 1.0 && there < depth), past);
}
