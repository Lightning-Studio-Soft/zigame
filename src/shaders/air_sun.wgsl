// How much of a cell of the air the sun reaches (docs/RENDERING.md → "Air that light shines
// through"). Concatenated with `air.wgsl` and `air_sheet.wgsl`; `air_blocks.wgsl` makes what is
// asked here.
//
// A cell is long and thin and often wider than a shaft and the board beside it: a few points of it
// that say yes or no miss the shafts by chance, each cell in its own way, and the picture shows
// that as smears. So the cell is cut along its length into steps, and each asks blocks of the map
// what share of them is lit. A step asks the map itself, at a few places, where no block is as fine
// as the cell, and where one says that its two depths are too few. Nothing in it is random: a cell
// says the same in every frame, in a window and in a picture by itself.

@group(1) @binding(3) var sun_blocks: texture_2d<u32>;
@group(1) @binding(4) var between_blocks: sampler;

/// Places of a step where it asks the map itself, four texels each.
const PLACES: u32 = 4u;

/// Steps along a cell: a coarse grid has few cells, and long ones.
fn sun_steps() -> u32 {
    return select(10u, 16u, air.cells.y < 64u);
}

/// A cell at a view depth: metres from its left side to its right one and from its top to its
/// bottom.
struct Across {
    right: vec3<f32>,
    down: vec3<f32>,
    sides: vec2<f32>,
};

fn cell_across(uv: vec2<f32>, depth: f32) -> Across {
    let middle = cell_point(uv, depth);
    let right = cell_point(uv + vec2<f32>(1.0 / f32(air.cells.x), 0.0), depth) - middle;
    let down = cell_point(uv + vec2<f32>(0.0, 1.0 / f32(air.cells.y)), depth) - middle;
    return Across(right, down, vec2<f32>(length(right), length(down)));
}

/// How far beside the cell's middle, in parts of the cell, step `index` asks its blocks: they are
/// as wide as its shorter side, and in turn go along what the longer one has more.
fn aside_in_cell(sides: vec2<f32>, index: u32) -> vec2<f32> {
    return (fract((f32(index) + 0.5) * vec2<f32>(0.375, 0.625)) - 0.5) * (1.0 - min(sides.x, sides.y) / sides);
}

/// The same for the `index`th place where the map itself is asked: they fill the cell evenly.
fn place_in_cell(index: u32) -> vec2<f32> {
    return fract((f32(index) + 0.5) * vec2<f32>(0.7548777, 0.5698403)) - 0.5;
}

/// Whether one of four gathered blocks says that there is more to it than two depths.
fn say_too_little(four: vec4<u32>) -> bool {
    return any((four & vec4<u32>(1u << 19u)) != vec4<u32>(0u));
}

/// The share of four gathered blocks, mixed by `part`, that light passes at `depth`, for a step that
/// is `deep` long along the light.
fn four_lit(four: vec4<u32>, part: vec2<f32>, depth: f32, deep: f32) -> f32 {
    let front = vec4<f32>(four >> vec4<u32>(20u)) / 4095.0;
    let back = vec4<f32>((four >> vec4<u32>(6u)) & vec4<u32>(8191u)) / 8191.0;
    let share = vec4<f32>(four & vec4<u32>(63u)) / 63.0;
    let before_front = saturate((front - depth) / deep + 0.5);
    let before_back = saturate((back - depth) / deep + 0.5);
    let lit = share * before_front + (1.0 - share) * before_back;
    // Gathered: (0, 1), (1, 1), (1, 0), (0, 0).
    return mix(mix(lit.w, lit.z, part.x), mix(lit.x, lit.y, part.x), part.y);
}

/// Four blocks of the sun's around `uv` (the map's own, going round), and how to mix them.
struct Blocks {
    four: vec4<u32>,
    part: vec2<f32>,
};

fn blocks_around(uv: vec2<f32>, layer: u32, size: u32, across: u32) -> Blocks {
    let along = f32(sheet_along(size, across));
    let at = fract(uv) * along - 0.5;
    var first = floor(at);
    let part = at - first;
    first = select(first, first + along, first < vec2<f32>(0.0));
    let place = vec2<f32>(sheet_place(sheet_sun(layer, across), size, across)) + first + 1.0;
    return Blocks(textureGather(0, sun_blocks, between_blocks, place / vec2<f32>(textureDimensions(sun_blocks))), part);
}

/// The share of a step that the sun's map itself says is lit. `at` is the step's middle in the map,
/// and `along`, `right` and `down` what the step and the cell are in it.
fn sun_by_map(at: vec3<f32>, layer: u32, along: vec3<f32>, right: vec3<f32>, down: vec3<f32>, step: u32) -> f32 {
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    var sum = 0.0;
    for (var i = 0u; i < PLACES; i = i + 1u) {
        let aside = place_in_cell(step * PLACES + i);
        let to = at + along * ((f32(i) + 0.5) / f32(PLACES) - 0.5) + right * aside.x + down * aside.y;
        // Round the layer, but not over the map's own edge: `sun_reaches`.
        let uv = clamp(to.xy, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + shadow_data.cascade_offsets[layer].xy;
        sum = sum + dot(textureGatherCompare(sun_shadow_map, shadow_wrap_sampler, uv, i32(layer), to.z), vec4<f32>(0.25));
    }
    return sum / f32(PLACES);
}

/// A way through the world as a cascade's map has it: across its texture, and deeper.
fn way_in_map(way: vec3<f32>, layer: u32) -> vec3<f32> {
    return (shadow_data.cascade_view_proj[layer] * vec4<f32>(way, 0.0)).xyz * vec3<f32>(0.5, -0.5, 1.0);
}

/// What `count` points of a cell say one by one, each cell's own: what is right, when they are many.
fn sun_at_points(uv: vec2<f32>, start: f32, end: f32, count: u32) -> f32 {
    let cells = vec2<f32>(air.cells.xy);
    let own = cell_offset(vec3<u32>(vec2<u32>(uv * cells), bitcast<u32>(end)));
    var sum = 0.0;
    for (var i = 0u; i < count; i = i + 1u) {
        let place = spread_in_cell(own, i);
        sum = sum + sun_reaches(cell_point(uv + (place.xy - 0.5) / cells, mix(start, end, place.z)));
    }
    return sum / f32(count);
}

/// The share the sun reaches of the cell with its middle at `uv`, from the depth `start` to `end`.
fn sun_in_cell(uv: vec2<f32>, start: f32, end: f32) -> f32 {
    if (shadow_data.sun_enabled == 0u) {
        return 1.0;
    }
    if (air.others.z >= 1.0) {
        return sun_at_points(uv, start, end, u32(air.others.z));
    }
    let count = clamp(shadow_data.cascade_count, 1u, 4u);
    // Blocks of size 1 along a layer; 0 for a map that isn't cut into blocks.
    let across = u32(air.others.w);
    let cell = cell_across(uv, (start + end) * 0.5);
    let steps = sun_steps();
    let way = (cell_point(uv, end) - cell_point(uv, start)) / f32(steps);
    var sum = 0.0;
    for (var step = 0u; step < steps; step = step + 1u) {
        let beside_middle = aside_in_cell(cell.sides, step) / vec2<f32>(air.cells.xy);
        let point = cell_point(uv + beside_middle, mix(start, end, (f32(step) + 0.5) / f32(steps)));
        var index = 0u;
        if (count > 1u) {
            let depth = dot(point - scene.camera_pos, shadow_data.camera_forward.xyz);
            while (index < count && depth > shadow_data.cascade_splits[index]) {
                index = index + 1u;
            }
        }
        if (index >= count) {
            sum = sum + 1.0;
            continue;
        }
        let place = shadow_data.cascade_view_proj[index] * vec4<f32>(point, 1.0);
        let at = vec2<f32>(place.x * 0.5 + 0.5, 0.5 - place.y * 0.5);
        if (across == 0u || any(at < vec2<f32>(0.0)) || any(at > vec2<f32>(1.0)) || place.z < 0.0 || place.z > 1.0) {
            sum = sum + sun_reaches(point);
            continue;
        }
        // Four blocks are mixed, which blurs over two: a third of the cell is wide enough, and a
        // quarter of the step. Near the map's edge never so wide that they reach what lies past it.
        let along = way_in_map(way, index);
        let wide = max(min(cell.sides.x, cell.sides.y) * 0.35 / shadow_data.cascade_params[index].z, length(along.xy) * 0.5);
        let beside = min(min(at.x, at.y), min(1.0 - at.x, 1.0 - at.y));
        let wanted = log2(max(min(wide, beside * 0.66), 1e-6) * f32(sheet_along(0u, across)));
        let finest = min(index, 1u);
        // Two centimetres before the point, as `sun_reaches` looks.
        let depth = place.z - 0.02 / shadow_data.cascade_params[index].y;
        if (wanted >= f32(finest) - 0.5) {
            let blocks = blocks_around(at + shadow_data.cascade_offsets[index].xy, index, clamp(u32(max(round(wanted), 0.0)), finest, finest + SHEET_SIZES - 1u), across);
            if (!say_too_little(blocks.four)) {
                sum = sum + four_lit(blocks.four, blocks.part, depth, max(abs(along.z), 1e-5));
                continue;
            }
        }
        sum = sum + sun_by_map(vec3<f32>(at, depth), index, along, way_in_map(cell.right, index), way_in_map(cell.down, index), step);
    }
    return sum / f32(steps);
}

var<private> sun_cell: vec4<f32>;
var<private> sun_known: f32;

/// The cell that `sun_here` answers for: `uv` of its middle, and the depths it lies between.
fn sun_asked_of(uv: vec2<f32>, start: f32, end: f32) {
    sun_cell = vec4<f32>(uv, start, end);
    sun_known = -1.0;
}

/// The share of that cell the sun reaches, worked out where the first of its fog asks.
fn sun_here() -> f32 {
    if (sun_known < 0.0) {
        sun_known = sun_in_cell(sun_cell.xy, sun_cell.z, sun_cell.w);
    }
    return sun_known;
}
