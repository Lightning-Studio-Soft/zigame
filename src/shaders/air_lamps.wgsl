// How much of a cell of the air a lamp reaches (docs/RENDERING.md → "Air that light shines
// through"): `air_sun.wgsl` for the maps of spots and of other lamps. Concatenated after it.
//
// A lamp's map is what a lens at the lamp sees, so a step along the cell has another width in it
// wherever it is, and depths are close to 1: `lens_depth` spreads them.

@group(1) @binding(5) var lamp_blocks: texture_2d<u32>;

/// Steps along a cell at least, shared out to the points it asks for its light.
const LAMP_STEPS: u32 = 8u;

// The part of the cell that `lamp_here` answers for: `uv` of its middle, and the depths it lies
// between; the steps that it is asked in, and which of the cell's the first of them is.
var<private> lamp_part: vec4<f32>;
var<private> lamp_steps: u32;
var<private> lamp_first: u32;

/// One of `count` points, `place` of the way through the cell from `start` to `end`, asks for the
/// part of it that it lies in: they lie in one each.
fn lamp_asked_of(uv: vec2<f32>, start: f32, end: f32, place: f32, count: u32) {
    let own = min(u32(place * f32(count)), count - 1u);
    let long = (end - start) / f32(count);
    lamp_part = vec4<f32>(uv, start + long * f32(own), start + long * f32(own + 1u));
    lamp_steps = (LAMP_STEPS + count - 1u) / count;
    lamp_first = own * lamp_steps;
}

/// Where a step is in one of a lamp's maps, and where it goes.
struct LampAt {
    // Metres along the map's axis; across it, as wide as that at the map's edge.
    at: vec3<f32>,
    way: vec3<f32>,
    // Near, far, and the tangent of half its angle.
    lens: vec3<f32>,
    // Its corner and its side, as parts of the page.
    place: vec3<f32>,
    // Where the blocks of the page or face begin, and how many of size 1 lie along it.
    corner: vec2<u32>,
    across: u32,
    there: bool,
};

/// `to` as the face sees it that was chosen by `by_x`, `by_y` and `turn`: across, and along its axis.
fn on_face(to: vec3<f32>, by_x: bool, by_y: bool, turn: f32) -> vec3<f32> {
    let across = select(select(vec2<f32>(to.x * turn, -to.y), vec2<f32>(to.x, to.z * turn), by_y), vec2<f32>(-to.z * turn, -to.y), by_x);
    return vec3<f32>(across, turn * select(select(to.z, to.y, by_y), to.x, by_x));
}

/// Where a step with its middle at `point`, `way` long, is in one of a light's maps, that of now or
/// the one before. As `shadow_atlas_at`.
fn lamp_at(light: GpuLight, maps: LampMaps, latest: bool, spot: bool, point: vec3<f32>, way: vec3<f32>) -> LampAt {
    let entry = maps.entry;
    var out: LampAt;
    out.place = vec3<f32>(0.0, 0.0, 1.0);
    let sheet = textureDimensions(lamp_blocks).x;
    out.across = lamps_across(sheet);
    var layer = 0u;
    var axis = 0u;
    var behind = false;
    out.there = true;
    if (spot) {
        var seen: mat4x4<f32>;
        if (entry >= 0) {
            seen = shadow_atlas.lights[entry].view_proj;
            out.lens = shadow_atlas.lights[entry].lens.xyz;
        } else {
            seen = shadow_data.spot_view_proj[maps.own];
            out.lens = shadow_data.spot_params[maps.own].yzw;
            layer = u32(maps.own);
        }
        let at = seen * vec4<f32>(point, 1.0);
        let on = seen * vec4<f32>(way, 0.0);
        out.at = vec3<f32>(at.x, -at.y, at.w);
        out.way = vec3<f32>(on.x, -on.y, on.w);
    } else {
        var center = light.position_range.xyz;
        out.lens = vec3<f32>(POINT_SHADOW_NEAR, max(light.position_range.w, 0.2), 1.0);
        if (entry >= 0) {
            center = shadow_atlas.lights[entry].position_blend.xyz;
        } else {
            layer = u32(maps.own) * 6u;
            out.across = out.across / 2u;
        }
        // The cube face it goes through.
        let to = point - center;
        let size = abs(to);
        let by_x = size.x >= size.y && size.x >= size.z;
        let by_y = !by_x && size.y >= size.z;
        let turn = select(-1.0, 1.0, select(select(to.z, to.y, by_y), to.x, by_x) > 0.0);
        out.at = on_face(to, by_x, by_y, turn);
        out.way = on_face(way, by_x, by_y, turn);
        axis = select(select(2u, 1u, by_y), 0u, by_x);
        behind = turn < 0.0;
    }
    if (entry >= 0) {
        let row = shadow_atlas.lights[entry].maps[axis];
        let pair = select(row.zw, row.xy, latest);
        let packed = select(pair.x, pair.y, behind);
        out.there = (packed >> 24u) != 0u;
        out.place = vec3<f32>(vec3<u32>(packed, packed >> 8u, packed >> 24u) & vec3<u32>(255u)) * 64.0 / f32(textureDimensions(spot_shadow_maps).x);
        out.corner = sheet_page((packed >> 16u) & 255u, out.across);
    } else if (spot) {
        out.corner = sheet_page(layer, out.across);
    } else {
        out.corner = sheet_face(layer + axis * 2u + select(0u, 1u, behind), out.across, lamps_rows(sheet));
    }
    return out;
}

/// The depth of a lens's map at `distance`, spread: the root of what is left of it to 1.
fn lens_depth(distance: f32, lens: vec3<f32>) -> f32 {
    let along = clamp(distance, lens.x, lens.y);
    return 1.0 - sqrt(lens.x * (lens.y - along) / (along * (lens.y - lens.x)));
}

/// The share of a step that light passes, for a cell `high` metres high, and 1; 0 and 0 where the
/// map says nothing: no light goes there. Below 0 when the map itself is to be asked (`sun_in_cell`).
fn lamp_step(step: LampAt, high: f32) -> vec2<f32> {
    var said = vec2<f32>(0.0);
    let distance = max(step.at.z, step.lens.x);
    let from_middle = step.at.xy / distance;
    if (step.there && step.at.z > step.lens.x && step.at.z < step.lens.y && all(abs(from_middle) <= vec2<f32>(1.0))) {
        said = vec2<f32>(-1.0);
        // In parts of the map: how long the step is, and the blocks it asks (`sun_in_cell`), at least
        // two of them along the map.
        let long = length(step.way.xy - from_middle * step.way.z) * 0.5 / distance;
        let wide = max(high * 0.25 / (step.lens.z * distance), long * 0.25);
        let finest = f32(step.across) * step.place.z;
        let wanted = log2(max(wide * finest * 2.0, 1e-3));
        let size = u32(clamp(round(wanted), 1.0, min(f32(SHEET_SIZES), floor(log2(finest) + 0.5))));
        let along = f32(sheet_along(size, step.across));
        // Held to the map: past its edge the edge goes on, or a neighbour's shadow would come in.
        let own = along * step.place.z;
        let at = step.place.xy * along + clamp((from_middle * 0.5 + 0.5) * own, vec2<f32>(0.5), vec2<f32>(own - 0.5)) - 0.5;
        let first = floor(at);
        let place = vec2<f32>(sheet_place(step.corner, size, step.across)) + first + 1.0;
        let four = textureGather(0, lamp_blocks, between_blocks, place / vec2<f32>(textureDimensions(lamp_blocks)));
        if (wanted >= 0.5 && !say_too_little(four)) {
            // Two centimetres before the point, as `map_reaches` looks.
            let half_way = abs(step.way.z) * 0.5;
            let front = lens_depth(distance - half_way - 0.02, step.lens);
            let back = lens_depth(distance + half_way - 0.02, step.lens);
            said = vec2<f32>(four_lit(four, at - first, (front + back) * 0.5, max(back - front, 1e-5)), 1.0);
        }
    }
    return said;
}

/// How much of that part of the cell a light reaches; `point` alone where nothing is cut into blocks,
/// and where many points of a cell are asked to know what is right.
///
/// All of it is one place that asks the blocks and one that asks a map, in loops: every call is a
/// copy, and Direct3D 12's old compiler takes long over each.
fn lamp_here(light: GpuLight, index: u32, point: vec3<f32>, spot: bool) -> f32 {
    if (light.params.z < 0.5) {
        return 1.0;
    }
    let maps = lamp_maps(index, spot);
    if (maps.entry < 0 && maps.own < 0) {
        return 1.0;
    }
    let steps = select(lamp_steps, 0u, air.others.z >= 1.0 || lamps_across(textureDimensions(lamp_blocks).x) == 0u);
    let cell = cell_across(lamp_part.xy, (lamp_part.z + lamp_part.w) * 0.5);
    let way = (cell_point(lamp_part.xy, lamp_part.w) - cell_point(lamp_part.xy, lamp_part.z)) / f32(lamp_steps);
    var share = 0.0;
    for (var before = 0u; before < 2u; before = before + 1u) {
        let part = select(maps.blend, 1.0 - maps.blend, before == 1u);
        if (part <= 0.0) {
            continue;
        }
        var sum = vec2<f32>(0.0);
        // A step more, at the point itself, where the maps say nothing of the others: a line past
        // the edge of the map, and the point may still be in it.
        for (var step = 0u; step <= steps; step = step + 1u) {
            let turn = lamp_first + step;
            var at = point;
            var said = vec2<f32>(-1.0);
            var places = 1u;
            if (step < steps) {
                let beside_middle = aside_in_cell(cell.sides, turn) / vec2<f32>(air.cells.xy);
                at = cell_point(lamp_part.xy + beside_middle, mix(lamp_part.z, lamp_part.w, (f32(step) + 0.5) / f32(steps)));
                said = lamp_step(lamp_at(light, maps, before == 0u, spot, at, way), min(cell.sides.x, cell.sides.y));
                places = PLACES;
            } else if (sum.y > 0.0) {
                break;
            }
            if (said.x < 0.0) {
                var lit = 0.0;
                for (var place = 0u; place < places; place = place + 1u) {
                    let aside = place_in_cell(turn * PLACES + place);
                    let beside = way * ((f32(place) + 0.5) / f32(PLACES) - 0.5) + cell.right * aside.x + cell.down * aside.y;
                    lit = lit + map_reaches(light, maps, before == 0u, at + select(beside, vec3<f32>(0.0), places == 1u), spot);
                }
                said = vec2<f32>(lit / f32(places), 1.0);
            }
            sum = sum + said;
        }
        share = share + part * sum.x / sum.y;
    }
    return share;
}
