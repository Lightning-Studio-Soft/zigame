// What a surface can be beyond its maps laid flat over its mesh once
// (docs/RENDERING.md -> "Depth in a surface", "Close and far"): the eye's ray
// goes on past the mesh into a height map, so stones stand up and joints sink;
// bumps finer than the maps show up close; and the maps are laid down so that
// no tile shows from afar, or from three sides where a mesh has no layout.
// Where the maps lie is `surface_layout.wgsl`'s, before this, and what lies on
// all of it `surface_wear.wgsl`'s, after.
//
// After `pbr.wgsl` in a module of its own (`gpu/surface_pipeline.zig`), as the
// layers are: the shader every other surface is drawn with does not hold a
// line of it. Each part is an `override`, so a surface pays for what it has.

// A height map: how far under the mesh each point of the surface lies.
override SURFACE_DEPTH: bool = false;
// A pixel whose ray leaves the mesh's layout before it lands is not drawn.
override SURFACE_CUT: bool = false;
// A second normal map, many times over in one repeat of the others.
override SURFACE_DETAIL: bool = false;
// The maps in patches, each shifted its own way.
override SURFACE_SCATTER: bool = false;

// ─── How a surface lies under a pixel ───────────────────────────────────────

/// A pixel's shorter side on the surface, in metres: that of the ellipse it is.
fn pixel_side(dp_dx: vec3<f32>, dp_dy: vec3<f32>) -> f32 {
    let xx = dot(dp_dx, dp_dx);
    let yy = dot(dp_dy, dp_dy);
    let xy = dot(dp_dx, dp_dy);
    let mean = 0.5 * (xx + yy);
    let square = max(xx * yy - xy * xy, 0.0);
    return sqrt(square / max(mean + sqrt(max(mean * mean - square, 0.0)), 1e-20));
}

/// How a tangent-space normal leans the surface it is on, `strength` times: the
/// sum of all that lean it, added to the mesh's normal, is the shading normal.
/// The same frame as `bend_normal`'s: red leans the way u grows, green the way
/// v falls, and of two layouts squeezed one way the tighter leans whole.
fn lean_of(lay: Lay, tangent_normal: vec3<f32>, strength: f32) -> vec3<f32> {
    let widest = max(dot(lay.along_u, lay.along_u), dot(lay.along_v, lay.along_v));
    let way = lay.along_u * tangent_normal.x - lay.along_v * tangent_normal.y;
    return way * (strength * inverseSqrt(max(widest, 1e-16)) / max(tangent_normal.z, 0.05));
}

/// One size the maps are laid in, `scale` times as often as they would be. In a
/// world whose origin has moved that starts from where it was, or the maps would
/// lie elsewhere after each move: `turn` is what to add, in repeats without the
/// whole ones, and on the patches' grid the whole `cells` and the `rest` of one.
struct Laid {
    scale: f32,
    turn: vec2<f32>,
    cells: vec2<i32>,
    rest: vec2<f32>,
};

/// A surface's `away`, `scale` times: whole numbers, and what is over.
struct Turned {
    whole: vec4<i32>,
    over: vec4<f32>,
};

fn turned(id: u32, scale: f32) -> Turned {
    // Twelve bits of one number times twelve of another are all in a product of
    // 32 bits: nothing is rounded, however far away it is.
    let high = bitcast<f32>(bitcast<u32>(scale) & 0xfffff000u);
    let low = scale - high;
    var out: Turned;
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let more = surfaces[id].away[i] * high;
        let less = surfaces[id].away[i] * low;
        out.whole = out.whole + vec4<i32>(floor(more)) + vec4<i32>(floor(less));
        out.over = out.over + fract(more) + fract(less);
    }
    out.whole = out.whole + vec4<i32>(floor(out.over));
    out.over = fract(out.over);
    return out;
}

fn laid(scale: f32, side: Side, id: u32) -> Laid {
    var out: Laid;
    out.scale = scale;
    if (SURFACE_WORLD && surfaces[id].depth.w > 0.5) {
        let there = turned(id, scale);
        let u = side.across.xz;
        let v = side.down.yz;
        out.turn = vec2<f32>(dot(u, there.over.xy), dot(v, there.over.zw));
        if (SURFACE_SCATTER) {
            // `patched`'s grid, where a repeat is two of u and 2.309 of v.
            let skewed = turned(id, scale * 1.15470054);
            let along = dot(vec2<i32>(u), there.whole.xy);
            let up = dot(vec2<i32>(v), skewed.whole.zw);
            let up_rest = dot(v, skewed.over.zw);
            out.cells = vec2<i32>(2 * along - up, 2 * up);
            out.rest = vec2<f32>(2.0 * out.turn.x - up_rest, 2.0 * up_rest);
        }
    }
    return out;
}

/// The unit vector from `at` to the eye: a camera without perspective looks
/// the same way everywhere.
fn eye_direction(at: vec3<f32>) -> vec3<f32> {
    if (scene.orthographic == 1u) {
        return -normalize(vec3<f32>(scene.view_proj[0].z, scene.view_proj[1].z, scene.view_proj[2].z));
    }
    return normalize(scene.camera_pos - at);
}

// ─── Where a texel of the maps lies ─────────────────────────────────────────

/// Where the maps are read, and how that changes across the pixel quad. In
/// patches (`SURFACE_SCATTER`), the three whose corners the pixel lies between
/// and the share of each.
struct Spot {
    uv: vec2<f32>,
    dx: vec2<f32>,
    dy: vec2<f32>,
    shift_a: vec2<f32>,
    shift_b: vec2<f32>,
    shift_c: vec2<f32>,
    share: vec3<f32>,
};

/// Two numbers of 0 to 1 for a corner of the patches' grid.
fn patch_shift(corner: vec2<i32>) -> vec2<f32> {
    // Integers, so a far corner is as random as a near one (pcg2d, Jarzynski
    // and Olano 2020).
    var v = bitcast<vec2<u32>>(corner) * 1664525u + 1013904223u;
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    return vec2<f32>(v & vec2<u32>(0xffffu)) / 65536.0;
}

// How many patches a repeat of the maps is wide.
const PATCHES: f32 = 2.0;

/// The patches at `spot`: a grid of triangles over the layout, each corner
/// with a patch of its own round it (Heitz and Neyret 2018, "High-Performance
/// By-Example Noise using a Histogram-Preserving Blending Operator"; weights
/// as Mikkelsen 2022, "Practical Real-Time Hex-Tiling").
fn patched(spot: Spot, one: Laid) -> Spot {
    let at = spot.uv * PATCHES;
    var skewed = vec2<f32>(at.x - at.y * 0.57735027, at.y * 1.15470054);
    if (SURFACE_WORLD) {
        skewed = skewed + one.rest;
    }
    let cell = floor(skewed);
    let part = skewed - cell;
    let left = 1.0 - part.x - part.y;
    var first = vec2<i32>(cell);
    if (SURFACE_WORLD) {
        first = first + one.cells;
    }
    // Which half of the cell is chosen, not branched to: every `patch_shift`
    // written here is one more in each place that reads the maps.
    let lower = left > 0.0;
    var out = spot;
    out.share = select(vec3<f32>(-left, 1.0 - part.y, 1.0 - part.x), vec3<f32>(left, part.y, part.x), lower);
    out.shift_a = patch_shift(first + select(vec2<i32>(1, 1), vec2<i32>(0, 0), lower));
    out.shift_b = patch_shift(first + select(vec2<i32>(1, 0), vec2<i32>(0, 1), lower));
    out.shift_c = patch_shift(first + select(vec2<i32>(0, 1), vec2<i32>(1, 0), lower));
    // One patch at a time over most of it: a mean of three is a blur. A share
    // that would change nothing is none, and its texels are not read.
    let sharp = out.share * out.share * out.share;
    out.share = sharp * sharp * out.share;
    out.share = select(out.share, vec3<f32>(0.0), out.share < vec3<f32>(0.004 * (out.share.x + out.share.y + out.share.z)));
    out.share = out.share / (out.share.x + out.share.y + out.share.z);
    return out;
}

/// `spot` with the maps laid as `one` says.
fn scaled(spot: Spot, one: Laid) -> Spot {
    var out = spot;
    out.uv = spot.uv * one.scale;
    out.dx = spot.dx * one.scale;
    out.dy = spot.dy * one.scale;
    if (SURFACE_SCATTER) {
        out = patched(out, one);
    }
    if (SURFACE_WORLD) {
        out.uv = out.uv + one.turn;
    }
    return out;
}

/// What each patch at `spot` has of `map`; nothing for one that counts for none.
struct Taps {
    a: vec4<f32>,
    b: vec4<f32>,
    c: vec4<f32>,
};

fn taps(map: texture_2d<f32>, spot: Spot) -> Taps {
    var out: Taps;
    if (spot.share.x > 0.0) {
        out.a = textureSampleGrad(map, material_sampler, spot.uv + spot.shift_a, spot.dx, spot.dy);
    }
    if (spot.share.y > 0.0) {
        out.b = textureSampleGrad(map, material_sampler, spot.uv + spot.shift_b, spot.dx, spot.dy);
    }
    if (spot.share.z > 0.0) {
        out.c = textureSampleGrad(map, material_sampler, spot.uv + spot.shift_c, spot.dx, spot.dy);
    }
    return out;
}

fn tap(map: texture_2d<f32>, spot: Spot) -> vec4<f32> {
    if (SURFACE_SCATTER) {
        let each = taps(map, spot);
        return each.a * spot.share.x + each.b * spot.share.y + each.c * spot.share.z;
    }
    return textureSampleGrad(map, material_sampler, spot.uv, spot.dx, spot.dy);
}

/// Which sizes of the maps a pixel reads: `near`, and `far`, that one's share.
struct Grain {
    near: Laid,
    far: Laid,
    share: f32,
};

// ─── Depth ──────────────────────────────────────────────────────────────────

// The most steps an eye's ray takes through the heights, and a light's. One
// along the surface passes many texels: with too few it goes through what is
// thin.
const EYE_STEPS: f32 = 64.0;
const LIGHT_STEPS: f32 = 16.0;
// The sine of the flattest angle a ray is followed at: past it, it goes no farther.
const LEAST_RISE: f32 = 0.08;
// How far over a light's ray a height takes all of it, as a slope: the
// shadows' softness.
const LIGHT_SPREAD: f32 = 0.12;

/// Which texels of the heights a pixel reads.
struct Heights {
    grain: Grain,
    // The level of what is laid as `grain.near` says.
    level: f32,
    // How high water stands in them: a ray comes down on that.
    water: f32,
};

fn height_tap(uv: vec2<f32>, one: Laid, level: f32) -> f32 {
    var spot: Spot;
    spot.uv = uv;
    spot = scaled(spot, one);
    if (SURFACE_SCATTER) {
        var height = 0.0;
        if (spot.share.x > 0.0) {
            height = textureSampleLevel(ramp_texture, material_sampler, spot.uv + spot.shift_a, level).r * spot.share.x;
        }
        if (spot.share.y > 0.0) {
            height += textureSampleLevel(ramp_texture, material_sampler, spot.uv + spot.shift_b, level).r * spot.share.y;
        }
        if (spot.share.z > 0.0) {
            height += textureSampleLevel(ramp_texture, material_sampler, spot.uv + spot.shift_c, level).r * spot.share.z;
        }
        return height;
    }
    return textureSampleLevel(ramp_texture, material_sampler, spot.uv, level).r;
}

/// The height at `uv`, 0 to 1 at the mesh itself. In the toon ramp's place: a
/// toon surface has no depth.
///
/// ⚠ A compiler puts all of this wherever it is called, and with a copy for each
/// height that is read, Windows' software card never got through the program
/// (docs/RENDERING.md -> "What a lit pixel costs"). Read several in a loop with
/// one call.
fn height_at(uv: vec2<f32>, heights: Heights) -> f32 {
    let near = height_tap(uv, heights.grain.near, heights.level);
    if (SURFACE_FAR && heights.grain.share > 0.0) {
        let far_level = max(heights.level + log2(heights.grain.far.scale / heights.grain.near.scale), 0.0);
        return mix(near, height_tap(uv, heights.grain.far, far_level), heights.grain.share);
    }
    return near;
}

/// `height_at`, or the water over it.
fn top_at(uv: vec2<f32>, heights: Heights) -> f32 {
    if (SURFACE_WEAR) {
        return max(height_at(uv, heights), heights.water);
    }
    return height_at(uv, heights);
}

fn height_size() -> vec2<f32> {
    return vec2<f32>(textureDimensions(ramp_texture));
}

/// The level of the heights a pixel reads: between the one its shorter side
/// asks for, which shimmers from afar, and the longer's, which is flat there.
fn height_level(duv_dx: vec2<f32>, duv_dy: vec2<f32>) -> f32 {
    let size = height_size();
    let texels = abs(duv_dx.x * duv_dy.y - duv_dy.x * duv_dx.y) * size.x * size.y;
    return max(0.5 * log2(max(texels, 1e-12)), 0.0);
}

/// How many steps take a ray over `shift` of the heights without missing much
/// that a pixel shows.
fn steps_over(shift: vec2<f32>, heights: Heights, fewest: f32, most: f32) -> f32 {
    return clamp(ceil(length(shift * height_size()) * (heights.grain.near.scale * exp2(-heights.level) * 0.75)), fewest, most);
}

/// Where a ray from `uv` lands that moves `shift` on its way down to height 0:
/// the UV, and the height there.
fn land(uv: vec2<f32>, shift: vec2<f32>, heights: Heights) -> vec3<f32> {
    let steps = steps_over(shift, heights, 6.0, EYE_STEPS);
    let count = u32(steps);
    var above = 1.0;
    var above_gap = 1.0;
    var under = 1.0;
    var under_gap = 1.0;
    // The first at the mesh itself.
    for (var i: u32 = 0u; i <= u32(EYE_STEPS) && i <= count && under_gap > 0.0; i = i + 1u) {
        above = under;
        above_gap = under_gap;
        under = 1.0 - f32(i) / steps;
        under_gap = under - top_at(uv + shift * (1.0 - under), heights);
    }
    if (under >= 1.0) {
        return vec3<f32>(uv, 1.0);
    }
    // Between the last point over the surface and the first under it, by where
    // a straight slope between them would be met. In a hollow that is always
    // over it, so neither end is the answer: the last meeting is.
    var between = mix(above, under, above_gap / max(above_gap - under_gap, 1e-5));
    for (var i: u32 = 0u; i < 2u; i = i + 1u) {
        let gap = between - top_at(uv + shift * (1.0 - between), heights);
        if (gap > 0.0) {
            above = between;
            above_gap = gap;
        } else {
            under = between;
            under_gap = gap;
        }
        between = mix(above, under, above_gap / max(above_gap - under_gap, 1e-5));
    }
    return vec3<f32>(uv + shift * (1.0 - between), between);
}

/// How much of a light gets past the heights to `uv`, 1 all of it: `shift` is
/// how far its ray goes until it is out, `rise` the sine of its angle, both of
/// the whole depth. Softer the farther off what is in its way.
fn light_past_heights(uv: vec2<f32>, shift: vec2<f32>, heights: Heights, rise: f32) -> f32 {
    // From the heights themselves: the eye's ray came to a hair over or under
    // them. And no step is shorter than a texel, or a surface shades itself in
    // specks by what its heights were rounded to.
    let height = top_at(uv, heights);
    let way = shift * (1.0 - height);
    let steps = steps_over(way, heights, 1.0, LIGHT_STEPS);
    let count = u32(steps);
    var taken = 0.0;
    for (var i: u32 = 1u; i < u32(LIGHT_STEPS) && i < count; i = i + 1u) {
        let part = f32(i) / steps;
        let over = height_at(uv + way * part, heights) - mix(height, 1.0, part) - 0.01;
        taken = max(taken, over * rise / (part * (1.0 - height) * LIGHT_SPREAD));
    }
    return 1.0 - min(taken, 1.0);
}

/// How the heights lean the surface at `uv`, `depth` metres from black to white.
fn lean_of_heights(lay: Lay, uv: vec2<f32>, heights: Heights, depth: f32) -> vec3<f32> {
    let texel = exp2(heights.level) / (height_size() * heights.grain.near.scale);
    // What is right less what is left, and the same of the layout's other way.
    var along = vec2<f32>(0.0);
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let way = select(vec2<f32>(0.0, 1.0), vec2<f32>(1.0, 0.0), i < 2u) * select(1.0, -1.0, (i & 1u) == 1u);
        along = along + way * height_at(uv + way * texel, heights);
    }
    return (lay.along_u * (along.x / (2.0 * texel.x)) + lay.along_v * (along.y / (2.0 * texel.y))) * -depth;
}

/// Where in one layout of the maps a pixel's ray comes down.
struct Landing {
    lay: Lay,
    uv: vec2<f32>,
    // How high that is, and how deep black is here (0: flat).
    height: f32,
    depth: f32,
    heights: Heights,
    // The size its detail is laid in.
    detail: Laid,
    // The point of the mesh right over it.
    over: vec3<f32>,
};

/// `depth` metres under the mesh at the most; `step` as `grain_of` has it;
/// `water` how high that stands, 0 to 1.
fn landing_at(at: vec3<f32>, mesh_normal: vec3<f32>, side: Side, dx: vec2<f32>, dy: vec2<f32>, depth: f32, step: f32, water: f32, id: u32) -> Landing {
    let lay = side.lay;
    let uv = side.uv;
    var landing: Landing;
    landing.lay = lay;
    landing.uv = uv;
    landing.height = 1.0;
    landing.over = at;
    var sizes = vec3<f32>(1.0, 1.0, 0.0);
    if (SURFACE_FAR) {
        sizes = grain_of(at, lay, step);
        landing.heights.grain.far = laid(sizes.y, side, id);
    }
    landing.heights.grain.near = laid(sizes.x, side, id);
    landing.heights.grain.share = sizes.z;
    if (SURFACE_DETAIL) {
        landing.detail = laid(surfaces[id].range.x, side, id);
    }
    landing.heights.water = water;
    if (SURFACE_DEPTH || SURFACE_HOLLOWS) {
        landing.heights.level = height_level(dx * sizes.x, dy * sizes.x);
    }
    if (SURFACE_DEPTH) {
        landing.depth = depth;
        if (depth > 0.0) {
            let to_eye = eye_direction(at);
            let facing = dot(mesh_normal, to_eye);
            let slide = (mesh_normal * facing - to_eye) / max(facing, LEAST_RISE);
            let landed = land(uv, uv_along(lay, slide) * depth, landing.heights);
            landing.uv = landed.xy;
            landing.height = landed.z;
            landing.over = at + slide * (depth * (1.0 - landed.z));
        }
    }
    return landing;
}

// ─── What the maps say ──────────────────────────────────────────────────────

/// What the maps say at one place.
struct Look {
    base: vec4<f32>,
    emissive: vec3<f32>,
    // How much of the light from around reaches here.
    occlusion: f32,
    // glTF packing: green = roughness, blue = metallic.
    surface: vec3<f32>,
    // How far the slopes too small for a pixel are from their mean.
    spread: f32,
    // All that leans the normal (`lean_of`).
    lean: vec3<f32>,
};

fn added(one: Look, two: Look, share: f32) -> Look {
    return Look(
        one.base + two.base * share,
        one.emissive + two.emissive * share,
        one.occlusion + two.occlusion * share,
        one.surface + two.surface * share,
        one.spread + two.spread * share,
        one.lean + two.lean * share,
    );
}

/// The mesh's second UV layout under a pixel. What a file lays out there is
/// baked for its mesh, so it stays where the mesh has it.
struct Second {
    spot: Spot,
    lay: Lay,
};

fn on_second(in: VertexOut, map: u32) -> bool {
    return LIT_UV1 && (u32(in.pbr.w + 0.5) & map) != 0u;
}

fn spot_of(in: VertexOut, map: u32, first: Spot, second: Second) -> Spot {
    if (on_second(in, map)) {
        return second.spot;
    }
    return first;
}

/// Every map at `at`, with derivatives given: this is past a branch.
fn read_look(in: VertexOut, at: Spot, lay: Lay, second: Second) -> Look {
    var first = at;
    var look: Look;
    if (SURFACE_SCATTER) {
        // Where two patches meet the brighter one wins, so the edge between
        // them follows what is in the picture.
        let each = taps(base_color_texture, first);
        let luma = vec3<f32>(0.2126, 0.7152, 0.0722);
        let weight = first.share * (vec3<f32>(dot(each.a.rgb, luma), dot(each.b.rgb, luma), dot(each.c.rgb, luma)) + 0.05);
        first.share = weight / (weight.x + weight.y + weight.z);
        look.base = each.a * first.share.x + each.b * first.share.y + each.c * first.share.z;
    } else {
        look.base = tap(base_color_texture, first);
    }
    look.emissive = tap(emissive_texture, spot_of(in, UV1_EMISSIVE, first, second)).rgb;
    let surface = tap(metallic_roughness_texture, spot_of(in, UV1_SURFACE, first, second));
    look.surface = surface.rgb;
    var occlusion = surface.r;
    if (LIT_OCCLUSION_MAP) {
        occlusion = tap(occlusion_texture, spot_of(in, UV1_OCCLUSION, first, second)).r;
    }
    look.occlusion = 1.0 + in.pbr.z * (occlusion - 1.0);
    // A scale of 0 is every surface without a normal map.
    if (in.emissive.w != 0.0) {
        let bent = texel_normal(tap(normal_map_texture, spot_of(in, UV1_NORMAL, first, second)).xyz);
        if (on_second(in, UV1_NORMAL)) {
            look.lean = lean_of(second.lay, bent, in.emissive.w);
        } else {
            look.lean = lean_of(lay, bent, in.emissive.w);
        }
    }
    return look;
}

/// All the maps say where a ray came down.
fn look_at(in: VertexOut, landing: Landing, dx: vec2<f32>, dy: vec2<f32>, second: Second, id: u32) -> Look {
    let grain = landing.heights.grain;
    let spot = Spot(landing.uv, dx, dy, vec2<f32>(0.0), vec2<f32>(0.0), vec2<f32>(0.0), vec3<f32>(1.0, 0.0, 0.0));
    var look = read_look(in, scaled(spot, grain.near), landing.lay, second);
    if (SURFACE_FAR && grain.share > 0.0) {
        let larger = read_look(in, scaled(spot, grain.far), landing.lay, second);
        var none: Look;
        look = added(added(none, look, 1.0 - grain.share), larger, grain.share);
    }
    if (SURFACE_DETAIL) {
        let often = landing.detail.scale;
        let hard = surfaces[id].range.y;
        // In the face shadow's place, which only a toon surface has. Its blue
        // is what its smaller levels leave out (`assets/detail_map.zig`).
        let fine = textureSampleGrad(face_shadow_texture, material_sampler, landing.uv * often + landing.detail.turn, dx * often, dy * often);
        look.lean = look.lean + lean_of(landing.lay, texel_normal(vec3<f32>(fine.xy, 0.0)), hard);
        look.spread = look.spread + fine.b * fine.b * hard * hard;
    }
    if (SURFACE_DEPTH) {
        let bend = surfaces[id].depth.z;
        if (bend > 0.0) {
            look.lean = look.lean + lean_of_heights(landing.lay, landing.uv, landing.heights, surfaces[id].depth.x * bend);
        }
    }
    return look;
}

/// `roughness` with slopes too small to see, as far apart as `spread` says.
fn rougher(roughness: f32, spread: f32) -> f32 {
    let alpha = roughness * roughness;
    return min(sqrt(sqrt(alpha * alpha + spread)), 1.0);
}

/// A surface as one pixel sees it, before any light.
struct Seen {
    albedo: vec3<f32>,
    alpha: f32,
    emissive: vec3<f32>,
    metallic: f32,
    normal: vec3<f32>,
    roughness: f32,
    // The mesh's own normal.
    mesh_normal: vec3<f32>,
    occlusion: f32,
    // Not drawn: cut out, faded out, or past the mesh's edge.
    gone: bool,
    // Where in its heights it is, for the light that has to come past them.
    landing: Landing,
};

/// What a pixel of the mesh shows. Takes its own derivatives, so it is called
/// before the first branch on the pixel (see `read_maps`).
fn see(in: VertexOut) -> Seen {
    let dp_dx = dpdx(in.world_position);
    let dp_dy = dpdy(in.world_position);
    let duv_dx = dpdx(in.uv);
    let duv_dy = dpdy(in.uv);
    // What the maps are read with, and how wide a pixel is taken to be: as sharp
    // as the screen, however large the scene is drawn. A layout is worked out
    // from the four above, which belong together.
    let read_x = duv_dx * scene.gradient_scale;
    let read_y = duv_dy * scene.gradient_scale;
    let pixel = pixel_side(dp_dx, dp_dy) * scene.gradient_scale;
    let id = u32(in.style + 0.5);
    let mesh_normal = normalize(in.world_normal);
    var seen: Seen;
    seen.mesh_normal = mesh_normal;

    // From where it moves nothing by a pixel the surface is flat.
    var depth = 0.0;
    if (SURFACE_DEPTH) {
        depth = surfaces[id].depth.x;
        depth = depth * saturate(depth / max(pixel, 1e-8) - 0.75);
    }
    var water = 0.0;
    var place: Place;
    if (SURFACE_WEAR) {
        place = place_of(in, wears[u32(surfaces[id].range.w)], mesh_normal, pixel, bend_of(dpdx(in.world_normal), dpdy(in.world_normal), dp_dx, dp_dy), read_x.xy, read_y.xy);
        water = place.line;
    }
    var second: Second;
    if (LIT_UV1) {
        second.spot = Spot(in.uv.zw, read_x.zw, read_y.zw, vec2<f32>(0.0), vec2<f32>(0.0), vec2<f32>(0.0), vec3<f32>(1.0, 0.0, 0.0));
        if (on_second(in, UV1_NORMAL)) {
            second.lay = lay_of(mesh_normal, dp_dx, dp_dy, duv_dx.zw, duv_dy.zw);
        }
    }

    var look: Look;
    var outside = false;
    // What the layout `seen.landing` is in is read with.
    var across_x = read_x.xy;
    var across_y = read_y.xy;
    let step = surfaces[id].range.z;
    if (SURFACE_WORLD) {
        let point = vec4<f32>(in.world_position, 1.0);
        let at = vec3<f32>(dot(surfaces[id].place_x, point), dot(surfaces[id].place_y, point), dot(surfaces[id].place_z, point));
        let facing = vec3<f32>(dot(surfaces[id].place_x.xyz, mesh_normal), dot(surfaces[id].place_y.xyz, mesh_normal), dot(surfaces[id].place_z.xyz, mesh_normal));
        // Each side by how squarely it is faced; one that hardly counts is not read.
        var shares = max(abs(facing) - vec3<f32>(0.25), vec3<f32>(0.0));
        shares = shares * shares * shares;
        shares = select(shares, vec3<f32>(0.0), shares < vec3<f32>(0.01 * (shares.x + shares.y + shares.z)));
        shares = shares / (shares.x + shares.y + shares.z);
        var most = 0.0;
        for (var axis: u32 = 0u; axis < 3u; axis = axis + 1u) {
            let share = dot(shares, vec3<f32>(vec3<u32>(axis) == vec3<u32>(0u, 1u, 2u)));
            if (share > 0.0) {
                let side = side_at(axis, at, facing, id);
                let dx = uv_along(side.lay, dp_dx) * scene.gradient_scale;
                let dy = uv_along(side.lay, dp_dy) * scene.gradient_scale;
                let landing = landing_at(in.world_position, mesh_normal, side, dx, dy, depth, step, water, id);
                look = added(look, look_at(in, landing, dx, dy, second, id), share);
                if (share > most) {
                    most = share;
                    seen.landing = landing;
                    across_x = dx;
                    across_y = dy;
                }
            }
        }
    } else {
        let whole = Side(lay_of(mesh_normal, dp_dx, dp_dy, duv_dx.xy, duv_dy.xy), in.uv.xy, vec3<f32>(0.0), vec3<f32>(0.0));
        seen.landing = landing_at(in.world_position, mesh_normal, whole, across_x, across_y, depth, step, water, id);
        look = look_at(in, seen.landing, across_x, across_y, second, id);
        if (SURFACE_CUT) {
            outside = any(seen.landing.uv < surfaces[id].bounds.xy) || any(seen.landing.uv > surfaces[id].bounds.zw);
        }
    }

    seen.albedo = in.material.xyz * look.base.rgb;
    seen.alpha = in.material.w;
    seen.emissive = in.emissive.xyz * look.emissive;
    seen.metallic = clamp(in.pbr.x * look.surface.b, 0.0, 1.0);
    seen.roughness = max(in.pbr.y * look.surface.g, 0.04);
    if (SURFACE_DETAIL) {
        seen.roughness = rougher(seen.roughness, look.spread);
    }
    seen.occlusion = look.occlusion;
    seen.normal = normalize(mesh_normal + look.lean - mesh_normal * dot(mesh_normal, look.lean));
    if (SURFACE_WEAR) {
        let file = wears[u32(surfaces[id].range.w)].maps.x;
        var lie = Lie(0.5, Seen01(0.0, 0.0), Seen01(0.0, 0.0), 0.0);
        if (SURFACE_DEPTH || SURFACE_HOLLOWS) {
            lie = lie_in_heights(seen.landing.uv, seen.landing.heights, file);
        } else if (in.emissive.w != 0.0 && !on_second(in, UV1_NORMAL)) {
            let near = seen.landing.heights.grain.near;
            lie = lie_in_normals(Spot(seen.landing.uv * near.scale + near.turn, across_x * near.scale, across_y * near.scale, vec2<f32>(0.0), vec2<f32>(0.0), vec2<f32>(0.0), vec3<f32>(1.0, 0.0, 0.0)), file);
        }
        seen = worn(seen, wears[u32(surfaces[id].range.w)], place, lie);
    }
    // What the sky does lies on all of it; an unlit one shows as it is.
    if (LIT_WEATHER && in.unlit < 0.5) {
        let out = env_weathered(in.world_position, mesh_normal, env_weather_share(in.pbr.w), Weathered(seen.albedo, seen.metallic, seen.roughness, seen.occlusion, seen.normal, 0.0, 0.0));
        seen.albedo = out.albedo;
        seen.metallic = out.metallic;
        seen.roughness = out.roughness;
        seen.occlusion = out.occlusion;
        seen.normal = out.normal;
    }
    // Last, so that nothing lies where the picture has a hole.
    seen.alpha = seen.alpha * look.base.a;
    seen.gone = outside || (LIT_HOLES && ((in.alpha_cutoff > 0.0 && seen.alpha < in.alpha_cutoff) || faded_out(in.fade, in.clip_position.xy)));
    return seen;
}

/// `shade_maps` for what `see` finds: the same lights, shadows and fog, but
/// that a light has to come past the heights.
fn shade_surface(in: VertexOut) -> Shaded {
    let seen = see(in);
    let asks = in.world_position + probe_nearer(in.world_position, dpdx(in.world_position), dpdy(in.world_position));
    // ONE `discard` for everything that is not drawn (see `shade_maps`).
    if ((LIT_HOLES || SURFACE_CUT) && seen.gone) {
        discard;
    }
    let receives_shadows = in.receive_shadows > 0.5;
    let under = seen.landing.depth * (1.0 - seen.landing.height);
    // The sun's shadow is looked up where its ray passes the mesh, as below.
    var sunlit = in.world_position;
    if (SURFACE_DEPTH && under > 0.0) {
        let toward = -sun_meets_away();
        let facing = dot(seen.mesh_normal, toward);
        sunlit = seen.landing.over + (toward - seen.mesh_normal * facing) * (under / max(facing, LEAST_RISE));
    }
    sun_see(in.world_normal, sunlit, in.clip_position.xy, SHADOW_TENT_PBR, receives_shadows && in.unlit <= 0.5);
    let fog = fog_factor(in.world_position);
    if (in.unlit > 0.5) {
        return Shaded(seen.albedo + seen.emissive, seen.alpha, true, fog);
    }
    let view_dir = normalize(scene.camera_pos - in.world_position);
    let f0 = mix(vec3<f32>(0.04), seen.albedo, seen.metallic);
    var color: vec3<f32>;
    if (!env_active()) {
        color = seen.albedo * scene.ambient * seen.occlusion;
    } else if (PROBE_LIT) {
        color = probe_ambient(asks, seen.mesh_normal, seen.normal, view_dir, seen.albedo, seen.metallic, seen.roughness) * seen.occlusion;
    } else {
        color = ambient_image_based(seen.normal, view_dir, seen.albedo, seen.metallic, seen.roughness, f0) * seen.occlusion;
    }

    let height_shadow = surfaces[u32(in.style + 0.5)].depth.y;
    let cluster = cluster_offsets[get_cluster_index(in.clip_position)];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        var contribution = calculate_light_pbr(light, in.world_position, seen.normal, view_dir, seen.albedo, seen.metallic, seen.roughness, f0);
        // The shadow maps hold the mesh and not its heights, so they are asked
        // where the light's ray passes the mesh.
        var enters = in.world_position;
        if (SURFACE_DEPTH && under > 0.0) {
            let light_dir = light_direction(light, in.world_position);
            let facing = dot(seen.mesh_normal, light_dir);
            let rise = max(facing, LEAST_RISE);
            let slide = (light_dir - seen.mesh_normal * facing) / rise;
            enters = seen.landing.over + slide * under;
            if (receives_shadows && height_shadow > 0.0 && light.params.z > 0.5 && max(max(contribution.r, contribution.g), contribution.b) > 0.0) {
                let past = light_past_heights(seen.landing.uv, uv_along(seen.landing.lay, slide) * seen.landing.depth, seen.landing.heights, rise);
                contribution = contribution * mix(1.0, past, height_shadow);
            }
        }
        color += contribution * light_shadow(light, light_idx, enters, seen.normal, receives_shadows);
    }
    color += seen.emissive;
    return Shaded(color, seen.alpha, false, fog);
}

@fragment
fn fs_surface(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    let shaded = shade_surface(surf);
    var color = shaded.color;
    // As `fs_main`: a lit pixel meets the fog and the air as radiance, an unlit
    // one as the picture shows it. `air_over` and `air_over_shown`, but that the
    // air is looked up in one place for both.
    let air = air_before(in.world_position);
    if (!shaded.unlit) {
        color = aces_filmic(mix(color, env.fog_color.rgb, shaded.fog) * air.through + air.light);
    } else {
        color = mix(color, aces_filmic(env.fog_color.rgb), shaded.fog) * air.through + aces_filmic(air.light);
    }
    return vec4<f32>(air_smooth(pow(saturate(color), vec3<f32>(1.0 / 2.2)), in.clip_position), shaded.alpha);
}

@fragment
fn fs_surface_hdr(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    let shaded = shade_surface(surf);
    let color = mix(shaded.color, env.fog_color.rgb, shaded.fog);
    return vec4<f32>(air_over(color, in.world_position), shaded.alpha);
}
