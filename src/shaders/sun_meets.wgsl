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
// A wall so thick, in metres, keeps the map from taking the lit ground behind it for the floor before it (`sun_meets_seen`).
const SUN_MEETS_WALL: f32 = 0.1;
// The sine of the lowest sun that a soft shadow's reads follow the surface under: half a degree.
const SUN_MEETS_LOWEST: f32 = 0.01;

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

