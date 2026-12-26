// How much of a cell of the air the sun reaches (docs/RENDERING.md → "Air that light shines
// through"). Concatenated with `air.wgsl` and `air_sheet.wgsl`; `air_blocks.wgsl` makes what is
// asked here.
//
// A cell is long and thin and often wider than a shaft and the board beside it: a few points of it
// that say yes or no miss the shafts by chance, each cell in its own way, and the picture shows
// that as smears. So the cell is cut along its length into steps, and each asks blocks of the map
// what share of them is lit. Nothing in it is random: a cell says the same in every frame, in a
// window and in a picture by itself.

@group(1) @binding(3) var sun_blocks: texture_2d<u32>;
@group(1) @binding(4) var between_blocks: sampler;

/// Steps along a cell.
const SUN_STEPS: u32 = 8u;

/// The share of the blocks around `uv` (the map's own, going round) that light passes at `depth`,
/// for a step that is `deep` long along the light.
fn blocks_lit(uv: vec2<f32>, layer: u32, size: u32, across: u32, depth: f32, deep: f32) -> f32 {
    let along = f32(sheet_along(size, across));
    let at = fract(uv) * along - 0.5;
    var first = floor(at);
    let part = at - first;
    first = select(first, first + along, first < vec2<f32>(0.0));
    let place = vec2<f32>(sheet_corner(layer, size, across)) + first + 1.0;
    let four = textureGather(0, sun_blocks, between_blocks, place / vec2<f32>(textureDimensions(sun_blocks)));
    let front = vec4<f32>(four >> vec4<u32>(19u)) / 8191.0;
    let back = vec4<f32>((four >> vec4<u32>(6u)) & vec4<u32>(8191u)) / 8191.0;
    let share = vec4<f32>(four & vec4<u32>(63u)) / 63.0;
    let before_front = saturate((front - depth) / deep + 0.5);
    let before_back = saturate((back - depth) / deep + 0.5);
    let lit = share * before_front + (1.0 - share) * before_back;
    // Gathered: (0, 1), (1, 1), (1, 0), (0, 0).
    return mix(mix(lit.w, lit.z, part.x), mix(lit.x, lit.y, part.x), part.y);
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
    // The height of a cell, in metres.
    let high = 2.0 * length(air.ray_up.xyz) / f32(air.cells.y) * select((start + end) * 0.5, 1.0, air.eye.w > 0.5);
    let first = cell_point(uv, start);
    let way = (cell_point(uv, end) - first) / f32(SUN_STEPS);
    var sum = 0.0;
    for (var step = 0u; step < SUN_STEPS; step = step + 1u) {
        let point = first + way * (f32(step) + 0.5);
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
        let along = shadow_data.cascade_view_proj[index] * vec4<f32>(way, 0.0);
        let at = vec2<f32>(place.x * 0.5 + 0.5, 0.5 - place.y * 0.5);
        if (across == 0u || any(at < vec2<f32>(0.0)) || any(at > vec2<f32>(1.0)) || place.z < 0.0 || place.z > 1.0) {
            sum = sum + sun_reaches(point);
            continue;
        }
        // Four blocks are mixed, which blurs over two: half the cell is wide enough, and a quarter
        // of the step. Near the map's edge never so wide that they reach what lies past it.
        let wide = max(high * 0.5 / shadow_data.cascade_params[index].z, length(along.xy) * 0.25);
        let beside = min(min(at.x, at.y), min(1.0 - at.x, 1.0 - at.y));
        let size = u32(max(round(log2(max(min(wide, beside * 0.66), 1e-6) * f32(sheet_along(0u, across)))), 0.0));
        let finest = sheet_finest(index);
        // Two centimetres before the point, as `sun_reaches` looks.
        let depth = place.z - 0.02 / shadow_data.cascade_params[index].y;
        sum = sum + blocks_lit(at + shadow_data.cascade_offsets[index].xy, index, clamp(size, finest, finest + SHEET_SIZES - 1u), across, depth, max(abs(along.z), 1e-5));
    }
    return sum / f32(SUN_STEPS);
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
