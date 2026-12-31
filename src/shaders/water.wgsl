// Water one sees into (docs/RENDERING.md -> "Water one sees into"): a `Water`
// with `clarity`. After `pbr.wgsl` in a module of its own
// (`gpu/water_pipeline.zig`), so no other surface's shader holds a line of it.
// This file is what such water is made of; `water_surface.wgsl` finds where the
// eye meets it, `water_look.wgsl` puts its colour together, and a project's own
// file may do either (docs/RENDERING.md -> "Water of your own").
//
// The small waves, the foam and the light on the floor are made from where a
// point is in the world and the scene's clock alone: the same picture every time.

/// Mirrors `Numbers` in `gpu/water_pipeline.zig`.
struct WaterData {
    /// From clip space to metres from the eye along the world's axes, with this frame's
    /// jitter in it.
    from_clip: mat4x4<f32>,
    /// The picture's size in pixels, and one over it.
    size: vec4<f32>,
    /// .rgb the colour of deep water, .w `clarity` in metres.
    color: vec4<f32>,
    /// .x foam, .y how many metres deep it reaches, .z chop, .w caustics.
    look: vec4<f32>,
    /// .xy which way the wind draws the small waves, .zw how far the current has
    /// carried what drifts on it, metres.
    wind: vec4<f32>,
    /// .xyz towards the sun, .w its place among the lights, less than 0 without one.
    sun: vec4<f32>,
    /// .xyz the way the camera looks, .w 1 where the surface is the engine's own, and rises
    /// no more steeply than `lens.w` says.
    forward: vec4<f32>,
    /// What the picture's depth is made of (`water_depth_at`): .x at the eye and .y a
    /// metre further ahead, and the same for what that is divided by in .z and .w.
    deep: vec4<f32>,
    /// `dot(ripples_x, vec4(point, 1))` and the same with `ripples_z`: where a point
    /// lies on the square of the ripples, 0 to 1 from end to end.
    ripples_x: vec4<f32>,
    ripples_z: vec4<f32>,
    /// .x metres along the square, .y along a cell of it, .z a cell as a share of it;
    /// .w 0 with no ripples.
    ripples: vec4<f32>,
    /// From the eye to the picture's plane before the lens: to its upper left corner,
    /// and from there across it and down it. The same for a plane far off. From the
    /// eye, and not from the world's middle: a pixel a kilometre from there would
    /// share its place with the next.
    near_from: vec4<f32>,
    near_x: vec4<f32>,
    near_y: vec4<f32>,
    far_from: vec4<f32>,
    far_x: vec4<f32>,
    far_y: vec4<f32>,
    /// `dot(over, vec4(point, 1))` is how far over the water's rest a point of the
    /// world is, `along` and `across` how far from its middle.
    over: vec4<f32>,
    along: vec4<f32>,
    across: vec4<f32>,
    /// The three large waves: .xy radians a metre along and across, .z metres from
    /// the rest to a crest, .w where it is now, radians.
    waves: array<vec4<f32>, 3>,
    /// .xyz one over the side of each square of small waves, metres (`water_chops`).
    squares: vec4<f32>,
    /// .xy half its width and half its length, .zw how far under and over its rest
    /// the surface may be.
    reach: vec4<f32>,
    /// How the eye's way to it is gone (`water_meets`): .x the shortest step, .y how
    /// much longer it is a metre further off, .z and with each late step, .w how much
    /// longer a step may be than the one before.
    march: vec4<f32>,
    /// .x metres across a pixel a metre off, .y across a pixel at any distance
    /// (a camera without perspective), .z roughness, .w how steep the surface may be,
    /// metres up a metre along.
    lens: vec4<f32>,
    /// `Water.shader_values`.
    values: array<vec4<f32>, 8>,
};

@group(3) @binding(0) var<uniform> water_data: WaterData;
/// The picture without this water, as light.
@group(3) @binding(1) var water_behind: texture_2d<f32>;
/// The depth of each of its pixels.
@group(3) @binding(2) var water_behind_depth: texture_2d<f32>;
@group(3) @binding(3) var water_sampler: sampler;
/// The ripples of whoever wades (`water/ripples.zig`): .r metres over the rest, .g
/// foam, .ba how the surface rises along the square.
@group(3) @binding(4) var water_ripples: texture_2d<f32>;
/// The pictures of a project's own file, `Water.shader_texture1` and `2`, and what
/// reads them, going round at their edges.
@group(3) @binding(5) var shader_texture1: texture_2d<f32>;
@group(3) @binding(6) var shader_texture2: texture_2d<f32>;
@group(3) @binding(7) var shader_sampler: sampler;
/// The small waves of a lower picture quality, three to a square (`water_chops.wgsl`).
@group(3) @binding(8) var water_chops: texture_2d_array<f32>;

/// How much of its look a picture quality leaves out (`WaterDetail` in
/// `project/rendering_settings.zig`): 0 nothing, 1 some of what one would have to look for,
/// 2 all that water can do without.
override WATER_DETAIL: u32 = 0u;

const WATER_INDEX: f32 = 1.33;
/// Reflected head-on by such a surface.
const WATER_HEAD_ON: f32 = 0.02;
const WATER_FOAM_COLOR: vec3<f32> = vec3<f32>(0.86, 0.9, 0.92);

// ─── Chance ─────────────────────────────────────────────────────────────────

/// Two numbers of 0 to 1 that belong to a square: the pcg2d of Jarzynski and
/// Olano, "Hash Functions for GPU Rendering" (JCGT 2020).
fn water_chance(square: vec2<f32>) -> vec2<f32> {
    var v = bitcast<vec2<u32>>(vec2<i32>(square));
    v = v * 1664525u + 1013904223u;
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    return vec2<f32>(v >> vec2<u32>(8u)) / 16777215.0;
}

/// Soft patches of 0 to 1, about a metre across at `at` in metres.
fn water_patches(at: vec2<f32>) -> f32 {
    return water_patches_two(at).x;
}

/// Two of them that know nothing of each other, for the price of one.
fn water_patches_two(at: vec2<f32>) -> vec2<f32> {
    let square = floor(at);
    let part = at - square;
    let blend = part * part * (3.0 - 2.0 * part);
    let low = mix(water_chance(square), water_chance(square + vec2<f32>(1.0, 0.0)), blend.x);
    let high = mix(water_chance(square + vec2<f32>(0.0, 1.0)), water_chance(square + vec2<f32>(1.0, 1.0)), blend.x);
    return mix(low, high, blend.y);
}

// ─── The small waves ────────────────────────────────────────────────────────

const WATER_CHOPS: u32 = 9u;
/// Each of them (`water/chop.zig`) in a wind that blows along x: .xy its way times radians
/// a metre, .z radians a metre, .w radians a second. A point is turned into the wind once
/// (`water_by_wind`), and not every wave for every point. Numbers of the shader and not of
/// `WaterData`: as many more there and a Radeon shades ten groups side by side, not twelve.
const WATER_CHOP_WAVES = array<vec4<f32>, 9>(
    vec4<f32>(2.6611213, -0.617472486, 2.7318197, 5.17678967),
    vec4<f32>(3.23190252, 2.08784307, 3.84763338, 6.14371902),
    vec4<f32>(5.40661097, 0.369198459, 5.41920194, 7.29125305),
    vec4<f32>(6.53025415, -3.95140054, 7.63267879, 8.65312539),
    vec4<f32>(9.45191053, 5.12145502, 10.7502518, 10.2693705),
    vec4<f32>(14.8696451, -2.85474751, 15.1411997, 12.1875005),
    vec4<f32>(11.8280889, -17.744829, 21.3256334, 14.4639021),
    vec4<f32>(28.7210955, 8.79011861, 30.0361034, 17.1654937),
    vec4<f32>(35.6140602, -22.8319627, 42.304371, 20.3716931),
);

/// `at` along the wind and across it.
fn water_by_wind(at: vec2<f32>) -> vec2<f32> {
    let wind = water_data.wind.xy;
    return vec2<f32>(dot(at, wind), dot(at, vec2<f32>(-wind.y, wind.x)));
}

/// And back.
fn water_from_wind(at: vec2<f32>) -> vec2<f32> {
    let wind = water_data.wind.xy;
    return wind * at.x + vec2<f32>(-wind.y, wind.x) * at.y;
}

/// Where the small wave `index` is now at `by_wind`, radians.
fn water_chop_phase(index: u32, by_wind: vec2<f32>) -> f32 {
    let wave = WATER_CHOP_WAVES[index];
    return dot(wave.xy, by_wind) - wave.w * scene.time + f32(index) * 1.7;
}

/// How steep each of them is; less where the wind does not reach.
fn water_chop_steepness(at: vec2<f32>) -> f32 {
    let gusts = water_patches(at * 0.09 + water_data.wind.xy * scene.time * 0.12);
    return 0.14 * water_data.look.z * (0.45 + gusts);
}

/// .xy the slope they give the surface at `place`, .z how uneven it stays by those
/// too fine to be drawn, a pixel being `footprint` metres of it.
fn water_chop(place: vec2<f32>, footprint: f32) -> vec3<f32> {
    let at = place - water_data.wind.zw;
    let steep = water_chop_steepness(at);
    if (WATER_DETAIL > 0u) {
        return water_chop_drawn(at, steep, footprint);
    }
    let by_wind = water_by_wind(at);
    var slope = vec2<f32>(0.0);
    var lost = 0.0;
    for (var i: u32 = 0u; i < WATER_CHOPS; i = i + 1u) {
        let wave = WATER_CHOP_WAVES[i];
        let seen = 1.0 - smoothstep(0.9, 2.6, wave.z * footprint);
        slope = slope + wave.xy / wave.z * (steep * seen * cos(water_chop_phase(i, by_wind)));
        lost = lost + steep * steep * 0.5 * (1.0 - seen * seen);
    }
    return vec3<f32>(water_from_wind(slope), lost);
}

// ─── The small waves, from a picture of them ────────────────────────────────

const WATER_SQUARES: u32 = 3u;

/// Radians a metre of the middle one of a square's three.
fn water_square_number(square: u32) -> f32 {
    return WATER_CHOP_WAVES[square * 3u + 1u].z;
}

/// `water_chop` of a lower quality.
fn water_chop_drawn(at: vec2<f32>, steep: f32, footprint: f32) -> vec3<f32> {
    let place = water_by_wind(at);
    var lean = vec2<f32>(0.0);
    var lost = 0.0;
    for (var i: u32 = 0u; i < WATER_SQUARES; i = i + 1u) {
        let seen = 1.0 - smoothstep(0.9, 2.6, water_square_number(i) * footprint);
        lean = lean + textureSampleLevel(water_chops, shader_sampler, place * water_data.squares[i], i, 0.0).xy * seen;
        lost = lost + 1.5 * (1.0 - seen * seen);
    }
    return vec3<f32>(water_from_wind(lean) * steep, lost * steep * steep);
}

/// `water_caustics` of a lower quality, of light that came in at `level`.
fn water_caustics_drawn(level: vec2<f32>, steep: f32, depth: f32, bend: f32, footprint: f32) -> f32 {
    let place = water_by_wind(level);
    var from_there = place;
    for (var i: u32 = 0u; i < WATER_SQUARES; i = i + 1u) {
        let soft = steep / (1.0 + water_square_number(i) * depth * 0.03);
        from_there = from_there - textureSampleLevel(water_chops, shader_sampler, place * water_data.squares[i], i, 0.0).xy * (bend * soft);
    }
    var curve = vec3<f32>(0.0);
    for (var i: u32 = 0u; i < WATER_SQUARES; i = i + 1u) {
        let number = water_square_number(i);
        let seen = 1.0 - smoothstep(0.9, 2.6, number * footprint);
        let soft = steep * seen / (1.0 + number * depth * 0.03);
        curve = curve + textureSampleLevel(water_chops, shader_sampler, from_there * water_data.squares[i], i + WATER_SQUARES, 0.0).xyz * (-bend * soft);
    }
    return min(1.0 / max(abs((1.0 + curve.x) * (1.0 + curve.z) - curve.y * curve.y), 0.16), 5.0);
}

/// How bright the sun is on a floor `depth` metres down, 1 being without waves:
/// each small wave is a lens. The light that lands at a point came in where the
/// surface's slope sent it there, and is as much brighter as the surface it
/// came through is larger than what it lands on.
fn water_caustics(floor_at: vec2<f32>, depth: f32, into: vec3<f32>, footprint: f32) -> f32 {
    // Deeper than this the waves' light has crossed itself, and evens out.
    let reach = 1.5 * depth / (1.0 + 0.3 * depth) + 0.1;
    let bend = (1.0 - 1.0 / WATER_INDEX) * reach;
    let level = floor_at - into.xz / max(-into.y, 0.2) * depth - water_data.wind.zw;
    let steep = water_chop_steepness(level);
    if (WATER_DETAIL > 0u) {
        return water_caustics_drawn(level, steep, depth, bend, footprint);
    }
    let by_wind = water_by_wind(level);
    var from_there = by_wind;
    for (var i: u32 = 0u; i < WATER_CHOPS; i = i + 1u) {
        let wave = WATER_CHOP_WAVES[i];
        let soft = steep / (1.0 + wave.z * depth * 0.03);
        from_there = from_there - wave.xy / wave.z * (bend * soft * cos(water_chop_phase(i, by_wind)));
    }
    // What a metre of the surface becomes on the floor.
    var xx = 1.0;
    var xz = 0.0;
    var zz = 1.0;
    for (var i: u32 = 0u; i < WATER_CHOPS; i = i + 1u) {
        let wave = WATER_CHOP_WAVES[i];
        let seen = 1.0 - smoothstep(0.9, 2.6, wave.z * footprint);
        let soft = steep * seen / (1.0 + wave.z * depth * 0.03);
        let curve = -bend * soft / wave.z * sin(water_chop_phase(i, from_there));
        xx = xx + curve * wave.x * wave.x;
        xz = xz + curve * wave.x * wave.y;
        zz = zz + curve * wave.y * wave.y;
    }
    return min(1.0 / max(abs(xx * zz - xz * xz), 0.16), 5.0);
}

// ─── The ripples ────────────────────────────────────────────────────────────

/// The square of the ripples at `at` of it, between its cells as a cubic B-spline:
/// with less, one sees the cells of a ring close by. Four reads (Sigg and Hadwiger,
/// "Fast Third-Order Texture Filtering", GPU Gems 2).
fn water_ripples_at(at: vec2<f32>) -> vec4<f32> {
    let cells = 1.0 / water_data.ripples.z;
    let place = at * cells - 0.5;
    let corner = floor(place);
    let part = place - corner;
    let rest = 1.0 - part;
    let w0 = rest * rest * rest / 6.0;
    let w1 = (4.0 - 6.0 * part * part + 3.0 * part * part * part) / 6.0;
    let w3 = part * part * part / 6.0;
    let w2 = 1.0 - w0 - w1 - w3;
    let low = (corner - 0.5 + w1 / (w0 + w1)) * water_data.ripples.z;
    let high = (corner + 1.5 + w3 / (w2 + w3)) * water_data.ripples.z;
    let first = w0 + w1;
    let last = w2 + w3;
    return textureSampleLevel(water_ripples, water_sampler, low, 0.0) * (first.x * first.y)
        + textureSampleLevel(water_ripples, water_sampler, vec2<f32>(high.x, low.y), 0.0) * (last.x * first.y)
        + textureSampleLevel(water_ripples, water_sampler, vec2<f32>(low.x, high.y), 0.0) * (first.x * last.y)
        + textureSampleLevel(water_ripples, water_sampler, high, 0.0) * (last.x * last.y);
}

/// Where `point` lies on their square.
fn water_ripples_place(point: vec3<f32>) -> vec2<f32> {
    return vec2<f32>(dot(water_data.ripples_x, vec4<f32>(point, 1.0)), dot(water_data.ripples_z, vec4<f32>(point, 1.0)));
}

/// What whoever wades did to the surface at `point`: .xyz how it leans, to be taken
/// from its normal, .w foam. None past the square, and none where a pixel holds
/// whole rings.
fn water_rippled(point: vec3<f32>, footprint: f32) -> vec4<f32> {
    let at = water_ripples_place(point);
    if (water_data.ripples.w <= 0.0 || any(at <= vec2<f32>(0.0)) || any(at >= vec2<f32>(1.0))) {
        return vec4<f32>(0.0);
    }
    let there = water_ripples_at(at);
    let shown = 1.0 - smoothstep(1.0, 4.0, footprint / water_data.ripples.y);
    let lean = (water_data.ripples_x.xyz * there.b + water_data.ripples_z.xyz * there.a) * water_data.ripples.x;
    return vec4<f32>(lean * shown, max(there.g, 0.0));
}

/// The same lens as `water_caustics`, of the rings: how bright the sun is under
/// `point` of the surface, what goes in there being bent by `bend` metres.
fn water_rings_light(point: vec3<f32>, bend: f32) -> f32 {
    let at = water_ripples_place(point);
    if (water_data.ripples.w <= 0.0 || any(at <= vec2<f32>(0.0)) || any(at >= vec2<f32>(1.0))) {
        return 1.0;
    }
    let cell = water_data.ripples.z;
    let along = textureSampleLevel(water_ripples, water_sampler, at + vec2<f32>(cell, 0.0), 0.0).b
        - textureSampleLevel(water_ripples, water_sampler, at - vec2<f32>(cell, 0.0), 0.0).b;
    let across = textureSampleLevel(water_ripples, water_sampler, at + vec2<f32>(0.0, cell), 0.0).a
        - textureSampleLevel(water_ripples, water_sampler, at - vec2<f32>(0.0, cell), 0.0).a;
    let curve = (along + across) / (2.0 * water_data.ripples.y);
    return clamp(1.0 / max(abs(1.0 + bend * curve), 0.3), 0.45, 3.0);
}

// ─── Foam ───────────────────────────────────────────────────────────────────

/// The walls between bubbles: 1 on one, 0 inside. `turn` moves them.
fn water_web(at: vec2<f32>, turn: f32) -> f32 {
    let square = floor(at);
    let part = at - square;
    var first = 8.0;
    var second = 8.0;
    for (var y: i32 = -1; y <= 1; y = y + 1) {
        for (var x: i32 = -1; x <= 1; x = x + 1) {
            let beside = vec2<f32>(f32(x), f32(y));
            let to = beside + 0.5 + 0.4 * sin(vec2<f32>(turn) + 6.2831853 * water_chance(square + beside)) - part;
            let far = dot(to, to);
            second = min(second, max(first, far));
            first = min(first, far);
        }
    }
    return 1.0 - smoothstep(0.02, 0.4, sqrt(second) - sqrt(first));
}

/// How much of the surface foam covers where there is `cover` of it, 0 to 1.
fn water_foam_drawn(at: vec2<f32>, cover: f32, footprint: f32) -> f32 {
    if (cover <= 0.001) {
        return 0.0;
    }
    let moved = at - water_data.wind.xy * scene.time * 0.05 - water_data.wind.zw;
    // Too far to see one: as much as there would be of them.
    let far = smoothstep(0.08, 0.3, footprint);
    var web = 0.4;
    if (far < 1.0) {
        var fine = 0.4;
        var bends = vec2<f32>(0.0);
        if (WATER_DETAIL == 2u) {
            // The least has no bubbles in it, but a cheaper pattern that tears it: with
            // straight edges it lies on the water like a net.
            let torn = water_patches_two(moved * 14.0);
            bends = 0.14 * (torn - 0.5);
            fine = mix(1.0 - smoothstep(0.0, 0.7, abs(2.0 * torn.x - 1.0)), fine, smoothstep(0.02, 0.07, footprint));
        }
        // Patches, with holes in them, with bubbles round those, which are not asked for in a
        // hole they could not fill.
        let coarse = 0.62 * water_web((moved + bends) * 2.6, scene.time * 0.5);
        if (WATER_DETAIL < 2u && mix(coarse + 0.38, 0.4, far) > 1.0 - 1.25 * cover) {
            fine = water_web(moved * 9.0 + 3.7, scene.time * 0.9);
        }
        web = mix(coarse + 0.38 * fine, 0.4, far);
    }
    let lace = smoothstep(1.0 - cover, 1.25 - 0.6 * cover, web + 0.25 * cover);
    // Thick foam is white between its bubbles too, and thin foam leaves milk behind.
    if (cover <= 0.35) {
        return lace;
    }
    let milk = smoothstep(0.35, 1.1, cover) * (0.35 + 0.4 * water_patches(moved * 5.0));
    return max(lace, milk);
}

/// How much foam lies where the water is `depth` metres deep: a rim that comes
/// and goes where it ends, and lines that run in to it.
fn water_shore(at: vec2<f32>, depth: f32) -> f32 {
    let wide = max(water_data.look.y, 0.01);
    if (depth >= wide * 1.5 || water_data.look.x <= 0.0) {
        return 0.0;
    }
    let along = water_patches(at * 0.35);
    let wash = 0.5 + 0.5 * sin(scene.time * 0.9 + along * 9.0);
    let rim = 1.0 - smoothstep(0.0, wide * (0.22 + 0.3 * wash), depth);
    let line = 1.0 - abs(fract(depth / wide * 1.6 + scene.time * 0.16 + along * 1.3) * 2.0 - 1.0);
    let lines = pow(line, 4.0) * (1.0 - smoothstep(0.3 * wide, 1.5 * wide, depth));
    return saturate(max(rim, 0.75 * lines)) * water_data.look.x;
}

// ─── The sun in it ──────────────────────────────────────────────────────────

/// How much of the sun comes to `place` in the water, 0 to 1. One comparison, where a
/// lit surface asks by many: a shadow down there is seen through waves, in moving
/// light, and one soft edge more would show nowhere. It is asked twelve times or more on a
/// way under water, and Direct3D 12's old compiler takes four times as long for a
/// water that holds the surface's own question twice (docs/RENDERING.md -> "Traps").
/// Not so `on_top`, on the water's own surface: from below one sees a shadow's edge there
/// as on land, and with one comparison it has the map's texels for teeth.
/// Without what the clouds take: two places a few metres apart lie under the same one.
fn water_sun_past_things(place: vec3<f32>, on_top: bool) -> f32 {
    let light = lights[u32(water_data.sun.w)];
    var lit = 1.0;
    if (shadow_data.sun_enabled != 0u && light.params.z > 0.5) {
        var cascades = SunCascades(0u, 1u, 0.0);
        if (shadow_data.cascade_count > 1u) {
            cascades = sun_cascades(place);
        }
        let texel = shadow_data.cascade_params[cascades.index].xy;
        let clip = shadow_data.cascade_view_proj[cascades.index] * vec4<f32>(place + vec3<f32>(0.0, texel.x * SUN_NORMAL_OFFSET_TEXELS, 0.0), 1.0);
        let uv = vec2<f32>(clip.x * 0.5 + 0.5, -clip.y * 0.5 + 0.5);
        if (cascades.layers > 0u && all(uv > vec2<f32>(0.0)) && all(uv < vec2<f32>(1.0)) && clip.z > 0.0 && clip.z < 1.0) {
            let bias = sun_world_bias(texel.x, 1.0 - water_data.sun.y, shadow_data.cascade_count <= 1u);
            let depth = clip.z - bias / texel.y;
            if (on_top) {
                lit = sun_tent(uv, i32(cascades.index), depth, SHADOW_TENT_PBR);
            } else {
                lit = sun_lit(uv, i32(cascades.index), depth);
            }
            // The last one's far end fades to lit, as on land.
            lit = mix(lit, 1.0, select(cascades.fade, 0.0, cascades.layers > 1u));
        }
    }
    return lit;
}

/// The same, and what the clouds leave of it.
fn water_sun_at(place: vec3<f32>, on_top: bool) -> f32 {
    var lit = water_sun_past_things(place, on_top);
    if (env.clouds_cover.w > 0.0) {
        lit = lit * env_cloud_shade(place, water_data.sun.xyz);
    }
    return lit;
}

/// The light that comes down into the water at `place` of its surface, on white: the
/// sky's, and the sun's where it reaches.
fn water_light_down(place: vec3<f32>) -> vec3<f32> {
    var light = water_sky_down(place);
    if (water_data.sun.w >= 0.0 && water_data.sun.y > 0.0) {
        light = light + light_radiance(lights[u32(water_data.sun.w)], place) * (water_data.sun.y / PI * water_sun_at(place, true));
    }
    return light;
}

/// The sky's alone. Where light bounces it is what comes to `place` from all around
/// (docs/RENDERING.md -> "Bounced light"): under a closed roof next to nothing.
fn water_sky_down(place: vec3<f32>) -> vec3<f32> {
    if (!env_active()) {
        return vec3<f32>(scene.ambient);
    }
    let up = vec3<f32>(0.0, 1.0, 0.0);
    let sky = sh_irradiance(up) * env.lighting.y;
    if (PROBE_LIT) {
        let found = probe_matte(probe_in_air(place, up, up), up);
        if (probe_lacks() > 0.0) {
            return probe_comes(found, sky);
        }
        return found;
    }
    return sky;
}

/// What `water_lit` has of the sky's picture along `way`, or of the room's light where that
/// bounces (`ambient_image_based`, `probe_ambient`).
fn water_sky_mirrored(place: vec3<f32>, way: vec3<f32>, normal: vec3<f32>, facing: f32, roughness: f32) -> vec3<f32> {
    let brdf = env_brdf(facing, roughness);
    let share = fresnel_schlick_roughness(facing, vec3<f32>(0.04), roughness) * brdf.x + brdf.y;
    if (PROBE_LIT) {
        let around = probe_in_air(place, normal, probe_lean(way, normal, roughness));
        let shine = probe_mirror(around, way, normal, roughness) * (0.04 * brdf.x + brdf.y);
        if (probe_lacks() > 0.0) {
            return probe_comes(shine, env_specular_sample(way, roughness) * share * env.lighting.z);
        }
        return shine;
    }
    return env_specular_sample(way, roughness) * share * env.lighting.z;
}

// ─── What is behind it ──────────────────────────────────────────────────────

/// Where in the world the picture behind the water is at `uv`; .w its depth, 1 the sky.
fn water_floor(uv: vec2<f32>) -> vec4<f32> {
    let pixel = clamp(vec2<i32>(uv * water_data.size.xy), vec2<i32>(0), vec2<i32>(water_data.size.xy) - 1);
    let depth = textureLoad(water_behind_depth, pixel, 0).r;
    let at = water_data.from_clip * vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    return vec4<f32>(scene.camera_pos + at.xyz / at.w, depth);
}

/// The picture without the water at `uv`, as light.
fn water_picture(uv: vec2<f32>) -> vec3<f32> {
    return textureSampleLevel(water_behind, water_sampler, uv, 0.0).rgb;
}

/// One of `Water.shader_values`, 0 past the last.
fn water_value(index: u32) -> f32 {
    return water_data.values[min(index / 4u, 7u)][index % 4u];
}

/// Where `point` is in the picture; .z how far before the camera, less than 0 behind it.
fn water_place(point: vec3<f32>) -> vec3<f32> {
    let clip = scene.view_proj * vec4<f32>(point, 1.0);
    // An orthographic camera's `w` is 1 everywhere.
    let far = select(clip.w, dot(point - scene.camera_pos, water_data.forward.xyz), scene.orthographic != 0u);
    return vec3<f32>(vec2<f32>(clip.x, -clip.y) / max(clip.w, 1e-4) * 0.5 + 0.5, far);
}

/// What the surface mirrors of the picture along `way`: .rgb, and .w how sure
/// it is. What it does not find the sky or a probe answers, as before.
fn water_mirrored(from_point: vec3<f32>, way: vec3<f32>) -> vec4<f32> {
    // Straight in the world is straight in the picture: both ends of the way once, and not
    // each of its steps, and of what stands there how far ahead that is before where.
    let clip = scene.view_proj * vec4<f32>(from_point, 1.0);
    let along = scene.view_proj * vec4<f32>(way, 0.0);
    let ahead = dot(from_point - scene.camera_pos, water_data.forward.xyz);
    let goes = dot(way, water_data.forward.xyz);
    let deep = water_data.deep;
    let last = vec2<i32>(water_data.size.xy) - 1;
    let steps = select(20u, 10u, WATER_DETAIL > 0u);
    let longer = select(1.3, 1.69, WATER_DETAIL > 0u);
    var near = 0.0;
    var reach = 0.3;
    for (var i: u32 = 0u; i < steps; i = i + 1u) {
        let point = clip.xyw + along.xyw * reach;
        let place = vec3<f32>(vec2<f32>(point.x, -point.y) / max(point.z, 1e-4) * 0.5 + 0.5, point.z);
        if (place.z <= 0.05 || any(place.xy <= vec2<f32>(0.0)) || any(place.xy >= vec2<f32>(1.0))) {
            break;
        }
        let depth = textureLoad(water_behind_depth, min(vec2<i32>(place.xy * water_data.size.xy), last), 0).r;
        let behind = ahead + goes * reach - (depth * deep.z - deep.x) / (deep.y - depth * deep.w);
        // Not the floor under this water, which it cannot mirror.
        if (depth < 1.0 && behind > 0.0 && behind < (reach - near) * 1.5 + 0.15 && water_floor(place.xy).y > from_point.y - 0.02) {
            var far = reach;
            var found = place.xy;
            for (var k: u32 = 0u; k < 4u; k = k + 1u) {
                let middle = 0.5 * (near + far);
                let at = water_place(from_point + way * middle);
                let seen = water_floor(at.xy);
                if (dot(from_point + way * middle - seen.xyz, water_data.forward.xyz) > 0.0) {
                    far = middle;
                    found = at.xy;
                } else {
                    near = middle;
                }
            }
            let edge = min(min(found.x, 1.0 - found.x), min(found.y, 1.0 - found.y));
            let sure = saturate(edge * 12.0) * (1.0 - f32(i) / f32(steps));
            return vec4<f32>(textureSampleLevel(water_behind, water_sampler, found, 0.0).rgb, sure);
        }
        near = reach;
        reach = reach * longer;
    }
    return vec4<f32>(0.0);
}

// ─── The surface ────────────────────────────────────────────────────────────

/// Schlick's, for what a flat bit of the surface reflects.
fn water_fresnel(cosine: f32) -> f32 {
    let x = saturate(1.0 - cosine);
    let x2 = x * x;
    return WATER_HEAD_ON + (1.0 - WATER_HEAD_ON) * x2 * x2 * x;
}

/// What a metre of the water takes away: least of the colour it has most of.
fn water_takes() -> vec3<f32> {
    let color = water_data.color.rgb;
    let most = max(max(color.r, color.g), max(color.b, 1e-4));
    return 3.0 / water_data.color.w * mix(vec3<f32>(1.8), vec3<f32>(0.65), color / most);
}

/// The water's own light, fog and air over it, and behind it what shows through,
/// which had its fog and air when it was drawn.
fn water_together(own: Shaded, at: vec3<f32>, seen: vec3<f32>, through: vec3<f32>) -> vec3<f32> {
    let hides = 1.0 - through;
    var color = mix(own.color, env.fog_color.rgb * hides, own.fog);
    if (!air_none()) {
        let air = air_before(at);
        color = color * air.through + air.light * hides;
    }
    return color + seen * through;
}
