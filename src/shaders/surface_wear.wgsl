// What time leaves on a surface (docs/RENDERING.md -> "Wear"): bare edges, dirt
// in the hollows, moss, dust, water and snow, each as much as `SurfaceWear`
// says, where it would gather: by which way the surface faces, by how high its
// texels lie, by how it is bent, and by noise. After `pbr_surface.wgsl`.
//
// Each lies over what was there before it, from the bottom up, and where it is
// thin the higher texels stand out of it. From afar, where a pixel is too wide
// for its hollows and its noise, it has what is on them on average.

// The surface wears something.
override SURFACE_WEAR: bool = false;
// A height map that only says where that gathers: the surface is flat.
override SURFACE_HOLLOWS: bool = false;

/// The numbers of one worn surface. Mirrors `WearParams` in
/// `gpu/surface_pipeline.zig`, 192 bytes.
struct Wear {
    // How much of each, 0 to 1: .x dirt, .y dust, .z moss, .w snow.
    amounts: vec4<f32>,
    // .x water; .y bare edges; .z patches of noise a metre; .w who painted
    // where it lies (0 nobody, 1 a picture, 2 the mesh's own colours).
    more: vec4<f32>,
    // Linear RGB each; .a of the edge: how much of a metal it is; .a of the
    // dirt: 1 where it stays on the skin of what bends; .a of the dust, the moss
    // and the snow: how many times 500 patches the world's origin has moved
    // along x, y and z, beyond what `place` adds.
    dirt: vec4<f32>,
    dust: vec4<f32>,
    moss: vec4<f32>,
    snow: vec4<f32>,
    edge: vec4<f32>,
    // The metres the noise lies in: the rows of what takes a point there.
    place_x: vec4<f32>,
    place_y: vec4<f32>,
    place_z: vec4<f32>,
    // Takes the first UV layout back to the mesh's own: times .xy, plus .zw.
    mask: vec4<f32>,
    // .x log2 of the longer side of the file its hollows and edges are read from,
    // whichever of its levels are in memory; 0 without one.
    maps: vec4<f32>,
};

@group(3) @binding(1) var<storage, read> wears: array<Wear>;
// Where somebody painted it: red dirt and dust, green moss and snow, blue
// water, alpha bare edges.
@group(3) @binding(2) var wear_texture: texture_2d<f32>;
// The mesh's own colours, four bytes a vertex; one white one for a mesh without.
@group(3) @binding(3) var<storage, read> vertex_colors: array<u32>;
// Where the vertices of a morphed mesh are at rest, three numbers each; one
// number for a mesh whose own positions say so.
@group(3) @binding(4) var<storage, read> rest_positions: array<f32>;

/// `lit_vertex` with the mesh's own colours, and where it would be if no bone
/// and no morph moved it.
fn worn_vertex(in: VertexIn, index: u32) -> VertexOut {
    var out = lit_vertex(in);
    if (index < arrayLength(&vertex_colors)) {
        out.color = unpack4x8unorm(vertex_colors[index]);
    }
    var rest = in.position;
    if (index * 3u + 2u < arrayLength(&rest_positions)) {
        rest = vec3<f32>(rest_positions[index * 3u], rest_positions[index * 3u + 1u], rest_positions[index * 3u + 2u]);
    }
    out.at_rest = (mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3) * vec4<f32>(rest, 1.0)).xyz;
    return out;
}

@vertex
fn vs_worn(in: VertexIn, @builtin(vertex_index) index: u32) -> VertexOut {
    return worn_vertex(in, index);
}

// ─── Noise ──────────────────────────────────────────────────────────────────

/// Numbers of 0 to 1 out of whole ones (two rounds of multiply and shift).
fn scrambled(sums: vec4<u32>) -> vec4<f32> {
    var v = sums;
    v = (v ^ (v >> vec4<u32>(15u))) * 0x2c1b3c6du;
    v = (v ^ (v >> vec4<u32>(12u))) * 0x297a2d39u;
    return vec4<f32>((v ^ (v >> vec4<u32>(15u))) >> vec4<u32>(8u)) / 16777216.0;
}

/// Smooth noise of 0 to 1, a value a unit, `far` whole ones from `at`.
fn soft_noise(at: vec3<f32>, far: vec3<u32>) -> f32 {
    let whole = floor(at);
    let part = at - whole;
    let blend = part * part * (3.0 - 2.0 * part);
    // A step along each axis adds an odd number of its own, so the eight
    // corners of a cell are sums and not eight times three products. They start
    // from a number, or the world's middle would always have nothing.
    let cell = (bitcast<vec3<u32>>(vec3<i32>(whole)) + far) * vec3<u32>(0x9e3779b1u, 0x85ebca77u, 0xc2b2ae3du);
    let near = vec4<u32>(cell.x + cell.y + cell.z) + vec4<u32>(0x3c6ef372u, 0xdaa66d23u, 0xc25abde9u, 0x6092379au);
    let face = mix(scrambled(near), scrambled(near + 0xc2b2ae3du), blend.z);
    let edge = mix(face.xz, face.yw, blend.x);
    return mix(edge.x, edge.y, blend.y);
}

/// What a pixel shows of something of 0 to 1: how much there is of it, and how
/// far that is from what it was before the pixel took the mean of it.
struct Seen01 {
    value: f32,
    lost: f32,
};

/// Two sizes of noise, spread over 0 to 1, for a pixel `pixel` units wide, that
/// lies `turns` hundreds of units from `at`: both sizes are whole there.
fn seen_noise(at: vec3<f32>, pixel: f32, turns: vec3<u32>) -> Seen01 {
    let shown = saturate(2.0 - 2.5 * pixel);
    if (shown <= 0.0) {
        return Seen01(0.5, 1.0);
    }
    var value = soft_noise(at, turns * 100u);
    let fine = saturate(2.0 - 7.0 * pixel);
    if (fine > 0.0) {
        value = mix(value, soft_noise(at * 2.83 + 17.3, turns * 283u), 0.36 * fine);
    }
    return Seen01(mix(0.5, smoothstep(0.2, 0.8, value), shown), 1.0 - shown);
}

// How far one of these noises is from its mean, as a standard deviation.
const ONE_NOISE: f32 = 0.28;

/// Two noises in one, `part` of it the finer; `lost` is a standard deviation.
fn mixed(coarse: Seen01, fine: Seen01, part: f32) -> Seen01 {
    let unseen = vec2<f32>(coarse.lost * (2.0 - coarse.lost), fine.lost * (2.0 - fine.lost));
    return Seen01(mix(coarse.value, fine.value, part), ONE_NOISE * length(vec2<f32>(1.0 - part, part) * sqrt(unseen)));
}

/// `x` of -1 to 1, times itself sixteen times: next to nothing but at the ends.
fn at_ends(x: f32) -> f32 {
    let square = x * x;
    let eighth = square * square * square * square;
    return x * eighth * eighth;
}

/// What `amount` of a surface has more of than this, of two noises `mixed` with
/// a third or so of the finer: measured, half way between a floor at 0, where
/// the numbers are spread widest, and one at any other height.
fn above_which(amount: f32) -> f32 {
    let x = 1.0 - 2.0 * amount;
    return 0.5 + x * (0.318 + 0.07 * x * x) + 0.112 * at_ends(x);
}

/// How much is covered of a place that has `over` more of what a thing gathers
/// by than the `amount` of the surface that has most of it, over an edge `soft`
/// wide: so `amount` is the share of it all, nothing at 0 and everything at 1.
/// `unseen` is the standard deviation of what the pixel only knows the mean of:
/// the edge is as much wider about the same middle, which is how much of it is
/// covered on average.
fn share_covered(amount: f32, over: f32, soft: f32, unseen: f32) -> f32 {
    let wide = sqrt(soft * soft + 16.0 * unseen * unseen);
    return smoothstep(-0.5 * wide, 0.5 * wide, over - 0.5 * soft * at_ends(1.0 - 2.0 * amount));
}

/// How much of a surface is covered, for `amount` of a thing that gathers where
/// `field` is high, both 0 to 1: nothing at 0, all of it at 1, and between the
/// two the highest of `field` first, over an edge `soft` wide. What that comes
/// to is up to `field`. `unseen` is as in `share_covered`, but four times it.
fn covered(amount: f32, field: f32, soft: f32, unseen: f32) -> f32 {
    let wide = sqrt(soft * soft + unseen * unseen);
    return smoothstep(0.0, wide, field + amount * (1.0 + soft) - 1.0 + (wide - soft) * 0.5);
}

// ─── Where a pixel lies ─────────────────────────────────────────────────────

/// Where a pixel is for what gathers on it, before its maps are read.
struct Place {
    // Two sizes of noise: patches as wide as the wear says, and grit.
    patches: Seen01,
    grit: Seen01,
    // Runs down a wall.
    runs: Seen01,
    // What somebody painted there: .x dirt and dust, .y moss and snow, .z
    // water, .w bare edges.
    painted: vec4<f32>,
    // How the mesh itself is bent: above 0 where it sticks out.
    bend: f32,
    // How high water stands in the heights, 0 to 1.
    line: f32,
};

/// `side` is how wide the pixel is on the surface, in metres; `read_x` and
/// `read_y` are what the mesh's first layout is read with.
fn place_of(in: VertexOut, wear: Wear, mesh_normal: vec3<f32>, side: f32, bend: f32, read_x: vec2<f32>, read_y: vec2<f32>) -> Place {
    let point = vec4<f32>(select(in.world_position, in.at_rest, wear.dirt.a > 0.5), 1.0);
    let at = vec3<f32>(dot(wear.place_x, point), dot(wear.place_y, point), dot(wear.place_z, point)) * wear.more.z;
    let pixel = side * wear.more.z;
    // 500 patches are five hundreds of the first noise, and as many times that
    // of the others as those are finer.
    let rounds = bitcast<vec3<u32>>(vec3<i32>(vec3<f32>(wear.dust.a, wear.moss.a, wear.snow.a)));
    var place: Place;
    place.patches = seen_noise(at, pixel, rounds * 5u);
    place.grit = seen_noise(at * 23.0 + 5.1, pixel * 23.0, rounds * 115u);
    // Only a wall has them, and only dirt.
    if (wear.amounts.x > 0.0 && abs(mesh_normal.y) < 0.9999) {
        place.runs = seen_noise(at * vec3<f32>(11.0, 0.8, 11.0) + 9.7, pixel * 11.0, rounds * vec3<u32>(55u, 4u, 55u));
    }
    place.bend = bend;
    place.painted = vec4<f32>(1.0);
    if (wear.more.w > 1.5) {
        place.painted = in.color;
    } else if (wear.more.w > 0.5) {
        place.painted = textureSampleGrad(wear_texture, material_sampler, in.uv.xy * wear.mask.xy + wear.mask.zw, read_x * wear.mask.xy, read_y * wear.mask.xy);
    }
    // Water stands from an amount of 0.4 on, in the lower patches first, and
    // only on what is level.
    let rises = (wear.more.x * place.painted.z - 0.4) / 0.6;
    place.line = saturate(1.3 * rises + 0.35 - 0.7 * place.patches.value) * saturate(rises * 8.0) * smoothstep(0.93, 0.985, mesh_normal.y);
    return place;
}

/// How the mesh is bent under a pixel, in one over metres: above 0 where it
/// sticks out. A box with hard edges is bent nowhere.
fn bend_of(dn_dx: vec3<f32>, dn_dy: vec3<f32>, dp_dx: vec3<f32>, dp_dy: vec3<f32>) -> f32 {
    return dot(dn_dx, dp_dx) / max(dot(dp_dx, dp_dx), 1e-12) + dot(dn_dy, dp_dy) / max(dot(dp_dy, dp_dy), 1e-12);
}

// What is bent over less than this, in metres, is an edge.
const EDGE: f32 = 0.012;
// How much of a surface is hollows and how much is edges, for a pixel too wide
// to tell.
const HOLLOWS: f32 = 0.2;
const EDGES: f32 = 0.1;
// How much of where dirt lies the hollows say, and not its noise.
const GATHERS: f32 = 0.38;
// A hollow is what lies under the mean of a piece of the maps this many times
// smaller than they are, and an edge what stands out of a piece as many times
// smaller as the second says.
const ROUND: f32 = 32.0;
const RIM: f32 = 128.0;

/// How high the texels of a pixel lie, and how far that is under those round it.
struct Lie {
    high: f32,
    // 0 to 1: how deep in a hollow, and how far out on an edge.
    hollow: Seen01,
    edge: Seen01,
    // 1 where a map says so, 0 where none does.
    told: f32,
};

/// How many of the largest levels of a map are not in memory (docs/ASSETS.md ->
/// "Streamed textures"): what is told from the level a pixel reads has to be the
/// same without them.
fn levels_left_out(file: f32, texels: f32) -> f32 {
    return max(round(file - log2(texels)), 0.0);
}

/// From the heights, where the maps have them.
fn lie_in_heights(uv: vec2<f32>, heights: Heights, file: f32) -> Lie {
    let texels = max(height_size().x, height_size().y);
    let round_level = log2(texels / ROUND);
    let rim_level = log2(texels / RIM);
    let left_out = levels_left_out(file, texels);
    // Here, all around, and close around.
    var high = 0.0;
    var wide = 0.0;
    var rim = 0.0;
    for (var i: u32 = 0u; i < 3u; i = i + 1u) {
        var read = heights;
        if (i == 1u) {
            read.level = max(heights.level, round_level);
        } else if (i == 2u) {
            read.level = max(heights.level, rim_level);
        }
        let height = height_at(uv, read);
        if (i == 0u) {
            high = height;
        } else if (i == 1u) {
            wide = height;
        } else {
            rim = height;
        }
    }
    return Lie(
        high,
        Seen01(saturate((wide - high) * 2.5), saturate((heights.level + left_out) / max(round_level + left_out, 1.0))),
        Seen01(saturate((high - rim) * 4.0), saturate((heights.level + left_out) / max(rim_level + left_out, 1.0))),
        1.0,
    );
}

/// From how the normal map bends, where they have none.
fn lie_in_normals(spot: Spot, file: f32) -> Lie {
    let size = vec2<f32>(textureDimensions(normal_map_texture));
    let side = 0.5 / ROUND;
    let texels = max(length(spot.dx * size), length(spot.dy * size));
    let level = max(log2(max(texels, 1e-6)), log2(max(size.x, size.y) * side));
    let right = texel_normal(textureSampleLevel(normal_map_texture, material_sampler, spot.uv + vec2<f32>(side, 0.0), level).xyz);
    let left = texel_normal(textureSampleLevel(normal_map_texture, material_sampler, spot.uv - vec2<f32>(side, 0.0), level).xyz);
    let down = texel_normal(textureSampleLevel(normal_map_texture, material_sampler, spot.uv + vec2<f32>(0.0, side), level).xyz);
    let up = texel_normal(textureSampleLevel(normal_map_texture, material_sampler, spot.uv - vec2<f32>(0.0, side), level).xyz);
    let bent = (left.x - right.x + down.y - up.y) * 0.8;
    let left_out = levels_left_out(file, max(size.x, size.y));
    let lost = saturate((level + left_out) / max(log2(max(size.x, size.y)) + left_out, 1.0) * 2.0 - 1.0);
    return Lie(saturate(0.5 - bent * 0.5), Seen01(saturate(bent * 2.5), lost), Seen01(saturate(bent * -3.5), lost), 1.0);
}

// ─── What lies on it ────────────────────────────────────────────────────────

/// How much of a place is rubbed bare that sticks out by `edge`.
fn bare_at(amount: f32, edge: f32, place: Place) -> f32 {
    let patches = place.patches;
    let grit = place.grit;
    return covered(amount, edge * 0.45 + (edge * 0.25 + 0.12) * patches.value + grit.value * 0.18, 0.12, length(vec2<f32>((edge * 0.25 + 0.12) * patches.lost, 0.18 * grit.lost)));
}

/// How much of a place is dirty that lies in a hollow by `hollow`, which counts
/// for `weight` of it; `noise` is what it is spread by besides.
fn dirt_at(amount: f32, hollow: f32, weight: f32, noise: Seen01) -> f32 {
    let rest = 1.0 - weight;
    return share_covered(amount, weight * (hollow - 1.0 + amount) + rest * (noise.value - above_which(amount)), 0.28, rest * noise.lost);
}

/// `seen` with `wear` on it.
fn worn(seen: Seen, wear: Wear, place: Place, lie: Lie) -> Seen {
    var out = seen;
    let hollow = saturate(lie.hollow.value - place.bend * EDGE * 2.5);
    let edge = saturate(lie.edge.value + place.bend * EDGE * 3.5);
    let patches = place.patches.value;
    let grit = place.grit.value;
    let floor_like = saturate(seen.normal.y);
    let wall_like = 1.0 - abs(seen.mesh_normal.y);

    // Rubbed bare where it sticks out.
    let rubbed = wear.more.y * place.painted.w;
    if (rubbed > 0.0) {
        let bare = mix(bare_at(rubbed, edge, place), mix(bare_at(rubbed, 0.0, place), bare_at(rubbed, 1.0, place), EDGES), lie.edge.lost);
        out.albedo = mix(out.albedo, wear.edge.rgb * (0.8 + 0.4 * grit), bare);
        out.metallic = mix(out.metallic, wear.edge.a, bare);
        out.roughness = mix(out.roughness, 0.3 + 0.3 * grit, bare);
    }

    // Dirt sits in the hollows, and in runs under them on a wall. Where nothing
    // tells of hollows its patches are all there is to go by.
    let soiled = wear.amounts.x * place.painted.x;
    var grime = 0.0;
    if (soiled > 0.0) {
        let runs = Seen01(mix(patches, place.runs.value, 0.7 * wall_like), mix(place.patches.lost, place.runs.lost, 0.7 * wall_like));
        let noise = mixed(runs, place.grit, 0.36);
        grime = mix(
            dirt_at(soiled, hollow, GATHERS * max(lie.told, hollow), noise),
            mix(dirt_at(soiled, 0.0, GATHERS, noise), dirt_at(soiled, 1.0, GATHERS, noise), HOLLOWS),
            lie.hollow.lost,
        );
        out.albedo = mix(out.albedo, wear.dirt.rgb * (0.6 + 0.8 * mix(grit, patches, 0.35)), grime);
        out.metallic = mix(out.metallic, 0.0, grime);
        out.roughness = mix(out.roughness, 0.82 + 0.16 * grit, grime);
    }

    // Moss: where water stays, less of a wall, on nothing that faces down, and
    // where snow would come last: half of each is seen side by side.
    let grown = wear.amounts.z * place.painted.y;
    var moss = 0.0;
    if (grown > 0.0) {
        let noise = mixed(place.patches, place.grit, 0.333);
        let steep = 0.4 * (1.0 - grown) * (1.0 - grown) * (1.0 - floor_like);
        moss = share_covered(grown, 0.63 * (1.0 - noise.value - above_which(grown)) + 0.2 * hollow - steep, 0.14, length(vec2<f32>(0.63 * noise.lost, 0.025 * lie.hollow.lost)))
            * smoothstep(-0.45, 0.1, seen.mesh_normal.y);
        out.albedo = mix(out.albedo, wear.moss.rgb * (0.45 + 1.1 * grit), moss);
        out.metallic = mix(out.metallic, 0.0, moss);
        out.roughness = mix(out.roughness, 0.95, moss);
    }

    // Dust: a veil on what faces up, as thick as there is of it.
    let veil = wear.amounts.y * place.painted.x * smoothstep(0.1, 0.6, seen.normal.y);
    if (veil > 0.0) {
        let dust = veil * (1.0 + (0.65 * patches + 0.35 * grit - 0.5) * 1.8 * (1.0 - veil)) * (0.7 + 0.2 * grit);
        out.albedo = mix(out.albedo, wear.dust.rgb * (0.88 + 0.24 * patches), dust);
        out.metallic = mix(out.metallic, 0.0, dust);
        out.roughness = mix(out.roughness, 0.95, dust);
    }

    // Water: what soaks it up gets dark, all of it gets smooth, and in the
    // lowest places it stands.
    let water = wear.more.x * place.painted.z;
    var normal = out.normal;
    if (water > 0.0) {
        let damp = covered(water, (1.0 - lie.high) * 0.3 + patches * 0.4 + floor_like * 0.3, 0.6, 0.4 * place.patches.lost);
        let soaks = saturate((out.roughness - 0.3) * 1.6) * (1.0 - out.metallic);
        out.albedo = out.albedo * mix(vec3<f32>(1.0), 0.3 + 0.4 * out.albedo, damp * soaks);
        out.roughness = mix(out.roughness, max(out.roughness * 0.42, 0.08), damp);
        let shore = length(vec3<f32>(0.06, 0.5 * place.patches.lost, 0.4 * lie.hollow.lost));
        let stands = smoothstep(0.0, shore, place.line - lie.high + (shore - 0.06) * 0.5) * saturate(place.line * 8.0);
        out.albedo = mix(out.albedo, out.albedo * 0.75, stands);
        out.metallic = mix(out.metallic, 0.0, stands);
        out.roughness = mix(out.roughness, 0.04, stands);
        out.occlusion = mix(out.occlusion, 1.0, stands);
        normal = mix(normal, out.mesh_normal, stands);
    }

    // Snow: on what faces up, from the low places over the high ones.
    let fallen = wear.amounts.w * place.painted.y;
    var snow = 0.0;
    if (fallen > 0.0) {
        let low = 0.4 * lie.told;
        let noise = mixed(place.patches, place.grit, 0.333);
        snow = share_covered(fallen, low * (fallen - lie.high) + (1.0 - low) * (noise.value - above_which(fallen)), 0.16, length(vec2<f32>((1.0 - low) * noise.lost, 0.125 * low * lie.hollow.lost)))
            * smoothstep(0.32, 0.66, mix(seen.mesh_normal.y, seen.normal.y, 0.6) + 0.25 * (grit - 0.5));
        out.albedo = mix(out.albedo, wear.snow.rgb, snow);
        out.metallic = mix(out.metallic, 0.0, snow);
        out.roughness = mix(out.roughness, 0.75, snow);
        out.occlusion = mix(out.occlusion, 1.0, snow * 0.7);
    }
    // What lies thick rounds off what is under it, and hides what is behind.
    normal = mix(normal, out.mesh_normal, max(snow * 0.85, moss * 0.4));
    out.alpha = mix(out.alpha, 1.0, max(snow, moss));
    out.normal = normalize(normal);
    out.emissive = out.emissive * (1.0 - max(max(snow, moss), grime));
    return out;
}
