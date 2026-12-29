// How much of a cell of the air the sun reaches (docs/RENDERING.md → "Air that light shines
// through"). Concatenated with `air.wgsl` and `air_sheet.wgsl`; `air_blocks.wgsl` makes what is
// asked here.
//
// A cell is long and thin and often wider than a shaft and the board beside it: a few points of it
// that say yes or no miss the shafts by chance, each cell in its own way, and the picture shows
// that as smears. So the cell asks blocks of the map what share of them is lit. Most cells are lit or
// dark all through, and four blocks that hold all of one say so at once. The others are cut along their
// length into steps, and each step asks the blocks about it in both halves of the cell: a thin shaft that goes
// along the cells may lie between the middles of two, and both would miss it there. Where no block is as fine as
// the cell, and where one says that its two depths are too few, the step asks the map itself at a few places.
// Nothing in it is random: a cell says the same in every frame, in a window and in a picture by itself.

@group(1) @binding(3) var sun_blocks: texture_2d<u32>;
@group(1) @binding(4) var between_blocks: sampler;
/// The farthest depth of what hides the most in this frame, in each column of cells and those around it.
@group(1) @binding(5) var farthest_seen: texture_2d<f32>;

/// Whether a cell can know which share of it the sun reaches (`plain` in air.wgsl). `air_sun_points.wgsl` says no.
const SUN_BY_CELL: bool = true;

/// Places of a step where it asks the map itself, four texels each: where a block has more behind each other
/// than it can say, and where no block is as fine as the cell.
const PLACES: u32 = 4u;
const PLACES_IN_SMALL: u32 = 3u;

/// Steps along a cell, at least and at most, and how long one may be, in parts of the cell's shorter side.
const FEWEST_STEPS: u32 = 3u;
const MOST_STEPS: u32 = 10u;
const STEP_LONG: f32 = 0.5;

/// How wide a block of a step is at best, in parts of the cell's shorter side, or of what it has across the way through it.
const BLOCK_WIDE: f32 = 0.35;

/// How far from the cell's edge a step asks in each half, in widths of its blocks. Nearer to the edge light goes into
/// the dark beside a shaft; farther from it a thin shaft between two cells fades.
const FROM_EDGE: f32 = 0.6;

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

/// How far from the middle of a cell that is `wide` its halves are asked, in blocks as wide as `block`: at most
/// in the halves' own middles.
fn half_aside(wide: f32, block: f32) -> f32 {
    return clamp(0.5 * wide - FROM_EDGE * block, 0.0, 0.25 * wide);
}

/// The `index`th place where the map itself is asked, from the middle of the cell in parts of it: they fill it evenly.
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

/// Which of the sun's maps holds a view depth: the first cascade that ends behind it; their count when
/// none does.
fn cascade_at(depth: f32, count: u32) -> u32 {
    let past = (vec4<f32>(depth) > shadow_data.cascade_splits) & (vec4<u32>(0u, 1u, 2u, 3u) < vec4<u32>(count)) & vec4<bool>(count > 1u);
    return u32(dot(select(vec4<f32>(0.0), vec4<f32>(1.0), past), vec4<f32>(1.0)));
}

/// The blocks of a size of one of the sun's maps: how many lie along it, and where they begin.
struct Blocks {
    along: f32,
    first: vec2<f32>,
};

fn blocks_of(layer: u32, size: u32, across: u32) -> Blocks {
    return Blocks(f32(sheet_along(size, across)), vec2<f32>(sheet_corner(layer, size, across)) + 1.0);
}

/// Four of them around `uv` (the map's own, going round), and in .zw how to mix them.
fn four_around(uv: vec2<f32>, blocks: Blocks) -> vec4<f32> {
    let at = fract(uv) * blocks.along - 0.5;
    let first = floor(at);
    return vec4<f32>(blocks.first + select(first, first + blocks.along, first < vec2<f32>(0.0)), at - first);
}

/// The share of a step that the sun's map itself says is lit. `at` is the step's middle in the map,
/// and `along`, `right` and `down` what the step and the cell are in it.
fn sun_by_map(at: vec3<f32>, layer: u32, along: vec3<f32>, right: vec3<f32>, down: vec3<f32>, step: u32, places: u32) -> f32 {
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    // Of a cell wider than its four texels each counts the same, and of a smaller one as near as it lies: else
    // an edge goes through the air in steps as long as a texel.
    let wide = max(max(abs(right.x), abs(right.y)), max(abs(down.x), abs(down.y))) > 4.0 * half_texel;
    var sum = 0.0;
    for (var i = 0u; i < places; i = i + 1u) {
        let aside = place_in_cell(step * places + i);
        let to = at + along * ((f32(i) + 0.5) / f32(places) - 0.5) + right * aside.x + down * aside.y;
        // Round the layer, but not over the map's own edge: `sun_reaches`.
        let uv = clamp(to.xy, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + shadow_data.cascade_offsets[layer].xy;
        if (wide) {
            sum = sum + dot(textureGatherCompare(sun_shadow_map, shadow_wrap_sampler, uv, i32(layer), to.z), vec4<f32>(0.25));
        } else {
            sum = sum + textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, uv, i32(layer), to.z);
        }
    }
    return sum / f32(places);
}

/// What four blocks around `uv` say of all of a cell that lies between the depths `near` and `far` and that
/// they hold: 1 when nothing stands before its far side, 0 when all light ends before its near one, else -1.
fn all_of_cell(uv: vec2<f32>, near: f32, far: f32, blocks: Blocks) -> f32 {
    let four = textureGather(0, sun_blocks, between_blocks, four_around(uv, blocks).xy / vec2<f32>(textureDimensions(sun_blocks)));
    let front = vec4<f32>(four >> vec4<u32>(20u)) / 4095.0;
    // Where what is behind begins. A little of it may lie deeper, at each size as much as `MOST_LOST` in
    // air_blocks.wgsl: a hundredth of the map's depth.
    let back = vec4<f32>((four >> vec4<u32>(6u)) & vec4<u32>(8191u)) / 8191.0 + 0.03;
    let known = select(-1.0, 0.0, all(back < vec4<f32>(near)));
    return select(select(known, 1.0, all(front > vec4<f32>(far))), -1.0, say_too_little(four));
}

/// A way through the world as a cascade's map has it: across its texture, and deeper.
fn way_in_map(way: vec3<f32>, layer: u32) -> vec3<f32> {
    return (shadow_data.cascade_view_proj[layer] * vec4<f32>(way, 0.0)).xyz * vec3<f32>(0.5, -0.5, 1.0);
}

/// The share the sun reaches of the cell with its middle at `uv`, from the depth `start` to `end`.
fn sun_in_cell(uv: vec2<f32>, start: f32, end: f32) -> f32 {
    let count = clamp(shadow_data.cascade_count, 1u, 4u);
    // Points of the cell that say one by one what is right, when many are asked for.
    let many = u32(air.sun_map.x);
    let own = cell_offset(vec3<u32>(vec2<u32>(uv * vec2<f32>(air.cells.xy)), bitcast<u32>(end)));
    // Blocks of size 1 along a layer; 0 for a map that isn't cut into blocks.
    let across = select(u32(air.sun_map.y), 0u, many > 0u);
    let cell = cell_across(uv, (start + end) * 0.5);
    let side = min(cell.sides.x, cell.sides.y);
    let from_point = cell_point(uv, start);
    let way = cell_point(uv, end) - from_point;
    // How far ahead of the camera it begins, and how much farther it ends: that chooses the cascade.
    let ahead = vec2<f32>(dot(from_point - scene.camera_pos, shadow_data.camera_forward.xyz), dot(way, shadow_data.camera_forward.xyz));
    let first = cascade_at(ahead.x, count);
    let in_one = first == cascade_at(ahead.x + ahead.y, count);
    let long = length(way_in_map(way, min(first, count - 1u)).xy) * shadow_data.cascade_params[min(first, count - 1u)].z;
    let steps = select(clamp(u32(ceil(long / (side * STEP_LONG))), FEWEST_STEPS, MOST_STEPS), many, many > 0u);
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    // The cell as one of the maps has it, a straight line from `at` and what lies beside it, and the blocks its
    // steps ask there: worked out once for each map it goes through.
    var index = 4u;
    var at: vec3<f32>;
    var along: vec3<f32>;
    var right: vec3<f32>;
    var down: vec3<f32>;
    var blocks: Blocks;
    // From the cell in the map to where its blocks lie in their sheet.
    var blocks_at = vec3<f32>(0.0);
    var fine = false;
    // From the cell's middle to that of its one half, in a step and in the one after it.
    var to_half = vec2<f32>(0.0);
    var to_half_next = vec2<f32>(0.0);
    var sum = 0.0;
    for (var step = 0u; step < steps; step = step + 1u) {
        var place = vec3<f32>(0.0, 0.0, (f32(step) + 0.5) / f32(steps));
        if (many > 0u) {
            place = spread_in_cell(own, step) - vec3<f32>(0.5, 0.5, 0.0);
        }
        let now = cascade_at(ahead.x + ahead.y * place.z, count);
        if (now != index && now < count) {
            index = now;
            at = (shadow_data.cascade_view_proj[index] * vec4<f32>(from_point, 1.0)).xyz * vec3<f32>(0.5, -0.5, 1.0) + vec3<f32>(0.5, 0.5, 0.0);
            // Two centimetres before the point, as `sun_reaches` looks.
            at.z = at.z - 0.02 / shadow_data.cascade_params[index].y;
            along = way_in_map(way, index);
            right = way_in_map(cell.right, index);
            down = way_in_map(cell.down, index);
            if (across > 0u) {
                let finest = sheet_finest(index);
                let widest = finest + SHEET_SIZES - 1u;
                let middle = at + along * 0.5;
                let reach = (abs(along) + abs(right) + abs(down)) * 0.5;
                let across_it = vec2<f32>(-along.y, along.x) / max(length(along.xy), 1e-9);
                let wide = abs(dot(right.xy, across_it)) + abs(dot(down.xy, across_it));
                blocks_at = vec3<f32>(shadow_data.cascade_offsets[index].xy + air.sheet_shift[index].xy, 0.0);
                // A quarter that waits is asked where its own, older map had the cell.
                let quarter = (index * 4u + (u32(fract(middle.y + blocks_at.y) * 4.0) & 3u)) * 3u;
                let from_middle = vec4<f32>(middle.xy - 0.5, middle.z, 1.0);
                blocks_at = blocks_at + vec3<f32>(dot(from_middle, air.sheet_turned[quarter]), dot(from_middle, air.sheet_turned[quarter + 1u]), dot(from_middle, air.sheet_turned[quarter + 2u]));
                let holding = u32(max(ceil(log2(max(max(reach.x, reach.y), 1e-6) * 2.0 * f32(sheet_along(0u, across)))), f32(finest)));
                if (step == 0u && in_one && holding <= widest && all(abs(middle - 0.5) + reach < vec3<f32>(0.5))) {
                    let there = middle + blocks_at;
                    let all_through = all_of_cell(there.xy, there.z - reach.z, there.z + reach.z, blocks_of(index, holding, across));
                    if (all_through >= 0.0) {
                        sum = all_through * f32(steps);
                        break;
                    }
                }
                // A cell of a window that is not 16:9 can be much longer across the way than its shorter side, and the
                // blocks of its halves have to reach each other (a square one that lies askew has 1.4 of its side there).
                let size = max(side / shadow_data.cascade_params[index].z, wide * 0.7);
                // Nor may there be holes between the steps.
                let broad = max(size * BLOCK_WIDE, length(along.xy) * 0.5 / f32(steps));
                let wanted = log2(max(broad, 1e-6) * f32(sheet_along(0u, across)));
                blocks = blocks_of(index, clamp(u32(max(round(wanted), 0.0)), finest, widest), across);
                // The halves lie across the way, by what the cell's light is spread over there: of a square one that lies
                // askew its side, not its diagonal. Before the sun the way is short and turns about from cell to cell: there
                // they lie along the cell's two diagonals by turns.
                let block = 1.0 / blocks.along;
                let spread = length(vec2<f32>(dot(right.xy, across_it), dot(down.xy, across_it)));
                let sides = max(vec2<f32>(length(right.xy), length(down.xy)), vec2<f32>(1e-9));
                let on_right = right.xy * (half_aside(sides.x, block) / sides.x);
                let on_down = down.xy * (half_aside(sides.y, block) / sides.y);
                let before_the_sun = length(along.xy) < wide;
                to_half = select(across_it * half_aside(spread, block), on_right + on_down, before_the_sun);
                to_half_next = select(across_it * half_aside(spread, block), on_right - on_down, before_the_sun);
                // In the first map no block may be coarser than that, for the camera may stand in a shaft; in the
                // others, whose cells are farther away, half as fine does.
                fine = wanted >= f32(finest) - select(1.5, 0.5, index == 0u);
            }
        }
        var lit = 1.0;
        if (now < count) {
            var to = at + along * place.z;
            if (many > 0u) {
                let point = cell_point(uv + place.xy / vec2<f32>(air.cells.xy), mix(start, end, place.z));
                to = at + way_in_map(point - from_point, index);
            }
            if (all(to >= vec3<f32>(0.0)) && all(to <= vec3<f32>(1.0))) {
                let round_the_layer = shadow_data.cascade_offsets[index].xy;
                if (across == 0u) {
                    lit = textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, clamp(to.xy, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + round_the_layer, i32(index), to.z);
                } else {
                    var said = fine;
                    if (fine) {
                        let aside = select(to_half, to_half_next, (step & 1u) == 1u);
                        let one = four_around(to.xy + blocks_at.xy - aside, blocks);
                        let other = four_around(to.xy + blocks_at.xy + aside, blocks);
                        let of_one = textureGather(0, sun_blocks, between_blocks, one.xy / vec2<f32>(textureDimensions(sun_blocks)));
                        let of_other = textureGather(0, sun_blocks, between_blocks, other.xy / vec2<f32>(textureDimensions(sun_blocks)));
                        said = !say_too_little(of_one | of_other);
                        let deep = max(abs(along.z) / f32(steps), 1e-5);
                        lit = 0.5 * four_lit(of_one, one.zw, to.z + blocks_at.z, deep) + 0.5 * four_lit(of_other, other.zw, to.z + blocks_at.z, deep);
                    }
                    if (!said) {
                        lit = sun_by_map(to, index, along / f32(steps), right, down, step, select(PLACES_IN_SMALL, PLACES, fine));
                    }
                }
            }
        }
        sum = sum + lit;
    }
    return select(sum / f32(steps), 1.0, shadow_data.sun_enabled == 0u);
}

/// Whether all that is `depth` before the camera or farther lies behind what one sees in `column`. Never in a frame
/// that drew no hiders: both numbers are 0 then. What lies beyond the camera's far plane counts as at it, for where
/// nothing hides, the sky shows the fog as far as that goes.
fn behind_all(column: vec2<u32>, depth: f32) -> bool {
    let deep = air.sun_map.z + air.sun_map.w * select(1.0 / max(depth, 1e-6), depth, air.eye.w > 0.5);
    return min(deep, 1.0) > textureLoad(farthest_seen, vec2<i32>(column), 0).x;
}

/// Whether nobody sees the cell in hand.
var<private> sun_unseen: bool;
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
